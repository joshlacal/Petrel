// Decode/encode timing & allocation profiling: Petrel's production Foundation
// Codable path vs a swift-serialization (NewCodable) prototype of the same models.
//
//   swift run -c release SerializationBench [--quick] [--filter <substring>]
//   swift run -c release SerializationBench --profile-op <op> [--profile-ms 3000]

import DarwinMallocCount
import Foundation
import NewCodable
import NewCodableEngine
import Petrel
import PetrelNewCodableModels

// MARK: - Options

let args = CommandLine.arguments
let quick = args.contains("--quick")
let filter: String? = args.firstIndex(of: "--filter").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
let profileOp: String? = args.firstIndex(of: "--profile-op").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
let profileMs: Int = args.firstIndex(of: "--profile-ms").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 3000
let samples = quick ? 5 : 15
let targetSampleMs = quick ? 40 : 150

// MARK: - Fixtures

func fixture(_ name: String) -> Data {
    guard let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"),
          let data = try? Data(contentsOf: url)
    else { fatalError("missing fixture \(name)") }
    return data
}

// MARK: - Formatting & Assertions

func fmt(_ ns: Double) -> String {
    ns >= 1_000_000 ? String(format: "%.2f ms", ns / 1_000_000) : String(format: "%.1f µs", ns / 1000)
}

func fmtKB(_ bytes: Int) -> String {
    bytes >= 1024 ? String(format: "%.1f KB", Double(bytes) / 1024.0) : "\(bytes) B"
}

func mbps(_ bytes: Int, _ ns: Double) -> String {
    String(format: "%.0f MB/s", Double(bytes) / (ns / 1e9) / 1_000_000)
}

struct Row {
    var payload: String
    var direction: String
    var bytes: Int
    var petrel: EngineMeasurement
    var new: EngineMeasurement
}

var rows: [Row] = []

func check(_ condition: Bool, _ message: @autoclosure () -> String) {
    if !condition {
        FileHandle.standardError.write("CHECK FAILED: \(message())\n".data(using: .utf8)!)
        exit(1)
    }
}

// MARK: - Correctness helpers

func petrelTimelineSummary(_ out: AppBskyFeedGetTimeline.Output) -> [String] {
    out.feed.map { item in
        var text = ""
        if case let .knownType(value) = item.post.record, let post = value as? AppBskyFeedPost {
            text = post.text
        }
        return "\(item.post.uri.uriString())|\(item.post.author.handle.description)|\(item.post.likeCount ?? -1)|\(text)"
    }
}

// MARK: - Focused Instruments Profile Mode

@MainActor func runProfileOp(_ op: String, durationMs: Int) throws {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: .milliseconds(durationMs))
    var iters = 0

    switch op {
    case "petrel-timeline-real-decode":
        let data = fixture("timeline-real")
        while clock.now < end {
            engineBlackHole(try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: data))
            iters += 1
        }
    case "new-timeline-real-decode":
        let data = fixture("timeline-real")
        while clock.now < end {
            engineBlackHole(try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data))
            iters += 1
        }
    case "new-timeline-type-first-decode":
        let data = fixture("timeline-real-type-first")
        while clock.now < end {
            engineBlackHole(try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data))
            iters += 1
        }
    case "petrel-timeline-real-encode":
        let data = fixture("timeline-real")
        let val = try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: data)
        while clock.now < end {
            engineBlackHole(try JSONEncoder().encode(val))
            iters += 1
        }
    case "new-timeline-real-encode":
        let data = fixture("timeline-real")
        let val = try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data)
        while clock.now < end {
            engineBlackHole(try NewJSONEncoder().encodeToData(val))
            iters += 1
        }
    default:
        FileHandle.standardError.write("Unknown --profile-op: \(op)\n".data(using: .utf8)!)
        exit(2)
    }

    print("Profile loop \(op): \(iters) iterations in \(durationMs) ms")
}

// MARK: - Benchmarks

@MainActor func benchTimeline(_ name: String, fixture file: String) throws {
    let data = fixture(file)

    // Correctness: both decoders read the same posts.
    let petrelValue = try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: data)
    let newValue = try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data)
    check(petrelTimelineSummary(petrelValue) == newTimelineSummary(newValue), "\(name): decoded posts differ")

    // Round trips: NewCodable output is read back by Petrel and vice versa.
    let newEncoded = try NewJSONEncoder().encodeToData(newValue)
    let petrelEncoded = try JSONEncoder().encode(petrelValue)
    let petrelFromNew = try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: newEncoded)
    let newFromPetrel = try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: petrelEncoded)
    check(petrelTimelineSummary(petrelFromNew) == petrelTimelineSummary(petrelValue), "\(name): new→Petrel round trip")
    check(newTimelineSummary(newFromPetrel) == newTimelineSummary(newValue), "\(name): Petrel→new round trip")
    let unknowns = countUnknowns(newValue)
    let unknownText = unknowns.isEmpty ? "none" : unknowns.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: ", ")
    print("✓ \(name): \(newValue.feed.count) items match; round trips OK; untyped records/views: \(unknownText)")
    print("  encoded size: Petrel \(petrelEncoded.count) B, NewCodable \(newEncoded.count) B (input \(data.count) B)")

    if filter == nil || name.contains(filter!) {
        let pd = try engineMeasure(label: "Petrel.decode.timeline", samples: samples, targetSampleMs: targetSampleMs) {
            engineBlackHole(try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: data))
        }
        let nd = try engineMeasure(label: "NewCodable.decode.timeline", samples: samples, targetSampleMs: targetSampleMs) {
            engineBlackHole(try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data))
        }
        rows.append(Row(payload: name, direction: "decode", bytes: data.count, petrel: pd, new: nd))

        let pe = try engineMeasure(label: "Petrel.encode.timeline", samples: samples, targetSampleMs: targetSampleMs) {
            engineBlackHole(try JSONEncoder().encode(petrelValue))
        }
        let ne = try engineMeasure(label: "NewCodable.encode.timeline", samples: samples, targetSampleMs: targetSampleMs) {
            engineBlackHole(try NewJSONEncoder().encodeToData(newValue))
        }
        rows.append(Row(payload: name, direction: "encode", bytes: petrelEncoded.count, petrel: pe, new: ne))
    }
}

@MainActor func benchProfile() throws {
    let name = "getProfile (real)"
    let data = fixture("profile-real")
    let petrelValue = try JSONDecoder().decode(AppBskyActorDefs.ProfileViewDetailed.self, from: data)
    let newValue = try NewJSONDecoder().decode(NProfileViewDetailed.self, fromData: data)
    check(petrelValue.handle.description == newValue.handle.description
        && petrelValue.followersCount == newValue.followersCount
        && petrelValue.description == newValue.description, "profile differs")
    let newEncoded = try NewJSONEncoder().encodeToData(newValue)
    let back = try JSONDecoder().decode(AppBskyActorDefs.ProfileViewDetailed.self, from: newEncoded)
    check(back.did.didString() == petrelValue.did.didString() && back.postsCount == petrelValue.postsCount, "profile round trip")
    print("✓ \(name): fields match; round trip OK")
    let petrelEncoded = try JSONEncoder().encode(petrelValue)
    if filter == nil || name.contains(filter!) {
        let pd = try engineMeasure(label: "Petrel.decode.profile", samples: samples, targetSampleMs: targetSampleMs) {
            engineBlackHole(try JSONDecoder().decode(AppBskyActorDefs.ProfileViewDetailed.self, from: data))
        }
        let nd = try engineMeasure(label: "NewCodable.decode.profile", samples: samples, targetSampleMs: targetSampleMs) {
            engineBlackHole(try NewJSONDecoder().decode(NProfileViewDetailed.self, fromData: data))
        }
        rows.append(Row(payload: name, direction: "decode", bytes: data.count, petrel: pd, new: nd))

        let pe = try engineMeasure(label: "Petrel.encode.profile", samples: samples, targetSampleMs: targetSampleMs) {
            engineBlackHole(try JSONEncoder().encode(petrelValue))
        }
        let ne = try engineMeasure(label: "NewCodable.encode.profile", samples: samples, targetSampleMs: targetSampleMs) {
            engineBlackHole(try NewJSONEncoder().encodeToData(newValue))
        }
        rows.append(Row(payload: name, direction: "encode", bytes: petrelEncoded.count, petrel: pe, new: ne))
    }
}

/// Floors: parsing the timeline into an untyped tree with each library.
@MainActor func benchFloors() throws {
    let name = "timeline (real), untyped tree"
    guard filter == nil || name.contains(filter!) else { return }
    let data = fixture("timeline-real")
    let p = try engineMeasure(label: "Petrel.parse.untyped", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try JSONSerialization.jsonObject(with: data))
    }
    let n = try engineMeasure(label: "NewCodable.parse.untyped", samples: samples, targetSampleMs: targetSampleMs) {
        engineBlackHole(try NewJSONDecoder().decode(JSONPrimitive.self, fromData: data))
    }
    rows.append(Row(payload: name, direction: "parse", bytes: data.count, petrel: p, new: n))
}

do {
    if let profileOp {
        try runProfileOp(profileOp, durationMs: profileMs)
        exit(0)
    }
    try benchTimeline("getTimeline 50 posts (synthetic)", fixture: "timeline-synthetic-50")
    try benchTimeline("getTimeline 29 items (real)", fixture: "timeline-real")
    try benchTimeline("getTimeline 29 items (real, $type moved first)", fixture: "timeline-real-type-first")
    try benchTimeline("discover feed (real)", fixture: "feed-discover-real")
    try benchProfile()
    try benchFloors()
} catch {
    FileHandle.standardError.write("error: \(error)\n".data(using: .utf8)!)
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
print("")
print("Platform: \(platform) \(arch) (\(osVer)), \(ProcessInfo.processInfo.activeProcessorCount) cores; \(samples) samples, median per operation.")
print("Petrel = Foundation JSONDecoder/JSONEncoder on Petrel's generated models (production path).")
print("NewCodable = swift-serialization 0.0.1 on the prototype models in PetrelNewCodableModels.")
print("Untyped tree row: Petrel column is JSONSerialization, NewCodable column is JSONPrimitive.")
print("")
let showAllocs = rows.first?.petrel.allocations != nil
let showBytes = rows.first?.petrel.allocatedBytes != nil
print("| Payload | Op | Size | Petrel | NewCodable | Speedup |"
    + (showAllocs ? " Allocs Petrel → NewCodable |" : "")
    + (showBytes ? " Alloc Bytes Petrel → NewCodable |" : ""))
print("|---|---|---|---|---|---|"
    + (showAllocs ? "---|" : "")
    + (showBytes ? "---|" : ""))
for r in rows {
    let speedup = String(format: "%.1f×", r.petrel.medianNs / r.new.medianNs)
    var line = "| \(r.payload) | \(r.direction) | \(r.bytes / 1024) KB | \(fmt(r.petrel.medianNs)) (\(mbps(r.bytes, r.petrel.medianNs))) | \(fmt(r.new.medianNs)) (\(mbps(r.bytes, r.new.medianNs))) | \(speedup) |"
    if showAllocs, let pa = r.petrel.allocations, let na = r.new.allocations {
        line += " \(pa) → \(na) |"
    }
    if showBytes, let pb = r.petrel.allocatedBytes, let nb = r.new.allocatedBytes {
        line += " \(fmtKB(pb)) → \(fmtKB(nb)) |"
    }
    print(line)
}
