#if DEBUG
    import Foundation
    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif
    @testable import Petrel
    import PetrelCrypto
    import PetrelGroups
    import PetrelGroupsInternal
    import PetrelOAuthScopes
    import Testing

    @Suite("PetrelGroups configuration, policy builder, admissions, and #atgrp helpers", .serialized)
    struct GroupHostClientTests {
        @Test("GroupHostConfiguration validates origins, derives serviceDID, handleDomain, and provisionScope")
        func hostConfiguration() throws {
            let prodURL = try #require(URL(string: "https://groups.tidder.online"))
            let prod = try GroupHostConfiguration(origin: prodURL)
            #expect(prod.originString == "https://groups.tidder.online")
            #expect(prod.serviceDID == "did:web:groups.tidder.online")
            #expect(prod.proxyHeaderValue == "did:web:groups.tidder.online#atgrp")
            #expect(prod.handleDomain == ".groups.tidder.online")
            let scope = try prod.provisionScope()
            #expect(try scope.canonicalScopeString() == "rpc:org.atgrp.internal.provisionGroup?aud=did:web:groups.tidder.online%23atgrp")
            #expect(prod.canProvisionGroup(grantedScopes: ATProtoScopeSet([.atproto, scope])))
            #expect(!prod.canProvisionGroup(grantedScopes: ATProtoScopeSet([.atproto])))

            let localURL = try #require(URL(string: "http://localhost:2699"))
            let local = try GroupHostConfiguration(origin: localURL, handleDomain: ".groups.test")
            #expect(local.serviceDID == "did:web:localhost%3A2699")
            #expect(local.handleDomain == ".groups.test")

            let insecureURL = try #require(URL(string: "http://groups.example.com"))
            let pathURL = try #require(URL(string: "https://groups.example.com/path"))
            #expect(throws: GroupHostError.self) { _ = try GroupHostConfiguration(origin: insecureURL) }
            #expect(throws: GroupHostError.self) { _ = try GroupHostConfiguration(origin: pathURL) }
        }

        @Test("OrgAtgrpPolicyBuilder builds private-by-default policies, deduplicates roles, and wraps for space unions")
        func policyBuilder() throws {
            let readSpace = try SpacePermission.parse("space:blue.catbird.drive.team?action=read")
            let policy = try OrgAtgrpPolicy.builder()
                .unlisted(true)
                .grant(role: "member", read: true, write: false)
                .grant(role: "admin", read: true, write: true, spacePermissions: [readSpace])
                .grant(role: "member", read: true, write: true)
                .build()

            #expect(policy.publicRead == false)
            #expect(policy.unlisted == true)
            #expect(policy.grants.count == 2)
            #expect(policy.grants[0].role.description == "member")
            #expect(policy.grants[0].write == true)
            #expect(policy.grants[1].role.description == "admin")
            #expect(policy.grants[1].permissions == ["space:blue.catbird.drive.team?action=read"])

            let union = try policy.toCreateSpacePolicyUnion()
            guard case let .unexpected(unknown) = union else {
                Issue.record("expected .unexpected open-union wrapper")
                return
            }
            #expect(try unknown.toData().typeIdentifier == "org.atgrp.policy")
            let decoded = try OrgAtgrpPolicy.decode(from: unknown)
            #expect(decoded.publicRead == false)
            #expect(decoded.grants.count == 2)
        }

        @Test("OrgAtgrpPolicyBuilder preserves percent-encoded did:web ports for round-trip parsing")
        func policyBuilderPreservesDidWebPortEncoding() throws {
            let encodedAuthority = "space:blue.catbird.drive.team?authority=did:web:example.com%253A8443&action=read"
            let spacePerm = try SpacePermission.parse(encodedAuthority)
            let scope = try ATProtoScope.parse(encodedAuthority)

            let fromPerm = try OrgAtgrpPolicy.builder()
                .grant(role: "admin", read: true, write: false, spacePermissions: [spacePerm])
                .build()
            let fromScope = try OrgAtgrpPolicy.builder()
                .grant(role: "admin", read: true, write: false, scopes: [scope])
                .build()

            let emittedPerm = try #require(fromPerm.grants.first?.permissions?.first)
            let emittedScope = try #require(fromScope.grants.first?.permissions?.first)
            #expect(emittedPerm.contains("%253A8443"))
            #expect(emittedScope.contains("%253A8443"))
            #expect(try SpacePermission.parse(emittedPerm).authority == .did("did:web:example.com%3A8443"))
            #expect(try SpacePermission.parse(emittedScope).authority == .did("did:web:example.com%3A8443"))
            #expect(try ATProtoScopeSet([ATProtoScope.parse(emittedPerm)]).covers(scope))
            #expect(try ATProtoScopeSet([ATProtoScope.parse(emittedScope)]).covers(scope))
        }

        @Test("FounderAdmission mints valid ES256 and ES256K JWTs with sub, iss, aud, lxm=redeemAdmission")
        func founderAdmissionJWT() async throws {
            let hostURL = try #require(URL(string: "https://groups.tidder.online"))
            let host = try GroupHostConfiguration(origin: hostURL)
            let p256 = P256Keypair.generate()
            let issuerDID = "did:web:tidder.online"
            let subjectDID = "did:plc:founder234567abcdefghijk"
            let now = Date(timeIntervalSince1970: 1_766_600_000)

            let token = try await FounderAdmission.create(
                issuerDID: issuerDID,
                subjectDID: subjectDID,
                host: host,
                signer: p256,
                now: now,
                lifetime: 120
            )

            let claims = try ServiceJWT.verify(
                token,
                publicKey: p256.publicKey,
                expectedAudience: "did:web:groups.tidder.online#atgrp",
                expectedMethod: "org.atgrp.internal.redeemAdmission",
                now: now
            )
            #expect(claims.iss == issuerDID)
            #expect(claims.exp == Int64(now.timeIntervalSince1970) + 120)

            let payload = try decodeJWTPayload(token)
            #expect(payload["sub"] as? String == subjectDID)
            #expect(payload["lxm"] as? String == "org.atgrp.internal.redeemAdmission")

            let k256 = K256Keypair.generate()
            let k256Token = try await FounderAdmission.create(
                issuerDID: issuerDID,
                subjectDID: subjectDID,
                host: host,
                signer: k256,
                now: now
            )
            let k256Claims = try ServiceJWT.verify(
                k256Token,
                publicKey: k256.publicKey,
                expectedAudience: "did:web:groups.tidder.online#atgrp",
                expectedMethod: "org.atgrp.internal.redeemAdmission",
                now: now
            )
            #expect(k256Claims.iss == issuerDID)
        }

        @Test("#atgrp proxy helpers (getGroup, getActorGroups, listMembers, listSpaceRecords, redeemAdmission) and getGroupAuth")
        func proxyHelpersAndGetGroupAuth() async throws {
            let backend = MockFounderPDSAndGroupHost()
            let resolver = ScriptedDIDResolver()
            let groupOrigin = try #require(URL(string: "https://\(backend.groupHostName)"))

            try await withGroupsMockNetwork([backend]) {
                let client = try await GroupsTestClientFactory.makeFounderClient(
                    namespace: "groups.proxy.helpers",
                    backend: backend,
                    resolver: resolver
                )
                let groupClient = try client.groupHost(GroupHostConfiguration(origin: groupOrigin))
                let groupDID = try DID(didString: backend.newGroupDID)

                let details = try await groupClient.getGroup(group: groupDID)
                #expect(details.group.did.didString() == backend.newGroupDID)
                #expect(details.group.displayName == "Alpha Team")

                let actorGroups = try await groupClient.getActorGroups(actor: ATIdentifier(string: backend.founderDID))
                #expect(actorGroups.groups.count == 1)

                let members = try await groupClient.listMembers(group: groupDID)
                #expect(members.members.count == 1)

                let records = try await groupClient.listSpaceRecords(
                    group: groupDID,
                    space: "at:space/\(backend.newGroupDID)/org.atgrp.meta/self"
                )
                #expect(records.records.isEmpty)

                let redeemed = try await groupClient.redeemAdmission(token: "dummy.jwt.token")
                #expect(redeemed.issuer.didString() == "did:web:app.example.test")

                let auth = try await groupClient.getGroupAuth(
                    group: groupDID,
                    space: "at:space/\(backend.newGroupDID)/online.tidder.communitySpace/self"
                )
                #expect(auth.did == groupDID)
                #expect(auth.accessJwt == "short-lived-group-jwt")
                #expect(auth.dpopNonce == "auth-nonce-2")
                for rendered in [String(describing: auth), String(reflecting: auth)] {
                    #expect(rendered.contains("<redacted>"))
                    #expect(!rendered.contains("short-lived-group-jwt"))
                }

                let internalInput = try OrgAtgrpInternalProvisionGroup.Input(
                    handle: Handle(handleString: "smoke.groups.example.test"),
                    displayName: "Smoke",
                    scope: "atproto",
                    clientId: GroupsTestClientFactory.clientID
                )
                #expect(internalInput.displayName == "Smoke")
            }
        }

        @Test("direct host calls map RepoDeactivated, RepoTakendown, RepoSuspended, and AccountDeactivated to AccountStatusError")
        func directHostCallsMapAccountStatusErrors() async throws {
            let backend = MockFounderPDSAndGroupHost()
            let resolver = ScriptedDIDResolver()
            let groupOrigin = try #require(URL(string: "https://\(backend.groupHostName)"))

            try await withGroupsMockNetwork([backend]) {
                let client = try await GroupsTestClientFactory.makeFounderClient(
                    namespace: "groups.direct.account.status",
                    backend: backend,
                    resolver: resolver
                )
                let groupClient = try client.groupHost(GroupHostConfiguration(origin: groupOrigin), proxyMode: .directServiceAuth)
                let groupDID = try DID(didString: backend.newGroupDID)

                let cases: [(String, AccountStatus.Reason)] = [
                    ("RepoDeactivated", .deactivated),
                    ("RepoTakendown", .takendown),
                    ("RepoSuspended", .suspended),
                    ("AccountDeactivated", .deactivated),
                ]
                for (wireError, reason) in cases {
                    let message = "Group is \(reason.rawValue)"
                    let expected = AccountStatusError(
                        status: AccountStatus(isActive: false, reason: reason),
                        message: message
                    )
                    backend.forcedProvisionError = ForcedHostError(status: 400, error: wireError, message: message)
                    await #expect(throws: expected) {
                        _ = try await groupClient.getGroup(group: groupDID, mode: .directServiceAuth)
                    }
                    await #expect(throws: expected) {
                        _ = try await groupClient.getGroupAuth(
                            group: groupDID,
                            space: "at:space/\(backend.newGroupDID)/org.atgrp.meta/self"
                        )
                    }
                }
            }
        }

        private func decodeJWTPayload(_ compact: String) throws -> [String: Any] {
            let payloadPart = String(compact.split(separator: ".")[1])
            var b64 = payloadPart.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while b64.count % 4 != 0 {
                b64.append("=")
            }
            let payloadData = try #require(Data(base64Encoded: b64))
            return try #require(try JSONSerialization.jsonObject(with: payloadData) as? [String: Any])
        }
    }
#endif
