import Foundation

let args = CommandLine.arguments
let quick = args.contains("--quick")
let forceFallback = args.contains("--force-fallback")
let filter = args.firstIndex(of: "--filter").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
let fixturesPath = args.firstIndex(of: "--fixtures").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
let enginePath = args.firstIndex(of: "--engine").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
let profileOp = args.firstIndex(of: "--profile-op").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
let profileMs = args.firstIndex(of: "--profile-ms").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 3000
let jsonOut = args.firstIndex(of: "--json-out").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }

let defaultFixturesDir: URL = {
    if let fixturesPath {
        return URL(fileURLWithPath: fixturesPath)
    }
    let execDir = URL(fileURLWithPath: args[0]).deletingLastPathComponent()
    let sibling = execDir.appendingPathComponent("Fixtures")
    if FileManager.default.fileExists(atPath: sibling.path) {
        return sibling
    }
    return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("Sources/SerializationBench/Fixtures")
}()

let config = BenchmarkRunner.Config(
    quick: quick,
    forceFallback: forceFallback,
    fixturesDirectory: defaultFixturesDir,
    explicitEnginePath: enginePath,
    filter: filter
)

do {
    if let profileOp {
        try BenchmarkRunner.runProfileOp(profileOp, durationMs: profileMs, config: config) { line in
            print(line)
            fflush(stdout)
        }
        exit(0)
    }

    let (report, _) = try BenchmarkRunner.runAll(config: config) { line in
        print(line)
        fflush(stdout)
    }

    if let jsonOut {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(report).write(to: URL(fileURLWithPath: jsonOut), options: .atomic)
    }
} catch {
    FileHandle.standardError.write("BENCH_ERROR: \(error)\n".data(using: .utf8)!)
    exit(1)
}
