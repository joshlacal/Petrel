import Foundation
import Testing
@testable import Petrel
import PetrelCore

@Suite("NewCodable Parity & Availability Tests")
struct NewCodableParityTests {
    @Test("PetrelJSON activates NewCodable on OS 26+ and respects fallback switch")
    func availabilityAndFallbackSwitch() {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            #expect(PetrelJSON.isUsingNewCodable == true)
            let insideFallback = _PetrelSerializationBackendControl.withFoundationFallback {
                PetrelJSON.isUsingNewCodable
            }
            #expect(insideFallback == false)
            #expect(PetrelJSON.isUsingNewCodable == true)
        } else {
            #expect(PetrelJSON.isUsingNewCodable == false)
        }
    }

    @Test("AppBskyFeedPost decode and encode parity with Foundation fallback")
    func feedPostParity() throws {
        let json = Data(#"""
        {
          "$type": "app.bsky.feed.post",
          "text": "Hello from swift-serialization! 🚀",
          "createdAt": "2026-04-01T12:34:56.789Z",
          "langs": ["en", "ja"],
          "facets": [
            {
              "index": { "byteStart": 0, "byteEnd": 5 },
              "features": [
                {
                  "uri": "https://catbird.blue/docs",
                  "$type": "app.bsky.richtext.facet#link"
                },
                {
                  "$type": "app.bsky.richtext.facet#tag",
                  "tag": "atproto"
                },
                {
                  "$type": "com.example.future#feature",
                  "extra": 42
                }
              ]
            }
          ],
          "embed": {
            "images": [
              {
                "alt": "A catbird",
                "image": {
                  "$type": "blob",
                  "ref": { "$link": "bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku" },
                  "mimeType": "image/jpeg",
                  "size": 12345
                },
                "aspectRatio": { "width": 800, "height": 600 }
              }
            ],
            "$type": "app.bsky.embed.images"
          },
          "xCustomField": { "nested": [1, true, null, "ok"] }
        }
        """#.utf8)

        let ncPost = try PetrelJSON.decode(AppBskyFeedPost.self, from: json)
        let fPost = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(AppBskyFeedPost.self, from: json)
        }

        #expect(ncPost == fPost)
        #expect(ncPost.text == "Hello from swift-serialization! 🚀")
        #expect(ncPost.langs?.count == 2)
        #expect(ncPost.facets?.first?.features.count == 3)
        #expect(ncPost.extraFields["xCustomField"] != nil)

        // Encode with NewCodable and decode back with Foundation, and vice versa.
        let ncEncoded = try PetrelJSON.encode(ncPost)
        let decodedByFoundation = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(AppBskyFeedPost.self, from: ncEncoded)
        }
        #expect(decodedByFoundation == fPost)

        let fEncoded = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.encode(fPost)
        }
        let decodedByNC = try PetrelJSON.decode(AppBskyFeedPost.self, from: fEncoded)
        #expect(decodedByNC == ncPost)
    }

    @Test("ATProtocolUnknown pure typed fast path, impure rewind, lazy mode, and ATProtoData parity")
    func unknownAndDataParity() throws {
        // 1. Pure core record (decodes as single-alloc typed box without allocating intermediate dictionary).
        let purePost = Data(#"""
        {
          "$type": "app.bsky.feed.post",
          "text": "Pure record",
          "createdAt": "2026-04-01T00:00:00Z"
        }
        """#.utf8)
        let ncPure = try PetrelJSON.decode(ATProtocolUnknown.self, from: purePost)
        let fPure = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(ATProtocolUnknown.self, from: purePost)
        }
        #expect(ncPure == fPure)
        #expect(ncPure.isTyped)
        #expect(ncPure.decoded(AppBskyFeedPost.self)?.text == "Pure record")

        // 2. Lazy mode skips eager hydration across both NewCodable and Foundation backends.
        let ncLazy = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try PetrelJSON.decode(ATProtocolUnknown.self, from: purePost)
        }
        let fLazy = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try _PetrelSerializationBackendControl.withFoundationFallback {
                try PetrelJSON.decode(ATProtocolUnknown.self, from: purePost)
            }
        }
        #expect(ncLazy == fLazy)
        #expect(!ncLazy.isTyped)
        #expect(ncLazy.typeIdentifier == AppBskyFeedPost.typeIdentifier)
        #expect(ncLazy.decoded(AppBskyFeedPost.self) == nil)
        #expect(try ncLazy.decode(as: AppBskyFeedPost.self).text == "Pure record")

        // 3. Impure record with extra undeclared field (rewinds and keeps extra field).
        let impurePost = Data(#"""
        {
          "text": "Impure record",
          "createdAt": "2026-04-01T00:00:00Z",
          "$type": "app.bsky.feed.post",
          "extraCustom": "preserved"
        }
        """#.utf8)
        let ncImpure = try PetrelJSON.decode(ATProtocolUnknown.self, from: impurePost)
        let fImpure = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(ATProtocolUnknown.self, from: impurePost)
        }
        #expect(ncImpure == fImpure)
        #expect(ncImpure.decoded(AppBskyFeedPost.self)?.extraFields["extraCustom"] == .string("preserved"))

        // 4. Single-key $link and $bytes in pure ATProtoData.
        let special = Data(#"""
        {
          "link": { "$link": "bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku" },
          "bytes": { "$bytes": "aGVsbG8" },
          "num": 42,
          "flt": 3.5,
          "flag": true,
          "empty": null
        }
        """#.utf8)
        let ncSpecial = try PetrelJSON.decode(ATProtoData.self, from: special)
        let fSpecial = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(ATProtoData.self, from: special)
        }
        #expect(ncSpecial == fSpecial)

        // Strict mode must reject fractional floats in untyped containers.
        #expect(throws: DecodingError.self) {
            _ = try ATProtoDecoding.decodeStrict(ATProtoData.self, from: special)
        }
    }

    @Test("Lenient degradation vs strict decoding parity")
    func lenientVsStrictParity() throws {
        let malformedOptional = Data(#"""
        {
          "$type": "app.bsky.feed.post",
          "text": "Hi",
          "createdAt": "2026-04-01T00:00:00Z",
          "langs": [12345]
        }
        """#.utf8)

        let ncLenient = try PetrelJSON.decode(AppBskyFeedPost.self, from: malformedOptional)
        let fLenient = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(AppBskyFeedPost.self, from: malformedOptional)
        }
        #expect(ncLenient == fLenient)
        #expect(ncLenient.langs == nil)

        #expect(throws: DecodingError.self) {
            _ = try ATProtoDecoding.decodeStrict(AppBskyFeedPost.self, from: malformedOptional)
        }
    }

    @Test("DIDDocument tolerant decoding and round-trip parity")
    func didDocumentParity() throws {
        let didDocJSON = Data(#"""
        {
          "@context": ["https://www.w3.org/ns/did/v1"],
          "id": "did:plc:ewvi7nxzyoun6zhxrhs64oiz",
          "alsoKnownAs": ["at://alice.bsky.social"],
          "verificationMethod": [
            {
              "id": "did:plc:ewvi7nxzyoun6zhxrhs64oiz#atproto",
              "type": "Multikey",
              "controller": "did:plc:ewvi7nxzyoun6zhxrhs64oiz",
              "publicKeyMultibase": "zQ3shXjHeiBuRCKmM36cuYnm7YNXXuvqpKhHgDvC18j9fX5nM"
            },
            {
              "broken": true
            }
          ],
          "service": [
            {
              "id": "#atproto_pds",
              "type": "AtprotoPersonalDataServer",
              "serviceEndpoint": "https://pds.example.com"
            },
            {
              "id": "#broken_service",
              "type": "AtprotoPersonalDataServer",
              "serviceEndpoint": { "not": "a string" }
            }
          ]
        }
        """#.utf8)

        let ncDoc = try PetrelJSON.decode(DIDDocument.self, from: didDocJSON)
        let fDoc = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(DIDDocument.self, from: didDocJSON)
        }
        #expect(ncDoc.id == fDoc.id)
        #expect(ncDoc.alsoKnownAs == fDoc.alsoKnownAs)
        #expect(ncDoc.verificationMethod.count == fDoc.verificationMethod.count)
        #expect(ncDoc.service.count == fDoc.service.count)
        #expect(ncDoc.service.first?.serviceEndpoint == fDoc.service.first?.serviceEndpoint)
    }

    @Test("BskyJSON deterministic sorted-keys and no-escaped-slashes serialization")
    func bskyJSONParity() throws {
        let input = Data(#"{"z":"https://example.com/a/b","a":1,"m":[true,null,2.5]}"#.utf8)
        let ncParsed = try BskyJSON.parse(input)
        let fParsed = try _PetrelSerializationBackendControl.withFoundationFallback {
            try BskyJSON.parse(input)
        }
        #expect(ncParsed == fParsed)

        let ncSerialized = try ncParsed.serialized()
        let fSerialized = try _PetrelSerializationBackendControl.withFoundationFallback {
            try fParsed.serialized()
        }
        #expect(String(data: ncSerialized, encoding: .utf8) == String(data: fSerialized, encoding: .utf8))
    }

    @Test("NewCodable errors bridge cleanly to Swift.DecodingError")
    func decodingErrorBridging() {
        let badTimeline = Data(#"{"feed":"not-an-array"}"#.utf8)
        do {
            _ = try PetrelJSON.decode(AppBskyFeedGetTimeline.Output.self, from: badTimeline)
            Issue.record("Expected DecodingError")
        } catch let err as DecodingError {
            switch err {
            case let .typeMismatch(_, ctx), let .dataCorrupted(ctx):
                #expect(ctx.codingPath.map(\.stringValue) == ["feed"])
            default:
                Issue.record("Expected .typeMismatch or .dataCorrupted at feed, got \(err)")
            }
        } catch {
            Issue.record("Expected Swift.DecodingError, got \(type(of: error)): \(error)")
        }

        let missingRequired = Data(#"{}"#.utf8)
        do {
            _ = try PetrelJSON.decode(AppBskyFeedGetTimeline.Output.self, from: missingRequired)
            Issue.record("Expected keyNotFound")
        } catch let DecodingError.keyNotFound(key, _) {
            #expect(key.stringValue == "feed")
        } catch {
            Issue.record("Expected DecodingError.keyNotFound(feed), got \(error)")
        }
    }

    private struct UnregisteredRecord: Codable, Equatable, Sendable {
        let title: String
        let count: Int
    }

    private struct PostTextProjection: Decodable, Equatable, Sendable {
        let text: String
    }

    private struct OverlayCustomValue: ATProtocolValue, Codable, Equatable, Sendable {
        static let typeIdentifier = "com.example.overlay.note"
        let text: String

        func isEqual(to other: any ATProtocolValue) -> Bool {
            guard let other = other as? Self else { return false }
            return self == other
        }

        func toCBORValue() throws -> Any {
            ["$type": Self.typeIdentifier, "text": text]
        }
    }

    @Test("ATProtocolUnknown.decode(as:) supports O(1) typed fast path, raw fallback, and custom projections")
    func unknownTypedDecodeHelper() throws {
        // 1. O(1) typed fast path (zero re-decoding)
        let purePostJSON = Data(#"""
        {
          "$type": "app.bsky.feed.post",
          "text": "Direct fast path",
          "createdAt": "2026-04-01T00:00:00Z"
        }
        """#.utf8)
        let pureSlot = try PetrelJSON.decode(ATProtocolUnknown.self, from: purePostJSON)
        let post: AppBskyFeedPost = try pureSlot.decode(as: AppBskyFeedPost.self)
        #expect(post.text == "Direct fast path")

        // Custom projection Decodable works even when the slot is already eagerly typed.
        let projection: PostTextProjection = try pureSlot.decode(as: PostTextProjection.self)
        #expect(projection == PostTextProjection(text: "Direct fast path"))

        // 2. Unregistered `$type` fallback decoding without global registry registration
        let unregisteredJSON = Data(#"""
        {
          "$type": "com.example.unregistered.record",
          "title": "Hello",
          "count": 7
        }
        """#.utf8)
        let unknownSlot = try PetrelJSON.decode(ATProtocolUnknown.self, from: unregisteredJSON)
        let decodedUnknown = try unknownSlot.decode(as: UnregisteredRecord.self)
        #expect(decodedUnknown == UnregisteredRecord(title: "Hello", count: 7))

        // 3. Plain object without `$type`
        let plainObjectJSON = Data(#"{"title":"Plain","count":9}"#.utf8)
        let objectSlot = try PetrelJSON.decode(ATProtocolUnknown.self, from: plainObjectJSON)
        let decodedObject: UnregisteredRecord = try objectSlot.decode()
        #expect(decodedObject == UnregisteredRecord(title: "Plain", count: 9))

        // 4. Mismatched record type throws DecodingError
        #expect(throws: DecodingError.self) {
            _ = try pureSlot.decode(as: AppBskyFeedLike.self)
        }
    }

    @Test("ATProtocolUnknown.Registry static core dispatch stays lock-free across overlay registrations and supports core overrides")
    func registryStaticDispatchAndOverrides() {
        let registry = ATProtocolUnknown.Registry()

        // Core types resolve directly to .core without any entries in overrides.
        if case let .core(type, verified, pure) = registry.resolve(for: "app.bsky.feed.post") {
            #expect(type == "app.bsky.feed.post")
            #expect(verified == true)
            #expect(pure == true)
        } else {
            Issue.record("Expected .core resolution for app.bsky.feed.post")
        }
        #expect(registry.resolve(for: "com.example.does.not.exist") == nil)

        // Registering an overlay namespace leaves core types on the lock-free .core path.
        let overlayDecoders = ATProtocolUnknown.Registry.typedDecoders(
            OverlayCustomValue.self,
            label: OverlayCustomValue.typeIdentifier
        )
        registry.register(
            OverlayCustomValue.typeIdentifier,
            registeredType: ObjectIdentifier(OverlayCustomValue.self),
            typeIdentifierMatches: true,
            decodeBox: overlayDecoders.decodeBox,
            newCodableBox: overlayDecoders.newCodableBox,
            overlayDecoders.decode
        )

        if case let .override(entry) = registry.resolve(for: OverlayCustomValue.typeIdentifier) {
            #expect(entry.isCoreID == false)
            #expect(entry.typeIdentifierVerified == true)
        } else {
            Issue.record("Expected .override resolution for registered overlay type")
        }
        if case .core = registry.resolve(for: "app.bsky.feed.post") {
            // Expected: non-core overlay registration must NOT push core lookups onto overrides
        } else {
            Issue.record("Expected app.bsky.feed.post to remain on .core path after overlay registration")
        }

        // Explicitly overriding a core ID switches that ID to .override while leaving other core IDs on .core.
        registry.register(
            "app.bsky.feed.post",
            registeredType: ObjectIdentifier(OverlayCustomValue.self),
            typeIdentifierMatches: false,
            decodeBox: overlayDecoders.decodeBox,
            newCodableBox: overlayDecoders.newCodableBox,
            overlayDecoders.decode
        )
        if case let .override(entry) = registry.resolve(for: "app.bsky.feed.post") {
            #expect(entry.isCoreID == true)
            #expect(entry.typeIdentifierVerified == false)
        } else {
            Issue.record("Expected .override resolution after overriding core ID")
        }
        if case .core = registry.resolve(for: "app.bsky.feed.like") {
            // Other core IDs still resolve cleanly to .core
        } else {
            Issue.record("Expected unoverridden core ID app.bsky.feed.like to remain .core")
        }
    }

    @Test("ATProtocolUnknown raw-JSON-slice .lazy mode preserves equality, hashing, DAG-CBOR, strictness, and verbatim encode parity")
    func lazyRawJSONSliceParity() throws {
        let prettyJSON = Data(#"""
        {
          "text": "Lazy slice test",
          "$type": "app.bsky.feed.post",
          "createdAt": "2026-04-01T00:00:00Z",
          "extraCustom": 9007199254740993
        }
        """#.utf8)
        let compactJSON = Data(
            #"{"$type":"app.bsky.feed.post","createdAt":"2026-04-01T00:00:00Z","extraCustom":9007199254740993,"text":"Lazy slice test"}"#.utf8
        )
        let escapedTypeJSON = Data(
            #"{"\u0024type":"app.bsky.feed.post","text":"Escaped key","createdAt":"2026-04-01T00:00:00Z"}"#.utf8
        )

        let ncPretty = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try PetrelJSON.decode(ATProtocolUnknown.self, from: prettyJSON)
        }
        let ncCompact = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try PetrelJSON.decode(ATProtocolUnknown.self, from: compactJSON)
        }
        let fPretty = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try _PetrelSerializationBackendControl.withFoundationFallback {
                try PetrelJSON.decode(ATProtocolUnknown.self, from: prettyJSON)
            }
        }
        let ncEscaped = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try PetrelJSON.decode(ATProtocolUnknown.self, from: escapedTypeJSON)
        }

        // Metadata & lazy semantics
        #expect(!ncPretty.isTyped)
        #expect(ncPretty.decoded(AppBskyFeedPost.self) == nil)
        #expect(ncPretty.typeIdentifier == AppBskyFeedPost.typeIdentifier)
        #expect(ncEscaped.typeIdentifier == AppBskyFeedPost.typeIdentifier)

        // Equatable + Hashable parity across pretty/compact raw slices and Foundation `.data`
        #expect(ncPretty == ncCompact)
        #expect(ncPretty.hashValue == ncCompact.hashValue)
        #expect(ncPretty == fPretty)
        #expect(ncPretty.hashValue == fPretty.hashValue)
        #expect(ncCompact == fPretty)
        #expect(ncCompact.hashValue == fPretty.hashValue)

        // On-demand decode into generated PetrelJSONDecodable + custom Decodable projection + ATProtoData
        let post = try ncPretty.decode(as: AppBskyFeedPost.self)
        #expect(post.text == "Lazy slice test")
        #expect(post.extraFields["extraCustom"] == .integer(9_007_199_254_740_993))

        let projection = try ncPretty.decode(as: PostTextProjection.self)
        #expect(projection == PostTextProjection(text: "Lazy slice test"))

        #expect(try ncPretty.toData() == fPretty.toData())
        #expect(ncPretty.rawData == fPretty.rawData)

        // Verbatim NewCodable encode + Foundation encode + DAG-CBOR parity
        let ncEncoded = try PetrelJSON.encode(ncCompact)
        #expect(ncEncoded == compactJSON)
        let fEncoded = try JSONEncoder().encode(ncCompact)
        let ncRoundTripped = try PetrelJSON.decode(ATProtoData.self, from: ncEncoded)
        let fRoundTripped = try PetrelJSON.decode(ATProtoData.self, from: fEncoded)
        #expect(ncRoundTripped == fRoundTripped)
        #expect(try ncPretty.encodedDAGCBOR() == fPretty.encodedDAGCBOR())

        // Strict decode on lazy raw slice rejects malformed optional fields and floats
        let malformedOpt = Data(#"{"$type":"app.bsky.feed.post","text":"Hi","createdAt":"2026-04-01T00:00:00Z","langs":[123]}"#.utf8)
        let lazyMalformed = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try PetrelJSON.decode(ATProtocolUnknown.self, from: malformedOpt)
        }
        #expect(try lazyMalformed.decode(as: AppBskyFeedPost.self, strict: false).langs == nil)
        #expect(throws: DecodingError.self) {
            _ = try lazyMalformed.decode(as: AppBskyFeedPost.self, strict: true)
        }

        let floatJSON = Data(#"{"v":1.5}"#.utf8)
        let lazyFloat = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try PetrelJSON.decode(ATProtocolUnknown.self, from: floatJSON)
        }
        #expect(throws: DecodingError.self) {
            _ = try lazyFloat.decode(as: ATProtoData.self, strict: true)
        }
        #expect(throws: DecodingError.self) {
            _ = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
                try ATProtoDecoding.decodeStrict(ATProtocolUnknown.self, from: floatJSON)
            }
        }

        // Non-object JSON values (int64 > 2^53, null, array, string) in .lazy mode
        for sample in [#"null"#, #"true"#, #"9007199254740993"#, #""hello""#, #"[1,null,"x"]"#] {
            let bytes = Data(sample.utf8)
            let ncVal = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
                try PetrelJSON.decode(ATProtocolUnknown.self, from: bytes)
            }
            let fVal = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
                try _PetrelSerializationBackendControl.withFoundationFallback {
                    try PetrelJSON.decode(ATProtocolUnknown.self, from: bytes)
                }
            }
            #expect(ncVal.typeIdentifier == nil)
            #expect(ncVal == fVal)
            #expect(ncVal.hashValue == fVal.hashValue)
            #expect(try PetrelJSON.encode(ncVal) == bytes)
        }
    }
}
