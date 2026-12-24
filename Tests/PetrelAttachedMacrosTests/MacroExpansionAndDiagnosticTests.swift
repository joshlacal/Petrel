import PetrelMacrosPlugin
import SwiftParser
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacros
import SwiftSyntaxMacrosTestSupport
import XCTest

private let allAttachedMacros: [String: any Macro.Type] = [
    "ATProtoRecord": ATProtoRecordMacro.self,
    "ATProtoObject": ATProtoObjectMacro.self,
    "LexiconKey": LexiconKeyMacro.self,
    "Indirect": IndirectMacro.self,
    "ATProtoUnion": ATProtoUnionMacro.self,
    "UnionCase": UnionCaseMacro.self,
    "Parametrizable": ParametrizableMacro.self,
    "QueryName": QueryNameMacro.self,
    "PetrelFastJSON": PetrelFastJSONMacro.self,
    "PetrelWireCodable": PetrelWireCodableMacro.self,
]

final class MacroExpansionAndDiagnosticTests: XCTestCase {
    // MARK: - @ATProtoRecord NSID Diagnostics

    func testATProtoRecordRejectsEmptyNSID() {
        assertMacroExpansion(
            """
            @ATProtoRecord("")
            public struct BadRecord {
                public let text: String
            }
            """,
            expandedSource: """
            public struct BadRecord {
                public let text: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid NSID \"\": is empty", line: 1, column: 16),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsTwoSegmentNSID() {
        assertMacroExpansion(
            """
            @ATProtoRecord("com.example")
            public struct BadRecord {
                public let text: String
            }
            """,
            expandedSource: """
            public struct BadRecord {
                public let text: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid NSID \"com.example\": needs at least three segments", line: 1, column: 16),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsHyphenInNameSegment() {
        assertMacroExpansion(
            """
            @ATProtoRecord("com.example.bad-name")
            public struct BadRecord {
                public let text: String
            }
            """,
            expandedSource: """
            public struct BadRecord {
                public let text: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid NSID \"com.example.bad-name\": name segment must contain only letters and digits", line: 1, column: 16),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsFragmentInRecordNSID() {
        assertMacroExpansion(
            """
            @ATProtoRecord("com.example.defs#card")
            public struct BadRecord {
                public let text: String
            }
            """,
            expandedSource: """
            public struct BadRecord {
                public let text: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid NSID \"com.example.defs#card\": contains a character outside A-Z a-z 0-9 . -", line: 1, column: 16),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsLeadingDigitInFirstSegment() {
        assertMacroExpansion(
            """
            @ATProtoRecord("1com.example.note")
            public struct BadRecord {
                public let text: String
            }
            """,
            expandedSource: """
            public struct BadRecord {
                public let text: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid NSID \"1com.example.note\": first segment must start with a letter", line: 1, column: 16),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsInterpolatedNSID() {
        assertMacroExpansion(
            #"""
            @ATProtoRecord("\(ns).example.note")
            public struct BadRecord {
                public let text: String
            }
            """#,
            expandedSource: """
            public struct BadRecord {
                public let text: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "@ATProtoRecord NSID must be a static string literal without interpolation",
                    line: 1,
                    column: 16
                ),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsClassTarget() {
        assertMacroExpansion(
            """
            @ATProtoRecord("com.example.note")
            public class NotAStruct {
                public let text: String
            }
            """,
            expandedSource: """
            public class NotAStruct {
                public let text: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "@ATProtoRecord can only be applied to a struct", line: 1, column: 1),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsLetWithInitializer() {
        assertMacroExpansion(
            """
            @ATProtoRecord("com.example.note")
            public struct BadRecord {
                public let count: Int = 0
            }
            """,
            expandedSource: """
            public struct BadRecord {
                public let count: Int = 0
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Stored 'let' property 'count' cannot have an inline initial value because it must be initialized during decoding; use 'var' for a default value or omit the initializer",
                    line: 3,
                    column: 16
                ),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsReservedDollarTypeWireKey() {
        assertMacroExpansion(
            """
            @ATProtoRecord("com.example.note")
            public struct BadRecord {
                @LexiconKey("$type")
                public let kind: String
            }
            """,
            expandedSource: """
            public struct BadRecord {
                public let kind: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Wire key '$type' is reserved for the AT Protocol type discriminator",
                    line: 3,
                    column: 5
                ),
            ],
            macros: allAttachedMacros
        )
    }

    // MARK: - @ATProtoObject Diagnostics

    func testATProtoObjectRejectsInvalidTypeIdentifierFragment() {
        assertMacroExpansion(
            """
            @ATProtoObject(typeIdentifier: "com.example.defs#1bad")
            public struct BadObject {
                public let title: String
            }
            """,
            expandedSource: """
            public struct BadObject {
                public let title: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Invalid Lexicon typeIdentifier \"com.example.defs#1bad\": fragment after '#' must start with a letter",
                    line: 1,
                    column: 32
                ),
            ],
            macros: allAttachedMacros
        )
    }

    // MARK: - @Indirect Expansion & Diagnostics

    func testIndirectExpandsOptionalVarAccessorAndPeer() {
        assertMacroExpansion(
            """
            public struct Node {
                @Indirect public var parent: Node?
            }
            """,
            expandedSource: """
            public struct Node {
                public var parent: Node? {
                    get {
                        _parent?.value
                    }
                    set {
                        _parent = newValue.map(IndirectBox.init)
                    }
                }

                var _parent: IndirectBox<Node>?
            }
            """,
            macros: allAttachedMacros,
            indentationWidth: .spaces(4)
        )
    }

    func testIndirectRejectsLetProperty() {
        assertMacroExpansion(
            """
            public struct Node {
                @Indirect public let parent: Node?
            }
            """,
            expandedSource: """
            public struct Node {
                public let parent: Node?
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "@Indirect requires a 'var' declaration so it can be synthesized as a computed property backed by IndirectBox; change 'let' to 'var'",
                    line: 2,
                    column: 22
                ),
            ],
            macros: allAttachedMacros
        )
    }

    // MARK: - @ATProtoUnion Diagnostics

    func testATProtoUnionRejectsMissingUnionCaseAttribute() {
        assertMacroExpansion(
            """
            @ATProtoUnion
            public enum BadUnion {
                case foo(String)
            }
            """,
            expandedSource: """
            public enum BadUnion {
                case foo(String)
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Case 'foo' in @ATProtoUnion requires a @UnionCase(\"<typeIdentifier>\") attribute",
                    line: 3,
                    column: 10
                ),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoUnionRejectsDuplicateTypeIdentifier() {
        assertMacroExpansion(
            """
            @ATProtoUnion
            public enum DupUnion {
                @UnionCase("com.example.embed#a")
                case first(String)
                @UnionCase("com.example.embed#a")
                case second(Int)
            }
            """,
            expandedSource: """
            public enum DupUnion {
                case first(String)
                case second(Int)
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Duplicate @UnionCase typeIdentifier \"com.example.embed#a\" in DupUnion",
                    line: 5,
                    column: 16
                ),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoUnionRejectsInvalidUnionCaseTypeID() {
        assertMacroExpansion(
            """
            @ATProtoUnion
            public enum BadTagUnion {
                @UnionCase("not-an-nsid")
                case first(String)
            }
            """,
            expandedSource: """
            public enum BadTagUnion {
                case first(String)
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Invalid @UnionCase typeIdentifier \"not-an-nsid\": needs at least three segments",
                    line: 3,
                    column: 16
                ),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoUnionRejectsUnexpectedInClosedUnion() {
        assertMacroExpansion(
            """
            @ATProtoUnion(closed: true)
            public enum ClosedUnion {
                @UnionCase("com.example.embed#a")
                case first(String)
                case unexpected(ATProtocolUnknown)
            }
            """,
            expandedSource: """
            public enum ClosedUnion {
                case first(String)
                case unexpected(ATProtocolUnknown)
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Closed @ATProtoUnion cannot declare an 'unexpected' case without @UnionCase",
                    line: 5,
                    column: 10
                ),
            ],
            macros: allAttachedMacros
        )
    }

    // MARK: - @Parametrizable Expansion & Diagnostics

    func testParametrizableExpansionWithQueryName() {
        assertMacroExpansion(
            """
            @Parametrizable
            public struct SearchParams {
                public let q: String
                @QueryName("max-age")
                public let maxAge: Int?
            }
            """,
            expandedSource: """
            public struct SearchParams {
                public let q: String
                public let maxAge: Int?

                public static var queryParameterNames: [String: String] {
                    ["maxAge": "max-age"]
                }

                public func asQueryItems() -> [_PetrelMacroURLQueryItem] {
                    var items: [_PetrelMacroURLQueryItem] = []
                    items.reserveCapacity(2)
                    _PetrelQueryItemEncoder.append(self.q, name: "q", to: &items)
                    _PetrelQueryItemEncoder.append(self.maxAge, name: "max-age", to: &items)
                    return items
                }
            }

            extension SearchParams: Parametrizable, Sendable {
            }
            """,
            macros: allAttachedMacros,
            indentationWidth: .spaces(4)
        )
    }

    func testParametrizableRejectsDuplicateQueryName() {
        assertMacroExpansion(
            """
            @Parametrizable
            public struct DupParams {
                public let q: String
                @QueryName("q")
                public let query: String?
            }
            """,
            expandedSource: """
            public struct DupParams {
                public let q: String
                public let query: String?
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Duplicate query parameter name \"q\" in DupParams",
                    line: 4,
                    column: 5
                ),
            ],
            macros: allAttachedMacros
        )
    }

    // MARK: - @PetrelFastJSON Expansion

    func testPetrelFastJSONExpansion() {
        assertMacroExpansion(
            """
            @PetrelFastJSON
            public struct CustomWireModel: Codable {
                public let value: String
            }
            """,
            expandedSource: """
            public struct CustomWireModel: Codable {
                public let value: String
            }

            extension CustomWireModel: _PetrelFastJSONCodable {
                @_optimize(size)
                public static func _petrelFastDecodeJSON(from data: _PetrelMacroData) throws -> Self? {
                    if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                        return try PetrelJSON._fastDecodeHook(Self.self, from: data)
                    }
                    return nil
                }

                @_optimize(size)
                public func _petrelFastEncodeJSON() throws -> _PetrelMacroData? {
                    if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                        return try PetrelJSON._fastEncodeHook(self)
                    }
                    return nil
                }
            }
            """,
            macros: allAttachedMacros,
            indentationWidth: .spaces(4)
        )
    }

    func testPetrelFastJSONDecodableOnlyExpansion() {
        assertMacroExpansion(
            """
            @PetrelFastJSON(decodableOnly: true)
            struct ResponseBody: Decodable {
                let ok: Bool
            }
            """,
            expandedSource: """
            struct ResponseBody: Decodable {
                let ok: Bool
            }

            extension ResponseBody: _PetrelFastJSONDecodable {
                @_optimize(size)
                static func _petrelFastDecodeJSON(from data: _PetrelMacroData) throws -> Self? {
                    if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                        return try PetrelJSON._fastDecodeHook(Self.self, from: data)
                    }
                    return nil
                }
            }
            """,
            macros: allAttachedMacros,
            indentationWidth: .spaces(4)
        )
    }

    // MARK: - Positive Macro Expansions (@ATProtoRecord, @ATProtoObject, @ATProtoUnion, @PetrelWireCodable)

    private func expandSource(_ source: String) -> (expanded: String, diagnostics: [String]) {
        let parsed = Parser.parse(source: source)
        let context = BasicMacroExpansionContext(
            sourceFiles: [parsed: .init(moduleName: "TestModule", fullFilePath: "Test.swift")]
        )
        let specs: [String: MacroSpec] = allAttachedMacros.mapValues { MacroSpec(type: $0) }
        let expanded = parsed.expand(
            macroSpecs: specs,
            contextGenerator: { _ in context },
            indentationWidth: .spaces(4)
        )
        return (expanded.description, context.diagnostics.map(\.message))
    }

    func testATProtoRecordPositiveExpansion() {
        let (expanded, diagnostics) = expandSource(
            """
            @ATProtoRecord("com.example.feed.note", key: .literal("self"))
            public struct NoteRecord {
                public let text: String
                @LexiconKey("created-at")
                public let createdAt: ATProtocolDate
                @Indirect public var reply: NoteRecord?
            }
            """
        )
        XCTAssertTrue(diagnostics.isEmpty, "Unexpected diagnostics: \(diagnostics)")
        XCTAssertTrue(expanded.contains("public static let typeIdentifier = \"com.example.feed.note\""))
        XCTAssertTrue(expanded.contains("public static let recordKeyType: LexiconRecordKeyType = LexiconRecordKeyType.literal(\"self\")"))
        XCTAssertTrue(expanded.contains("public let extraFields: [String: ATProtoData]"))
        XCTAssertTrue(expanded.contains("var _reply: IndirectBox<NoteRecord>?"))
        XCTAssertTrue(expanded.contains("_JSONRawKeyDecodingField"))
        XCTAssertTrue(expanded.contains("static func _fieldRawBytes"))
        XCTAssertTrue(expanded.contains("from decoder: inout JSONParserDecoder"))
        XCTAssertTrue(expanded.contains("_decodeStructFast"))
        XCTAssertTrue(expanded.contains("_encodePreformatted"))
        XCTAssertTrue(expanded.contains("public static func _decodeNewCodable"))
        XCTAssertTrue(expanded.contains("public func _encodeNewCodable"))
        XCTAssertTrue(expanded.contains("public static func _decodeDAGCBOR"))
        XCTAssertTrue(expanded.contains("public func _encodeDAGCBOR"))
        XCTAssertTrue(expanded.contains("_beginCanonicalMap"))
        XCTAssertTrue(expanded.contains("_beginDynamicCanonicalMap"))
        XCTAssertTrue(expanded.contains("_encodeDynamicMapEntry"))
        XCTAssertTrue(expanded.contains("_appendPreformattedCBOR"))
        XCTAssertFalse(expanded.contains("_encodeDAGCBORWithExtraFields"))
        XCTAssertFalse(expanded.contains("_decodeNewCodable<D"))
        XCTAssertFalse(expanded.contains("_decodeDAGCBOR<D"))
        XCTAssertTrue(expanded.contains("_fastDecodeHook"))
        XCTAssertTrue(expanded.contains("OrderedCBORMap(minimumCapacity: 4)"))
        XCTAssertTrue(expanded.contains("extension NoteRecord: _LexiconObjectNewCodable"))
        XCTAssertTrue(expanded.contains("extension NoteRecord: _LexiconObjectCBORCodable"))
        XCTAssertTrue(expanded.contains("_PetrelFastJSONCodable"))
        XCTAssertTrue(expanded.contains("_PetrelFastDAGCBORCodable"))
        XCTAssertTrue(expanded.contains("case createdAt = \"created-at\""))
    }

    func testATProtoObjectPositiveExpansion() {
        let (expanded, diagnostics) = expandSource(
            """
            @ATProtoObject(typeIdentifier: "com.example.defs#card")
            public struct CardObject {
                public let title: String
                public let subtitle: String?
            }
            """
        )
        XCTAssertTrue(diagnostics.isEmpty, "Unexpected diagnostics: \(diagnostics)")
        XCTAssertTrue(expanded.contains("public static let typeIdentifier = \"com.example.defs#card\""))
        XCTAssertTrue(expanded.contains("private let wireTypeTag: String?"))
        XCTAssertTrue(expanded.contains("ATProtoData._decodeTypeTag"))
        XCTAssertTrue(expanded.contains("ATProtoData.addingTypeTag"))
        XCTAssertTrue(expanded.contains("extension CardObject: _LexiconObjectNewCodable"))
        XCTAssertTrue(expanded.contains("extension CardObject: _LexiconObjectCBORCodable"))
        XCTAssertTrue(expanded.contains("_PetrelFastJSONCodable"))
        XCTAssertTrue(expanded.contains("_PetrelFastDAGCBORCodable"))
    }

    func testATProtoUnionOpenAndClosedPositiveExpansions() {
        let (openExpanded, openDiags) = expandSource(
            """
            @ATProtoUnion
            public enum OpenEmbed {
                @UnionCase("com.example.defs#a")
                case first(CardA)
                @UnionCase("com.example.defs#b")
                case second(CardB)
            }
            """
        )
        XCTAssertTrue(openDiags.isEmpty, "Unexpected diagnostics: \(openDiags)")
        XCTAssertTrue(openExpanded.contains("case unexpected(ATProtocolUnknown)"))
        XCTAssertTrue(openExpanded.contains("public var first: CardA?"))
        XCTAssertTrue(openExpanded.contains("public var second: CardB?"))
        XCTAssertTrue(openExpanded.contains("public var unexpected: ATProtocolUnknown?"))
        XCTAssertTrue(openExpanded.contains("OrderedCBORMap.unionVariant"))
        XCTAssertTrue(openExpanded.contains("extension OpenEmbed: PetrelJSONCodable"))
        XCTAssertTrue(openExpanded.contains("extension OpenEmbed: PetrelCBORCodable"))
        XCTAssertTrue(openExpanded.contains("_PetrelFastJSONCodable"))
        XCTAssertTrue(openExpanded.contains("_PetrelFastDAGCBORCodable"))

        let (closedExpanded, closedDiags) = expandSource(
            """
            @ATProtoUnion(closed: true)
            public enum ClosedEmbed {
                @UnionCase("com.example.defs#a")
                case first(CardA)
            }
            """
        )
        XCTAssertTrue(closedDiags.isEmpty, "Unexpected diagnostics: \(closedDiags)")
        XCTAssertFalse(closedExpanded.contains("case unexpected(ATProtocolUnknown)"))
        XCTAssertTrue(closedExpanded.contains("is not a member of this closed union"))
        XCTAssertTrue(closedExpanded.contains("extension ClosedEmbed: PetrelJSONCodable"))
    }

    func testPetrelWireCodableSnakeCaseExpansion() {
        let (expanded, diagnostics) = expandSource(
            """
            @PetrelWireCodable(keyStrategy: .snakeCase)
            public struct WireSample: Codable {
                public let requestURI: String
                public let expiresIn: Int?
            }
            """
        )
        XCTAssertTrue(diagnostics.isEmpty, "Unexpected diagnostics: \(diagnostics)")
        XCTAssertTrue(expanded.contains("case requestURI = \"request_uri\""))
        XCTAssertTrue(expanded.contains("case expiresIn = \"expires_in\""))
        XCTAssertTrue(expanded.contains("_JSONRawKeyDecodingField"))
        XCTAssertTrue(expanded.contains("static func _fieldRawBytes"))
        XCTAssertTrue(expanded.contains("from decoder: inout JSONParserDecoder"))
        XCTAssertTrue(expanded.contains("_decodeStructFast"))
        XCTAssertTrue(expanded.contains("_encodePreformatted"))
        XCTAssertTrue(expanded.contains("case 10:"))
        XCTAssertTrue(expanded.contains("case 11:"))
        XCTAssertTrue(expanded.contains("_LexiconUnionNewCoding.decodeFromGeneric(Self.self, from: &decoder)"))
        XCTAssertTrue(expanded.contains("_d._trySpecField"))
        XCTAssertTrue(expanded.contains("_PetrelWireValueCoding.decode(Int?.self, from: &_d)"))
        XCTAssertTrue(expanded.contains("_PetrelWireValueCoding.encodableValue"))
        XCTAssertTrue(expanded.contains("extension WireSample: PetrelJSONCodable"))
        XCTAssertTrue(expanded.contains("extension WireSample: _PetrelFastJSONCodable"))
    }

    func testPetrelWireCodableDecodableOnlyExpansion() {
        let (expanded, diagnostics) = expandSource(
            """
            @PetrelWireCodable(keyStrategy: .snakeCase, decodableOnly: true)
            struct DecodeOnlySample: Decodable {
                let errorDescription: String?
            }
            """
        )
        XCTAssertTrue(diagnostics.isEmpty, "Unexpected diagnostics: \(diagnostics)")
        XCTAssertTrue(expanded.contains("case errorDescription = \"error_description\""))
        XCTAssertTrue(expanded.contains("extension DecodeOnlySample: PetrelJSONDecodable"))
        XCTAssertTrue(expanded.contains("extension DecodeOnlySample: _PetrelFastJSONDecodable"))
        XCTAssertFalse(expanded.contains("func encode(to encoder: inout JSONDirectEncoder)"))
    }
}
