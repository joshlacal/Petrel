import Foundation
import SIMDSerialization
import Petrel
import PetrelCore
import Testing

// MARK: - Macro-Annotated Test Fixtures

@ATProtoObject(typeIdentifier: "com.example.macros.defs#imageCard")
public struct MacroImageCard {
    public let alt: String
    public let width: Int?
    public let height: Int?
}

@ATProtoObject(typeIdentifier: "com.example.macros.defs#linkCard", preserveExtraFields: false)
public struct MacroLinkCardNoExtra {
    public let url: URI
    public let title: String
}

@ATProtoObject(typeIdentifier: "com.example.macros.defs#treeNode")
public struct MacroTreeNode {
    public let label: String
    @Indirect public var parent: MacroTreeNode?
}

@ATProtoObject
public struct MacroAnonymousMeta {
    @LexiconKey("display-name")
    public let displayName: String
    public let note: ATProtoNullable<String>?
}

@ATProtoUnion
public enum MacroOpenEmbed {
    @UnionCase("com.example.macros.defs#imageCard")
    case image(MacroImageCard)

    @UnionCase("com.example.macros.defs#linkCard")
    case link(MacroLinkCardNoExtra)
}

@ATProtoUnion(closed: true)
public enum MacroClosedEmbed {
    @UnionCase("com.example.macros.defs#imageCard")
    case image(MacroImageCard)

    @UnionCase("com.example.macros.defs#linkCard")
    case link(MacroLinkCardNoExtra)
}

@ATProtoRecord("com.example.macros.journal", key: .tid)
public struct MacroJournalRecord {
    public let title: String
    public let createdAt: ATProtocolDate
    public let author: DID?
    public let tags: [String]?
    public let embed: MacroOpenEmbed?
    public let meta: MacroAnonymousMeta?
    @LexiconKey("x-priority")
    public let priority: Int?
    @Indirect public var parentNode: MacroTreeNode?
}

@ATProtoRecord("com.example.macros.singleton", key: .literal("self"), preserveExtraFields: false)
public struct MacroSingletonRecord {
    public let enabled: Bool
    public var label: String = "default"
}

public enum MacroSortOrder: String, Sendable, Equatable {
    case latest
    case top
}

@Parametrizable
public struct MacroSearchParams {
    public let q: String
    public let actor: ATIdentifier?
    public let limit: Int?
    public let includeArchived: Bool?
    public let tags: [String]?
    public let sort: MacroSortOrder?
    public let since: ATProtocolDate?
    @QueryName("max-age")
    public let maxAge: Int?
}

@PetrelWireCodable(keyStrategy: .snakeCase)
public struct MacroOAuthLikeDoc: Codable, Equatable, Sendable {
    public let issuerUrl: URL
    public let authServers: [URL]
    public let optionalDocs: URL?
    @LexiconKey("custom_flag")
    public let enabledFlag: Bool?
}

@PetrelFastJSON
public struct MacroManualFastJSON: Codable, Equatable, Sendable {
    public let code: String
    public let count: Int
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension MacroManualFastJSON: PetrelJSONCodable {
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> MacroManualFastJSON {
        try decoder.decodeStruct { sd throws(CodingError.Decoding) in
            var code: String?
            var count: Int?
            try sd.decodeEachKeyAndValue { key, val throws(CodingError.Decoding) -> Void in
                switch key {
                case "code": code = try val.decode(String.self)
                case "count": count = try val.decode(Int.self)
                default: break
                }
            }
            guard let code else { throw CodingError.keyNotFound("code", at: sd.codingPath) }
            guard let count else { throw CodingError.keyNotFound("count", at: sd.codingPath) }
            return MacroManualFastJSON(code: code, count: count)
        }
    }

    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeDictionary { d throws(CodingError.Encoding) in
            try d.encode(key: "code", value: code)
            try d.encode(key: "count", value: count)
        }
    }
}

@ATProtoObject(typeIdentifier: "com.example.macros.defs#hygiene")
public struct MacroHygieneObject {
    public let none: String
    @LexiconKey("a/b")
    public let slashKey: Int
    public let optTag: String?
}

@ATProtoObject(typeIdentifier: "com.example.macros.defs#prefixSelf")
public struct MacroPrefixAndSelfObject {
    public let id: String
    public let id_str: String
    public let url: String?
    public let urlTitle: String?
    public let `default`: String
    @Indirect public var parent: Self?
    public let children: [Self]?
}

@ATProtoObject(preserveExtraFields: false)
public struct MacroPrefixNoExtraObject {
    public let a: String
    public let ab: String
}

@PetrelWireCodable(keyStrategy: .snakeCase)
public struct MacroPrefixAndSelfWire: Equatable {
    public let id: String
    public let idStr: String
    public let `default`: String
    public let children: [Self]?
}

// MARK: - Runtime End-to-End Tests

@Suite("Attached Macros End-to-End Runtime Tests")
struct AttachedMacrosRuntimeTests {
    private func decodeFoundation<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(type, from: data)
        }
    }

    private func encodeFoundation<T: Encodable>(_ value: T) throws -> Data {
        try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.encode(value)
        }
    }

    // MARK: - @ATProtoRecord & @ATProtoObject Parity

    @Test("@ATProtoRecord metadata, memberwise defaults, and Foundation vs NewCodable parity")
    func recordDifferentialParity() throws {
        #expect(MacroJournalRecord.typeIdentifier == "com.example.macros.journal")
        #expect(MacroJournalRecord.recordKeyType == .tid)
        #expect(MacroSingletonRecord.typeIdentifier == "com.example.macros.singleton")
        #expect(MacroSingletonRecord.recordKeyType == .literal("self"))
        #expect(MacroSingletonRecord.recordKeyType.accepts("self"))
        #expect(!MacroSingletonRecord.recordKeyType.accepts("other"))
        #expect(MacroImageCard.typeIdentifier == "com.example.macros.defs#imageCard")
        #expect(MacroAnonymousMeta.typeIdentifier == "")

        let singletonDefault = MacroSingletonRecord(enabled: true)
        #expect(singletonDefault.label == "default")

        // Record with preserveExtraFields: false ignores unknown keys and round-trips JSON + DAG-CBOR
        let singletonJSON = Data(#"""
        {
          "$type": "com.example.macros.singleton",
          "enabled": true,
          "label": "custom",
          "ignoredFutureField": 42
        }
        """#.utf8)
        let singletonNC = try PetrelJSON.decode(MacroSingletonRecord.self, from: singletonJSON)
        let singletonF = try decodeFoundation(MacroSingletonRecord.self, from: singletonJSON)
        #expect(singletonNC == singletonF)
        #expect(singletonNC == MacroSingletonRecord(enabled: true, label: "custom"))
        #expect(try MacroSingletonRecord.decodedFromDAGCBOR(singletonNC.encodedDAGCBOR()) == singletonNC)

        let json = Data(#"""
        {
          "$type": "com.example.macros.journal",
          "title": "Swift Macros Day",
          "createdAt": "2026-12-09T10:30:00.123Z",
          "author": "did:plc:ewvi7nxzyoun6zhxrhs64oiz",
          "tags": ["swift", "atproto"],
          "embed": {
            "$type": "com.example.macros.defs#imageCard",
            "alt": "Macro diagram",
            "width": 1200,
            "height": 800,
            "futureImageFlag": true
          },
          "meta": {
            "display-name": "Josh",
            "note": null
          },
          "x-priority": 5,
          "parentNode": {
            "label": "leaf",
            "parent": {
              "label": "middle",
              "parent": {
                "label": "root"
              }
            }
          },
          "customExtra": { "count": 42, "nested": [1, "two", null] }
        }
        """#.utf8)

        let ncDecoded = try PetrelJSON.decode(MacroJournalRecord.self, from: json)
        let fDecoded = try decodeFoundation(MacroJournalRecord.self, from: json)

        #expect(ncDecoded == fDecoded)
        #expect(ncDecoded.hashValue == fDecoded.hashValue)
        #expect(ncDecoded.isEqual(to: fDecoded))
        #expect(ncDecoded.title == "Swift Macros Day")
        #expect(ncDecoded.priority == 5)
        #expect(ncDecoded.tags == ["swift", "atproto"])
        #expect(ncDecoded.meta?.displayName == "Josh")
        #expect(ncDecoded.meta?.note == .null)
        #expect(ncDecoded.parentNode?.label == "leaf")
        #expect(ncDecoded.parentNode?.parent?.label == "middle")
        #expect(ncDecoded.parentNode?.parent?.parent?.label == "root")
        #expect(ncDecoded.parentNode?.parent?.parent?.parent == nil)
        #expect(ncDecoded.embed?.image?.alt == "Macro diagram")
        #expect(ncDecoded.embed?.image?.extraFields["futureImageFlag"] == .bool(true))
        #expect(ncDecoded.extraFields["customExtra"] != nil)

        // Cross-backend encode -> decode round-trip
        let ncEncoded = try PetrelJSON.encode(ncDecoded)
        let fEncoded = try encodeFoundation(fDecoded)
        #expect(try decodeFoundation(MacroJournalRecord.self, from: ncEncoded) == fDecoded)
        #expect(try PetrelJSON.decode(MacroJournalRecord.self, from: fEncoded) == ncDecoded)

        // Verify static _PetrelFastJSONCodable dispatch is live on OS 26+
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            let fastDecoded = try #require(try MacroJournalRecord._petrelFastDecodeJSON(from: json))
            #expect(fastDecoded == ncDecoded)
            let fastEncoded = try #require(try fastDecoded._petrelFastEncodeJSON())
            #expect(try decodeFoundation(MacroJournalRecord.self, from: fastEncoded) == fDecoded)
        }
    }

    @Test("Duplicate JSON keys resolve first-key-wins identically across NewCodable and Foundation")
    func duplicateKeysFirstWinsParity() throws {
        let json = Data(#"""
        {
          "$type": "com.example.macros.journal",
          "title": "First",
          "title": "Second",
          "createdAt": "2026-12-09T10:30:00Z",
          "createdAt": "2020-01-01T00:00:00Z",
          "x-priority": null,
          "x-priority": 99,
          "extraDup": "keep-first",
          "extraDup": "drop-second"
        }
        """#.utf8)

        let nc = try PetrelJSON.decode(MacroJournalRecord.self, from: json)
        let foundation = try decodeFoundation(MacroJournalRecord.self, from: json)

        #expect(nc == foundation)
        #expect(nc.title == "First")
        #expect(nc.priority == nil)
        #expect(nc.extraFields["extraDup"] == .string("keep-first"))
    }

    // MARK: - Lenient vs Strict Optional Degradation & extraFields

    @Test("Lenient optional degradation preserves malformed value in extraFields; strict rejects")
    func lenientVsStrictDegradation() throws {
        let malformedOptional = Data(#"""
        {
          "$type": "com.example.macros.journal",
          "title": "Lenient test",
          "createdAt": "2026-12-09T10:30:00Z",
          "author": "not-a-valid-did",
          "x-priority": "wrong-type"
        }
        """#.utf8)

        let ncLenient = try PetrelJSON.decode(MacroJournalRecord.self, from: malformedOptional)
        let fLenient = try decodeFoundation(MacroJournalRecord.self, from: malformedOptional)

        #expect(ncLenient == fLenient)
        #expect(ncLenient.author == nil)
        #expect(ncLenient.priority == nil)
        #expect(ncLenient.extraFields["author"] == .string("not-a-valid-did"))
        #expect(ncLenient.extraFields["x-priority"] == .string("wrong-type"))

        // Re-encoding preserves the degraded raw values in JSON and DAG-CBOR
        let reEncoded = try PetrelJSON.encode(ncLenient)
        let rawObj = try PetrelJSON.decode(ATProtoData.self, from: reEncoded)
        if case let .object(dict) = rawObj {
            #expect(dict["author"] == .string("not-a-valid-did"))
            #expect(dict["x-priority"] == .string("wrong-type"))
        } else {
            Issue.record("Expected JSON object")
        }

        // Strict mode must reject malformed optionals on both backends:
        // - invalid DID throws DecodingError (NewCodable) / ATProtocolError (Foundation)
        // - wrong-typed Int throws DecodingError on both backends
        #expect(throws: DecodingError.self) {
            _ = try ATProtoDecoding.decodeStrict(MacroJournalRecord.self, from: malformedOptional)
        }
        #expect(throws: ATProtocolError.self) {
            _ = try _PetrelSerializationBackendControl.withFoundationFallback {
                try ATProtoDecoding.decodeStrict(MacroJournalRecord.self, from: malformedOptional)
            }
        }

        let wrongTypedPriority = Data(#"""
        {
          "$type": "com.example.macros.journal",
          "title": "Wrong priority type",
          "createdAt": "2026-12-09T10:30:00Z",
          "x-priority": "not-an-int"
        }
        """#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try ATProtoDecoding.decodeStrict(MacroJournalRecord.self, from: wrongTypedPriority)
        }
        #expect(throws: DecodingError.self) {
            _ = try _PetrelSerializationBackendControl.withFoundationFallback {
                try ATProtoDecoding.decodeStrict(MacroJournalRecord.self, from: wrongTypedPriority)
            }
        }

        // Typed property overrides any same-named key in extraFields (hasValue(forField:) guard)
        let date = try #require(ATProtocolDate(iso8601String: "2026-12-09T10:30:00Z"))
        let overridingRecord = MacroJournalRecord(
            title: "Override",
            createdAt: date,
            priority: 7,
            extraFields: ["x-priority": .string("stale-malformed"), "other": .integer(1)]
        )
        let overrideNC = try PetrelJSON.decode(MacroJournalRecord.self, from: try PetrelJSON.encode(overridingRecord))
        let overrideF = try decodeFoundation(MacroJournalRecord.self, from: try encodeFoundation(overridingRecord))
        #expect(overrideNC.priority == 7)
        #expect(overrideF.priority == 7)
        #expect(overrideNC.extraFields == ["other": .integer(1)])
        #expect(overrideF.extraFields == ["other": .integer(1)])
        let overrideCBOR = try MacroJournalRecord.decodedFromDAGCBOR(try overridingRecord.encodedDAGCBOR())
        #expect(overrideCBOR.priority == 7)
        #expect(overrideCBOR.extraFields == ["other": .integer(1)])

        // Explicit null on non-nullable optional rejects in strict mode on both backends
        let explicitNull = Data(#"""
        {
          "$type": "com.example.macros.journal",
          "title": "Null check",
          "createdAt": "2026-12-09T10:30:00Z",
          "x-priority": null
        }
        """#.utf8)
        #expect(try PetrelJSON.decode(MacroJournalRecord.self, from: explicitNull).priority == nil)
        #expect(throws: DecodingError.self) {
            _ = try ATProtoDecoding.decodeStrict(MacroJournalRecord.self, from: explicitNull)
        }
        #expect(throws: DecodingError.self) {
            _ = try _PetrelSerializationBackendControl.withFoundationFallback {
                try ATProtoDecoding.decodeStrict(MacroJournalRecord.self, from: explicitNull)
            }
        }
    }

    @Test("@ATProtoObject preserves incoming $type tag losslessly without affecting equality")
    func objectWireTypeTagRoundTrip() throws {
        let jsonWithType = Data(#"""
        {
          "$type": "com.example.macros.defs#imageCard",
          "alt": "Sunset",
          "width": 640
        }
        """#.utf8)
        let decodedNC = try PetrelJSON.decode(MacroImageCard.self, from: jsonWithType)
        let decodedF = try decodeFoundation(MacroImageCard.self, from: jsonWithType)
        let constructed = MacroImageCard(alt: "Sunset", width: 640)

        // wireTypeTag does NOT participate in equality or hashing
        #expect(decodedNC == constructed)
        #expect(decodedF == constructed)
        #expect(decodedNC.hashValue == constructed.hashValue)

        // Re-encoding preserves the incoming `$type` tag on both JSON and DAG-CBOR
        let reEncodedNC = try PetrelJSON.encode(decodedNC)
        let reEncodedF = try encodeFoundation(decodedF)
        let rawNC = try PetrelJSON.decode(ATProtoData.self, from: reEncodedNC)
        let rawF = try PetrelJSON.decode(ATProtoData.self, from: reEncodedF)
        #expect(rawNC.typeIdentifier == "com.example.macros.defs#imageCard")
        #expect(rawF.typeIdentifier == "com.example.macros.defs#imageCard")
        #expect(try decodedNC.encodedDAGCBOR() == decodedF.encodedDAGCBOR())
    }

    // MARK: - @Indirect Mutation & Value Semantics

    @Test("@Indirect supports recursive mutation while preserving value semantics")
    func indirectMutationValueSemantics() throws {
        let root = MacroTreeNode(label: "root")
        var child = MacroTreeNode(label: "child", parent: root)
        let copyBeforeMutation = child

        child.parent = MacroTreeNode(label: "new-root")
        #expect(child.parent?.label == "new-root")
        #expect(copyBeforeMutation.parent?.label == "root")
        #expect(child != copyBeforeMutation)
    }

    // MARK: - Canonical DAG-CBOR & CID Verification

    @Test("Canonical DAG-CBOR bytes and CID match manual canonical encoding and round-trip losslessly")
    func canonicalDAGCBORAndCID() throws {
        let date = try #require(ATProtocolDate(iso8601String: "2026-12-09T12:00:00.000Z"))
        let did = try DID(didString: "did:plc:ewvi7nxzyoun6zhxrhs64oiz")
        let record = MacroJournalRecord(
            title: "CBOR Check",
            createdAt: date,
            author: did,
            tags: ["a", "b"],
            priority: 3,
            extraFields: ["zExtra": .integer(99)]
        )

        let cborBytes = try record.encodedDAGCBOR()
        let cid = CID.fromDAGCBOR(cborBytes)

        // Compare against manually constructed canonical OrderedCBORMap
        var expectedMap = OrderedCBORMap()
        expectedMap.append(key: "$type", value: "com.example.macros.journal")
        expectedMap.append(key: "title", value: "CBOR Check")
        expectedMap.append(key: "createdAt", value: "2026-12-09T12:00:00.000Z")
        expectedMap.append(key: "author", value: "did:plc:ewvi7nxzyoun6zhxrhs64oiz")
        expectedMap.append(key: "tags", value: ["a", "b"])
        expectedMap.append(key: "x-priority", value: 3)
        expectedMap.append(key: "zExtra", value: 99)
        let expectedBytes = try DAGCBOR.encodeValue(expectedMap)
        let expectedCID = CID.fromDAGCBOR(expectedBytes)

        #expect(cborBytes == expectedBytes)
        #expect(cid == expectedCID)

        // Round-trip through DAG-CBOR decoding
        let fromCBOR = try MacroJournalRecord.decodedFromDAGCBOR(cborBytes)
        #expect(fromCBOR == record)
        #expect(try fromCBOR.encodedDAGCBOR() == cborBytes)

        // JSON -> decode on both backends -> DAG-CBOR produces identical CID
        let jsonData = try PetrelJSON.encode(record)
        let fromNC = try PetrelJSON.decode(MacroJournalRecord.self, from: jsonData)
        let fromF = try decodeFoundation(MacroJournalRecord.self, from: jsonData)
        #expect(CID.fromDAGCBOR(try fromNC.encodedDAGCBOR()) == cid)
        #expect(CID.fromDAGCBOR(try fromF.encodedDAGCBOR()) == cid)
    }

    // MARK: - ATProtocolUnknown Registration (Eager, Lazy, Single-Pass Encode)

    @Test("ATProtocolUnknown eager/lazy registration and single-pass encoding for @ATProtoRecord")
    func unknownRegistrationAndSinglePassEncode() throws {
        ATProtocolUnknown.registerDecoder(
            forType: MacroJournalRecord.typeIdentifier,
            as: MacroJournalRecord.self
        )

        let json = Data(#"""
        {
          "$type": "com.example.macros.journal",
          "title": "Unknown Envelope",
          "createdAt": "2026-12-09T14:00:00Z",
          "extraKey": "kept"
        }
        """#.utf8)

        // Eager decode hydrates directly to MacroJournalRecord on both backends
        let ncEager = try PetrelJSON.decode(ATProtocolUnknown.self, from: json)
        let fEager = try decodeFoundation(ATProtocolUnknown.self, from: json)
        #expect(ncEager == fEager)
        #expect(ncEager.isTyped)
        #expect(fEager.isTyped)
        #expect(ncEager.typeIdentifier == MacroJournalRecord.typeIdentifier)
        let hydrated = try #require(ncEager.decoded(MacroJournalRecord.self))
        #expect(hydrated.title == "Unknown Envelope")
        #expect(hydrated.extraFields["extraKey"] == .string("kept"))

        // Lazy mode defers hydration on both backends and decodes on demand
        let ncLazy = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try PetrelJSON.decode(ATProtocolUnknown.self, from: json)
        }
        let fLazy = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try decodeFoundation(ATProtocolUnknown.self, from: json)
        }
        #expect(!ncLazy.isTyped)
        #expect(!fLazy.isTyped)
        #expect(ncLazy == fLazy)
        #expect(ncLazy.typeIdentifier == MacroJournalRecord.typeIdentifier)
        #expect(try ncLazy.decode(as: MacroJournalRecord.self) == hydrated)

        // Single-pass encoding writes exactly one `$type` discriminator
        let encodedNC = try PetrelJSON.encode(ncEager)
        let encodedF = try encodeFoundation(fEager)
        let ncStr = try #require(String(data: encodedNC, encoding: .utf8))
        let fStr = try #require(String(data: encodedF, encoding: .utf8))
        #expect(ncStr.components(separatedBy: "\"$type\"").count - 1 == 1)
        #expect(fStr.components(separatedBy: "\"$type\"").count - 1 == 1)
        #expect(try PetrelJSON.decode(ATProtocolUnknown.self, from: encodedNC) == ncEager)
        #expect(try decodeFoundation(ATProtocolUnknown.self, from: encodedF) == fEager)
    }

    // MARK: - @ATProtoUnion Open & Closed Tests

    @Test("@ATProtoUnion open and closed decoding, accessors, parity, and DAG-CBOR")
    func unionOpenAndClosed() throws {
        let linkJSON = Data(#"""
        {
          "$type": "com.example.macros.defs#linkCard",
          "url": "https://catbird.blue",
          "title": "Catbird"
        }
        """#.utf8)

        let openNC = try PetrelJSON.decode(MacroOpenEmbed.self, from: linkJSON)
        let openF = try decodeFoundation(MacroOpenEmbed.self, from: linkJSON)
        let closedNC = try PetrelJSON.decode(MacroClosedEmbed.self, from: linkJSON)
        let closedF = try decodeFoundation(MacroClosedEmbed.self, from: linkJSON)

        #expect(openNC == openF)
        #expect(closedNC == closedF)
        #expect(openNC.link?.title == "Catbird")
        #expect(openNC.image == nil)
        #expect(openNC.unexpected == nil)
        #expect(closedNC.link?.title == "Catbird")

        // Convenience initializer matches decoded value
        let built = MacroOpenEmbed(MacroLinkCardNoExtra(url: URI(uriString: "https://catbird.blue"), title: "Catbird"))
        #expect(built == openNC)
        #expect(built.isEqual(to: openNC))
        #expect(built.hashValue == openNC.hashValue)

        // Round-trip encode includes `$type` even when member has preserveExtraFields: false
        let encodedLinkNC = try PetrelJSON.encode(openNC)
        let encodedLinkF = try encodeFoundation(openF)
        #expect(try PetrelJSON.decode(MacroOpenEmbed.self, from: encodedLinkNC) == openNC)
        #expect(try decodeFoundation(MacroOpenEmbed.self, from: encodedLinkF) == openF)
        #expect(try openNC.encodedDAGCBOR() == openF.encodedDAGCBOR())
        #expect(try MacroOpenEmbed.decodedFromDAGCBOR(openNC.encodedDAGCBOR()) == openNC)

        // Unknown `$type`: open union captures `.unexpected`, closed union rejects on both backends
        let unknownJSON = Data(#"""
        {
          "$type": "com.example.future#videoCard",
          "duration": 30
        }
        """#.utf8)
        let unexpectedNC = try PetrelJSON.decode(MacroOpenEmbed.self, from: unknownJSON)
        let unexpectedF = try decodeFoundation(MacroOpenEmbed.self, from: unknownJSON)
        #expect(unexpectedNC == unexpectedF)
        #expect(unexpectedNC.unexpected?.typeIdentifier == "com.example.future#videoCard")
        #expect(unexpectedNC.image == nil)
        #expect(unexpectedNC.link == nil)

        // Round-trip `.unexpected` across both backends and DAG-CBOR
        let reEncodedUnexpected = try PetrelJSON.encode(unexpectedNC)
        #expect(try decodeFoundation(MacroOpenEmbed.self, from: reEncodedUnexpected) == unexpectedF)
        #expect(try unexpectedNC.encodedDAGCBOR() == unexpectedF.encodedDAGCBOR())

        #expect(throws: DecodingError.self) {
            _ = try PetrelJSON.decode(MacroClosedEmbed.self, from: unknownJSON)
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeFoundation(MacroClosedEmbed.self, from: unknownJSON)
        }

        // Missing `$type` throws on both open and closed unions across both backends
        let missingType = Data(#"{"alt":"no type"}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try PetrelJSON.decode(MacroOpenEmbed.self, from: missingType)
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeFoundation(MacroOpenEmbed.self, from: missingType)
        }
    }

    // MARK: - @Parametrizable Compile-Time Query Encoding

    @Test("@Parametrizable synthesizes static zero-Mirror asQueryItems and queryParameterNames")
    func parametrizableQueryItems() throws {
        #expect(MacroSearchParams.queryParameterNames == ["maxAge": "max-age"])

        let actor = try ATIdentifier(string: "alice.bsky.social")
        let since = try #require(ATProtocolDate(iso8601String: "2026-12-09T00:00:00Z"))
        let params = MacroSearchParams(
            q: "catbird",
            actor: actor,
            limit: 25,
            includeArchived: false,
            tags: ["swift", "macros"],
            sort: .latest,
            since: since,
            maxAge: 3600
        )

        func encodeViaProtocol<P: Parametrizable>(_ p: P) -> [URLQueryItem] {
            p.asQueryItems()
        }

        let direct = params.asQueryItems()
        let viaProto = encodeViaProtocol(params)
        #expect(direct == viaProto)
        #expect(direct == [
            URLQueryItem(name: "q", value: "catbird"),
            URLQueryItem(name: "actor", value: "alice.bsky.social"),
            URLQueryItem(name: "limit", value: "25"),
            URLQueryItem(name: "includeArchived", value: "false"),
            URLQueryItem(name: "tags", value: "swift"),
            URLQueryItem(name: "tags", value: "macros"),
            URLQueryItem(name: "sort", value: "latest"),
            URLQueryItem(name: "since", value: "2026-12-09T00:00:00Z"),
            URLQueryItem(name: "max-age", value: "3600"),
        ])

        // Nil optionals are omitted
        let minimal = MacroSearchParams(
            q: "hello",
            actor: nil,
            limit: nil,
            includeArchived: nil,
            tags: nil,
            sort: nil,
            since: nil,
            maxAge: nil
        )
        #expect(minimal.asQueryItems() == [URLQueryItem(name: "q", value: "hello")])
    }

    // MARK: - @PetrelWireCodable & @PetrelFastJSON

    @Test("@PetrelWireCodable handles snake_case, URL/[URL], @LexiconKey, and first-key-wins parity")
    func wireCodableParity() throws {
        let json = Data(#"""
        {
          "issuer_url": "https://auth1.example",
          "issuer_url": "https://auth2.example",
          "auth_servers": ["https://s1.example", "https://s2.example"],
          "auth_servers": ["https://ignored.example"],
          "optional_docs": null,
          "optional_docs": "https://docs.example",
          "custom_flag": true,
          "custom_flag": false,
          "ignored_extra": 123
        }
        """#.utf8)

        let nc = try PetrelJSON.decode(MacroOAuthLikeDoc.self, from: json)
        let foundation = try decodeFoundation(MacroOAuthLikeDoc.self, from: json)

        #expect(nc == foundation)
        #expect(nc.issuerUrl == URL(string: "https://auth1.example"))
        #expect(nc.authServers == [
            URL(string: "https://s1.example")!,
            URL(string: "https://s2.example")!,
        ])
        #expect(nc.optionalDocs == nil)
        #expect(nc.enabledFlag == true)

        // Encode round-trip across both backends
        let ncData = try PetrelJSON.encode(nc)
        let fData = try encodeFoundation(foundation)
        #expect(try decodeFoundation(MacroOAuthLikeDoc.self, from: ncData) == nc)
        #expect(try PetrelJSON.decode(MacroOAuthLikeDoc.self, from: fData) == foundation)

        // Invalid URL fails on both backends
        let badURL = Data(#"{"issuer_url":"","auth_servers":[]}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try PetrelJSON.decode(MacroOAuthLikeDoc.self, from: badURL)
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeFoundation(MacroOAuthLikeDoc.self, from: badURL)
        }
    }

    @Test("@PetrelFastJSON bridges custom PetrelJSONCodable types statically")
    func fastJSONBridge() throws {
        let input = MacroManualFastJSON(code: "ok", count: 7)
        let encoded = try PetrelJSON.encode(input)
        let decoded = try PetrelJSON.decode(MacroManualFastJSON.self, from: encoded)
        #expect(decoded == input)

        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            let fastBytes = try #require(try input._petrelFastEncodeJSON())
            let fastVal = try #require(try MacroManualFastJSON._petrelFastDecodeJSON(from: fastBytes))
            #expect(fastVal == input)
        }
    }

    @Test("Speculative wire-order, out-of-order, case none & slash-key hygiene, and keyNotFound parity")
    func fastPathEdgeCasesAndHygiene() throws {
        // 1. Hygiene: `none` property and non-JSON-safe slash wire key round-trip identically
        let hygiene = MacroHygieneObject(none: "ok", slashKey: 42, optTag: "v1")
        let ncBytes = try PetrelJSON.encode(hygiene)
        let fBytes = try encodeFoundation(hygiene)
        #expect(try PetrelJSON.decode(MacroHygieneObject.self, from: ncBytes) == hygiene)
        #expect(try decodeFoundation(MacroHygieneObject.self, from: ncBytes) == hygiene)
        #expect(try PetrelJSON.decode(MacroHygieneObject.self, from: fBytes) == hygiene)

        // 2. Out-of-order wire keys + duplicate keys + extra fields
        let outOfOrder = Data(#"{"optTag":"first","a/b":7,"a/b":99,"none":"yes","none":"no","unknownExtra":true}"#.utf8)
        let ncOOO = try PetrelJSON.decode(MacroHygieneObject.self, from: outOfOrder)
        let fOOO = try decodeFoundation(MacroHygieneObject.self, from: outOfOrder)
        #expect(ncOOO == fOOO)
        #expect(ncOOO.none == "yes")
        #expect(ncOOO.slashKey == 7)
        #expect(ncOOO.optTag == "first")
        #expect(ncOOO.extraFields["unknownExtra"] == .bool(true))

        // 3. Missing required field throws DecodingError.keyNotFound with exact wire key (bitmask path)
        let missingSecond = Data(#"{"none":"present"}"#.utf8)
        do {
            _ = try PetrelJSON.decode(MacroHygieneObject.self, from: missingSecond)
            Issue.record("Expected keyNotFound for missing 'a/b'")
        } catch let DecodingError.keyNotFound(key, _) {
            #expect(key.stringValue == "a/b")
        }

        // 4. Union with `$type` last (Mode-2 peekField + _decodeStructFast)
        let typeLastJSON = Data(#"{"title":"LateType","url":"https://catbird.blue","$type":"com.example.macros.defs#linkCard"}"#.utf8)
        let ncUnion = try PetrelJSON.decode(MacroOpenEmbed.self, from: typeLastJSON)
        let fUnion = try decodeFoundation(MacroOpenEmbed.self, from: typeLastJSON)
        #expect(ncUnion == fUnion)
        #expect(ncUnion.link?.title == "LateType")
    }

    @Test("Prefix-sharing property names, keyword labels, and Self-typed recursive fields compile and round-trip on both concrete and generic paths")
    func prefixSharingAndSelfTypedMacroHygiene() throws {
        // 1. @ATProtoObject with prefix-sharing names (`id`/`id_str`, `url`/`urlTitle`), escaped keyword `default`,
        //    `@Indirect var parent: Self?`, and `children: [Self]?`
        let objJSON = Data(#"""
        {
          "id": "root-1",
          "id_str": "root-1-str",
          "url": "https://catbird.blue",
          "urlTitle": "Catbird",
          "default": "fallback",
          "parent": {
            "id": "anc-0",
            "id_str": "anc-0-str",
            "default": "top"
          },
          "children": [
            {
              "id": "child-1",
              "id_str": "child-1-str",
              "default": "leaf"
            }
          ]
        }
        """#.utf8)

        let ncObj = try PetrelJSON.decode(MacroPrefixAndSelfObject.self, from: objJSON)
        let fObj = try decodeFoundation(MacroPrefixAndSelfObject.self, from: objJSON)
        #expect(ncObj == fObj)
        #expect(ncObj.id == "root-1")
        #expect(ncObj.id_str == "root-1-str")
        #expect(ncObj.url == "https://catbird.blue")
        #expect(ncObj.urlTitle == "Catbird")
        #expect(ncObj.default == "fallback")
        #expect(ncObj.parent?.id == "anc-0")
        #expect(ncObj.children?.count == 1)
        #expect(ncObj.children?.first?.id_str == "child-1-str")

        // Round-trip encode -> decode
        let encObj = try PetrelJSON.encode(ncObj)
        #expect(try PetrelJSON.decode(MacroPrefixAndSelfObject.self, from: encObj) == ncObj)
        #expect(try decodeFoundation(MacroPrefixAndSelfObject.self, from: encObj) == fObj)

        // 2. @ATProtoObject(preserveExtraFields: false) with prefix-sharing `a` / `ab`
        let noExtraJSON = Data(#"{"a":"short","ab":"longer","extra":123}"#.utf8)
        let ncNoExtra = try PetrelJSON.decode(MacroPrefixNoExtraObject.self, from: noExtraJSON)
        let fNoExtra = try decodeFoundation(MacroPrefixNoExtraObject.self, from: noExtraJSON)
        #expect(ncNoExtra == fNoExtra)
        #expect(ncNoExtra.a == "short")
        #expect(ncNoExtra.ab == "longer")

        // 3. @PetrelWireCodable with prefix-sharing `id`/`idStr`, escaped keyword `default`, and `children: [Self]?`
        let wireJSON = Data(#"""
        {
          "id": "w1",
          "id_str": "w1-str",
          "default": "ok",
          "children": [
            {
              "id": "w2",
              "id_str": "w2-str",
              "default": "nested"
            }
          ]
        }
        """#.utf8)
        let ncWire = try PetrelJSON.decode(MacroPrefixAndSelfWire.self, from: wireJSON)
        let fWire = try decodeFoundation(MacroPrefixAndSelfWire.self, from: wireJSON)
        #expect(ncWire == fWire)
        #expect(ncWire.id == "w1")
        #expect(ncWire.idStr == "w1-str")
        #expect(ncWire.default == "ok")
        #expect(ncWire.children?.first?.idStr == "w2-str")

        let encWire = try PetrelJSON.encode(ncWire)
        #expect(try PetrelJSON.decode(MacroPrefixAndSelfWire.self, from: encWire) == ncWire)
        #expect(try decodeFoundation(MacroPrefixAndSelfWire.self, from: encWire) == fWire)

        // 4. Exercise the cold generic `JSONDecoderProtocol` path explicitly via `JSONPrimitiveDecoder`
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            let objPrim = try NewJSONDecoder().decode(JSONPrimitive.self, fromData: objJSON)
            var objPrimDec = JSONPrimitiveDecoder(value: objPrim)
            let genObj = try MacroPrefixAndSelfObject.decode(from: &objPrimDec)
            #expect(genObj == ncObj)

            let noExtraPrim = try NewJSONDecoder().decode(JSONPrimitive.self, fromData: noExtraJSON)
            var noExtraPrimDec = JSONPrimitiveDecoder(value: noExtraPrim)
            let genNoExtra = try MacroPrefixNoExtraObject.decode(from: &noExtraPrimDec)
            #expect(genNoExtra == ncNoExtra)

            let wirePrim = try NewJSONDecoder().decode(JSONPrimitive.self, fromData: wireJSON)
            var wirePrimDec = JSONPrimitiveDecoder(value: wirePrim)
            let genWire = try MacroPrefixAndSelfWire.decode(from: &wirePrimDec)
            #expect(genWire == ncWire)

            // 5. Single-pass extraField purity (#113) on @ATProtoObject: valid extra stays pure;
            //    float extra and duplicate unknown key mark impure.
            let pureExtraJSON = Data(#"{"none":"ok","a/b":1,"extraStr":"v1","extraObj":{"k":42}}"#.utf8)
            let pureBox = _PetrelPureDecodeScope.Box()
            let pureObj = try _PetrelPureDecodeScope.$current.withValue(pureBox) {
                try PetrelJSON.decode(MacroHygieneObject.self, from: pureExtraJSON)
            }
            #expect(pureBox.isPure == true)
            #expect(pureObj.extraFields["extraStr"] == .string("v1"))

            let floatExtraJSON = Data(#"{"none":"ok","a/b":1,"extraFloat":1.5}"#.utf8)
            let floatBox = _PetrelPureDecodeScope.Box()
            _ = try _PetrelPureDecodeScope.$current.withValue(floatBox) {
                try PetrelJSON.decode(MacroHygieneObject.self, from: floatExtraJSON)
            }
            #expect(floatBox.isPure == false)

            let dupExtraJSON = Data(#"{"none":"ok","a/b":1,"dup":1,"dup":2}"#.utf8)
            let dupBox = _PetrelPureDecodeScope.Box()
            let dupObj = try _PetrelPureDecodeScope.$current.withValue(dupBox) {
                try PetrelJSON.decode(MacroHygieneObject.self, from: dupExtraJSON)
            }
            #expect(dupBox.isPure == false)
            #expect(dupObj.extraFields["dup"] == .integer(1))
        }
    }
}
