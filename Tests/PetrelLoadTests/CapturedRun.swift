import Foundation

/// Runs a command to completion and keeps what it wrote.
///
/// Output goes to files, not pipes: a pipe holds only a few kilobytes, so a child that fills it
/// blocks in write while the caller blocks in `waitUntilExit`.
struct CapturedRun {
    let terminationReason: Process.TerminationReason
    let terminationStatus: Int32
    let standardOutput: Data
    let standardError: Data

    init(executableURL: URL, arguments: [String]) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("petrel-load-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputURL = directory.appendingPathComponent("stdout")
        let errorURL = directory.appendingPathComponent("stderr")
        try Data().write(to: outputURL)
        try Data().write(to: errorURL)
        let output = try FileHandle(forWritingTo: outputURL)
        let errors = try FileHandle(forWritingTo: errorURL)
        defer {
            try? output.close()
            try? errors.close()
        }
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        terminationReason = process.terminationReason
        terminationStatus = process.terminationStatus
        standardOutput = try Data(contentsOf: outputURL)
        standardError = try Data(contentsOf: errorURL)
    }
}
