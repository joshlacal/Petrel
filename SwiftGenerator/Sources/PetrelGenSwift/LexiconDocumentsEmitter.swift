import PetrelGenModel

/// Port of `render_lexicon_documents`: every emitted Lexicon document as a minified JSON
/// string literal, ordered by NSID, appended in chunks of 20.
public enum LexiconDocumentsEmitter {
    public static let chunkSize = 20

    public static func render(_ documents: [LexiconDocument], typeName: String, access: String) throws -> String {
        guard access == "internal" || access == "public" else {
            throw LexiconModelError.invalidManifest("lexicon_documents.access must be 'internal' or 'public', not '\(access)'")
        }
        guard typeName.wholeMatch(of: /[A-Z][A-Za-z0-9_]*/) != nil else {
            throw LexiconModelError.invalidManifest("lexicon_documents.type must be a Swift type name, not '\(typeName)'")
        }
        let modifier = access == "public" ? "public " : ""
        // Python's sorted() is stable and compares str by code point.
        let ordered = documents.enumerated().sorted { lhs, rhs in
            let l = Array(lhs.element.id.unicodeScalars.map(\.value))
            let r = Array(rhs.element.id.unicodeScalars.map(\.value))
            return l == r ? lhs.offset < rhs.offset : l.lexicographicallyPrecedes(r)
        }.map(\.element)
        let literals = ordered.map { SwiftSource.escapeStringLiteral(JSONWriter.compact(.object($0.json))) }
        let chunks = stride(from: 0, to: literals.count, by: chunkSize).map {
            Array(literals[$0..<min($0 + chunkSize, literals.count)])
        }
        var lines = [
            "import Foundation",
            "",
            "/// The Lexicon documents the generated types of this package were built from, as JSON.",
            "///",
            "/// A runtime validator loads them to check data against the same schemas: the",
            "/// generated types enforce shape, the schemas also carry lengths, ranges and enums.",
            "\(modifier)enum \(typeName) {",
            "    /// The number of documents.",
            "    \(modifier)static let count = \(literals.count)",
            "",
            "    /// Every document as minified JSON, ordered by NSID.",
            "    \(modifier)static var all: [String] {",
            "        var documents: [String] = []",
            "        documents.reserveCapacity(count)",
        ]
        lines += chunks.indices.map { "        appendChunk\($0)(to: &documents)" }
        lines += ["        return documents", "    }"]
        for (index, chunk) in chunks.enumerated() {
            lines += ["", "    private static func appendChunk\(index)(to documents: inout [String]) {"]
            lines += chunk.map { "        documents.append(\"\($0)\")" }
            lines += ["    }"]
        }
        lines += ["}", ""]
        return lines.joined(separator: "\n")
    }
}
