import Foundation
import PetrelGenModel
import PetrelGenTemplate

/// Compares the per-lexicon Swift generator with renders recorded from the Python generator
/// (`SwiftGenerator/Scripts/record-renders.py`): each lexicon's `convert()` result must be the
/// recorded result byte for byte. A mismatch names the first template call that differs and the
/// context values that differ in it.
public enum LexiconParity {
    public struct Report: Sendable {
        public var compared = 0
        public var missingRecordings: [String] = []
        public var mismatches: [(lexicon: String, detail: String)] = []
    }

    public static func run(generator: SwiftGenerator, templatesDirectory: String, recordingsDirectory: String) throws -> Report {
        var calls: [String: [(template: String, context: TemplateDict, output: String)]] = [:]
        let bodies = try generator.lexiconBodies(templatesDirectory: templatesDirectory) { id, template, context, output in
            calls[id, default: []].append((template, context, output))
        }
        var report = Report()
        for (id, _, body) in bodies {
            guard let data = FileManager.default.contents(atPath: "\(recordingsDirectory)/\(id).json") else {
                report.missingRecordings.append(id)
                continue
            }
            report.compared += 1
            let recording = try JSONValue.parse(Array(data))
            let expected = recording["result"]?.stringValue ?? ""
            guard body != expected else { continue }
            report.mismatches.append((id, try explain(actual: calls[id] ?? [], recorded: recording["calls"]?.arrayValue ?? [], body: body, expected: expected)))
        }
        return report
    }

    static func explain(actual: [(template: String, context: TemplateDict, output: String)], recorded: [JSONValue], body: String, expected: String) throws -> String {
        for index in 0..<max(actual.count, recorded.count) {
            guard index < actual.count else {
                return "call \(index): Python rendered \(recorded[index]["t"]?.stringValue ?? "?"), Swift made no more calls"
            }
            guard index < recorded.count else {
                return "call \(index): Swift rendered \(actual[index].template), Python made no more calls"
            }
            let template = recorded[index]["t"]?.stringValue ?? ""
            if actual[index].template != template {
                return "call \(index): Python rendered \(template), Swift rendered \(actual[index].template)"
            }
            let expectedOutput = recorded[index]["out"]?.stringValue ?? ""
            if actual[index].output == expectedOutput { continue }
            var lines = ["call \(index) \(template): \(RenderReplay.firstDifference(expected: expectedOutput, actual: actual[index].output))"]
            if case let .dict(context) = try TemplateValue(json: recorded[index]["ctx"] ?? .null) {
                let keys = context.keys + actual[index].context.keys.filter { context[$0] == nil }
                for key in keys {
                    let python = context[key]?.pythonRepr ?? "<missing>"
                    let swift = actual[index].context[key]?.pythonRepr ?? "<missing>"
                    if python != swift {
                        lines.append("  \(key): python \(clip(python, around: swift)) | swift \(clip(swift, around: python))")
                    }
                }
            }
            return lines.joined(separator: "\n")
        }
        return "every template call matched; post-processing differs: \(RenderReplay.firstDifference(expected: expected, actual: body))"
    }

    /// Up to 160 characters around where two reprs first differ.
    static func clip(_ text: String, around other: String) -> String {
        let a = Array(text.utf8), b = Array(other.utf8)
        var start = 0
        while start < a.count, start < b.count, a[start] == b[start] { start += 1 }
        let lower = max(0, start - 60)
        let upper = min(a.count, lower + 160)
        return (lower > 0 ? "…" : "") + String(decoding: a[lower..<upper], as: UTF8.self) + (upper < a.count ? "…" : "")
    }
}
