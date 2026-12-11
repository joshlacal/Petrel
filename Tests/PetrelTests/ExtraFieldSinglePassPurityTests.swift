import Foundation
import SIMDSerialization
@testable import Petrel
import PetrelCore
import Testing

@Suite("Single-Pass ExtraField Purity & Fallback Invariants (#113)")
struct ExtraFieldSinglePassPurityTests {
    private static func decodeFoundation<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(type, from: data)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct _GenericOverloadBox<Value: PetrelJSONDecodable>: JSONDecodable {
        let value: Value

        @inline(never)
        private static func _decodeGeneric<D: JSONDecoderProtocol & ~Escapable>(
            from decoder: inout D
        ) throws(CodingError.Decoding) -> Value {
            try Value.decode(from: &decoder)
        }

        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            Self(value: try _decodeGeneric(from: &decoder))
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private static func decodeWithPurityProbe<T: PetrelJSONDecodable>(
        _ type: T.Type,
        from data: Data
    ) throws -> (value: T, isPure: Bool) {
        let box = _PetrelPureDecodeScope.Box()
        let decoded = try _PetrelPureDecodeScope.$current.withValue(box) {
            try PetrelJSON.decodeNewCodable(type, from: data)
        }
        return (decoded, box.isPure)
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private static func decodeGenericWithPurityProbe<T: PetrelJSONDecodable>(
        _ type: T.Type,
        from data: Data
    ) throws -> (value: T, isPure: Bool) {
        let box = _PetrelPureDecodeScope.Box()
        let decoded = try _PetrelPureDecodeScope.$current.withValue(box) {
            try _petrelNewJSONDecoder().decode(_GenericOverloadBox<T>.self, fromData: data).value
        }
        return (decoded, box.isPure)
    }

    private static func nestedObjects(_ depth: Int, leaf: String = "1") -> String {
        String(repeating: #"{"a":"#, count: depth) + leaf + String(repeating: "}", count: depth)
    }

    // MARK: - Invariant 1 & Core Single-Pass Preservation

    @Test("Valid non-float extraFields stay pure single-pass, hydrate .typed, and match Foundation + DAG-CBOR")
    func validExtraFieldsStayPureAndMatchFoundationAndDAGCBOR() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }

        let cid = "bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"
        let json = Data(#"""
        {
          "$type": "app.bsky.feed.post",
          "text": "Schema-drifted post",
          "createdAt": "2026-12-09T10:00:00.000Z",
          "extraStr": "v1",
          "extraInt": 9007199254740993,
          "extraNegInt": -42,
          "extraBool": true,
          "extraNull": null,
          "extraArr": [1, "two", null, false],
          "extraObj": {
            "nested": "ok",
            "link": {"$link": "\#(cid)"},
            "bytes": {"$bytes": "YWJj"}
          }
        }
        """#.utf8)

        // Direct decode probe verifies single-pass purity (`isPure == true`).
        let (post, isPure) = try Self.decodeWithPurityProbe(AppBskyFeedPost.self, from: json)
        #expect(isPure == true)
        #expect(post.extraFields["extraStr"] == .string("v1"))
        #expect(post.extraFields["extraInt"] == .integer(9_007_199_254_740_993))
        #expect(post.extraFields["extraNegInt"] == .integer(-42))
        #expect(post.extraFields["extraBool"] == .bool(true))
        #expect(post.extraFields["extraNull"] == .null)
        #expect(post.extraFields["extraArr"] == .array([.integer(1), .string("two"), .null, .bool(false)]))
        if case let .object(nested) = post.extraFields["extraObj"] {
            #expect(nested["nested"] == .string("ok"))
            #expect(nested["link"] == .link(try ATProtoLink(cidString: cid)))
            #expect(nested["bytes"] == .bytes(Bytes(data: Data("abc".utf8))))
        } else {
            Issue.record("Expected nested object in extraObj")
        }

        // Eager ATProtocolUnknown hydrates directly into `.typed(AppBskyFeedPost)` with exact
        // Foundation and canonical DAG-CBOR equality.
        let ncUnknown = try PetrelJSON.decodeNewCodable(ATProtocolUnknown.self, from: json)
        let fdUnknown = try Self.decodeFoundation(ATProtocolUnknown.self, from: json)
        #expect(ncUnknown == fdUnknown)
        let typed = try #require(ncUnknown.decoded(AppBskyFeedPost.self))
        #expect(typed == post)
        #expect(try ncUnknown.encodedDAGCBOR() == fdUnknown.encodedDAGCBOR())
        #expect(try typed.encodedDAGCBOR() == fdUnknown.encodedDAGCBOR())

        // Also exercise the cold generic `JSONDecoderProtocol` path via `JSONPrimitiveDecoder`.
        let prim = try _petrelNewJSONDecoder().decode(JSONPrimitive.self, fromData: json)
        let genBox = _PetrelPureDecodeScope.Box()
        let genPost = try _PetrelPureDecodeScope.$current.withValue(genBox) {
            var dec = JSONPrimitiveDecoder(value: prim)
            return try AppBskyFeedPost.decode(from: &dec)
        }
        #expect(genBox.isPure == true)
        #expect(genPost == post)
    }

    // MARK: - Invariant 1: Float Demotion

    @Test("Float in extraFields marks impure and demotes ATProtocolUnknown to .data at root, in arrays, in dicts, and in nested duplicates")
    func floatInExtraFieldsDemotesToRawData() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }

        let cases: [(label: String, extraSnippet: String)] = [
            ("root float", #""score": 1.5"#),
            ("nested array float", #""scores": [1, 2.5, 3]"#),
            ("nested dict float", #""meta": {"weight": 0.25}"#),
            ("duplicate key with float inside extra dict", #""meta": {"k": 1, "k": 1.5}"#),
        ]

        for (label, extraSnippet) in cases {
            let json = Data(#"{"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-12-09T10:00:00Z",\#(extraSnippet)}"#.utf8)

            let (_, isPure) = try Self.decodeWithPurityProbe(AppBskyFeedPost.self, from: json)
            #expect(isPure == false, "Expected impure for \(label)")

            let ncUnknown = try PetrelJSON.decodeNewCodable(ATProtocolUnknown.self, from: json)
            let fdUnknown = try Self.decodeFoundation(ATProtocolUnknown.self, from: json)
            #expect(ncUnknown == fdUnknown, "Foundation parity mismatch for \(label)")

            if label != "duplicate key with float inside extra dict" {
                // DAG-CBOR rejects floating-point values, so both backends must demote to raw `.data`.
                #expect(ncUnknown.decoded(AppBskyFeedPost.self) == nil, "Expected .data demotion for \(label)")
                #expect(fdUnknown.decoded(AppBskyFeedPost.self) == nil, "Expected FD .data demotion for \(label)")
            }
        }
    }

    // MARK: - Invariant 2: Duplicate Unknown Keys

    @Test("Duplicate unknown keys mark impure on both concrete and generic paths and preserve first-wins parity")
    func duplicateUnknownKeyMarksImpure() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }

        let dupValid = Data(#"{"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-12-09T10:00:00Z","dup":1,"dup":2}"#.utf8)
        let (post, isPure) = try Self.decodeWithPurityProbe(AppBskyFeedPost.self, from: dupValid)
        #expect(isPure == false)
        #expect(post.extraFields["dup"] == .integer(1))

        let ncUnknown = try PetrelJSON.decodeNewCodable(ATProtocolUnknown.self, from: dupValid)
        let fdUnknown = try Self.decodeFoundation(ATProtocolUnknown.self, from: dupValid)
        #expect(ncUnknown == fdUnknown)
        #expect(ncUnknown.decoded(AppBskyFeedPost.self)?.extraFields["dup"] == .integer(1))

        // Generic JSONDecoderProtocol overload (preserving raw duplicate wire keys, unlike
        // dictionary-backed JSONPrimitive) also marks impure on duplicate unknown keys.
        let (genPost, genPure) = try Self.decodeGenericWithPurityProbe(AppBskyFeedPost.self, from: dupValid)
        #expect(genPure == false)
        #expect(genPost.extraFields["dup"] == .integer(1))

        // Second duplicate carrying invalid JSON in an ATProtocolUnknown must still be caught via fallback.
        let dupInvalid = Data(#"{"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-12-09T10:00:00Z","dup":1,"dup":[1,]}"#.utf8)
        #expect(throws: (any Error).self) {
            _ = try PetrelJSON.decodeNewCodable(ATProtocolUnknown.self, from: dupInvalid)
        }
    }

    // MARK: - Invariant 3: Depth-64 / Depth-65 Bound

    @Test("ExtraField nesting depth bound enforces depth-64 acceptance and depth-65 degradation/rejection")
    func extraFieldDepth64And65Bound() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }

        // 61 nested objects inside root extra (total record depth 1 + 61 = 62 < 63): pure single-pass.
        let depth62Record = Data(
            (#"{"$type":"app.bsky.feed.post","text":"d62","createdAt":"2026-12-09T10:00:00Z","x":"#
                + Self.nestedObjects(61) + "}").utf8
        )
        let (_, pure62) = try Self.decodeWithPurityProbe(AppBskyFeedPost.self, from: depth62Record)
        #expect(pure62 == true)

        // 63 nested objects inside root extra (total record depth 1 + 63 = 64 == maxDecodingDepth):
        // marks impure (>= 63) so fallback validates exact whole-record depth, then succeeds as `.typed`.
        let depth64Record = Data(
            (#"{"$type":"app.bsky.feed.post","text":"d64","createdAt":"2026-12-09T10:00:00Z","x":"#
                + Self.nestedObjects(63) + "}").utf8
        )
        let (_, pure64) = try Self.decodeWithPurityProbe(AppBskyFeedPost.self, from: depth64Record)
        #expect(pure64 == false)
        let nc64 = try PetrelJSON.decodeNewCodable(ATProtocolUnknown.self, from: depth64Record)
        let fd64 = try Self.decodeFoundation(ATProtocolUnknown.self, from: depth64Record)
        #expect(nc64 == fd64)
        #expect(nc64.decoded(AppBskyFeedPost.self)?.text == "d64")

        // 64 nested objects inside root extra (total record depth 1 + 64 = 65 > maxDecodingDepth):
        // lenient ATProtocolUnknown degrades to ATProtocolDecodingFailure placeholder; strict throws.
        let depth65Record = Data(
            (#"{"$type":"app.bsky.feed.post","text":"d65","createdAt":"2026-12-09T10:00:00Z","x":"#
                + Self.nestedObjects(64) + "}").utf8
        )
        let nc65 = try PetrelJSON.decodeNewCodable(ATProtocolUnknown.self, from: depth65Record)
        let fd65 = try Self.decodeFoundation(ATProtocolUnknown.self, from: depth65Record)
        #expect(nc65 == fd65)
        #expect(nc65.decoded(AppBskyFeedPost.self) == nil)
        #expect(throws: (any Error).self) {
            _ = try ATProtoDecoding.decodeStrict(ATProtocolUnknown.self, from: depth65Record)
        }

        // Direct typed decode (`AppBskyFeedPost.self`, outside `ATProtocolUnknown`) still permits
        // depth-64 extraFields matching Foundation (`ATProtoDataStackDepthTests`).
        let directNC = try PetrelJSON.decodeNewCodable(AppBskyFeedPost.self, from: depth65Record)
        let directFD = try Self.decodeFoundation(AppBskyFeedPost.self, from: depth65Record)
        #expect(directNC == directFD)
    }

    @Test("Nested sub-object extraFields enforce exact whole-record depth-64/65 bound across facets and embed.images (#126)")
    func nestedSubObjectExtraFieldDepthBound() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }

        let cid = "bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"

        func facetPostJSON(extraDepth: Int) -> Data {
            Data((#"""
            {"$type":"app.bsky.feed.post","text":"#hi","createdAt":"2026-12-09T10:00:00Z","facets":[{"index":{"byteStart":0,"byteEnd":3},"features":[{"$type":"app.bsky.richtext.facet#tag","tag":"hi","x":\#(Self.nestedObjects(extraDepth))}]}]}
            """#).utf8)
        }

        func embedImagePostJSON(extraDepth: Int) -> Data {
            Data((#"""
            {"$type":"app.bsky.feed.post","text":"img","createdAt":"2026-12-09T10:00:00Z","embed":{"$type":"app.bsky.embed.images","images":[{"alt":"pic","image":{"$type":"blob","ref":{"$link":"\#(cid)"},"mimeType":"image/jpeg","size":123},"x":\#(Self.nestedObjects(extraDepth))}]}}
            """#).utf8)
        }

        // Shallow nested sub-object extraField (L=5 + 2 = 7 < 64) stays pure single-pass.
        let (_, facetShallowPure) = try Self.decodeWithPurityProbe(AppBskyFeedPost.self, from: facetPostJSON(extraDepth: 2))
        #expect(facetShallowPure == true)
        let (_, embedShallowPure) = try Self.decodeWithPurityProbe(AppBskyFeedPost.self, from: embedImagePostJSON(extraDepth: 2))
        #expect(embedShallowPure == true)

        // Case 1: facets[0].features[0] (L=5) + 59 nested objects => total depth 64 (exact boundary).
        let facet64 = facetPostJSON(extraDepth: 59)
        let (_, facet64Pure) = try Self.decodeWithPurityProbe(AppBskyFeedPost.self, from: facet64)
        #expect(facet64Pure == false)
        let ncFacet64 = try PetrelJSON.decodeNewCodable(ATProtocolUnknown.self, from: facet64)
        let fdFacet64 = try Self.decodeFoundation(ATProtocolUnknown.self, from: facet64)
        #expect(ncFacet64 == fdFacet64)
        #expect(ncFacet64.decoded(AppBskyFeedPost.self) != nil)
        let strictFacet64 = try ATProtoDecoding.decodeStrict(ATProtocolUnknown.self, from: facet64)
        #expect(strictFacet64 == fdFacet64)

        // Case 1b: facets[0].features[0] (L=5) + 60 nested objects => total depth 65 (> 64).
        let facet65 = facetPostJSON(extraDepth: 60)
        let (_, facet65Pure) = try Self.decodeWithPurityProbe(AppBskyFeedPost.self, from: facet65)
        #expect(facet65Pure == false)
        let ncFacet65 = try PetrelJSON.decodeNewCodable(ATProtocolUnknown.self, from: facet65)
        let fdFacet65 = try Self.decodeFoundation(ATProtocolUnknown.self, from: facet65)
        #expect(ncFacet65 == fdFacet65)
        #expect(ncFacet65.decoded(AppBskyFeedPost.self) == nil)
        #expect(ncFacet65.decodingFailure?.reason == .nestingDepthExceeded)
        #expect(throws: (any Error).self) {
            _ = try ATProtoDecoding.decodeStrict(ATProtocolUnknown.self, from: facet65)
        }

        // Case 2: embed.images[0] (L=4) + 60 nested objects => total depth 64 (exact boundary).
        let embed64 = embedImagePostJSON(extraDepth: 60)
        let (_, embed64Pure) = try Self.decodeWithPurityProbe(AppBskyFeedPost.self, from: embed64)
        #expect(embed64Pure == false)
        let ncEmbed64 = try PetrelJSON.decodeNewCodable(ATProtocolUnknown.self, from: embed64)
        let fdEmbed64 = try Self.decodeFoundation(ATProtocolUnknown.self, from: embed64)
        #expect(ncEmbed64 == fdEmbed64)
        #expect(ncEmbed64.decoded(AppBskyFeedPost.self) != nil)
        let strictEmbed64 = try ATProtoDecoding.decodeStrict(ATProtocolUnknown.self, from: embed64)
        #expect(strictEmbed64 == fdEmbed64)

        // Case 2b: embed.images[0] (L=4) + 61 nested objects => total depth 65 (> 64).
        let embed65 = embedImagePostJSON(extraDepth: 61)
        let (_, embed65Pure) = try Self.decodeWithPurityProbe(AppBskyFeedPost.self, from: embed65)
        #expect(embed65Pure == false)
        let ncEmbed65 = try PetrelJSON.decodeNewCodable(ATProtocolUnknown.self, from: embed65)
        let fdEmbed65 = try Self.decodeFoundation(ATProtocolUnknown.self, from: embed65)
        #expect(ncEmbed65 == fdEmbed65)
        #expect(ncEmbed65.decoded(AppBskyFeedPost.self) == nil)
        #expect(ncEmbed65.decodingFailure?.reason == .nestingDepthExceeded)
        #expect(throws: (any Error).self) {
            _ = try ATProtoDecoding.decodeStrict(ATProtocolUnknown.self, from: embed65)
        }

        // Generic JSONDecoderProtocol overload also enforces nested depth-65 impurity.
        let (_, genFacet65Pure) = try Self.decodeGenericWithPurityProbe(AppBskyFeedPost.self, from: facet65)
        #expect(genFacet65Pure == false)
        let (_, genEmbed65Pure) = try Self.decodeGenericWithPurityProbe(AppBskyFeedPost.self, from: embed65)
        #expect(genEmbed65Pure == false)
    }

    // MARK: - Invariant 5 Bonus: Bytes.decode Purity (`fieldCount != 1`)

    @Test("Bytes.decode stays pure for single-key $bytes and marks impure on extra or duplicate keys")
    func bytesDecodePurity() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }

        let pureBytesJSON = Data(#"{"$bytes":"YWJj"}"#.utf8)
        let (bytesVal, isPure) = try Self.decodeWithPurityProbe(Bytes.self, from: pureBytesJSON)
        #expect(isPure == true)
        #expect(bytesVal.data == Data("abc".utf8))

        // Generic JSONDecoderProtocol path also stays pure for single-key `$bytes`.
        let purePrim = try _petrelNewJSONDecoder().decode(JSONPrimitive.self, fromData: pureBytesJSON)
        let genPureBox = _PetrelPureDecodeScope.Box()
        let genPureBytes = try _PetrelPureDecodeScope.$current.withValue(genPureBox) {
            var dec = JSONPrimitiveDecoder(value: purePrim)
            return try Bytes.decode(from: &dec)
        }
        #expect(genPureBox.isPure == true)
        #expect(genPureBytes.data == Data("abc".utf8))

        // Extra key after `$bytes` -> marks impure on both concrete and generic paths.
        let extraAfterJSON = Data(#"{"$bytes":"YWJj","extra":1}"#.utf8)
        let (extraAfterVal, extraAfterPure) = try Self.decodeWithPurityProbe(Bytes.self, from: extraAfterJSON)
        #expect(extraAfterPure == false)
        #expect(extraAfterVal.data == Data("abc".utf8))

        // Extra key before `$bytes` -> marks impure.
        let extraBeforeJSON = Data(#"{"extra":1,"$bytes":"YWJj"}"#.utf8)
        let (extraBeforeVal, extraBeforePure) = try Self.decodeWithPurityProbe(Bytes.self, from: extraBeforeJSON)
        #expect(extraBeforePure == false)
        #expect(extraBeforeVal.data == Data("abc".utf8))

        // Duplicate `$bytes` key -> marks impure and keeps first value.
        let dupBytesJSON = Data(#"{"$bytes":"YWJj","$bytes":"ZGVm"}"#.utf8)
        let (dupVal, dupPure) = try Self.decodeWithPurityProbe(Bytes.self, from: dupBytesJSON)
        #expect(dupPure == false)
        #expect(dupVal.data == Data("abc".utf8))

        // Generic path with extra key and duplicate `$bytes` also marks impure.
        let (genExtraBytes, genExtraPure) = try Self.decodeGenericWithPurityProbe(Bytes.self, from: extraAfterJSON)
        #expect(genExtraPure == false)
        #expect(genExtraBytes.data == Data("abc".utf8))
        let (genDupBytes, genDupPure) = try Self.decodeGenericWithPurityProbe(Bytes.self, from: dupBytesJSON)
        #expect(genDupPure == false)
        #expect(genDupBytes.data == Data("abc".utf8))
    }
}
