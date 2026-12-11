// Production Petrel serialization, syntax, DAG-CBOR, CAR, and macro benchmark harness.
//
// Usage:
//   swift run -c release SerializationBench [--quick] [--filter <substring>] [--json <path>] [--include-prototype]
//   swift run -c release SerializationBench --car-walk [--car-walk-rounds N]   (see CARWalkWorkloads.swift)
//   swift run -c release SerializationBench --profile-op <op> [--profile-ms 3000]
//   CBOR profile ops: w3-encode w3-decode-typed w3-decode-lazy w3-preflight w4-hydrate-eager w4-hydrate-lazy w4-open w6-ws-typed w6-relay w6-relay-records

import DarwinMallocCount
import Foundation
import SIMDSerialization
import NewCodableEngine
import Petrel
import PetrelCore
import PetrelCrypto
import PetrelNewCodableModels
import PetrelRepo

// MARK: - CLI Options

let args = CommandLine.arguments
let quick = args.contains("--quick")
let includePrototype = args.contains("--include-prototype")
let verifyBinaryOnly = args.contains("--verify-binary")
let filter: String? = args.firstIndex(of: "--filter").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
let jsonOutputPath: String? = args.firstIndex(of: "--json").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
let profileOp: String? = args.firstIndex(of: "--profile-op").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
let profileMs: Int = args.firstIndex(of: "--profile-ms").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 3000
let samples = quick ? 5 : 15
let targetSampleMs = quick ? 40 : 120

func matchesFilter(_ name: String) -> Bool {
    if verifyBinaryOnly { return false }
    guard let filter else { return true }
    // `|` separates alternatives: `--filter "W3|W4 car hydrate|W6"`.
    return filter.split(separator: "|").contains { name.localizedCaseInsensitiveContains($0) }
}

func check(_ condition: Bool, _ message: @autoclosure () -> String) {
    if !condition {
        FileHandle.standardError.write(Data("CHECK FAILED: \(message())\n".utf8))
        exit(1)
    }
}

// MARK: - Formatting & Structured Report

func fmtUs(_ ns: Double) -> String {
    let us = ns / 1_000.0
    if us >= 10_000 {
        return String(format: "%.2f ms", us / 1_000.0)
    } else if us >= 100 {
        return String(format: "%.1f µs", us)
    } else if us >= 10 {
        return String(format: "%.2f µs", us)
    } else {
        return String(format: "%.3f µs", us)
    }
}

func fmtOps(_ opsPerSec: Double) -> String {
    if opsPerSec >= 1_000_000 {
        return String(format: "%.2fM/s", opsPerSec / 1_000_000.0)
    } else if opsPerSec >= 10_000 {
        return String(format: "%.1fK/s", opsPerSec / 1_000.0)
    } else if opsPerSec >= 1_000 {
        return String(format: "%.2fK/s", opsPerSec / 1_000.0)
    } else {
        return String(format: "%.1f/s", opsPerSec)
    }
}

func fmtKB(_ bytes: Int) -> String {
    if bytes >= 1024 * 1024 {
        return String(format: "%.2f MB", Double(bytes) / (1024.0 * 1024.0))
    } else if bytes >= 1024 {
        return String(format: "%.1f KB", Double(bytes) / 1024.0)
    } else {
        return "\(bytes) B"
    }
}

func fmtMBps(_ bytes: Int?, _ meanNs: Double) -> String {
    guard let bytes, meanNs > 0 else { return "—" }
    let mbps = Double(bytes) / (meanNs / 1e9) / 1_000_000.0
    return String(format: "%.0f MB/s", mbps)
}

struct BenchEntry: Codable, Sendable {
    let suite: String
    let tier: String
    let name: String
    let direction: String
    let bytes: Int?
    let opsPerSec: Double
    let meanUs: Double
    let p50Us: Double
    let p95Us: Double
    let minUs: Double
    let mbPerSecMean: Double?
    let allocations: Int?
    let allocatedBytes: Int?
    let samples: Int
    let itersPerSample: Int
    let baselineName: String?
    let speedupVsBaselineMean: Double?
    /// Logical items per op (e.g. firehose frames) for `items/s` reporting.
    let itemsPerOp: Int?
    let itemLabel: String?
}

struct FullBenchReport: Codable, Sendable {
    let platform: String
    let arch: String
    let osVersion: String
    let cpuCores: Int
    let samples: Int
    let targetSampleMs: Int
    let entries: [BenchEntry]
}

var entries: [BenchEntry] = []

@MainActor
func recordEntry(
    suite: String,
    tier: String,
    name: String,
    direction: String,
    bytes: Int? = nil,
    measurement m: EngineMeasurement,
    baselineName: String? = nil,
    baselineMeasurement: EngineMeasurement? = nil,
    items: Int? = nil,
    itemLabel: String? = nil
) {
    let mbps = bytes.map { Double($0) / (m.meanNs / 1e9) / 1_000_000.0 }
    let speedup = baselineMeasurement.map { $0.meanNs / m.meanNs }
    entries.append(BenchEntry(
        suite: suite,
        tier: tier,
        name: name,
        direction: direction,
        bytes: bytes,
        opsPerSec: m.opsPerSec,
        meanUs: m.meanUs,
        p50Us: m.p50Us,
        p95Us: m.p95Us,
        minUs: m.minUs,
        mbPerSecMean: mbps,
        allocations: m.allocations,
        allocatedBytes: m.allocatedBytes,
        samples: m.samples,
        itersPerSample: m.itersPerSample,
        baselineName: baselineName,
        speedupVsBaselineMean: speedup,
        itemsPerOp: items,
        itemLabel: itemLabel
    ))
}

// MARK: - Production Correctness Helpers

func productionTimelineSummary(_ out: AppBskyFeedGetTimeline.Output) -> [String] {
    out.feed.map { item in
        let text = item.post.record.decoded(AppBskyFeedPost.self)?.text ?? ""
        return "\(item.post.uri.uriString())|\(item.post.author.handle.description)|\(item.post.likeCount ?? -1)|\(text)"
    }
}

func productionFeedSummary(_ out: AppBskyFeedGetFeed.Output) -> [String] {
    out.feed.map { item in
        let text = item.post.record.decoded(AppBskyFeedPost.self)?.text ?? ""
        return "\(item.post.uri.uriString())|\(item.post.author.handle.description)|\(item.post.likeCount ?? -1)|\(text)"
    }
}

func lazyTimelineHydratedSummary(_ out: AppBskyFeedGetTimeline.Output) throws -> [String] {
    try out.feed.map { item in
        let post = try item.post.record.decode(as: AppBskyFeedPost.self)
        return "\(item.post.uri.uriString())|\(item.post.author.handle.description)|\(item.post.likeCount ?? -1)|\(post.text)"
    }
}

// MARK: - Focused CPU Profile Loops (`--profile-op`)

@MainActor
func runProfileOp(_ op: String, durationMs: Int) throws {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: .milliseconds(durationMs))
    var iters = 0

    switch op {
    case "prod-timeline-valid50-decode":
        let data = BenchFixtures.fixture("timeline-valid-50")
        while clock.now < end {
            engineBlackHole(try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data))
            iters += 1
        }
    case "prod-timeline-valid50-min-decode":
        let data = BenchFixtures.fixture("timeline-valid-50.min")
        while clock.now < end {
            engineBlackHole(try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data))
            iters += 1
        }
    case "prod-timeline-valid50-encode":
        let data = BenchFixtures.fixture("timeline-valid-50")
        let val = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
        while clock.now < end {
            engineBlackHole(try JSONCoders.encode(val))
            iters += 1
        }
    case "prod-timeline-real-decode":
        let data = BenchFixtures.fixture("timeline-real")
        while clock.now < end {
            engineBlackHole(try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data))
            iters += 1
        }
    case "prod-timeline-real-encode":
        let data = BenchFixtures.fixture("timeline-real")
        let val = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
        while clock.now < end {
            engineBlackHole(try JSONCoders.encode(val))
            iters += 1
        }
    case "prod-timeline-valid50-extra1-decode":
        let (data, count) = try BenchFixtures.withExtraFieldOnEveryRecord(BenchFixtures.fixture("timeline-valid-50"))
        check(count > 0, "extra1 injected 0 records")
        while clock.now < end {
            engineBlackHole(try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data))
            iters += 1
        }
    case "prod-timeline-real-extra1-decode":
        let (data, count) = try BenchFixtures.withExtraFieldOnEveryRecord(BenchFixtures.fixture("timeline-real"))
        check(count > 0, "extra1 injected 0 records")
        while clock.now < end {
            engineBlackHole(try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data))
            iters += 1
        }
    case "prod-timeline-valid50-lazy-decode":
        let data = BenchFixtures.fixture("timeline-valid-50")
        while clock.now < end {
            let out = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
                try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
            }
            engineBlackHole(out)
            iters += 1
        }
    case "prod-timeline-valid50-lazy-hydrate50":
        let data = BenchFixtures.fixture("timeline-valid-50")
        while clock.now < end {
            let out = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
                try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
            }
            var chars = 0
            for item in out.feed {
                chars &+= try item.post.record.decode(as: AppBskyFeedPost.self).text.utf8.count
            }
            engineBlackHole(chars)
            iters += 1
        }
    case "petrel-timeline-real-decode":
        let data = BenchFixtures.fixture("timeline-real")
        while clock.now < end {
            engineBlackHole(try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: data))
            iters += 1
        }
    case "new-timeline-real-decode":
        let data = BenchFixtures.fixture("timeline-real")
        while clock.now < end {
            engineBlackHole(try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data))
            iters += 1
        }
    case "new-timeline-type-first-decode":
        let data = BenchFixtures.fixture("timeline-real-type-first")
        while clock.now < end {
            engineBlackHole(try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data))
            iters += 1
        }
    case "petrel-timeline-real-encode":
        let data = BenchFixtures.fixture("timeline-real")
        let val = try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: data)
        while clock.now < end {
            engineBlackHole(try JSONEncoder().encode(val))
            iters += 1
        }
    case "new-timeline-real-encode":
        let data = BenchFixtures.fixture("timeline-real")
        let val = try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data)
        while clock.now < end {
            engineBlackHole(try NewJSONEncoder().encodeToData(val))
            iters += 1
        }
    default:
        FileHandle.standardError.write(Data("Unknown --profile-op: \(op)\n".utf8))
        exit(2)
    }

    print("Profile loop \(op): \(iters) iterations in \(durationMs) ms")
}

// MARK: - W1a: Primary Production Full-Model Leaderboard (Tier 1: Eager Full Typed)

@MainActor
func benchProductionTimeline(_ label: String, fixture file: String, includeEncode: Bool = true) throws {
    let data = BenchFixtures.fixture(file)

    // Pre-timing correctness: NewCodable production JSONCoders == Foundation fallback + round-trip + DAG-CBOR
    let ncValue = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
    let fdValue = try _PetrelSerializationBackendControl.withFoundationFallback {
        try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
    }
    check(ncValue.feed.count == fdValue.feed.count, "\(label): feed count differs")
    check(ncValue.cursor == fdValue.cursor, "\(label): cursor differs")
    check(ncValue.feed == fdValue.feed, "\(label): NewCodable != Foundation decoded models")

    let ncEncoded = try JSONCoders.encode(ncValue)
    let fdEncoded = try _PetrelSerializationBackendControl.withFoundationFallback {
        try JSONCoders.encode(fdValue)
    }
    let ncRoundTrip = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: ncEncoded)
    let fdFromNC = try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: ncEncoded)
    check(productionTimelineSummary(ncRoundTrip) == productionTimelineSummary(ncValue), "\(label): NC round-trip failed")
    check(productionTimelineSummary(fdFromNC) == productionTimelineSummary(fdValue), "\(label): NC→Foundation round-trip failed")
    print("✓ [W1a] \(label): \(ncValue.feed.count) items; NC == Foundation; round-trips OK (in \(data.count) B, NC enc \(ncEncoded.count) B, FD enc \(fdEncoded.count) B)")

    if matchesFilter("W1a \(label)") {
        let fdDec = try engineMeasure(label: "FD.decode", samples: samples, targetSampleMs: targetSampleMs) {
            engineBlackHole(try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: data))
        }
        let ncDec = try engineMeasure(label: "Prod.decode", samples: samples, targetSampleMs: targetSampleMs) {
            engineBlackHole(try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data))
        }
        recordEntry(suite: "W1a", tier: "Tier 1 (Foundation)", name: "\(label) [Foundation]", direction: "decode", bytes: data.count, measurement: fdDec)
        recordEntry(suite: "W1a", tier: "Tier 1 (Eager)", name: "\(label) [Petrel JSONCoders]", direction: "decode", bytes: data.count, measurement: ncDec, baselineName: "Foundation", baselineMeasurement: fdDec)

        if includeEncode {
            let fdEnc = try engineMeasure(label: "FD.encode", samples: samples, targetSampleMs: targetSampleMs) {
                engineBlackHole(try JSONEncoder().encode(fdValue))
            }
            let ncEnc = try engineMeasure(label: "Prod.encode", samples: samples, targetSampleMs: targetSampleMs) {
                engineBlackHole(try JSONCoders.encode(ncValue))
            }
            recordEntry(suite: "W1a", tier: "Tier 1 (Foundation)", name: "\(label) [Foundation]", direction: "encode", bytes: fdEncoded.count, measurement: fdEnc)
            recordEntry(suite: "W1a", tier: "Tier 1 (Eager)", name: "\(label) [Petrel JSONCoders]", direction: "encode", bytes: ncEncoded.count, measurement: ncEnc, baselineName: "Foundation", baselineMeasurement: fdEnc)
        }
    }
}

@MainActor
func benchProductionDiscover() throws {
    let label = "discover feed (real)"
    let data = BenchFixtures.fixture("feed-discover-real")
    let ncValue = try JSONCoders.decode(AppBskyFeedGetFeed.Output.self, from: data)
    let fdValue = try JSONDecoder().decode(AppBskyFeedGetFeed.Output.self, from: data)
    check(ncValue.feed == fdValue.feed, "\(label): NC != Foundation")
    let ncEncoded = try JSONCoders.encode(ncValue)
    let fdEncoded = try JSONEncoder().encode(fdValue)
    let rt = try JSONCoders.decode(AppBskyFeedGetFeed.Output.self, from: ncEncoded)
    check(productionFeedSummary(rt) == productionFeedSummary(ncValue), "\(label): round-trip failed")
    print("✓ [W1a] \(label): \(ncValue.feed.count) items; NC == Foundation; round-trip OK (in \(data.count) B)")

    guard matchesFilter("W1a \(label)") else { return }
    let fdDec = try engineMeasure(label: "FD.discover.dec", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONDecoder().decode(AppBskyFeedGetFeed.Output.self, from: data))
    }
    let ncDec = try engineMeasure(label: "Prod.discover.dec", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.decode(AppBskyFeedGetFeed.Output.self, from: data))
    }
    recordEntry(suite: "W1a", tier: "Tier 1 (Foundation)", name: "\(label) [Foundation]", direction: "decode", bytes: data.count, measurement: fdDec)
    recordEntry(suite: "W1a", tier: "Tier 1 (Eager)", name: "\(label) [Petrel JSONCoders]", direction: "decode", bytes: data.count, measurement: ncDec, baselineName: "Foundation", baselineMeasurement: fdDec)

    let fdEnc = try engineMeasure(label: "FD.discover.enc", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONEncoder().encode(fdValue))
    }
    let ncEnc = try engineMeasure(label: "Prod.discover.enc", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.encode(ncValue))
    }
    recordEntry(suite: "W1a", tier: "Tier 1 (Foundation)", name: "\(label) [Foundation]", direction: "encode", bytes: fdEncoded.count, measurement: fdEnc)
    recordEntry(suite: "W1a", tier: "Tier 1 (Eager)", name: "\(label) [Petrel JSONCoders]", direction: "encode", bytes: ncEncoded.count, measurement: ncEnc, baselineName: "Foundation", baselineMeasurement: fdEnc)
}

@MainActor
func benchProductionProfile() throws {
    let label = "getProfile (real)"
    let data = BenchFixtures.fixture("profile-real")
    let ncValue = try JSONCoders.decode(AppBskyActorDefs.ProfileViewDetailed.self, from: data)
    let fdValue = try JSONDecoder().decode(AppBskyActorDefs.ProfileViewDetailed.self, from: data)
    check(ncValue == fdValue, "\(label): NC != Foundation")
    let ncEncoded = try JSONCoders.encode(ncValue)
    let fdEncoded = try JSONEncoder().encode(fdValue)
    let rt = try JSONCoders.decode(AppBskyActorDefs.ProfileViewDetailed.self, from: ncEncoded)
    check(rt == ncValue, "\(label): round-trip failed")
    print("✓ [W1a] \(label): NC == Foundation; round-trip OK (in \(data.count) B)")

    guard matchesFilter("W1a \(label)") else { return }
    let fdDec = try engineMeasure(label: "FD.profile.dec", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONDecoder().decode(AppBskyActorDefs.ProfileViewDetailed.self, from: data))
    }
    let ncDec = try engineMeasure(label: "Prod.profile.dec", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.decode(AppBskyActorDefs.ProfileViewDetailed.self, from: data))
    }
    recordEntry(suite: "W1a", tier: "Tier 1 (Foundation)", name: "\(label) [Foundation]", direction: "decode", bytes: data.count, measurement: fdDec)
    recordEntry(suite: "W1a", tier: "Tier 1 (Eager)", name: "\(label) [Petrel JSONCoders]", direction: "decode", bytes: data.count, measurement: ncDec, baselineName: "Foundation", baselineMeasurement: fdDec)

    let fdEnc = try engineMeasure(label: "FD.profile.enc", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONEncoder().encode(fdValue))
    }
    let ncEnc = try engineMeasure(label: "Prod.profile.enc", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.encode(ncValue))
    }
    recordEntry(suite: "W1a", tier: "Tier 1 (Foundation)", name: "\(label) [Foundation]", direction: "encode", bytes: fdEncoded.count, measurement: fdEnc)
    recordEntry(suite: "W1a", tier: "Tier 1 (Eager)", name: "\(label) [Petrel JSONCoders]", direction: "encode", bytes: ncEncoded.count, measurement: ncEnc, baselineName: "Foundation", baselineMeasurement: fdEnc)
}

// MARK: - W1b: 3-Tier Timeline Decode Separation (Eager vs Lazy Capture vs Realistic UI Hydration)

@MainActor
func benchThreeTierTimeline(_ label: String, fixture file: String) throws {
    let data = BenchFixtures.fixture(file)

    // Pre-timing correctness: .lazy hydrated records == .eager decoded records
    let eager = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
    let lazy = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
        try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
    }
    check(eager.feed.count == lazy.feed.count, "\(label) lazy: feed count differs")
    check(try lazyTimelineHydratedSummary(lazy) == productionTimelineSummary(eager), "\(label) lazy: hydrated records != eager")
    let nAll = eager.feed.count
    let nVisible = min(10, nAll)
    print("✓ [W1b] \(label) 3-tier parity OK (eager == lazy hydrated across \(nAll) items)")

    guard matchesFilter("W1b \(label)") else { return }

    // Tier 1: Eager full typed materialization + O(1) read all N posts
    let tier1 = try engineMeasure(label: "W1b.tier1.eager", samples: samples, targetSampleMs: targetSampleMs) {
        let out = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
        var chars = 0
        for item in out.feed {
            if let post = item.post.record.decoded(AppBskyFeedPost.self) {
                chars &+= post.text.utf8.count
            }
        }
        engineBlackHole(chars)
    }
    // Tier 1 repeated 2x access (O(1) concrete box cast, zero re-decode)
    let tier1Repeat2x = try engineMeasure(label: "W1b.tier1.repeat2x", samples: samples, targetSampleMs: targetSampleMs) {
        let out = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
        var chars = 0
        for _ in 0 ..< 2 {
            for item in out.feed {
                if let post = item.post.record.decoded(AppBskyFeedPost.self) {
                    chars &+= post.text.utf8.count
                }
            }
        }
        engineBlackHole(chars)
    }
    // Tier 2: Lazy raw JSON slice capture only (no record hydration)
    let tier2 = try engineMeasure(label: "W1b.tier2.lazy", samples: samples, targetSampleMs: targetSampleMs) {
        let out = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
        }
        engineBlackHole(out)
    }
    // Tier 3a: Lazy capture + hydrate first 10 visible records
    let tier3First10 = try engineMeasure(label: "W1b.tier3.first10", samples: samples, targetSampleMs: targetSampleMs) {
        let out = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
        }
        var chars = 0
        for i in 0 ..< nVisible {
            let post = try out.feed[i].post.record.decode(as: AppBskyFeedPost.self)
            chars &+= post.text.utf8.count
        }
        engineBlackHole(chars)
    }
    // Tier 3b: Lazy capture + hydrate all N records
    let tier3All = try engineMeasure(label: "W1b.tier3.all", samples: samples, targetSampleMs: targetSampleMs) {
        let out = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
        }
        var chars = 0
        for item in out.feed {
            let post = try item.post.record.decode(as: AppBskyFeedPost.self)
            chars &+= post.text.utf8.count
        }
        engineBlackHole(chars)
    }
    // Tier 3c: Lazy capture + 2x repeated access of all N records (shows uncached _Storage.rawJSON re-decode cost)
    let tier3Repeat2x = try engineMeasure(label: "W1b.tier3.repeat2x", samples: samples, targetSampleMs: targetSampleMs) {
        let out = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
        }
        var chars = 0
        for _ in 0 ..< 2 {
            for item in out.feed {
                let post = try item.post.record.decode(as: AppBskyFeedPost.self)
                chars &+= post.text.utf8.count
            }
        }
        engineBlackHole(chars)
    }

    recordEntry(suite: "W1b", tier: "Tier 1 (Eager)", name: "\(label): eager + read all \(nAll)", direction: "decode", bytes: data.count, measurement: tier1)
    recordEntry(suite: "W1b", tier: "Tier 1 (Eager)", name: "\(label): eager + 2x read all \(nAll)", direction: "decode", bytes: data.count, measurement: tier1Repeat2x, baselineName: "Tier 1", baselineMeasurement: tier1)
    recordEntry(suite: "W1b", tier: "Tier 2 (Lazy)", name: "\(label): lazy capture only", direction: "decode", bytes: data.count, measurement: tier2, baselineName: "Tier 1", baselineMeasurement: tier1)
    recordEntry(suite: "W1b", tier: "Tier 3 (UI Hydrate)", name: "\(label): lazy + hydrate first \(nVisible)", direction: "decode", bytes: data.count, measurement: tier3First10, baselineName: "Tier 1", baselineMeasurement: tier1)
    recordEntry(suite: "W1b", tier: "Tier 3 (UI Hydrate)", name: "\(label): lazy + hydrate all \(nAll)", direction: "decode", bytes: data.count, measurement: tier3All, baselineName: "Tier 1", baselineMeasurement: tier1)
    recordEntry(suite: "W1b", tier: "Tier 3 (UI Hydrate)", name: "\(label): lazy + 2x access all \(nAll) (uncached)", direction: "decode", bytes: data.count, measurement: tier3Repeat2x, baselineName: "Tier 1 2x", baselineMeasurement: tier1Repeat2x)
}

// MARK: - W1d: Generic (Untyped) Unknown Slots

/// Every unknown slot materialized as generic `ATProtoData`: the Foundation backend in `.lazy`
/// mode (the only way to get that before `withGenericUnknownDecoding`) against
/// `ATProtoDecoding.withGenericUnknownDecoding` on the `swift-serialization` backend.
@MainActor
func benchGenericUnknown(_ label: String, fixture file: String) throws {
    let data = BenchFixtures.fixture(file)
    func foundationGeneric() throws -> AppBskyFeedGetTimeline.Output {
        try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try _PetrelSerializationBackendControl.withFoundationFallback {
                try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
            }
        }
    }
    func directGeneric() throws -> AppBskyFeedGetTimeline.Output {
        try ATProtoDecoding.withGenericUnknownDecoding {
            try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
        }
    }

    // Pre-timing correctness: equal values, every slot generic, equal JSON (order-insensitive).
    let fdValue = try foundationGeneric()
    let ncValue = try directGeneric()
    check(fdValue.feed == ncValue.feed, "\(label) W1d: generic values differ")
    check(ncValue.feed.allSatisfy { $0.post.record.typeIdentifier != nil && $0.post.record.decoded(AppBskyFeedPost.self) == nil },
          "\(label) W1d: slot was typed, not generic")
    let fdEncoded = try _PetrelSerializationBackendControl.withFoundationFallback { try JSONCoders.encode(fdValue) }
    let ncEncoded = try JSONCoders.encode(ncValue)
    let fdObject = try JSONSerialization.jsonObject(with: fdEncoded) as? NSObject
    let ncObject = try JSONSerialization.jsonObject(with: ncEncoded) as? NSObject
    check(fdObject != nil && fdObject == ncObject, "\(label) W1d: re-encoded JSON differs")
    print("✓ [W1d] \(label): \(ncValue.feed.count) generic slots; Foundation-generic == direct generic")

    guard matchesFilter("W1d \(label)") else { return }
    let fdDec = try engineMeasure(label: "W1d.fd.decode", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try foundationGeneric())
    }
    let ncDec = try engineMeasure(label: "W1d.nc.decode", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try directGeneric())
    }
    let fdEnc = try engineMeasure(label: "W1d.fd.encode", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try _PetrelSerializationBackendControl.withFoundationFallback { try JSONCoders.encode(fdValue) })
    }
    let ncEnc = try engineMeasure(label: "W1d.nc.encode", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.encode(ncValue))
    }
    recordEntry(suite: "W1d", tier: "Generic (Foundation)", name: "\(label) [lazy + Foundation]", direction: "decode", bytes: data.count, measurement: fdDec)
    recordEntry(suite: "W1d", tier: "Generic (direct)", name: "\(label) [withGenericUnknownDecoding]", direction: "decode", bytes: data.count, measurement: ncDec, baselineName: "lazy + Foundation", baselineMeasurement: fdDec)
    recordEntry(suite: "W1d", tier: "Generic (Foundation)", name: "\(label) [lazy + Foundation]", direction: "encode", bytes: fdEncoded.count, measurement: fdEnc)
    recordEntry(suite: "W1d", tier: "Generic (direct)", name: "\(label) [withGenericUnknownDecoding]", direction: "encode", bytes: ncEncoded.count, measurement: ncEnc, baselineName: "lazy + Foundation", baselineMeasurement: fdEnc)
}

/// One post record as generic `ATProtoData` against the generated type, both through DAG-CBOR.
@MainActor
func benchGenericRecordCBOR() throws {
    let timeline = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: BenchFixtures.fixture("timeline-valid-50"))
    guard let post = timeline.feed.lazy.compactMap({ $0.post.record.decoded(AppBskyFeedPost.self) }).first else {
        check(false, "W1d record: no post")
        return
    }
    let bytes = try DAGCBOR.encode(post)
    let generic = try ATProtoData.decodedFromDAGCBOR(bytes)
    check(try DAGCBOR.encode(generic) == bytes, "W1d record: generic DAG-CBOR round-trip differs")
    check(try DAGCBOR.encode(AppBskyFeedPost.decodedFromDAGCBOR(bytes)) == bytes, "W1d record: typed DAG-CBOR round-trip differs")
    print("✓ [W1d] post record \(bytes.count) B: generic and typed DAG-CBOR round-trips OK")

    guard matchesFilter("W1d record") else { return }
    let typedDec = try engineMeasure(label: "W1d.rec.typed.decode", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try AppBskyFeedPost.decodedFromDAGCBOR(bytes))
    }
    let genericDec = try engineMeasure(label: "W1d.rec.generic.decode", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try ATProtoData.decodedFromDAGCBOR(bytes))
    }
    let typedEnc = try engineMeasure(label: "W1d.rec.typed.encode", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try DAGCBOR.encode(post))
    }
    let genericEnc = try engineMeasure(label: "W1d.rec.generic.encode", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try DAGCBOR.encode(generic))
    }
    recordEntry(suite: "W1d", tier: "Record (typed)", name: "post record DAG-CBOR [AppBskyFeedPost]", direction: "decode", bytes: bytes.count, measurement: typedDec)
    recordEntry(suite: "W1d", tier: "Record (generic)", name: "post record DAG-CBOR [ATProtoData]", direction: "decode", bytes: bytes.count, measurement: genericDec, baselineName: "typed", baselineMeasurement: typedDec)
    recordEntry(suite: "W1d", tier: "Record (typed)", name: "post record DAG-CBOR [AppBskyFeedPost]", direction: "encode", bytes: bytes.count, measurement: typedEnc)
    recordEntry(suite: "W1d", tier: "Record (generic)", name: "post record DAG-CBOR [ATProtoData]", direction: "encode", bytes: bytes.count, measurement: genericEnc, baselineName: "typed", baselineMeasurement: typedEnc)
}

// MARK: - W1c: Controlled Alternate & Adversarial Input Shapes

@MainActor
func benchAdversarialShapes(_ label: String, fixture file: String) throws {
    let baseData = BenchFixtures.fixture(file)
    let typeFirstData = try BenchFixtures.withTypeFirst(baseData)
    let typeLastData = try BenchFixtures.withTypeLast(baseData)
    let reorderedData = try BenchFixtures.withReorderedKeys(baseData)
    let (extra1Data, injectedCount) = try BenchFixtures.withExtraFieldOnEveryRecord(baseData)
    let (unknownTypeData, rewrittenCount) = try BenchFixtures.withUnknownRecordTypes(baseData)

    // Pre-timing correctness assertions for every shape variant
    let baseDecoded = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: baseData)
    let tfDecoded = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: typeFirstData)
    let tlDecoded = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: typeLastData)
    let reordDecoded = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: reorderedData)
    let extraDecoded = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: extra1Data)
    let unkDecoded = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: unknownTypeData)

    let baseSum = productionTimelineSummary(baseDecoded)
    check(productionTimelineSummary(tfDecoded) == baseSum, "\(label): $type-first != baseline")
    check(productionTimelineSummary(tlDecoded) == baseSum, "\(label): $type-last != baseline")
    check(productionTimelineSummary(reordDecoded) == baseSum, "\(label): reordered keys != baseline")
    check(productionTimelineSummary(extraDecoded) == baseSum, "\(label): +1 extraField posts != baseline")
    check(injectedCount >= baseDecoded.feed.count, "\(label): expected >= \(baseDecoded.feed.count) injected records, got \(injectedCount)")
    check(rewrittenCount >= baseDecoded.feed.count, "\(label): expected >= \(baseDecoded.feed.count) unknown-type records, got \(rewrittenCount)")

    // Verify "+1 extraField" actually preserved `_benchExtra: "probe"` on decoded feed posts
    var preservedExtras = 0
    for item in extraDecoded.feed {
        if let post = item.post.record.decoded(AppBskyFeedPost.self),
           case let .string(v) = post.extraFields["_benchExtra"], v == "probe"
        {
            preservedExtras += 1
        }
    }
    check(preservedExtras == extraDecoded.feed.count, "\(label): expected all \(extraDecoded.feed.count) posts to preserve _benchExtra, got \(preservedExtras)")

    // Verify unknown `$type` records fell back to untyped ATProtoData preserving `text`
    var preservedUnknown = 0
    for item in unkDecoded.feed {
        if !item.post.record.isTyped,
           item.post.record.typeIdentifier == "com.example.bench.unknownRecord",
           let dataObj = try? item.post.record.toData(),
           case let .object(dict) = dataObj,
           case .string = dict["text"]
        {
            preservedUnknown += 1
        }
    }
    check(preservedUnknown == unkDecoded.feed.count, "\(label): expected all \(unkDecoded.feed.count) unknown-$type records preserved as ATProtoData, got \(preservedUnknown)")

    print("✓ [W1c] \(label) shapes OK ($type-first == $type-last == reordered == +1 extraField[\(injectedCount) recs]; unknown-$type[\(rewrittenCount) recs] preserved)")

    guard matchesFilter("W1c \(label)") else { return }

    let mFirst = try engineMeasure(label: "W1c.typeFirst", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: typeFirstData))
    }
    let mLast = try engineMeasure(label: "W1c.typeLast", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: typeLastData))
    }
    let mReord = try engineMeasure(label: "W1c.reordered", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: reorderedData))
    }
    let mExtra = try engineMeasure(label: "W1c.extra1", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: extra1Data))
    }
    let mUnknown = try engineMeasure(label: "W1c.unknownType", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: unknownTypeData))
    }

    recordEntry(suite: "W1c", tier: "Shape ($type-first)", name: "\(label): $type-first (compact)", direction: "decode", bytes: typeFirstData.count, measurement: mFirst)
    recordEntry(suite: "W1c", tier: "Shape ($type-last)", name: "\(label): $type-last (compact)", direction: "decode", bytes: typeLastData.count, measurement: mLast, baselineName: "$type-first", baselineMeasurement: mFirst)
    recordEntry(suite: "W1c", tier: "Shape (reordered)", name: "\(label): reversed object keys", direction: "decode", bytes: reorderedData.count, measurement: mReord, baselineName: "$type-first", baselineMeasurement: mFirst)
    recordEntry(suite: "W1c", tier: "Shape (+1 extraField)", name: "\(label): +1 extraField (\(injectedCount) recs)", direction: "decode", bytes: extra1Data.count, measurement: mExtra, baselineName: "$type-first", baselineMeasurement: mFirst)
    recordEntry(suite: "W1c", tier: "Shape (unknown $type)", name: "\(label): unknown $type (\(rewrittenCount) recs)", direction: "decode", bytes: unknownTypeData.count, measurement: mUnknown, baselineName: "$type-first", baselineMeasurement: mFirst)
}

// MARK: - W2: ATProto Syntax Validation Sweep

@MainActor
func benchW2Syntax() throws {
    let dids = [
        "did:plc:z72i7hdynmk6r22z27h6tvur", "did:plc:ewvi7nxzyoun6zhxrhs64oiz",
        "did:web:bsky.app", "did:web:example.com%3A3000",
        "did:key:zQ3shokFTS3brHcDQrn82RUDfCZESWL1ZdCEJwekUDPQiYBme",
        "did:plc:", "DID:plc:bad",
    ]
    let handles = [
        "bsky.app", "jay.bsky.team", "alice-123.sub.domain.example.com",
        "MixedCase.Bsky.Social", "catbird.blue", "-bad.bsky.app", "foo.123",
    ]
    let nsids = [
        "app.bsky.feed.post", "app.bsky.feed.getTimeline", "com.atproto.repo.createRecord",
        "blue.catbird.mlsChat.sendMessage", "tools.ozone.moderation.emitEvent",
        "app.bsky", "app.bsky.feed.bad-name",
    ]
    let tids = [
        "3l5a7b6c2d4e6", "3k2yihcrp6f2c", "3jzfcijpj2z2a", "2222222222222",
        "jzzzzzzzzzzzz", "3l5a7b6c2d4e", "zzzzzzzzzzzzz",
    ]
    let rkeys = [
        "self", "3l5a7b6c2d4e6", "whats-hot", "my-custom_key.1:2~3",
        "app.bsky.feed.generator", "..", "bad/key",
    ]
    let aturis = [
        "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3l5a7b6c2d4e6",
        "at://jay.bsky.team/app.bsky.actor.profile/self",
        "at://did:web:bsky.app/app.bsky.feed.generator/whats-hot",
        "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz",
        "at:space/did:plc:z72i7hdynmk6r22z27h6tvur/blue.catbird.mlsChat.space/3l5a7b6c2d4e6",
        "https://bsky.app", "at://did:plc:z72i7hdynmk6r22z27h6tvur/bad",
    ]
    let datetimes = [
        "2026-12-09T09:15:32.123Z", "2024-02-29T23:59:59.999Z", "2025-07-04T12:00:00Z",
        "2026-03-15T18:30:45.123456+02:00", "1985-04-12T23:20:50.520Z",
        "2026-02-29T00:00:00Z", "2026-12-09 09:15:32Z",
    ]
    let langs = [
        "en", "ja", "en-US", "pt-BR", "zh-Hans", "hy-Latn-IT-arevela",
        "en-US-u-ca-gregory-x-private", "en--US", "123-US",
    ]

    // Pre-timing sanity check: 5 valid + 2 invalid in each 7-item list (7 valid + 2 invalid in langs)
    check(dids.filter { DID.isValidDID($0) }.count == 5, "W2 DID sanity failed")
    check(handles.filter { Handle.isValidHandle($0) }.count == 5, "W2 Handle sanity failed")
    check(nsids.filter { NSID.isValidNSID($0) }.count == 5, "W2 NSID sanity failed")
    check(tids.filter { TID.isValidTID($0) }.count == 5, "W2 TID sanity failed")
    check(rkeys.filter { RecordKey.isValidRecordKey($0) }.count == 5, "W2 RecordKey sanity failed")
    check(aturis.filter { ATProtocolURI.isValidATURI($0) }.count == 5, "W2 ATURI sanity failed")
    check(datetimes.filter { ATProtocolDate.isValidDatetime($0) }.count == 5, "W2 Datetime sanity failed")
    check(langs.filter { LanguageTag.isValid($0) }.count == 7, "W2 LanguageTag sanity failed")
    print("✓ [W2] Syntax sweep sanity OK (all 8 ATProto syntax families)")

    guard matchesFilter("W2 syntax") else { return }

    let mMix = engineMeasure(label: "W2.all8.mix580", samples: samples, targetSampleMs: targetSampleMs) {
        var acc = 0
        for _ in 0 ..< 10 {
            for s in dids { if DID.isValidDID(s) { acc &+= 1 } }
            for s in handles { if Handle.isValidHandle(s) { acc &+= 1 } }
            for s in nsids { if NSID.isValidNSID(s) { acc &+= 1 } }
            for s in tids { if TID.isValidTID(s) { acc &+= 1 } }
            for s in rkeys { if RecordKey.isValidRecordKey(s) { acc &+= 1 } }
            for s in aturis { if ATProtocolURI.isValidATURI(s) { acc &+= 1 } }
            for s in datetimes { if ATProtocolDate.isValidDatetime(s) { acc &+= 1 } }
            for s in langs { if LanguageTag.isValid(s) { acc &+= 1 } }
        }
        engineBlackHole(acc)
    }
    recordEntry(suite: "W2", tier: "Syntax (580 checks)", name: "all-8 ATProto validators (580 checks/op)", direction: "validate", measurement: mMix)
}

// W3 (DAG-CBOR), W4 hydration, and W6 (firehose) live in CBORWorkloads.swift.

// MARK: - W4: Authenticated CAR Repository Import (real-repo/repo.car)

@MainActor
func benchW4CARRepo() async throws {
    guard let carData = BenchFixtures.realRepoVector("repo.car"),
          let didDocData = BenchFixtures.realRepoVector("diddoc.json"),
          let expectedData = BenchFixtures.realRepoVector("expected.json")
    else {
        print("⚠ [W4] real-repo vectors not found under Tests/PetrelRepoTests/Vectors/real-repo; skipping W4.")
        return
    }

    struct RepoExpected: Decodable {
        let did: String
        let rev: String
        let commit: String
        let data: String
        let records: Int
        let frames: Int
    }
    let expected = try JSONDecoder().decode(RepoExpected.self, from: expectedData)
    let signingKey = try Repository.signingKey(fromDIDDocument: didDocData, did: expected.did)

    // Pre-timing oracle check (secp256k1 sig + all block SHA-256 CIDs + CBOR preflight + MST walk + DID match)
    let verifiedRepo = try await Repository.open(
        car: carData,
        verification: .signingKey(signingKey),
        expectedDID: expected.did,
        store: InMemoryRepositoryBlockStore()
    )
    check(verifiedRepo.did == expected.did, "W4 CAR: DID mismatch")
    check(verifiedRepo.revision.value == expected.rev, "W4 CAR: rev mismatch")
    check(verifiedRepo.commit.cid.string == expected.commit, "W4 CAR: commit CID mismatch")
    check(verifiedRepo.commit.dataCID.string == expected.data, "W4 CAR: MST root CID mismatch")
    check(verifiedRepo.commit.isSignatureVerified, "W4 CAR: signature not verified")
    check(verifiedRepo.statistics?.recordCount == expected.records, "W4 CAR: record count mismatch")
    print("✓ [W4] CAR repo.car verified (\(carData.count) B, \(expected.frames) blocks, \(expected.records) records, secp256k1 sig OK)")

    guard matchesFilter("W4 car") else { return }

    let mVerified = try await engineMeasureAsync(label: "W4.car.verified", samples: samples, targetSampleMs: max(targetSampleMs, 120)) {
        let repo = try await Repository.open(
            car: carData,
            verification: .signingKey(signingKey),
            expectedDID: expected.did,
            store: InMemoryRepositoryBlockStore()
        )
        engineBlackHole(repo)
    }
    recordEntry(suite: "W4", tier: "CAR (verified)", name: "real-repo/repo.car full verify (sig+SHA256+MST)", direction: "import", bytes: carData.count, measurement: mVerified)
}

// MARK: - W5: Swift Macros (Freestanding Literals + Attached Macros vs Foundation & @JSONCodable)

@MainActor
func benchW5Macros() throws {
    // Pre-timing correctness: freestanding literal macros == runtime parsed values
    let lit = MacroBenchPayloads.constructLiteralMacros()
    let rt = try MacroBenchPayloads.constructRuntimeParsed()
    check(lit.0 == rt.0 && lit.1 == rt.1 && lit.2 == rt.2 && lit.3 == rt.3, "W5 literal macros 0..3 mismatch")
    check(lit.4 == rt.4 && lit.5 == rt.5 && lit.6 == rt.6 && lit.7 == rt.7, "W5 literal macros 4..7 mismatch")

    let plain50Data = MacroBenchPayloads.makeBatch50JSON(withUnion: false)
    let union50Data = MacroBenchPayloads.makeBatch50JSON(withUnion: true)

    let recNC = try JSONCoders.decode([BenchMacroRecord].self, from: plain50Data)
    let recFD = try JSONDecoder().decode([BenchMacroRecord].self, from: plain50Data)
    let recNoExtraNC = try JSONCoders.decode([BenchMacroRecordNoExtra].self, from: plain50Data)
    let wireNC = try JSONCoders.decode([BenchMacroWireDoc].self, from: plain50Data)
    let refNC = try NewJSONDecoder().decode([BenchMacroJSONCodableRef].self, fromData: plain50Data)
    let unionNC = try JSONCoders.decode([BenchMacroTypedUnionRecord].self, from: union50Data)
    let unionFD = try JSONDecoder().decode([BenchMacroTypedUnionRecord].self, from: union50Data)

    check(recNC == recFD && recNC.count == 50, "W5 @ATProtoRecord NC != FD")
    check(recNoExtraNC.count == 50 && wireNC.count == 50 && refNC.count == 50, "W5 macro batch count mismatch")
    check(recNC[0].uri == refNC[0].uri && recNC[49].likeCount == refNC[49].likeCount, "W5 @ATProtoRecord != @JSONCodable ref")
    check(unionNC == unionFD && unionNC.count == 50, "W5 @ATProtoUnion NC != FD")

    let searchParams = BenchMacroSearchParams(
        q: "atproto simd",
        actor: try ATIdentifier(string: "jay.bsky.team"),
        limit: 50,
        since: #atDate("2026-12-09T09:15:32.123Z"),
        tags: ["swift", "atproto", "mls"],
        maxAge: 3600
    )
    check(searchParams.asQueryItems().count == 8, "W5 @Parametrizable query item count mismatch")
    print("✓ [W5] Swift macros verified (8 freestanding literals, @ATProtoRecord/@ATProtoObject/@ATProtoUnion, @PetrelWireCodable, @Parametrizable, @JSONCodable ref)")

    guard matchesFilter("W5 macro") else { return }

    // Freestanding literal macros vs runtime parsing (100x 8-type tuple per op)
    let mLit = engineMeasure(label: "W5.literals.macro", samples: samples, targetSampleMs: targetSampleMs) {
        for _ in 0 ..< 100 {
            engineBlackHole(MacroBenchPayloads.constructLiteralMacros())
        }
    }
    let mRt = try engineMeasure(label: "W5.literals.runtime", samples: samples, targetSampleMs: targetSampleMs) {
        for _ in 0 ..< 100 {
            engineBlackHole(try MacroBenchPayloads.constructRuntimeParsed())
        }
    }
    recordEntry(suite: "W5", tier: "Literal Macros", name: "runtime parse 8 syntax types ×100", direction: "construct", measurement: mRt)
    recordEntry(suite: "W5", tier: "Literal Macros", name: "literal macros (#did..#languageTag) ×100", direction: "construct", measurement: mLit, baselineName: "runtime", baselineMeasurement: mRt)

    // @Parametrizable (100 calls/op)
    let mParams = engineMeasure(label: "W5.parametrizable", samples: samples, targetSampleMs: targetSampleMs) {
        for _ in 0 ..< 100 {
            engineBlackHole(searchParams.asQueryItems())
        }
    }
    recordEntry(suite: "W5", tier: "Attached Macros", name: "@Parametrizable asQueryItems() ×100", direction: "encode", measurement: mParams)

    // 50-item batch decode & encode: @ATProtoRecord (FD vs NC), preserveExtraFields:false, @PetrelWireCodable, @JSONCodable ref, @ATProtoUnion
    let mRecFDDec = try engineMeasure(label: "W5.rec.fd.dec", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONDecoder().decode([BenchMacroRecord].self, from: plain50Data))
    }
    let mRecNCDec = try engineMeasure(label: "W5.rec.nc.dec", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.decode([BenchMacroRecord].self, from: plain50Data))
    }
    let mRecNoExtraDec = try engineMeasure(label: "W5.recNoEx.dec", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.decode([BenchMacroRecordNoExtra].self, from: plain50Data))
    }
    let mWireDec = try engineMeasure(label: "W5.wire.dec", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.decode([BenchMacroWireDoc].self, from: plain50Data))
    }
    let mRefDec = try engineMeasure(label: "W5.jsoncodable.dec", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try NewJSONDecoder().decode([BenchMacroJSONCodableRef].self, fromData: plain50Data))
    }
    let mUnionFDDec = try engineMeasure(label: "W5.union.fd.dec", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONDecoder().decode([BenchMacroTypedUnionRecord].self, from: union50Data))
    }
    let mUnionNCDec = try engineMeasure(label: "W5.union.nc.dec", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.decode([BenchMacroTypedUnionRecord].self, from: union50Data))
    }

    let mRecFDEnc = try engineMeasure(label: "W5.rec.fd.enc", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONEncoder().encode(recFD))
    }
    let mRecNCEnc = try engineMeasure(label: "W5.rec.nc.enc", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.encode(recNC))
    }
    let mRefEnc = try engineMeasure(label: "W5.jsoncodable.enc", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try NewJSONEncoder().encodeToData(refNC))
    }
    let mUnionNCEnc = try engineMeasure(label: "W5.union.nc.enc", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONCoders.encode(unionNC))
    }

    recordEntry(suite: "W5", tier: "Attached Macros", name: "@ATProtoRecord 50-batch [Foundation]", direction: "decode", bytes: plain50Data.count, measurement: mRecFDDec)
    recordEntry(suite: "W5", tier: "Attached Macros", name: "@ATProtoRecord 50-batch [NewCodable]", direction: "decode", bytes: plain50Data.count, measurement: mRecNCDec, baselineName: "Foundation", baselineMeasurement: mRecFDDec)
    recordEntry(suite: "W5", tier: "Attached Macros", name: "@ATProtoRecord(noExtra) 50-batch [NC]", direction: "decode", bytes: plain50Data.count, measurement: mRecNoExtraDec, baselineName: "Foundation", baselineMeasurement: mRecFDDec)
    recordEntry(suite: "W5", tier: "Attached Macros", name: "@PetrelWireCodable 50-batch [NC]", direction: "decode", bytes: plain50Data.count, measurement: mWireDec, baselineName: "Foundation", baselineMeasurement: mRecFDDec)
    recordEntry(suite: "W5", tier: "Wave 5E Ref", name: "@JSONCodable 50-batch [NewCodable ref]", direction: "decode", bytes: plain50Data.count, measurement: mRefDec, baselineName: "Foundation", baselineMeasurement: mRecFDDec)
    recordEntry(suite: "W5", tier: "Attached Macros", name: "@ATProtoRecord+@ATProtoUnion 50 [FD]", direction: "decode", bytes: union50Data.count, measurement: mUnionFDDec)
    recordEntry(suite: "W5", tier: "Attached Macros", name: "@ATProtoRecord+@ATProtoUnion 50 [NC]", direction: "decode", bytes: union50Data.count, measurement: mUnionNCDec, baselineName: "Foundation", baselineMeasurement: mUnionFDDec)

    recordEntry(suite: "W5", tier: "Attached Macros", name: "@ATProtoRecord 50-batch [Foundation]", direction: "encode", bytes: plain50Data.count, measurement: mRecFDEnc)
    recordEntry(suite: "W5", tier: "Attached Macros", name: "@ATProtoRecord 50-batch [NewCodable]", direction: "encode", bytes: plain50Data.count, measurement: mRecNCEnc, baselineName: "Foundation", baselineMeasurement: mRecFDEnc)
    recordEntry(suite: "W5", tier: "Wave 5E Ref", name: "@JSONCodable 50-batch [NewCodable ref]", direction: "encode", bytes: plain50Data.count, measurement: mRefEnc, baselineName: "Foundation", baselineMeasurement: mRecFDEnc)
    recordEntry(suite: "W5", tier: "Attached Macros", name: "@ATProtoRecord+@ATProtoUnion 50 [NC]", direction: "encode", bytes: union50Data.count, measurement: mUnionNCEnc)
}

// MARK: - Untyped Tree Floor & Optional Prototype Comparison

@MainActor
func benchFloors() throws {
    let data = BenchFixtures.fixture("timeline-real")
    guard matchesFilter("floor untyped") else { return }
    let p = try engineMeasure(label: "Floor.JSONSerialization", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONSerialization.jsonObject(with: data))
    }
    let n = try engineMeasure(label: "Floor.JSONPrimitive", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try NewJSONDecoder().decode(JSONPrimitive.self, fromData: data))
    }
    recordEntry(suite: "Floor", tier: "Untyped Tree", name: "timeline-real [JSONSerialization]", direction: "parse", bytes: data.count, measurement: p)
    recordEntry(suite: "Floor", tier: "Untyped Tree", name: "timeline-real [NewCodable JSONPrimitive]", direction: "parse", bytes: data.count, measurement: n, baselineName: "JSONSerialization", baselineMeasurement: p)
}

@MainActor
func benchPrototypeComparison() throws {
    for (label, file) in [
        ("timeline-valid-50 [prototype ~40 models]", "timeline-valid-50"),
        ("timeline-real [prototype ~40 models]", "timeline-real"),
    ] {
        let data = BenchFixtures.fixture(file)
        let prodVal = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: data)
        let protoVal = try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data)
        check(productionTimelineSummary(prodVal) == newTimelineSummary(protoVal), "\(label): prototype != production")
        guard matchesFilter("Prototype \(label)") else { continue }
        let mDec = try engineMeasure(label: "Proto.decode", samples: samples, targetSampleMs: targetSampleMs) {
            engineBlackHole(try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data))
        }
        let mEnc = try engineMeasure(label: "Proto.encode", samples: samples, targetSampleMs: targetSampleMs) {
            engineBlackHole(try NewJSONEncoder().encodeToData(protoVal))
        }
        recordEntry(suite: "Prototype", tier: "Prototype (~40 models)", name: label, direction: "decode", bytes: data.count, measurement: mDec)
        recordEntry(suite: "Prototype", tier: "Prototype (~40 models)", name: label, direction: "encode", bytes: data.count, measurement: mEnc)
    }
}

// MARK: - Entry Point

do {
    if verifyBinaryOnly {
        try await benchCBORSuites()
        exit(0)
    }
    if args.contains("--car-walk") {
        let rounds = args.firstIndex(of: "--car-walk-rounds").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 30
        try runCARWalkComparison(rounds: rounds)
        exit(0)
    }
    if let profileOp {
        if try runCARWalkProfileOp(profileOp, durationMs: profileMs) {
            exit(0)
        }
        if try await !runCBORProfileOp(profileOp, durationMs: profileMs) {
            try runProfileOp(profileOp, durationMs: profileMs)
        }
        exit(0)
    }

    // W1a: Primary full-model production leaderboard (all ~500 Lexicons via JSONCoders vs Foundation)
    try benchProductionTimeline("timeline-valid-50 (canonical pretty)", fixture: "timeline-valid-50")
    try benchProductionTimeline("timeline-valid-50.min (canonical minified)", fixture: "timeline-valid-50.min")
    try benchProductionTimeline("timeline-real ($type last)", fixture: "timeline-real")
    try benchProductionTimeline("timeline-real-type-first ($type first)", fixture: "timeline-real-type-first", includeEncode: false)
    try benchProductionDiscover()
    try benchProductionProfile()
    try benchProductionTimeline("timeline-synthetic-50 [placeholder-only]", fixture: "timeline-synthetic-50")

    // W1b: Explicit 3-tier timeline decode separation
    try benchThreeTierTimeline("timeline-valid-50", fixture: "timeline-valid-50")
    try benchThreeTierTimeline("timeline-real", fixture: "timeline-real")

    // W1d: Generic (untyped) unknown slots and records
    try benchGenericUnknown("timeline-valid-50", fixture: "timeline-valid-50")
    try benchGenericUnknown("timeline-real", fixture: "timeline-real")
    try benchGenericRecordCBOR()

    // W1c: Controlled alternate & adversarial input shapes
    try benchAdversarialShapes("timeline-valid-50", fixture: "timeline-valid-50")
    try benchAdversarialShapes("timeline-real", fixture: "timeline-real")

    // W2–W5 & untyped floor
    try benchW2Syntax()
    try await benchW4CARRepo()
    try await benchCBORSuites()
    try benchW5Macros()
    try benchFloors()
    if includePrototype {
        try benchPrototypeComparison()
    }
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}

#if os(Linux)
let platform = "Linux"
#elseif os(macOS)
let platform = "macOS"
#else
let platform = "other"
#endif
#if arch(x86_64)
let arch = "x86_64"
#elseif arch(arm64)
let arch = "arm64"
#else
let arch = "?"
#endif

let osVer = ProcessInfo.processInfo.operatingSystemVersionString
let cores = ProcessInfo.processInfo.activeProcessorCount

print("")
print("Platform: \(platform) \(arch) (\(osVer)), \(cores) cores | \(samples) samples, ~\(targetSampleMs) ms/sample")
print("Statistics: ops/s = 1e9 / meanNs (mean µs = 1,000,000 / ops/s), paired explicitly with p50 µs and p95 µs.")
print("Allocs/Bytes: Darwin malloc_logger in a dedicated post-timing pass (zero timing interference).")
print("")
print("| Suite | Tier | Benchmark | Op | Size | ops/s | Mean µs | p50 µs | p95 µs | MB/s (mean) | Allocs | Alloc Bytes | vs Base (mean) |")
print("|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
for e in entries {
    let szStr = e.bytes.map(fmtKB) ?? "—"
    let allocStr = e.allocations.map(String.init) ?? "n/a"
    let bytesStr = e.allocatedBytes.map(fmtKB) ?? "n/a"
    let spStr = e.speedupVsBaselineMean.map { String(format: "%.2f×", $0) } ?? "—"
    let mbpsStr = e.mbPerSecMean.map { String(format: "%.0f MB/s", $0) } ?? "—"
    print("| \(e.suite) | \(e.tier) | \(e.name) | \(e.direction) | \(szStr) | \(fmtOps(e.opsPerSec)) | \(fmtUs(e.meanUs * 1_000.0)) | \(fmtUs(e.p50Us * 1_000.0)) | \(fmtUs(e.p95Us * 1_000.0)) | \(mbpsStr) | \(allocStr) | \(bytesStr) | \(spStr) |")
}

let itemRows = entries.filter { $0.itemsPerOp != nil }
if !itemRows.isEmpty {
    print("")
    print("| Suite | Benchmark | items/op | items/s | Mean µs/item | p50 µs/item | p95 µs/item | MB/s (mean) | Allocs/item | Alloc Bytes/item |")
    print("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|")
    for e in itemRows {
        let n = Double(e.itemsPerOp ?? 1)
        let perItem = { (us: Double) in fmtUs(us * 1_000.0 / n) }
        let allocStr = e.allocations.map { String(format: "%.1f", Double($0) / n) } ?? "n/a"
        let bytesStr = e.allocatedBytes.map { fmtKB(Int(Double($0) / n)) } ?? "n/a"
        let mbpsStr = e.mbPerSecMean.map { String(format: "%.0f MB/s", $0) } ?? "—"
        print("| \(e.suite) | \(e.name) | \(e.itemsPerOp ?? 0) \(e.itemLabel ?? "") | \(fmtOps(e.opsPerSec * n)) | \(perItem(e.meanUs)) | \(perItem(e.p50Us)) | \(perItem(e.p95Us)) | \(mbpsStr) | \(allocStr) | \(bytesStr) |")
    }
}

if let jsonOutputPath {
    let report = FullBenchReport(
        platform: platform,
        arch: arch,
        osVersion: osVer,
        cpuCores: cores,
        samples: samples,
        targetSampleMs: targetSampleMs,
        entries: entries
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let outData = try encoder.encode(report)
    try outData.write(to: URL(fileURLWithPath: jsonOutputPath))
    print("\nWrote JSON report -> \(jsonOutputPath)")
}
