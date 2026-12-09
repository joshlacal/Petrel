import Darwin
import Foundation
import os
import Petrel

#if os(iOS)
import UIKit
#endif

// MARK: - Report Model

struct BenchRowReport: Codable, Sendable {
    var payload: String
    var direction: String
    var bytes: Int
    var petrel: HostMeasurement
    var newCodable: HostMeasurement?
}

struct BridgeOverheadReport: Codable, Sendable {
    var payload: String
    var inEngineMedianNs: Double
    var viaCAbiMedianNs: Double
    var deltaNs: Double
    var overheadPct: Double
}

struct BenchFullReport: Codable, Sendable {
    var timestampISO8601: String
    var deviceModel: String
    var osVersion: String
    var arch: String
    var cpuCores: Int
    var thermalState: String
    var hostMinOS: String
    var backendStatus: String
    var fallbackVerified: Bool
    var samples: Int
    var targetSampleMs: Int
    var notes: [String]
    var rows: [BenchRowReport]
    var bridgeOverhead: BridgeOverheadReport?
}

// MARK: - Timing & Allocation Measurement (Host Side, iOS 18+ / macOS 15+)

@inline(never)
private func hostBlackHole<T>(_ value: T) {
    withExtendedLifetime(value) {}
}

private let hostSignposter = OSSignposter(subsystem: "blue.catbird.SerializationBench", category: "HostRunner")

private func hostMeasure(
    label: StaticString,
    samples: Int,
    targetSampleMs: Int,
    _ body: () throws -> Void
) rethrows -> HostMeasurement {
    let clock = ContinuousClock()
    let warmEnd = clock.now.advanced(by: .milliseconds(100))
    var warmIters = 0
    while clock.now < warmEnd {
        try body()
        warmIters += 1
    }
    let perOp = 0.1 / Double(max(warmIters, 1))
    let targetSec = Double(targetSampleMs) / 1000.0
    let iters = max(1, Int(targetSec / perOp))

    var perOpNs: [Double] = []
    perOpNs.reserveCapacity(samples)
    var totalElapsedNs: Double = 0

    let state = hostSignposter.beginInterval(label)
    for _ in 0 ..< samples {
        let start = clock.now
        for _ in 0 ..< iters {
            try body()
        }
        let elapsed = clock.now - start
        let ns = Double(elapsed.components.seconds) * 1e9 + Double(elapsed.components.attoseconds) / 1e9
        totalElapsedNs += ns
        perOpNs.append(ns / Double(iters))
    }
    hostSignposter.endInterval(label, state)

    let meanNs = totalElapsedNs / Double(max(samples * iters, 1))
    let opsPerSec = meanNs > 0 ? 1e9 / meanNs : 0

    perOpNs.sort()
    let median = perOpNs[perOpNs.count / 2]
    let minVal = perOpNs[0]
    let p95Index = min(perOpNs.count - 1, Int(Double(perOpNs.count - 1) * 0.95))
    let p95 = perOpNs[p95Index]

    var allocations: Int?
    var allocatedBytes: Int?
    if darwin_malloc_count_supported() {
        let allocRuns: UInt64 = 20
        var totalAllocs: UInt64 = 0
        var totalBytes: UInt64 = 0
        darwin_malloc_count_begin()
        for _ in 0 ..< allocRuns {
            try body()
        }
        darwin_malloc_count_end(&totalAllocs, &totalBytes)
        allocations = Int(totalAllocs / allocRuns)
        allocatedBytes = Int(totalBytes / allocRuns)
    }

    return HostMeasurement(
        meanNs: meanNs,
        opsPerSec: opsPerSec,
        medianNs: median,
        minNs: minVal,
        p95Ns: p95,
        itersPerSample: iters,
        allocations: allocations,
        allocatedBytes: allocatedBytes
    )
}

// MARK: - Hardware Info

private func hardwareIdentifier() -> String {
    #if os(macOS)
    var brandSize = 0
    if sysctlbyname("machdep.cpu.brand_string", nil, &brandSize, nil, 0) == 0, brandSize > 0 {
        var buf = [CChar](repeating: 0, count: brandSize)
        if sysctlbyname("machdep.cpu.brand_string", &buf, &brandSize, nil, 0) == 0 {
            let brand = String(cString: buf)
            if !brand.isEmpty { return brand }
        }
    }
    #endif
    var modelSize = 0
    let key = {
        #if os(macOS)
        return "hw.model"
        #else
        return "hw.machine"
        #endif
    }()
    if sysctlbyname(key, nil, &modelSize, nil, 0) == 0, modelSize > 0 {
        var buf = [CChar](repeating: 0, count: modelSize)
        if sysctlbyname(key, &buf, &modelSize, nil, 0) == 0 {
            return String(cString: buf)
        }
    }
    return "Unknown Apple Device"
}

private func thermalStateName(_ state: ProcessInfo.ThermalState) -> String {
    switch state {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    @unknown default: return "unknown"
    }
}

// MARK: - Benchmark Runner

enum BenchmarkRunner {
    struct Config: Sendable {
        var quick: Bool = false
        var forceFallback: Bool = false
        var fixturesDirectory: URL? = nil
        var explicitEnginePath: String? = nil
        var filter: String? = nil
    }

    private static func loadFixture(_ name: String, config: Config) throws -> Data {
        if let dir = config.fixturesDirectory {
            let url = dir.appendingPathComponent("\(name).json")
            return try Data(contentsOf: url)
        }
        if let url = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")
            ?? Bundle.main.url(forResource: name, withExtension: "json")
        {
            return try Data(contentsOf: url)
        }
        throw NSError(domain: "BenchmarkRunner", code: 404, userInfo: [
            NSLocalizedDescriptionKey: "Missing fixture \(name).json",
        ])
    }

    private static func petrelTimelineSummary(_ out: AppBskyFeedGetTimeline.Output) -> [String] {
        out.feed.map { item in
            let text = item.post.record.decoded(AppBskyFeedPost.self)?.text ?? ""
            return "\(item.post.uri.uriString())|\(item.post.author.handle.description)|\(item.post.likeCount ?? -1)|\(text)"
        }
    }

    static func runProfileOp(
        _ op: String,
        durationMs: Int,
        config: Config,
        log: @Sendable (String) -> Void
    ) throws {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
        let backend = SerializationBackend.resolve(
            forceFallback: config.forceFallback,
            explicitEnginePath: config.explicitEnginePath
        )
        log("Profile op: \(op) for \(durationMs) ms | backend: \(backend.description)")

        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .milliseconds(durationMs))
        var iters: Int64 = 0

        switch op {
        case "petrel-timeline-real-decode":
            let data = try loadFixture("timeline-real", config: config)
            let state = hostSignposter.beginInterval("Profile.Petrel.timeline-real.decode")
            while clock.now < end {
                hostBlackHole(try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: data))
                iters += 1
            }
            hostSignposter.endInterval("Profile.Petrel.timeline-real.decode", state)

        case "petrel-timeline-real-encode":
            let data = try loadFixture("timeline-real", config: config)
            let val = try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: data)
            let state = hostSignposter.beginInterval("Profile.Petrel.timeline-real.encode")
            while clock.now < end {
                hostBlackHole(try JSONEncoder().encode(val))
                iters += 1
            }
            hostSignposter.endInterval("Profile.Petrel.timeline-real.encode", state)

        case "new-timeline-real-decode":
            guard case let .newCodable(engine) = backend else {
                throw NSError(domain: "BenchmarkRunner", code: 2, userInfo: [NSLocalizedDescriptionKey: "NewCodable backend unavailable"])
            }
            let data = try loadFixture("timeline-real", config: config)
            let state = hostSignposter.beginInterval("Profile.NewCodable.timeline-real.decode")
            iters = engine.profileLoop(opKind: 0, json: data, durationMs: Int32(durationMs))
            hostSignposter.endInterval("Profile.NewCodable.timeline-real.decode", state)

        case "new-timeline-type-first-decode":
            guard case let .newCodable(engine) = backend else {
                throw NSError(domain: "BenchmarkRunner", code: 2, userInfo: [NSLocalizedDescriptionKey: "NewCodable backend unavailable"])
            }
            let data = try loadFixture("timeline-real-type-first", config: config)
            let state = hostSignposter.beginInterval("Profile.NewCodable.timeline-type-first.decode")
            iters = engine.profileLoop(opKind: 0, json: data, durationMs: Int32(durationMs))
            hostSignposter.endInterval("Profile.NewCodable.timeline-type-first.decode", state)

        case "new-timeline-real-encode":
            guard case let .newCodable(engine) = backend else {
                throw NSError(domain: "BenchmarkRunner", code: 2, userInfo: [NSLocalizedDescriptionKey: "NewCodable backend unavailable"])
            }
            let data = try loadFixture("timeline-real", config: config)
            let state = hostSignposter.beginInterval("Profile.NewCodable.timeline-real.encode")
            iters = engine.profileLoop(opKind: 1, json: data, durationMs: Int32(durationMs))
            hostSignposter.endInterval("Profile.NewCodable.timeline-real.encode", state)

        default:
            throw NSError(domain: "BenchmarkRunner", code: 3, userInfo: [NSLocalizedDescriptionKey: "Unknown profile op: \(op)"])
        }

        log("PROFILE_DONE op=\(op) iters=\(iters) durationMs=\(durationMs)")
    }

    static func runAll(
        config: Config,
        log: @Sendable (String) -> Void
    ) throws -> (report: BenchFullReport, markdown: String) {
        // Pin benchmark thread to Performance cores so macOS/iOS doesn't migrate
        // mid-suite onto an Efficiency core after sustained CPU usage.
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
        let samples = config.quick ? 5 : 15
        let targetMs = config.quick ? 40 : 150
        var notes: [String] = []
        var rows: [BenchRowReport] = []

        // 1. Explicitly verify fallback compatibility path BEFORE loading OS-27 engine.
        let forcedFallback = SerializationBackend.resolve(forceFallback: true)
        guard case .foundationFallback = forcedFallback else {
            throw NSError(domain: "BenchmarkRunner", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Forced fallback did not select Foundation Codable",
            ])
        }
        let fallbackTimelineData = try loadFixture("timeline-real", config: config)
        let fallbackDecoded = try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: fallbackTimelineData)
        let fallbackReencoded = try JSONEncoder().encode(fallbackDecoded)
        let fallbackRoundTrip = try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: fallbackReencoded)
        let fallbackVerified = petrelTimelineSummary(fallbackDecoded) == petrelTimelineSummary(fallbackRoundTrip)
            && fallbackDecoded.feed.count == 29
        guard fallbackVerified else {
            throw NSError(domain: "BenchmarkRunner", code: 11, userInfo: [
                NSLocalizedDescriptionKey: "Foundation fallback verification failed",
            ])
        }
        let fbNote = "✓ Fallback compatibility verified (iOS 18+ / macOS 15+ Foundation path decoded & round-tripped 29 items without loading OS-27 engine)"
        notes.append(fbNote)
        log(fbNote)

        // 2. Resolve actual runtime backend (dlopen OS-27 engine only inside #available(iOS 27, macOS 27, *)).
        let backend = SerializationBackend.resolve(
            forceFallback: config.forceFallback,
            explicitEnginePath: config.explicitEnginePath
        )
        log("Active backend: \(backend.description)")

        let engine: NewCodableDynamicEngine? = {
            if case let .newCodable(e) = backend { return e }
            return nil
        }()

        // 3. Timelines
        let timelines: [(name: String, file: String)] = [
            ("getTimeline 50 posts (canonical valid-CID)", "timeline-valid-50"),
            ("getTimeline 50 posts (canonical valid-CID, minified)", "timeline-valid-50.min"),
            ("getTimeline 29 items (real)", "timeline-real"),
            ("getTimeline 29 items (real, $type moved first)", "timeline-real-type-first"),
            ("discover feed (real)", "feed-discover-real"),
            ("getTimeline 50 posts [placeholder-only]", "timeline-synthetic-50"),
        ]

        var typeFirstInEngineNs: Double?

        for tl in timelines {
            let data = try loadFixture(tl.file, config: config)
            let petrelVal = try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: data)
            let petrelEncoded = try JSONEncoder().encode(petrelVal)
            let petrelSum = petrelTimelineSummary(petrelVal)

            if let engine {
                let (ncVerify, ncEncoded) = try engine.verifyTimeline(json: data, petrelEncoded: petrelEncoded)
                guard ncVerify.summary == petrelSum else {
                    throw NSError(domain: "BenchmarkRunner", code: 20, userInfo: [
                        NSLocalizedDescriptionKey: "\(tl.name): decoded posts differ between Petrel and NewCodable",
                    ])
                }
                guard ncVerify.petrelRoundTripOK else {
                    throw NSError(domain: "BenchmarkRunner", code: 21, userInfo: [
                        NSLocalizedDescriptionKey: "\(tl.name): Petrel→NewCodable round trip failed",
                    ])
                }
                let petrelFromNew = try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: ncEncoded)
                guard petrelTimelineSummary(petrelFromNew) == petrelSum else {
                    throw NSError(domain: "BenchmarkRunner", code: 22, userInfo: [
                        NSLocalizedDescriptionKey: "\(tl.name): NewCodable→Petrel round trip failed",
                    ])
                }
                let unknownText = ncVerify.unknowns.isEmpty
                    ? "none"
                    : ncVerify.unknowns.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: ", ")
                let msg = "✓ \(tl.name): \(ncVerify.itemCount) items match; round trips OK; untyped: \(unknownText) (encoded Petrel \(petrelEncoded.count) B, NewCodable \(ncEncoded.count) B)"
                notes.append(msg)
                log(msg)
            } else {
                let msg = "✓ \(tl.name): \(petrelVal.feed.count) items (Foundation fallback only; encoded \(petrelEncoded.count) B)"
                notes.append(msg)
                log(msg)
            }

            if config.filter == nil || tl.name.contains(config.filter!) {
                let pd = try hostMeasure(label: "Petrel.decode.timeline", samples: samples, targetSampleMs: targetMs) {
                    hostBlackHole(try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: data))
                }
                let pe = try hostMeasure(label: "Petrel.encode.timeline", samples: samples, targetSampleMs: targetMs) {
                    hostBlackHole(try JSONEncoder().encode(petrelVal))
                }
                let ncPair = try engine?.benchTimeline(json: data, samples: samples, targetMs: targetMs)
                if tl.file == "timeline-real-type-first" {
                    typeFirstInEngineNs = ncPair?.decode.medianNs
                }
                rows.append(BenchRowReport(payload: tl.name, direction: "decode", bytes: data.count, petrel: pd, newCodable: ncPair?.decode))
                rows.append(BenchRowReport(payload: tl.name, direction: "encode", bytes: petrelEncoded.count, petrel: pe, newCodable: ncPair?.encode))
            }
        }

        // 4. Profile
        do {
            let name = "getProfile (real)"
            let data = try loadFixture("profile-real", config: config)
            let petrelVal = try JSONDecoder().decode(AppBskyActorDefs.ProfileViewDetailed.self, from: data)
            let petrelEncoded = try JSONEncoder().encode(petrelVal)

            if let engine {
                let (ncVerify, ncEncoded) = try engine.verifyProfile(json: data)
                guard ncVerify.handle == petrelVal.handle.description,
                      ncVerify.followersCount == petrelVal.followersCount,
                      ncVerify.description == petrelVal.description
                else {
                    throw NSError(domain: "BenchmarkRunner", code: 30, userInfo: [NSLocalizedDescriptionKey: "profile differs"])
                }
                let back = try JSONDecoder().decode(AppBskyActorDefs.ProfileViewDetailed.self, from: ncEncoded)
                guard back.did.didString() == petrelVal.did.didString(),
                      back.postsCount == petrelVal.postsCount
                else {
                    throw NSError(domain: "BenchmarkRunner", code: 31, userInfo: [NSLocalizedDescriptionKey: "profile round trip failed"])
                }
                let msg = "✓ \(name): fields match; round trip OK"
                notes.append(msg)
                log(msg)
            }

            if config.filter == nil || name.contains(config.filter!) {
                let pd = try hostMeasure(label: "Petrel.decode.profile", samples: samples, targetSampleMs: targetMs) {
                    hostBlackHole(try JSONDecoder().decode(AppBskyActorDefs.ProfileViewDetailed.self, from: data))
                }
                let pe = try hostMeasure(label: "Petrel.encode.profile", samples: samples, targetSampleMs: targetMs) {
                    hostBlackHole(try JSONEncoder().encode(petrelVal))
                }
                let ncPair = try engine?.benchProfile(json: data, samples: samples, targetMs: targetMs)
                rows.append(BenchRowReport(payload: name, direction: "decode", bytes: data.count, petrel: pd, newCodable: ncPair?.decode))
                rows.append(BenchRowReport(payload: name, direction: "encode", bytes: petrelEncoded.count, petrel: pe, newCodable: ncPair?.encode))
            }
        }

        // 5. Untyped tree floor
        do {
            let name = "timeline (real), untyped tree"
            if config.filter == nil || name.contains(config.filter!) {
                let data = try loadFixture("timeline-real", config: config)
                let p = try hostMeasure(label: "Petrel.parse.untyped", samples: samples, targetSampleMs: targetMs) {
                    hostBlackHole(try JSONSerialization.jsonObject(with: data))
                }
                let n = try engine?.benchUntyped(json: data, samples: samples, targetMs: targetMs)
                rows.append(BenchRowReport(payload: name, direction: "parse", bytes: data.count, petrel: p, newCodable: n))
            }
        }

        // 6. C-ABI dynamic bridge overhead check (zero-copy call crossing dlopen boundary per op)
        var bridgeOverhead: BridgeOverheadReport?
        if let engine, let inEngineNs = typeFirstInEngineNs {
            let data = try loadFixture("timeline-real-type-first", config: config)
            let viaCAbi = hostMeasure(label: "Bridge.cabi.decode", samples: samples, targetSampleMs: targetMs) {
                let rc = engine.decodeTimelineOnce(json: data)
                precondition(rc == 29)
            }
            let delta = viaCAbi.medianNs - inEngineNs
            let pct = (delta / inEngineNs) * 100.0
            bridgeOverhead = BridgeOverheadReport(
                payload: "getTimeline 29 items (real, $type moved first)",
                inEngineMedianNs: inEngineNs,
                viaCAbiMedianNs: viaCAbi.medianNs,
                deltaNs: delta,
                overheadPct: pct
            )
        }

        #if os(iOS)
        let hostMinOS = "iOS 18.0"
        #elseif os(macOS)
        let hostMinOS = "macOS 15.0"
        #else
        let hostMinOS = "unknown"
        #endif

        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif

        let report = BenchFullReport(
            timestampISO8601: ISO8601DateFormatter().string(from: Date()),
            deviceModel: hardwareIdentifier(),
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            arch: arch,
            cpuCores: ProcessInfo.processInfo.activeProcessorCount,
            thermalState: thermalStateName(ProcessInfo.processInfo.thermalState),
            hostMinOS: hostMinOS,
            backendStatus: backend.description,
            fallbackVerified: fallbackVerified,
            samples: samples,
            targetSampleMs: targetMs,
            notes: notes,
            rows: rows,
            bridgeOverhead: bridgeOverhead
        )

        let md = formatMarkdown(report)
        log("\n" + md)
        return (report, md)
    }

    private static func fmt(_ ns: Double) -> String {
        ns >= 1_000_000 ? String(format: "%.2f ms", ns / 1_000_000) : String(format: "%.1f µs", ns / 1000)
    }

    private static func fmtKB(_ bytes: Int) -> String {
        bytes >= 1024 ? String(format: "%.1f KB", Double(bytes) / 1024.0) : "\(bytes) B"
    }

    private static func mbps(_ bytes: Int, _ ns: Double) -> String {
        String(format: "%.0f MB/s", Double(bytes) / (ns / 1e9) / 1_000_000)
    }

    static func formatMarkdown(_ report: BenchFullReport) -> String {
        var lines: [String] = []
        lines.append("Device: \(report.deviceModel) (\(report.arch), \(report.cpuCores) cores)")
        lines.append("OS: \(report.osVersion) | Host Deployment Floor: \(report.hostMinOS) | Thermal: \(report.thermalState)")
        lines.append("Backend: \(report.backendStatus) | Fallback Verified: \(report.fallbackVerified ? "YES" : "NO")")
        lines.append("Sampling: \(report.samples) samples, \(report.targetSampleMs) ms target/sample (mean/p50/p95 paired explicitly; ops/s = 1e9/meanNs).")
        lines.append("")

        let hasNew = report.rows.contains { $0.newCodable != nil }
        if hasNew {
            lines.append("| Payload | Op | Size | Petrel (mean / p50 / p95) | NewCodable (mean / p50 / p95) | Speedup (mean) | Allocs Petrel → NewCodable | Alloc Bytes Petrel → NewCodable |")
            lines.append("|---|---|---|---|---|---|---|---|")
            for r in report.rows {
                let pMean = r.petrel.meanNs ?? r.petrel.medianNs
                let pStr = "\(fmt(pMean)) / \(fmt(r.petrel.medianNs)) / \(fmt(r.petrel.p95Ns)) (\(mbps(r.bytes, pMean)))"
                if let n = r.newCodable {
                    let nMean = n.meanNs ?? n.medianNs
                    let nStr = "\(fmt(nMean)) / \(fmt(n.medianNs)) / \(fmt(n.p95Ns)) (\(mbps(r.bytes, nMean)))"
                    let sp = String(format: "%.1f×", pMean / nMean)
                    let aStr = (r.petrel.allocations != nil && n.allocations != nil)
                        ? "\(r.petrel.allocations!) → \(n.allocations!)"
                        : "n/a"
                    let bStr = (r.petrel.allocatedBytes != nil && n.allocatedBytes != nil)
                        ? "\(fmtKB(r.petrel.allocatedBytes!)) → \(fmtKB(n.allocatedBytes!))"
                        : "n/a"
                    lines.append("| \(r.payload) | \(r.direction) | \(r.bytes / 1024) KB | \(pStr) | \(nStr) | \(sp) | \(aStr) | \(bStr) |")
                } else {
                    lines.append("| \(r.payload) | \(r.direction) | \(r.bytes / 1024) KB | \(pStr) | fallback | — | \(r.petrel.allocations.map(String.init) ?? "n/a") | \(r.petrel.allocatedBytes.map(fmtKB) ?? "n/a") |")
                }
            }
        } else {
            lines.append("| Payload | Op | Size | Petrel Foundation Fallback (mean / p50 / p95) | Allocs | Alloc Bytes |")
            lines.append("|---|---|---|---|---|---|")
            for r in report.rows {
                let pMean = r.petrel.meanNs ?? r.petrel.medianNs
                let pStr = "\(fmt(pMean)) / \(fmt(r.petrel.medianNs)) / \(fmt(r.petrel.p95Ns)) (\(mbps(r.bytes, pMean)))"
                lines.append("| \(r.payload) | \(r.direction) | \(r.bytes / 1024) KB | \(pStr) | \(r.petrel.allocations.map(String.init) ?? "n/a") | \(r.petrel.allocatedBytes.map(fmtKB) ?? "n/a") |")
            }
        }

        if let bo = report.bridgeOverhead {
            lines.append("")
            lines.append(String(
                format: "dlopen C-ABI Bridge Overhead (%@): in-engine %@ vs per-call C-ABI %@ (delta %+.1f µs / %+.1f%%)",
                bo.payload, fmt(bo.inEngineMedianNs), fmt(bo.viaCAbiMedianNs), bo.deltaNs / 1000.0, bo.overheadPct
            ))
        }
        return lines.joined(separator: "\n")
    }
}
