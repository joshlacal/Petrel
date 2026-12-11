import Foundation
import PetrelGenModel
import PetrelGenTemplate

/// The Swift Jinja templates in `generator/templates/`, rendered by `PetrelGenTemplate` with the
/// filters `templates.TemplateManager` registers.
public final class SwiftTemplates {
    public let environment: TemplateEnvironment

    public init(templatesDirectory: String) {
        environment = TemplateEnvironment { name in
            let path = templatesDirectory + "/" + name
            guard let data = FileManager.default.contents(atPath: path), let source = String(data: data, encoding: .utf8) else {
                throw TemplateError.notFound(path)
            }
            return source
        }
        SwiftTemplateFilters.install(into: environment)
    }

    public func render(_ template: String, context: TemplateDict) throws -> String {
        try environment.render(template, context: context)
    }
}

/// Checks the template engine against renders recorded from the Python generator
/// (`SwiftGenerator/Scripts/record-renders.py`): every recorded template call is rendered again
/// from its recorded context and must give the same bytes.
public enum RenderReplay {
    public struct Mismatch: Sendable {
        public let lexicon: String
        public let template: String
        public let call: Int
        public let detail: String
    }

    public static func run(recordingsDirectory: String, templatesDirectory: String, limit: Int = 20) throws -> (calls: Int, mismatches: [Mismatch]) {
        let templates = SwiftTemplates(templatesDirectory: templatesDirectory)
        let files = try FileManager.default.contentsOfDirectory(atPath: recordingsDirectory).filter { $0.hasSuffix(".json") }.sorted()
        var calls = 0
        var mismatches: [Mismatch] = []
        for file in files {
            guard let data = FileManager.default.contents(atPath: recordingsDirectory + "/" + file) else { continue }
            let recording = try JSONValue.parse(Array(data))
            let lexicon = recording["id"]?.stringValue ?? file
            for (index, call) in (recording["calls"]?.arrayValue ?? []).enumerated() {
                calls += 1
                let template = call["t"]?.stringValue ?? ""
                let expected = call["out"]?.stringValue ?? ""
                let detail: String?
                do {
                    guard case let .dict(context) = try TemplateValue(json: call["ctx"] ?? .null) else { throw TemplateError.runtime("context is not an object") }
                    let actual = try templates.render(template, context: context)
                    detail = actual == expected ? nil : firstDifference(expected: expected, actual: actual)
                } catch {
                    detail = "error: \(error)"
                }
                if let detail {
                    mismatches.append(Mismatch(lexicon: lexicon, template: template, call: index, detail: detail))
                    if mismatches.count >= limit { return (calls, mismatches) }
                }
            }
        }
        return (calls, mismatches)
    }

    static func firstDifference(expected: String, actual: String) -> String {
        let a = Array(expected.utf8), b = Array(actual.utf8)
        var offset = 0
        while offset < a.count, offset < b.count, a[offset] == b[offset] { offset += 1 }
        func excerpt(_ bytes: [UInt8]) -> String {
            let start = max(0, offset - 120), end = min(bytes.count, offset + 120)
            return String(decoding: bytes[start..<end], as: UTF8.self)
        }
        let line = a[..<min(offset, a.count)].filter { $0 == 0x0A }.count + 1
        return "first difference at byte \(offset) (line \(line)); expected \(a.count) bytes, got \(b.count)\n--- expected ---\n\(excerpt(a))\n--- actual ---\n\(excerpt(b))"
    }
}
