import Foundation
import os
import SwiftUI

private let benchLogger = Logger(subsystem: "blue.catbird.SerializationBench", category: "iOSApp")

@Observable
@MainActor
final class BenchViewModel {
    var status: String = "Starting benchmark…"
    var outputText: String = ""
    var isRunning: Bool = false

    func start() {
        guard !isRunning else { return }
        isRunning = true
        status = "Running…"
        outputText = ""

        let args = CommandLine.arguments
        let quick = args.contains("--quick")
        let forceFallback = args.contains("--force-fallback")
        let exitWhenDone = args.contains("--exit-when-done")
        let filter = args.firstIndex(of: "--filter").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        let profileOp = args.firstIndex(of: "--profile-op").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        let profileMs = args.firstIndex(of: "--profile-ms").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 3000

        let config = BenchmarkRunner.Config(
            quick: quick,
            forceFallback: forceFallback,
            fixturesDirectory: nil,
            explicitEnginePath: nil,
            filter: filter
        )

        Task.detached(priority: .userInitiated) {
            let emit: @Sendable (String) -> Void = { line in
                print(line)
                fflush(stdout)
                benchLogger.notice("\(line, privacy: .public)")
                Task { @MainActor in
                    self.outputText += (self.outputText.isEmpty ? "" : "\n") + line
                }
            }

            do {
                if let profileOp {
                    try BenchmarkRunner.runProfileOp(profileOp, durationMs: profileMs, config: config, log: emit)
                    await MainActor.run {
                        self.status = "Profile done: \(profileOp)"
                        self.isRunning = false
                    }
                    if exitWhenDone {
                        fflush(stdout)
                        exit(0)
                    }
                    return
                }

                let (report, markdown) = try BenchmarkRunner.runAll(config: config, log: emit)

                if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                    let mdURL = docs.appendingPathComponent("bench_results.md")
                    let jsonURL = docs.appendingPathComponent("bench_results.json")
                    try markdown.write(to: mdURL, atomically: true, encoding: .utf8)
                    let enc = JSONEncoder()
                    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                    try enc.encode(report).write(to: jsonURL, options: .atomic)
                    emit("SAVED_RESULTS md=\(mdURL.path) json=\(jsonURL.path)")
                }
                emit("BENCH_COMPLETE")

                await MainActor.run {
                    self.status = "Complete (\(report.backendStatus))"
                    self.isRunning = false
                }
                if exitWhenDone {
                    fflush(stdout)
                    exit(0)
                }
            } catch {
                emit("BENCH_ERROR: \(error)")
                await MainActor.run {
                    self.status = "Error: \(error.localizedDescription)"
                    self.isRunning = false
                }
                if exitWhenDone {
                    fflush(stdout)
                    exit(1)
                }
            }
        }
    }
}

struct ContentView: View {
    @State private var model = BenchViewModel()

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    if model.isRunning {
                        ProgressView()
                    }
                    Text(model.status)
                        .font(.headline)
                    Spacer()
                    Button("Re-run") { model.start() }
                        .disabled(model.isRunning)
                }
                .padding(.horizontal)

                ScrollView([.vertical, .horizontal]) {
                    Text(model.outputText.isEmpty ? "Preparing…" : model.outputText)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .padding()
                }
                .background(Color(uiColor: .secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding([.horizontal, .bottom])
            }
            .navigationTitle("Petrel Serialization Bench")
            .onAppear {
                UIApplication.shared.isIdleTimerDisabled = true
                model.start()
            }
        }
    }
}

@main
struct SerializationBenchApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
