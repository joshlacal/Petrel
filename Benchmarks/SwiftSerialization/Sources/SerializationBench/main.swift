// Decode/encode timing: Petrel's production Foundation Codable path vs a
// swift-serialization (NewCodable) prototype of the same models.
//
//   swift run -c release SerializationBench [--quick] [--filter <substring>]

import Foundation
import NewCodable
import Petrel
import PetrelNewCodableModels

// MARK: - Options

let args = CommandLine.arguments
let quick = args.contains("--quick")
let filter: String? = args.firstIndex(of: "--filter").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
let samples = quick ? 5 : 15
let targetSampleTime: Duration = quick ? .milliseconds(40) : .milliseconds(150)

// MARK: - Fixtures

func fixture(_ name: String) -> Data {
    guard let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"),
          let data = try? Data(contentsOf: url)
    else { fatalError("missing fixture \(name)") }
    return data
}

// MARK: - Timing

@inline(never) func blackHole<T>(_ value: T) { withExtendedLifetime(value) {} }

struct Measurement {
    var medianNs: Double
    var minNs: Double
    /// Heap allocations per operation, when run with Tools/malloc_count.c preloaded.
    var allocations: Int?
}

/// `malloc_count_get` from the optional LD_PRELOAD shim in Tools/malloc_count.c.
let mallocCount: (@convention(c) () -> UInt64)? = {
    guard let handle = dlopen(nil, RTLD_NOW), let sym = dlsym(handle, "malloc_count_get") else { return nil }
    return unsafeBitCast(sym, to: (@convention(c) () -> UInt64).self)
}()

/// Calibrates an iteration count that fills `targetSampleTime`, then takes
/// `samples` samples and reports the per-operation median and minimum.
func measure(_ body: () throws -> Void) rethrows -> Measurement {
    let clock = ContinuousClock()
    // Warm up for ~100 ms.
    let warmEnd = clock.now.advanced(by: .milliseconds(100))
    var warmIters = 0
    while clock.now < warmEnd { try body(); warmIters += 1 }
    let perOp = 0.1 / Double(max(warmIters, 1))
    let target = Double(targetSampleTime.components.attoseconds) / 1e18 + Double(targetSampleTime.components.seconds)
    let iters = max(1, Int(target / perOp))
    var perOpNs: [Double] = []
    for _ in 0 ..< samples {
        let start = clock.now
        for _ in 0 ..< iters { try body() }
        let elapsed = clock.now - start
        let ns = Double(elapsed.components.seconds) * 1e9 + Double(elapsed.components.attoseconds) / 1e9
        perOpNs.append(ns / Double(iters))
    }
    perOpNs.sort()
    var allocations: Int?
    if let mallocCount {
        let runs: UInt64 = 20
        let before = mallocCount()
        for _ in 0 ..< runs { try body() }
        allocations = Int((mallocCount() - before) / runs)
    }
    return Measurement(medianNs: perOpNs[perOpNs.count / 2], minNs: perOpNs[0], allocations: allocations)
}

func fmt(_ ns: Double) -> String {
    ns >= 1_000_000 ? String(format: "%.2f ms", ns / 1_000_000) : String(format: "%.1f µs", ns / 1000)
}

func mbps(_ bytes: Int, _ ns: Double) -> String {
    String(format: "%.0f MB/s", Double(bytes) / (ns / 1e9) / 1_000_000)
}

struct Row {
    var payload: String
    var direction: String
    var bytes: Int
    var petrel: Measurement
    var new: Measurement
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

func newTimelineSummary(_ out: NGetTimelineOutput) -> [String] {
    out.feed.map { item in
        var text = ""
        if case let .post(post) = item.post.record { text = post.text }
        return "\(item.post.uri.uriString())|\(item.post.author.handle.description)|\(item.post.likeCount ?? -1)|\(text)"
    }
}

/// Counts `.unknown` union values, so the report can say how much of each
/// payload fell back to an untyped JSON value instead of a model.
func countUnknowns(_ out: NGetTimelineOutput) -> [String: Int] {
    var counts: [String: Int] = [:]
    func record(_ r: NRecordValue) { if case let .unknown(t, _) = r { counts[t, default: 0] += 1 } }
    func embed(_ e: NEmbedView?) {
        guard let e else { return }
        switch e {
        case let .recordView(rv): recordView(rv)
        case let .recordWithMediaView(rwm): recordView(rwm.record)
        case let .unknown(t, _): counts[t, default: 0] += 1
        default: break
        }
    }
    func recordView(_ rv: NRecordView) {
        switch rv.record {
        case let .viewRecord(vr):
            record(vr.value)
            vr.embeds?.forEach { embed($0) }
        case let .unknown(t, _): counts[t, default: 0] += 1
        default: break
        }
    }
    func post(_ p: NPostView) {
        record(p.record)
        embed(p.embed)
        if let tg = p.threadgate?.record { record(tg) }
        if let s = p.author.status { record(s.record) }
    }
    for item in out.feed {
        post(item.post)
        if let reply = item.reply {
            for r in [reply.root, reply.parent] { if case let .postView(p) = r { post(p) } }
        }
    }
    return counts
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
        let pd = try measure { blackHole(try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: data)) }
        let nd = try measure { blackHole(try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data)) }
        rows.append(Row(payload: name, direction: "decode", bytes: data.count, petrel: pd, new: nd))
        let pe = try measure { blackHole(try JSONEncoder().encode(petrelValue)) }
        let ne = try measure { blackHole(try NewJSONEncoder().encodeToData(newValue)) }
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
        let pd = try measure { blackHole(try JSONDecoder().decode(AppBskyActorDefs.ProfileViewDetailed.self, from: data)) }
        let nd = try measure { blackHole(try NewJSONDecoder().decode(NProfileViewDetailed.self, fromData: data)) }
        rows.append(Row(payload: name, direction: "decode", bytes: data.count, petrel: pd, new: nd))
        let pe = try measure { blackHole(try JSONEncoder().encode(petrelValue)) }
        let ne = try measure { blackHole(try NewJSONEncoder().encodeToData(newValue)) }
        rows.append(Row(payload: name, direction: "encode", bytes: petrelEncoded.count, petrel: pe, new: ne))
    }
}

/// Floors: parsing the timeline into an untyped tree with each library.
@MainActor func benchFloors() throws {
    let name = "timeline (real), untyped tree"
    guard filter == nil || name.contains(filter!) else { return }
    let data = fixture("timeline-real")
    let p = try measure { blackHole(try JSONSerialization.jsonObject(with: data)) }
    let n = try measure { blackHole(try NewJSONDecoder().decode(JSONPrimitive.self, fromData: data)) }
    rows.append(Row(payload: name, direction: "parse", bytes: data.count, petrel: p, new: n))
}

do {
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

print("")
print("Platform: \(platform) \(arch), \(ProcessInfo.processInfo.activeProcessorCount) cores; \(samples) samples, median per operation.")
print("Petrel = Foundation JSONDecoder/JSONEncoder on Petrel's generated models (production path).")
print("NewCodable = swift-serialization 0.0.1 on the prototype models in PetrelNewCodableModels.")
print("Untyped tree row: Petrel column is JSONSerialization, NewCodable column is JSONPrimitive.")
print("")
let showAllocs = mallocCount != nil
print("| Payload | Op | Size | Petrel | NewCodable | Speedup |" + (showAllocs ? " Allocs Petrel → NewCodable |" : ""))
print("|---|---|---|---|---|---|" + (showAllocs ? "---|" : ""))
for r in rows {
    let speedup = String(format: "%.1f×", r.petrel.medianNs / r.new.medianNs)
    var line = "| \(r.payload) | \(r.direction) | \(r.bytes / 1024) KB | \(fmt(r.petrel.medianNs)) (\(mbps(r.bytes, r.petrel.medianNs))) | \(fmt(r.new.medianNs)) (\(mbps(r.bytes, r.new.medianNs))) | \(speedup) |"
    if showAllocs, let pa = r.petrel.allocations, let na = r.new.allocations {
        line += " \(pa) → \(na) |"
    }
    print(line)
}
if !showAllocs {
    print("\n(Allocation counts: on Linux, run with LD_PRELOAD of Tools/malloc_count.c; see README.)")
}
