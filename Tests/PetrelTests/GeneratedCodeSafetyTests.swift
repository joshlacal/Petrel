import Foundation
@testable import Petrel
import PetrelCore
import Testing

/// Behaviour of the generator's trap-free paths: generated union `$type` lookup resolves
/// duplicates first-wins on every backend, unknown object keys are kept (the path that
/// used to force-unwrap the key), and an authenticated init with `.none` throws instead
/// of trapping.
@Suite("Generated code safety")
struct GeneratedCodeSafetyTests {
    private typealias EmbedUnion = AppBskyFeedPost.AppBskyFeedPostEmbedUnion

    private static func decodeBothBackends<T: Decodable>(_ type: T.Type, _ json: String) throws -> [String: T] {
        let data = Data(json.utf8)
        return try [
            "newCodable": PetrelJSON.decode(type, from: data),
            "foundationFallback": _PetrelSerializationBackendControl.withFoundationFallback {
                try PetrelJSON.decode(type, from: data)
            },
            "foundationJSONDecoder": JSONDecoder().decode(type, from: data),
        ]
    }

    @Test("Generated union $type lookup: first occurrence wins on every backend")
    func unionDuplicateTypeFirstWins() throws {
        let externalFirst = #"""
        {"$type":"app.bsky.embed.external","external":{"uri":"https://example.com","title":"t","description":"d"},"$type":"app.bsky.embed.images"}
        """#
        for (label, value) in try Self.decodeBothBackends(EmbedUnion.self, externalFirst) {
            guard case let .appBskyEmbedExternal(external) = value else {
                Issue.record("path \(label): expected external, got \(value)")
                continue
            }
            #expect(external.external.title == "t", "path \(label)")
        }

        let imagesFirst = #"""
        {"$type":"app.bsky.embed.images","images":[],"$type":"app.bsky.embed.external"}
        """#
        for (label, value) in try Self.decodeBothBackends(EmbedUnion.self, imagesFirst) {
            guard case .appBskyEmbedImages = value else {
                Issue.record("path \(label): expected images, got \(value)")
                continue
            }
        }
    }

    @Test("Unknown object keys are preserved through decode and re-encode")
    func unknownKeysRoundTrip() throws {
        let json = #"""
        {"uri":"https://example.com","title":"t","description":"d","zzExtra":{"nested":[1,2]},"aaExtra":"x"}
        """#
        for (label, value) in try Self.decodeBothBackends(AppBskyEmbedExternal.External.self, json) {
            let encoded = try PetrelJSON.encode(value)
            let object = try #require(
                JSONSerialization.jsonObject(with: encoded) as? [String: Any],
                "path \(label)"
            )
            #expect(object["aaExtra"] as? String == "x", "path \(label)")
            #expect((object["zzExtra"] as? [String: Any])?["nested"] != nil, "path \(label)")
            #expect(object["$petrelUnknownField"] == nil, "path \(label)")
        }
    }

    @Test("Authenticated init with .none auth mode throws instead of trapping")
    func authenticatedInitRejectsNoneMode() async {
        let config = OAuthConfig(
            clientId: "https://example.com/client-metadata.json",
            redirectUri: "https://example.com/callback",
            scope: "atproto"
        )
        await #expect(throws: APIError.self) {
            _ = try await ATProtoClient(
                oauthConfig: config,
                namespace: "blue.catbird.petrel.tests.none-mode",
                authMode: .none
            )
        }
    }
}
