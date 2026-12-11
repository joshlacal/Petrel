@testable import PetrelGenModel
@testable import PetrelGenSwift
import Testing

struct SwiftEmitterTests {
    @Test func escapesLikeThePythonGenerator() {
        #expect(SwiftSource.escapeStringLiteral("a\"b\\c\n\r\t\0") == #"a\"b\\c\n\r\t\0"#)
        #expect(SwiftSource.escapeStringLiteral("\u{1}\u{7F}\u{2028}é") == #"\u{1}\u{7f}\u{2028}é"#)
    }

    @Test func headerIsAddedOnce() {
        let once = SwiftSource.withHeader("import Foundation")
        #expect(once == SwiftSource.header + "import Foundation")
        #expect(SwiftSource.withHeader(once) == once)
    }

    @Test func parserGateRejectsBrokenSource() throws {
        try SwiftSource.parse("struct A {}\n", path: "A.swift")
        #expect(throws: SwiftSource.SyntaxRejection.self) {
            try SwiftSource.parse("struct A {\n", path: "B.swift")
        }
    }

    @Test func packedDispatchMatchesPythonShapes() {
        let body = PackedDispatch.packedBody(
            [(wireName: "ab", caseName: "x"), (wireName: "abcdefghij", caseName: "y")],
            returnCase: { "return .\($0)" },
            onMiss: "return nil"
        )
        #expect(body == """
        switch _count {
        case 2:
            if _NewCodableMacroSupport.loadU16(_base) == 0x6261 { return .x }
        case 10:
            if ((_NewCodableMacroSupport.loadU64(_base) ^ 0x6867666564636261) | (_NewCodableMacroSupport.loadU64(_base, offset: 2) ^ 0x6A69686766656463)) == 0 { return .y }
        default: break
        }
        return nil
        """)
    }

    @Test func namespaceClassesNestAndAlias() {
        var tree = NamespaceTree()
        tree.insert(["app", "bsky"])
        let code = ClientEmitter.namespaceClasses(tree)
        #expect(code.hasPrefix("public var app: App { App(networkService: networkService) }\n\n"))
        #expect(code.contains("    public struct Bsky: Sendable {\n"))
    }

    @Test func lexiconDocumentsAreSortedAndChunked() throws {
        let documents = try (0..<21).reversed().map { index -> LexiconDocument in
            let id = "com.example.doc" + (index < 10 ? "0\(index)" : "\(index)")
            let json = try #require(JSONValue.parse(Array(#"{"lexicon":1,"id":"\#(id)","defs":{}}"#.utf8)).objectValue)
            return LexiconDocument(path: "\(id).json", json: json, id: id)
        }
        let text = try LexiconDocumentsEmitter.render(documents, typeName: "Docs", access: "public")
        #expect(text.contains("public static let count = 21"))
        #expect(text.contains("appendChunk1(to: &documents)"))
        let first = try #require(text.range(of: "doc00"))
        let last = try #require(text.range(of: "doc20"))
        #expect(first.lowerBound < last.lowerBound)
    }
}
