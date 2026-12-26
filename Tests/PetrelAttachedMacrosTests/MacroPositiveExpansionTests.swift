import PetrelMacrosPlugin
import SwiftParser
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacros
import SwiftSyntaxMacrosTestSupport
import XCTest

final class MacroPositiveExpansionTests: XCTestCase {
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
