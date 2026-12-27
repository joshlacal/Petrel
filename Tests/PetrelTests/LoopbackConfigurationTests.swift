import Foundation
@testable import Petrel
import Testing
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite("Loopback Configuration Propagation")
struct LoopbackConfigurationTests {
    @Test("ATProtoClient unauthenticated init forwards allowsLoopback to NetworkService and DIDResolutionService")
    func clientUnauthenticatedInitPropagatesAllowsLoopback() async throws {
        let localURL = try #require(URL(string: "http://127.0.0.1:2583"))
        let enabledClient = await ATProtoClient(baseURL: localURL, allowsLoopback: true)
        #expect(await enabledClient.networkService.allowsLoopback == true)

        let disabledClient = await ATProtoClient(baseURL: localURL, allowsLoopback: false)
        #expect(await disabledClient.networkService.allowsLoopback == false)
    }

    @Test("GatewayConfiguration and ATProtoClient propagate allowsLoopback")
    func gatewayConfigurationPropagatesAllowsLoopback() async throws {
        try await withSerializedStorageOverrideTest {
            let gatewayURL = try #require(URL(string: "http://127.0.0.1:8080"))
            let callbackURL = try #require(URL(string: "https://example.com/oauth/callback"))
            let permissionURL = try #require(URL(string: "https://example.com/oauth/permission-callback"))
            let config = try GatewayConfiguration(
                gatewayURL: gatewayURL,
                callbackURL: callbackURL,
                permissionCallbackURL: permissionURL,
                allowsLoopback: true
            )
            #expect(config.allowsLoopback == true)

            let oauthConfig = OAuthConfig(
                clientId: "https://example.com/client-metadata.json",
                redirectUri: "https://example.com/oauth/callback",
                scope: "atproto"
            )

            let client = try await ATProtoClient(
                oauthConfig: oauthConfig,
                namespace: "test.gateway.loopback.\(UUID().uuidString)",
                authMode: .gateway(config),
                allowsLoopback: false
            )
            #expect(await client.networkService.allowsLoopback == true)
            await client.waitForDeferredMaintenanceForTesting()
        }
    }

    @Test("SpaceHostResolver and SpaceCredentialManager propagate allowsLoopback")
    func spaceComponentsPropagateAllowsLoopback() async throws {
        let localURL = try #require(URL(string: "http://127.0.0.1:2583"))
        let client = await ATProtoClient(baseURL: localURL, allowsLoopback: true)
        let resolver = SpaceHostResolver(didResolver: IdentityResolver(), allowsLoopback: true)
        #expect(await resolver.allowsLoopback == true)
        #expect(await resolver.sessionDelegate?.allowsLoopback == true)

        let docURL = try SpaceHostResolver.didDocumentURL(
            for: "did:web:localhost%3A2583",
            allowsLoopback: true
        )
        #expect(docURL.absoluteString == "http://localhost:2583/.well-known/did.json")
        #expect(throws: SpaceHostResolutionError.self) {
            _ = try SpaceHostResolver.didDocumentURL(
                for: "did:web:localhost%3A2583",
                allowsLoopback: false
            )
        }

        let manager = SpaceCredentialManager(client: client, resolver: resolver)
        #expect(await manager.allowsLoopback == true)
        #expect(await manager.sessionDelegate?.allowsLoopback == true)

        let disabledManager = SpaceCredentialManager(
            client: client,
            authorityHostProvider: { _ in localURL },
            allowsLoopback: false
        )
        #expect(await disabledManager.allowsLoopback == false)
        #expect(await disabledManager.sessionDelegate?.allowsLoopback == false)
    }
}
