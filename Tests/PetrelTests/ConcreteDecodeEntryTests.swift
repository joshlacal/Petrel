import Foundation
import SIMDSerialization
@testable import Petrel
import PetrelCore
import Testing

@Suite("Concrete JSONParserDecoder entry point parity")
struct ConcreteDecodeEntryTests {
    private static let samplePostJSON = Data(#"""
    {
      "$type": "app.bsky.feed.post",
      "text": "Concrete decode parity check",
      "createdAt": "2026-12-07T18:00:00.000Z",
      "facets": [
        {
          "index": {"byteStart": 0, "byteEnd": 8},
          "features": [
            {"$type": "app.bsky.richtext.facet#tag", "tag": "concrete"}
          ]
        }
      ],
      "embed": {
        "$type": "app.bsky.embed.external",
        "external": {
          "uri": "https://catbird.blue",
          "title": "Catbird",
          "description": "Concrete entry test"
        }
      },
      "unknownFutureField": 42
    }
    """#.utf8)

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inline(never)
    private static func decodeOpaque<T: JSONDecodable>(_ type: T.Type, from data: Data) throws -> T {
        try NewJSONDecoder().decode(type, fromData: data)
    }

    @Test("Direct NewJSONDecoder, opaque generic wrapper, and Foundation decode identical AppBskyFeedPost")
    func postDirectAndOpaqueParity() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }

        let foundationPost = try Differential.decodeFoundation(AppBskyFeedPost.self, Self.samplePostJSON)
        let directPost = try NewJSONDecoder().decode(AppBskyFeedPost.self, fromData: Self.samplePostJSON)
        let opaquePost = try Self.decodeOpaque(AppBskyFeedPost.self, from: Self.samplePostJSON)

        #expect(directPost == foundationPost)
        #expect(opaquePost == foundationPost)
        #expect(directPost.extraFields["unknownFutureField"] == .integer(42))
        #expect(directPost.extraFields["$type"] == nil)
        guard case let .appBskyEmbedExternal(ext) = directPost.embed else {
            Issue.record("Expected external embed union, got \(String(describing: directPost.embed))")
            return
        }
        #expect(ext.external.title == "Catbird")
        #expect(ext.extraFields["$type"] == nil)
    }

    @Test("ATProtocolUnknown concrete JSONParserDecoder entry decodes both known and unknown types identically")
    func unknownConcreteEntryParity() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }

        // Known core type
        let knownDirect = try NewJSONDecoder().decode(ATProtocolUnknown.self, fromData: Self.samplePostJSON)
        let knownOpaque = try Self.decodeOpaque(ATProtocolUnknown.self, from: Self.samplePostJSON)
        let knownFoundation = try Differential.decodeFoundation(ATProtocolUnknown.self, Self.samplePostJSON)
        #expect(knownDirect == knownFoundation)
        #expect(knownOpaque == knownFoundation)
        #expect(knownDirect.typeIdentifier == AppBskyFeedPost.typeIdentifier)
        #expect(try knownDirect.decode(as: AppBskyFeedPost.self).text == "Concrete decode parity check")
        let lazyKnown = try Differential.lazy { try NewJSONDecoder().decode(ATProtocolUnknown.self, fromData: Self.samplePostJSON) }
        #expect(lazyKnown.typeIdentifier == AppBskyFeedPost.typeIdentifier)
        #expect(try lazyKnown.decode(as: AppBskyFeedPost.self).text == "Concrete decode parity check")

        // Unknown / unregistered $type
        let unregistered = Data(#"{"$type":"com.example.future.thing","count":7,"nested":{"ok":true}}"#.utf8)
        let unkDirect = try NewJSONDecoder().decode(ATProtocolUnknown.self, fromData: unregistered)
        let unkOpaque = try Self.decodeOpaque(ATProtocolUnknown.self, from: unregistered)
        let unkFoundation = try Differential.decodeFoundation(ATProtocolUnknown.self, unregistered)
        #expect(unkDirect == unkFoundation)
        #expect(unkOpaque == unkFoundation)
    }

    @Test("Union member decoding hides $type identically on JSONParserDecoder and JSONPrimitiveDecoder")
    func unionMemberHidesTypeTagOnBothDecoders() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }

        let embedJSON = Data(#"""
        {
          "$type": "app.bsky.embed.external",
          "external": {
            "uri": "https://catbird.blue",
            "title": "Title",
            "description": "Desc"
          },
          "extraHint": "kept"
        }
        """#.utf8)

        let fromParser = try NewJSONDecoder().decode(AppBskyFeedPost.AppBskyFeedPostEmbedUnion.self, fromData: embedJSON)
        let primitive = try NewJSONDecoder().decode(JSONPrimitive.self, fromData: embedJSON)
        var primitiveDecoder = JSONPrimitiveDecoder(value: primitive)
        let fromPrimitive = try AppBskyFeedPost.AppBskyFeedPostEmbedUnion.decode(from: &primitiveDecoder)

        #expect(fromParser == fromPrimitive)
        guard case let .appBskyEmbedExternal(ext) = fromParser else {
            Issue.record("Expected external embed")
            return
        }
        #expect(ext.extraFields["$type"] == nil)
        #expect(ext.extraFields["extraHint"] == .string("kept"))
    }

    @Test("Cold-namespace ChatBskyConvoListConvos decodes identically across direct, opaque, and JSONPrimitiveDecoder")
    func coldNamespaceConcreteParity() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }

        let convoJSON = Data(#"""
        {
          "cursor": "cur-1",
          "convos": [
            {
              "id": "convo-1",
              "rev": "rev-1",
              "members": [
                {
                  "did": "did:plc:z72i7hdynmk6r22z27h6tvur",
                  "handle": "bsky.app",
                  "displayName": "Bluesky"
                }
              ],
              "lastMessage": {
                "$type": "chat.bsky.convo.defs#messageView",
                "id": "msg-1",
                "rev": "rev-1",
                "text": "hello cold namespace",
                "sender": {"did": "did:plc:z72i7hdynmk6r22z27h6tvur"},
                "sentAt": "2026-12-07T18:00:00.000Z"
              },
              "muted": false,
              "status": "accepted",
              "unreadCount": 2
            }
          ]
        }
        """#.utf8)

        let foundation = try Differential.decodeFoundation(ChatBskyConvoListConvos.Output.self, convoJSON)
        let direct = try NewJSONDecoder().decode(ChatBskyConvoListConvos.Output.self, fromData: convoJSON)
        let opaque = try Self.decodeOpaque(ChatBskyConvoListConvos.Output.self, from: convoJSON)
        let primitive = try NewJSONDecoder().decode(JSONPrimitive.self, fromData: convoJSON)
        var primDecoder = JSONPrimitiveDecoder(value: primitive)
        let fromPrim = try ChatBskyConvoListConvos.Output.decode(from: &primDecoder)

        #expect(direct.cursor == foundation.cursor)
        #expect(direct.convos == foundation.convos)
        #expect(opaque.cursor == foundation.cursor)
        #expect(opaque.convos == foundation.convos)
        #expect(fromPrim.cursor == foundation.cursor)
        #expect(fromPrim.convos == foundation.convos)
        #expect(direct.convos.count == 1)
    }
}
