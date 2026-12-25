#if DEBUG
    import Foundation
    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif
    @testable import Petrel
    import PetrelGroups
    import PetrelOAuthScopes
    import Testing

    private struct HostErrorCase {
        let wire: String
        let message: String
        let expected: GroupHostError
    }

    @Suite("PetrelGroups provisioning and group OAuth sign-in", .serialized)
    struct GroupHostProvisionTests {
        @Test("provisionGroup handles dual auth, confidential use_dpop_nonce retry, DID propagation retry, and session adoption")
        func provisionGroupFullSuccessWithConfidentialRetry() async throws {
            let backend = MockFounderPDSAndGroupHost()
            let resolver = ScriptedDIDResolver()
            let groupOrigin = try #require(URL(string: "https://\(backend.groupHostName)"))
            resolver.setSequence(for: backend.newGroupDID, results: [
                .failure(NetworkError.requestFailed),
                .failure(NetworkError.requestFailed),
                .success(("alpha.groups.example.test", groupOrigin)),
            ])

            try await withGroupsMockNetwork([backend]) {
                let client = try await GroupsTestClientFactory.makeFounderClient(
                    namespace: "groups.provision.success",
                    backend: backend,
                    resolver: resolver
                )
                try await client.useClientAssertionSigner(OAuthClientAssertionKey.generate(keyID: "app-key-1"))

                let groupClient = try GroupHostClient(
                    host: GroupHostConfiguration(origin: groupOrigin),
                    client: client,
                    didVerificationRetryDelays: [.milliseconds(1), .milliseconds(1), .milliseconds(1)]
                )
                let req = ProvisionGroupRequest(
                    handle: "alpha.groups.example.test",
                    displayName: "Alpha Team",
                    description: "Engineering group",
                    joinPolicy: .approval,
                    metaPublicRead: false,
                    scope: "atproto space:online.tidder.communitySpace?authority=self&collection=online.tidder.post&manage=create&manage=update"
                )
                let provisioned = try await groupClient.provisionGroup(req)
                try await assertProvisionedResult(
                    provisioned,
                    request: req,
                    client: client,
                    backend: backend,
                    resolver: resolver
                )
            }
        }

        private func assertProvisionedResult(
            _ provisioned: ProvisionedGroup,
            request req: ProvisionGroupRequest,
            client: ATProtoClient,
            backend: MockFounderPDSAndGroupHost,
            resolver: ScriptedDIDResolver
        ) async throws {
            #expect(provisioned.did == backend.newGroupDID)
            #expect(provisioned.approvingMemberDID == backend.founderDID)
            #expect(provisioned.metaSpace == "at:space/\(backend.newGroupDID)/org.atgrp.meta/self")
            #expect(provisioned.membersSpace == "at:space/\(backend.newGroupDID)/org.atgrp.members/self")
            #expect(resolver.lookupCount(for: backend.newGroupDID) == 3)
            #expect(await client.getCurrentAccount()?.did == backend.newGroupDID)
            #expect(await client.approvingMemberDID(for: backend.newGroupDID) == backend.founderDID)
            #expect(try provisioned.grantedScopes.covers(ATProtoScopeSet(strict: req.scope), forAccount: backend.newGroupDID))

            let provCalls = backend.requests.filter { $0.path == "/xrpc/org.atgrp.internal.provisionGroup" }
            #expect(provCalls.count == 2)
            let body0 = try #require(JSONSerialization.jsonObject(with: provCalls[0].body) as? [String: Any])
            let body1 = try #require(JSONSerialization.jsonObject(with: provCalls[1].body) as? [String: Any])
            #expect(body0["clientAssertionType"] as? String == "urn:ietf:params:oauth:client-assertion-type:jwt-bearer")
            #expect(body1["clientAssertionType"] as? String == "urn:ietf:params:oauth:client-assertion-type:jwt-bearer")
            #expect(body0["clientAssertion"] as? String != body1["clientAssertion"] as? String)
            #expect(provCalls[0].headerValue("DPoP") != nil)
            #expect(provCalls[0].headerValue("DPoP") != provCalls[1].headerValue("DPoP"))
            #expect(provCalls[0].headerValue("Authorization")?.hasPrefix("Bearer ") == true)
            #expect(backend.revoked.isEmpty)
        }

        @Test("provisionGroup revokes and refuses adoption when DID document #atproto_pds does not match host")
        func provisionGroupRejectsDIDHostMismatchAndRevokes() async throws {
            let backend = MockFounderPDSAndGroupHost()
            let resolver = ScriptedDIDResolver()
            let groupOrigin = try #require(URL(string: "https://\(backend.groupHostName)"))
            let evilOrigin = try #require(URL(string: "https://evil-other-pds.example"))
            resolver.register(did: backend.newGroupDID, handle: "victim.bsky.social", pds: evilOrigin)

            try await withGroupsMockNetwork([backend]) {
                let client = try await GroupsTestClientFactory.makeFounderClient(
                    namespace: "groups.provision.mismatch",
                    backend: backend,
                    resolver: resolver
                )
                let groupClient = try GroupHostClient(
                    host: GroupHostConfiguration(origin: groupOrigin),
                    client: client,
                    didVerificationRetryDelays: [.milliseconds(1)]
                )

                await #expect(throws: GroupHostError.didHostMismatch(
                    did: backend.newGroupDID,
                    expectedOrigin: "https://\(backend.groupHostName)",
                    actualOrigin: "https://evil-other-pds.example"
                )) {
                    _ = try await groupClient.provisionGroup(
                        ProvisionGroupRequest(handle: "victim.groups.example.test", displayName: "Hijack", scope: "atproto")
                    )
                }
                #expect(await client.getCurrentAccount()?.did == backend.founderDID)
                #expect(backend.revoked == ["grp-refresh-1"])
            }
        }

        @Test("provisionGroup revokes and fails closed when DID document never propagates")
        func provisionGroupTimeoutRevokes() async throws {
            let backend = MockFounderPDSAndGroupHost()
            let resolver = ScriptedDIDResolver()
            let groupOrigin = try #require(URL(string: "https://\(backend.groupHostName)"))
            resolver.setSequence(for: backend.newGroupDID, results: [.failure(NetworkError.requestFailed)])

            try await withGroupsMockNetwork([backend]) {
                let client = try await GroupsTestClientFactory.makeFounderClient(
                    namespace: "groups.provision.timeout",
                    backend: backend,
                    resolver: resolver
                )
                let groupClient = try GroupHostClient(
                    host: GroupHostConfiguration(origin: groupOrigin),
                    client: client,
                    didVerificationRetryDelays: [.milliseconds(1), .milliseconds(1)]
                )

                await #expect(throws: GroupHostError.didVerificationTimeout(did: backend.newGroupDID)) {
                    _ = try await groupClient.provisionGroup(
                        ProvisionGroupRequest(handle: "slow.groups.example.test", displayName: "Slow PLC", scope: "atproto")
                    )
                }
                #expect(resolver.lookupCount(for: backend.newGroupDID) == 3)
                #expect(await client.getCurrentAccount()?.did == backend.founderDID)
                #expect(backend.revoked == ["grp-refresh-1"])
            }
        }

        @Test("provisionGroup maps host errors, rejects founder==group DID, and omits clientAssertion for public clients")
        func provisionGroupErrorMappingAndPublicClientPayload() async throws {
            let backend = MockFounderPDSAndGroupHost()
            let resolver = ScriptedDIDResolver()
            let groupOrigin = try #require(URL(string: "https://\(backend.groupHostName)"))
            resolver.register(did: backend.newGroupDID, handle: "ok.groups.example.test", pds: groupOrigin)

            try await withGroupsMockNetwork([backend]) {
                let client = try await GroupsTestClientFactory.makeFounderClient(
                    namespace: "groups.provision.errors",
                    backend: backend,
                    resolver: resolver
                )
                let groupClient = try GroupHostClient(
                    host: GroupHostConfiguration(origin: groupOrigin),
                    client: client,
                    didVerificationRetryDelays: [.milliseconds(1)]
                )

                let cases: [HostErrorCase] = [
                    .init(wire: "NotAllowed", message: "invite required", expected: .notAllowed("invite required")),
                    .init(wire: "HandleTaken", message: "already taken", expected: .handleTaken("already taken")),
                    .init(wire: "UntrustedApp", message: "not allowlisted", expected: .untrustedApp("not allowlisted")),
                    .init(wire: "InvalidScope", message: "bad scope", expected: .invalidScope("bad scope")),
                ]
                for item in cases {
                    backend.requireDPoPNonceOnFirstProvision = false
                    backend.forcedProvisionError = ForcedHostError(status: 400, error: item.wire, message: item.message)
                    await #expect(throws: item.expected) {
                        _ = try await groupClient.provisionGroup(
                            ProvisionGroupRequest(handle: "err.groups.example.test", displayName: "Err", scope: "atproto")
                        )
                    }
                }

                let lastBody = try #require(
                    backend.requests.last(where: { $0.path == "/xrpc/org.atgrp.internal.provisionGroup" })?.body
                )
                let json = try #require(JSONSerialization.jsonObject(with: lastBody) as? [String: Any])
                #expect(json["clientId"] as? String == GroupsTestClientFactory.clientID)
                #expect(json["clientAssertion"] == nil)
                #expect(json["clientAssertionType"] == nil)

                backend.forcedProvisionError = nil
                backend.returnedGroupDIDOverride = backend.founderDID
                await #expect(throws: GroupHostError.invalidProvisionResponse("group DID must not equal founder DID")) {
                    _ = try await groupClient.provisionGroup(
                        ProvisionGroupRequest(handle: "self.groups.example.test", displayName: "Self", scope: "atproto")
                    )
                }
                #expect(backend.revoked.contains("grp-refresh-1"))
            }
        }

        @Test("startGroupSignIn and completeGroupSignIn preserve member claim and verify split-scope coverage")
        func groupSignInPreservesMemberAndVerifiesSplitScopes() async throws {
            let backend = MockFounderPDSAndGroupHost()
            let resolver = ScriptedDIDResolver()
            let groupOrigin = try #require(URL(string: "https://\(backend.groupHostName)"))
            resolver.register(did: backend.newGroupDID, handle: "alpha.groups.example.test", pds: groupOrigin)

            try await withGroupsMockNetwork([backend]) {
                let client = try await GroupsTestClientFactory.makeFounderClient(
                    namespace: "groups.signin.split",
                    backend: backend,
                    resolver: resolver
                )
                let groupClient = try client.groupHost(GroupHostConfiguration(origin: groupOrigin))
                let required = try ATProtoScopeSet(
                    strict: "atproto space:online.tidder.communitySpace?authority=self&collection=online.tidder.post&manage=create&manage=update"
                )

                let authURL = try await groupClient.startGroupSignIn(
                    groupIdentifier: "alpha.groups.example.test",
                    scopes: required
                )
                #expect(authURL.host == backend.groupHostName)
                let state1 = try #require(backend.capturedPARState)
                let callback1 = try #require(URL(
                    string: "\(GroupsTestClientFactory.redirectURI)?code=code-1&state=\(state1)&iss=https://\(backend.groupHostName)"
                ))
                let signedIn = try await groupClient.completeGroupSignIn(callbackURL: callback1, requiredScopes: required)
                #expect(signedIn.did == backend.newGroupDID)
                #expect(signedIn.approvingMemberDID == backend.founderDID)
                #expect(await client.approvingMemberDID(for: backend.newGroupDID) == backend.founderDID)

                backend.groupHostGrantedScope =
                    "atproto space:online.tidder.communitySpace?authority=\(backend.newGroupDID)&collection=online.tidder.post&action=read&action=create&action=update&action=delete "
                        + "space:online.tidder.communitySpace?authority=\(backend.newGroupDID)&action=read&manage=create"
                _ = try await groupClient.startGroupSignIn(scopes: required)
                let state2 = try #require(backend.capturedPARState)
                let callback2 = try #require(URL(
                    string: "\(GroupsTestClientFactory.redirectURI)?code=code-2&state=\(state2)&iss=https://\(backend.groupHostName)"
                ))
                do {
                    _ = try await groupClient.completeGroupSignIn(
                        callbackURL: callback2,
                        requiredScopes: required,
                        logoutOnInsufficientScopes: true
                    )
                    Issue.record("Expected GroupHostError.insufficientGroupScopes")
                } catch let GroupHostError.insufficientGroupScopes(req, granted) {
                    #expect(req == required)
                    #expect(!granted.covers(required, forAccount: backend.newGroupDID))
                }
                #expect(backend.revoked.contains("grp-signin-refresh-1"))
            }
        }
    }
#endif
