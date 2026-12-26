#if DEBUG
    import Foundation
    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif
    @testable import Petrel
    import Testing

    @Suite("Group OAuth ephemeral proofs and session adoption flows", .serialized)
    struct GroupSessionAdoptionFlowTests {
        private static let groupDID = "did:plc:group234567abcdefghijklm"
        private static let memberDID = "did:plc:member234567abcdefghijkl"

        @Test("prepareEphemeralOAuthRequestAuth mints fresh DPoP proof (no ath) and fresh confidential client assertion per retry")
        func ephemeralProofAndConfidentialAssertionPerAttempt() async throws {
            let server = FakeOAuthServer()
            let key = try OAuthClientAssertionKey.generate(keyID: "conf-key-1")
            server.clientAuthentication = .jwks([key.publicJWK])
            try await withOAuthTestNetwork([server]) {
                let client = try await ATProtoClient(
                    baseURL: server.pdsURL,
                    oauthConfig: OAuthConfig(
                        clientId: OAuthTestClient.clientID,
                        redirectUri: OAuthTestClient.redirectURI,
                        scope: "atproto"
                    ),
                    namespace: "ephemeral.confidential",
                    authMode: .publicOAuth,
                    didResolver: OAuthTestDIDResolver()
                )
                let ephemeral = OAuthEphemeralDPoPKey()
                let endpoint = try #require(URL(string: "\(server.pdsOrigin)/xrpc/org.atgrp.internal.provisionGroup"))

                try await verifyPublicEphemeralAuth(client: client, endpoint: endpoint, issuer: server.issuer, ephemeral: ephemeral)
                try await client.useClientAssertionSigner(key)
                try await verifyConfidentialRetryAuth(client: client, endpoint: endpoint, issuer: server.issuer, ephemeral: ephemeral)
            }
        }

        private func verifyPublicEphemeralAuth(
            client: ATProtoClient,
            endpoint: URL,
            issuer: String,
            ephemeral: OAuthEphemeralDPoPKey
        ) async throws {
            let (proof, creds) = try await client.prepareEphemeralOAuthRequestAuth(
                method: "POST",
                endpoint: endpoint,
                issuer: issuer,
                ephemeralKey: ephemeral,
                nonce: nil
            )
            #expect(creds.clientID == OAuthTestClient.clientID)
            #expect(creds.clientAssertion == nil)
            #expect(creds.clientAssertionType == nil)
            let decoded = try #require(DecodedDPoPProof(proof))
            #expect(decoded.signatureValid)
            #expect(decoded.htm == "POST")
            #expect(decoded.htu == endpoint.absoluteString)
            #expect(decoded.ath == nil)
            #expect(decoded.nonce == nil)
            #expect(decoded.thumbprint == ephemeral.thumbprint)
        }

        private func verifyConfidentialRetryAuth(
            client: ATProtoClient,
            endpoint: URL,
            issuer: String,
            ephemeral: OAuthEphemeralDPoPKey
        ) async throws {
            let (proof0, creds0) = try await client.prepareEphemeralOAuthRequestAuth(
                method: "POST",
                endpoint: endpoint,
                issuer: issuer,
                ephemeralKey: ephemeral,
                nonce: nil
            )
            let (proof1, creds1) = try await client.prepareEphemeralOAuthRequestAuth(
                method: "POST",
                endpoint: endpoint,
                issuer: issuer,
                ephemeralKey: ephemeral,
                nonce: "server-nonce-42"
            )
            let decoded0 = try #require(DecodedDPoPProof(proof0))
            let decoded1 = try #require(DecodedDPoPProof(proof1))
            #expect(decoded0.signatureValid && decoded1.signatureValid)
            #expect(decoded0.ath == nil && decoded1.ath == nil)
            #expect(decoded0.jti != decoded1.jti)
            #expect(decoded0.nonce == nil && decoded1.nonce == "server-nonce-42")
            #expect(decoded0.thumbprint == decoded1.thumbprint)

            #expect(creds0.clientAssertionType == "urn:ietf:params:oauth:client-assertion-type:jwt-bearer")
            #expect(creds1.clientAssertionType == "urn:ietf:params:oauth:client-assertion-type:jwt-bearer")
            let assertion0 = try #require(creds0.clientAssertion)
            let assertion1 = try #require(creds1.clientAssertion)
            #expect(assertion0 != assertion1)
            let claims0 = try #require(TestJOSE.decodeObject(String(assertion0.split(separator: ".")[1])))
            let claims1 = try #require(TestJOSE.decodeObject(String(assertion1.split(separator: ".")[1])))
            #expect(claims0["aud"] as? String == issuer)
            #expect(claims1["aud"] as? String == issuer)
            #expect(claims0["jti"] as? String != claims1["jti"] as? String)
        }

        @Test("adoptOAuthSession validates tokens, persists DPoP key, scopes, and member claim")
        func adoptOAuthSessionPersistsAndAuthenticates() async throws {
            let server = FakeOAuthServer()
            try await withOAuthTestNetwork([server]) {
                let resolver = OAuthTestDIDResolver()
                resolver.register(did: Self.groupDID, handle: "team.groups.test", pds: server.pdsURL)
                let client = try await ATProtoClient(
                    baseURL: server.pdsURL,
                    oauthConfig: OAuthConfig(
                        clientId: OAuthTestClient.clientID,
                        redirectUri: OAuthTestClient.redirectURI,
                        scope: "atproto"
                    ),
                    namespace: "adopt.session",
                    authMode: .publicOAuth,
                    didResolver: resolver
                )
                let ephemeral = OAuthEphemeralDPoPKey()
                try await assertInvalidAdoptionsRejected(client: client, pdsURL: server.pdsURL, ephemeral: ephemeral)

                let validAdopted = OAuthAdoptedSession(
                    did: Self.groupDID,
                    handle: "team.groups.test",
                    pdsURL: server.pdsURL,
                    accessToken: "acc-adopted",
                    refreshToken: "ref-adopted",
                    tokenType: "DPoP",
                    expiresIn: 3600,
                    scope: "atproto space:online.tidder.communitySpace?authority=\(Self.groupDID)&action=read",
                    member: Self.memberDID,
                    dpopNonce: "adopted-nonce-1"
                )
                let result = try await client.adoptOAuthSession(validAdopted, ephemeralKey: ephemeral)
                #expect(result.did == Self.groupDID)
                #expect(result.handle == "team.groups.test")
                #expect(result.pdsURL == server.pdsURL)
                #expect(await client.approvingMemberDID() == Self.memberDID)
                #expect(await client.approvingMemberDID(for: Self.groupDID) == Self.memberDID)
                let granted = await client.grantedScopes(for: Self.groupDID)
                #expect(granted.includesAtproto)
                #expect(granted.rejected.isEmpty)
                #expect(granted.allowsSpace(
                    SpaceTarget(spaceType: "online.tidder.communitySpace", authority: Self.groupDID, skey: "self"),
                    operation: .read
                ))
            }
        }

        private func assertInvalidAdoptionsRejected(
            client: ATProtoClient,
            pdsURL: URL,
            ephemeral: OAuthEphemeralDPoPKey
        ) async throws {
            let badAdopted = OAuthAdoptedSession(
                did: Self.groupDID,
                handle: "team.groups.test",
                pdsURL: pdsURL,
                accessToken: "acc-1",
                refreshToken: "ref-1",
                tokenType: "Bearer",
                expiresIn: 3600,
                scope: "atproto",
                member: Self.memberDID
            )
            await #expect(throws: AuthError.invalidResponse) {
                _ = try await client.adoptOAuthSession(badAdopted, ephemeralKey: ephemeral)
            }

            let missingAtproto = OAuthAdoptedSession(
                did: Self.groupDID,
                handle: "team.groups.test",
                pdsURL: pdsURL,
                accessToken: "acc-1",
                refreshToken: "ref-1",
                tokenType: "DPoP",
                expiresIn: 3600,
                scope: "repo:com.example.post",
                member: Self.memberDID
            )
            await #expect(throws: AuthError.invalidResponse) {
                _ = try await client.adoptOAuthSession(missingAtproto, ephemeralKey: ephemeral)
            }
        }

        @Test("adoptOAuthSession applies service DIDs when switchToAccount is true and leaves them unchanged when false")
        func adoptOAuthSessionUpdatesServiceDIDMappingOnlyWhenSwitching() async throws {
            let server = FakeOAuthServer()
            try await withOAuthTestNetwork([server]) {
                let prevAppView = "did:web:prev-appview.example#bsky_appview"
                let prevChat = "did:web:prev-chat.example#bsky_chat"
                let customAppView = "did:web:group-appview.example#bsky_appview"
                let customChat = "did:web:group-chat.example#bsky_chat"
                let secondGroupDID = "did:plc:group234567abcdefghijknn"

                let client = try await ATProtoClient(
                    baseURL: server.pdsURL,
                    oauthConfig: OAuthConfig(
                        clientId: OAuthTestClient.clientID,
                        redirectUri: OAuthTestClient.redirectURI,
                        scope: "atproto"
                    ),
                    namespace: "adopt.service.dids",
                    authMode: .publicOAuth,
                    didResolver: OAuthTestDIDResolver(),
                    bskyAppViewDID: prevAppView,
                    bskyChatDID: prevChat
                )

                // switchToAccount: false must NOT overwrite active service DID mappings
                try await adoptForServiceDIDTest(
                    client: client,
                    did: Self.groupDID,
                    pdsURL: server.pdsURL,
                    serviceDIDs: (customAppView, customChat),
                    switchToAccount: false
                )
                #expect(await client.networkService.getServiceDID(for: "app.bsky.feed.getTimeline") == prevAppView)
                #expect(await client.networkService.getServiceDID(for: "chat.bsky.convo.listConvos") == prevChat)

                // switchToAccount: true applies adopted account's custom service DIDs
                try await adoptForServiceDIDTest(
                    client: client,
                    did: Self.groupDID,
                    pdsURL: server.pdsURL,
                    serviceDIDs: (customAppView, customChat),
                    switchToAccount: true
                )
                #expect(await client.networkService.getServiceDID(for: "app.bsky.feed.getTimeline") == customAppView)
                #expect(await client.networkService.getServiceDID(for: "chat.bsky.convo.listConvos") == customChat)

                // switchToAccount: true with default (nil) service DIDs resets to defaults instead of leaking previous
                try await adoptForServiceDIDTest(
                    client: client,
                    did: secondGroupDID,
                    pdsURL: server.pdsURL,
                    serviceDIDs: nil,
                    switchToAccount: true
                )
                #expect(await client.networkService.getServiceDID(for: "app.bsky.feed.getTimeline") == "did:web:api.bsky.app#bsky_appview")
                #expect(await client.networkService.getServiceDID(for: "chat.bsky.convo.listConvos") == "did:web:api.bsky.chat#bsky_chat")
            }
        }
    }

    private extension GroupSessionAdoptionFlowTests {
        func adoptForServiceDIDTest(
            client: ATProtoClient,
            did: String,
            pdsURL: URL,
            serviceDIDs: (appView: String, chat: String)?,
            switchToAccount: Bool
        ) async throws {
            _ = try await client.adoptOAuthSession(
                OAuthAdoptedSession(
                    did: did,
                    pdsURL: pdsURL,
                    accessToken: "acc-\(switchToAccount)",
                    scope: "atproto",
                    bskyAppViewDID: serviceDIDs?.appView,
                    bskyChatDID: serviceDIDs?.chat
                ),
                ephemeralKey: OAuthEphemeralDPoPKey(),
                switchToAccount: switchToAccount
            )
        }
    }
#endif
