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

    @Test("ATProtocolValueContainer pure typed fast path, impure rewind, strict floats, $link, $bytes")
    func valueContainerParity() throws {
        // 1. Pure core record (decodes as .knownType without allocating intermediate dictionary).
        let purePost = Data(#"""
        {
          "$type": "app.bsky.feed.post",
          "text": "Pure record",
          "createdAt": "2026-04-01T00:00:00Z"
        }
        """#.utf8)
        let ncPure = try PetrelJSON.decode(ATProtocolValueContainer.self, from: purePost)
        let fPure = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(ATProtocolValueContainer.self, from: purePost)
        }
        #expect(ncPure == fPure)
        if case let .knownType(val) = ncPure {
            #expect(val is AppBskyFeedPost)
        } else {
            Issue.record("Expected .knownType(AppBskyFeedPost), got \(ncPure)")
        }

        // 2. Impure record with extra undeclared field (rewinds and keeps extra field).
        let impurePost = Data(#"""
        {
          "text": "Impure record",
          "createdAt": "2026-04-01T00:00:00Z",
          "$type": "app.bsky.feed.post",
          "extraCustom": "preserved"
        }
        """#.utf8)
        let ncImpure = try PetrelJSON.decode(ATProtocolValueContainer.self, from: impurePost)
        let fImpure = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(ATProtocolValueContainer.self, from: impurePost)
        }
        #expect(ncImpure == fImpure)

        // 3. Single-key $link and $bytes.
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
        let ncSpecial = try PetrelJSON.decode(ATProtocolValueContainer.self, from: special)
        let fSpecial = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(ATProtocolValueContainer.self, from: special)
        }
        #expect(ncSpecial == fSpecial)

        // Strict mode must reject fractional floats in untyped containers.
        #expect(throws: DecodingError.self) {
            _ = try ATProtoDecoding.decodeStrict(ATProtocolValueContainer.self, from: special)
        }
    }

    @Test("Lenient degradation vs strict decoding parity")
    func lenientVsStrictParity() throws {
        // Invalid `langs` element (number instead of language tag string) in an optional property:
        // lenient mode degrades the property and keeps malformed raw value in extraFields;
        // strict mode throws DecodingError.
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

    @Test("ATProtocolValueContainer.decode(as:) supports .knownType fast path and .unknownType/.object fallback")
    func valueContainerTypedDecodeHelper() throws {
        // 1. O(1) .knownType fast path (zero re-decoding)
        let purePostJSON = Data(#"""
        {
          "$type": "app.bsky.feed.post",
          "text": "Direct fast path",
          "createdAt": "2026-04-01T00:00:00Z"
        }
        """#.utf8)
        let pureContainer = try PetrelJSON.decode(ATProtocolValueContainer.self, from: purePostJSON)
        let post: AppBskyFeedPost = try pureContainer.decode(as: AppBskyFeedPost.self)
        #expect(post.text == "Direct fast path")

        // 2. .unknownType fallback decoding without global registry registration
        let unregisteredJSON = Data(#"""
        {
          "$type": "com.example.unregistered.record",
          "title": "Hello",
          "count": 7
        }
        """#.utf8)
        let unknownContainer = try PetrelJSON.decode(ATProtocolValueContainer.self, from: unregisteredJSON)
        let decodedUnknown = try unknownContainer.decode(as: UnregisteredRecord.self)
        #expect(decodedUnknown == UnregisteredRecord(title: "Hello", count: 7))

        // 3. Plain .object fallback
        let plainObjectJSON = Data(#"{"title":"Plain","count":9}"#.utf8)
        let objectContainer = try PetrelJSON.decode(ATProtocolValueContainer.self, from: plainObjectJSON)
        let decodedObject: UnregisteredRecord = try objectContainer.decode()
        #expect(decodedObject == UnregisteredRecord(title: "Plain", count: 9))

        // 4. Mismatched type throws DecodingError
        #expect(throws: DecodingError.self) {
            _ = try pureContainer.decode(as: AppBskyFeedLike.self)
        }
        #expect(throws: DecodingError.self) {
            _ = try ATProtocolValueContainer.decodeError("boom").decode(as: UnregisteredRecord.self)
        }
    }

    @Test("TypeDecoderFactory static core dispatch stays lock-free across overlay registrations and supports core overrides")
    func typeDecoderFactoryStaticDispatchAndOverrides() {
        let factory = ATProtocolValueContainer.TypeDecoderFactory()

        // Core types resolve directly to .core without any entries in overrides.
        if case let .core(type, verified, pure) = factory.resolve(for: "app.bsky.feed.post") {
            #expect(type == "app.bsky.feed.post")
            #expect(verified == true)
            #expect(pure == true)
        } else {
            Issue.record("Expected .core resolution for app.bsky.feed.post")
        }
        #expect(factory.resolve(for: "com.example.does.not.exist") == nil)

        // Registering an overlay namespace leaves core types on the lock-free .core path.
        let overlayDecoders = ATProtocolValueContainer.TypeDecoderFactory.typedDecoders(
            OverlayCustomValue.self,
            label: OverlayCustomValue.typeIdentifier
        )
        factory.register(
            OverlayCustomValue.typeIdentifier,
            registeredType: ObjectIdentifier(OverlayCustomValue.self),
            typeIdentifierMatches: true,
            decodeTyped: overlayDecoders.decodeTyped,
            newCodableBox: overlayDecoders.newCodableBox,
            overlayDecoders.decode
        )

        if case let .override(entry) = factory.resolve(for: OverlayCustomValue.typeIdentifier) {
            #expect(entry.isCoreID == false)
            #expect(entry.typeIdentifierVerified == true)
        } else {
            Issue.record("Expected .override resolution for registered overlay type")
        }
        if case .core = factory.resolve(for: "app.bsky.feed.post") {
            // Expected: non-core overlay registration must NOT push core lookups onto overrides
        } else {
            Issue.record("Expected app.bsky.feed.post to remain on .core path after overlay registration")
        }

        // Explicitly overriding a core ID switches that ID to .override while leaving other core IDs on .core.
        factory.register(
            "app.bsky.feed.post",
            registeredType: ObjectIdentifier(OverlayCustomValue.self),
            typeIdentifierMatches: false,
            decodeTyped: overlayDecoders.decodeTyped,
            newCodableBox: overlayDecoders.newCodableBox,
            overlayDecoders.decode
        )
        if case let .override(entry) = factory.resolve(for: "app.bsky.feed.post") {
            #expect(entry.isCoreID == true)
            #expect(entry.typeIdentifierVerified == false)
        } else {
            Issue.record("Expected .override resolution after overriding core ID")
        }
        if case .core = factory.resolve(for: "app.bsky.feed.like") {
            // Other core IDs still resolve cleanly to .core
        } else {
            Issue.record("Expected unoverridden core ID app.bsky.feed.like to remain .core")
        }
    }
}
