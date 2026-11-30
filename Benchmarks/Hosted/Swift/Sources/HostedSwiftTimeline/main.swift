import Dispatch
import Foundation
import Petrel

struct RoundStat: Encodable {
    let round: Int
    let ops: Int
    let elapsed_ms: Double
    let ops_per_sec: Double
    let ns_per_op: Double
    let p95_ns_per_op: UInt64
}

struct TimelineResult: Encodable {
    let name = "W1a_timeline_decode"
    let items_per_op = 50
    let warmup_ms: Int
    let warmup_ops: Int
    let round_min_ms: Int
    let rounds_count: Int
    let rounds: [RoundStat]
    let ops_per_sec: Double
    let ns_per_op: Double
    let min_ns_per_op: UInt64
    let p50_ns_per_op: UInt64
    let p95_ns_per_op: UInt64
    let p99_ns_per_op: UInt64
    let max_ns_per_op: UInt64
    let checksum: Int
}

func percentile(_ sorted: [UInt64], _ p: Double) -> UInt64 {
    sorted[Int((Double(sorted.count - 1) * p).rounded())]
}

func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    let middle = sorted.count / 2
    return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
}

func measure(_ data: Data, smoke: Bool) throws -> TimelineResult {
    let decoder = JSONDecoder()
    let initial = try JSONDecoder().decode(AppBskyFeedGetTimeline.Output.self, from: data)
    precondition(initial.feed.count == 50, "Expected the 50-post fixture")

    func decode() throws -> Int {
        let timeline = try decoder.decode(AppBskyFeedGetTimeline.Output.self, from: data)
        return timeline.feed.count
    }

    let warmupMs = smoke ? 50 : 550
    let roundMs = smoke ? 100 : 520
    let roundsCount = smoke ? 2 : 5
    let warmupNs = UInt64(warmupMs) * 1_000_000
    let roundNs = UInt64(roundMs) * 1_000_000

    var checksum = 0
    var warmupOps = 0
    let warmupStart = DispatchTime.now().uptimeNanoseconds
    while DispatchTime.now().uptimeNanoseconds - warmupStart < warmupNs {
        checksum &+= try decode()
        warmupOps += 1
    }

    var allSamples: [UInt64] = []
    allSamples.reserveCapacity(16_384)
    var rounds: [RoundStat] = []
    for round in 1...roundsCount {
        var samples: [UInt64] = []
        samples.reserveCapacity(4_096)
        let start = DispatchTime.now().uptimeNanoseconds
        while true {
            let before = DispatchTime.now().uptimeNanoseconds
            checksum &+= try decode()
            let after = DispatchTime.now().uptimeNanoseconds
            samples.append(after - before)
            if after - start >= roundNs { break }
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start)
        let ops = samples.count
        rounds.append(RoundStat(
            round: round, ops: ops, elapsed_ms: elapsed / 1_000_000,
            ops_per_sec: Double(ops) / (elapsed / 1_000_000_000),
            ns_per_op: elapsed / Double(ops), p95_ns_per_op: percentile(samples.sorted(), 0.95)
        ))
        allSamples.append(contentsOf: samples)
    }

    precondition(checksum == 50 * (warmupOps + allSamples.count), "Incomplete timeline decode")
    let sorted = allSamples.sorted()
    return TimelineResult(
        warmup_ms: warmupMs, warmup_ops: warmupOps, round_min_ms: roundMs, rounds_count: roundsCount,
        rounds: rounds, ops_per_sec: median(rounds.map(\.ops_per_sec)), ns_per_op: median(rounds.map(\.ns_per_op)),
        min_ns_per_op: sorted[0], p50_ns_per_op: percentile(sorted, 0.50),
        p95_ns_per_op: percentile(sorted, 0.95), p99_ns_per_op: percentile(sorted, 0.99),
        max_ns_per_op: sorted[sorted.count - 1], checksum: checksum
    )
}

let args = Array(CommandLine.arguments.dropFirst())
guard args.count == 2 || (args.count == 3 && args[2] == "--smoke") else {
    FileHandle.standardError.write(Data("Usage: HostedSwiftTimeline FIXTURE OUTPUT [--smoke]\n".utf8))
    exit(64)
}
let data = try Data(contentsOf: URL(fileURLWithPath: args[0]))
let result = try measure(data, smoke: args.count == 3)
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
try encoder.encode(result).write(to: URL(fileURLWithPath: args[1]), options: .atomic)
