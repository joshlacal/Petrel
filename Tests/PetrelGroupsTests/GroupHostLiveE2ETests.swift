#if DEBUG && canImport(Darwin)
    import Foundation
    @testable import Petrel
    import PetrelGroups
    import PetrelOAuthScopes
    import Testing

    @Suite("PetrelGroups Live group-host E2E", .serialized)
    struct GroupHostLiveE2ETests {
        private static let defaultBinaryPath = "/Users/joshlacalamito/Developer/group-host/target/debug/group-host"
        private static let requestedScope =
            "atproto space:online.tidder.communitySpace?authority=self&collection=online.tidder.post&action=read&action=create&action=update&action=delete&manage=create&manage=update"

        @Test("Full end-to-end flow against real local group-host binary (admission -> provision -> split scopes -> space -> refresh -> #atgrp helpers -> revoke)")
        func liveLocalGroupHostEndToEnd() async throws {
            let binaryPath = ProcessInfo.processInfo.environment["GROUP_HOST_BIN"] ?? Self.defaultBinaryPath
            guard FileManager.default.isExecutableFile(atPath: binaryPath) else { return }

            let mockState = LivePLCAndFounderPDS()
            let mockServer = try LoopbackHTTPServer { mockState.handle($0) }
            defer { mockServer.stop() }
            mockState.mockPort = mockServer.port

            let groupHostPort = try LoopbackHTTPServer.reserveFreeLoopbackPort()
            mockState.groupHostPort = groupHostPort
            mockState.seedInitialDIDDocuments()

            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("petrel-groups-e2e-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let groupOrigin = try #require(URL(string: "http://localhost:\(groupHostPort)"))
            let process = try LiveGroupHostProcess.launch(
                binaryPath: binaryPath,
                groupOrigin: groupOrigin,
                dataDir: tempDir,
                mockState: mockState
            )
            defer {
                if process.isRunning {
                    process.terminate()
                    process.waitUntilExit()
                }
            }
            try await LiveGroupHostProcess.waitForHealth(port: groupHostPort)

            try await GroupsTestProcessGate.shared.withExclusive {
                try await runLiveFlow(
                    mockState: mockState,
                    mockPort: mockServer.port,
                    groupOrigin: groupOrigin
                )
            }
        }

        private func runLiveFlow(
            mockState: LivePLCAndFounderPDS,
            mockPort: UInt16,
            groupOrigin: URL
        ) async throws {
            let storage = GroupsInMemorySecureStorage()
            KeychainManager._setStorageOverride(storage)
            NetworkService.setNetworkTestProtocolClasses(nil)
            NetworkService.dnsResolverOverride = nil
            defer { KeychainManager._setStorageOverride(nil) }

            let client = try await makeLiveClient(mockState: mockState, mockPort: mockPort)
            let hostConfig = try GroupHostConfiguration(origin: groupOrigin, handleDomain: ".groups.test")
            let groupClient = GroupHostClient(host: hostConfig, client: client, proxyMode: .pdsProxy)

            let provisioned = try await verifyAdmissionAndProvision(
                groupClient: groupClient,
                client: client,
                mockState: mockState
            )
            try await verifyGroupSpaceAndRefresh(
                provisioned: provisioned,
                client: client,
                founderDID: mockState.founderDID
            )
            try await verifyProxyHelpersAndRevoke(
                provisioned: provisioned,
                groupClient: groupClient,
                client: client,
                founderDID: mockState.founderDID
            )
        }

        private func makeLiveClient(
            mockState: LivePLCAndFounderPDS,
            mockPort: UInt16
        ) async throws -> ATProtoClient {
            var components = try #require(URLComponents(string: "http://localhost"))
            components.queryItems = [
                URLQueryItem(name: "redirect_uri", value: "http://127.0.0.1/callback"),
                URLQueryItem(name: "scope", value: Self.requestedScope),
            ]
            let loopbackClientID = try #require(components.url?.absoluteString)
            let founderPDSURL = try #require(URL(string: "http://127.0.0.1:\(mockPort)"))
            let client = try await ATProtoClient(
                baseURL: founderPDSURL,
                oauthConfig: OAuthConfig(
                    clientId: loopbackClientID,
                    redirectUri: "http://127.0.0.1/callback",
                    scope: Self.requestedScope
                ),
                namespace: "petrel.groups.live.e2e.\(UUID().uuidString)",
                authMode: .publicOAuth,
                didResolver: LocalPLCDIDResolver(plcOrigin: founderPDSURL)
            )
            _ = try await client.adoptOAuthSession(
                OAuthAdoptedSession(
                    did: mockState.founderDID,
                    handle: "founder.test",
                    pdsURL: founderPDSURL,
                    accessToken: "founder-live-access",
                    refreshToken: "founder-live-refresh",
                    tokenType: "DPoP",
                    expiresIn: 3600,
                    scope: Self.requestedScope
                ),
                ephemeralKey: OAuthEphemeralDPoPKey()
            )
            return client
        }

        private func verifyAdmissionAndProvision(
            groupClient: GroupHostClient,
            client: ATProtoClient,
            mockState: LivePLCAndFounderPDS
        ) async throws -> ProvisionedGroup {
            let provisionReq = ProvisionGroupRequest(
                handle: "alpha.groups.test",
                displayName: "Alpha Team",
                description: "Created by Swift PetrelGroups live E2E",
                joinPolicy: .approval,
                metaPublicRead: false,
                scope: Self.requestedScope
            )
            do {
                _ = try await groupClient.provisionGroup(provisionReq)
                Issue.record("Expected GroupHostError.notAllowed before founder admission")
            } catch let error as GroupHostError {
                guard case .notAllowed = error else {
                    Issue.record("Expected .notAllowed, got \(error)")
                    throw error
                }
            }

            let admissionJWT = try await groupClient.createFounderAdmission(
                issuerDID: mockState.issuerDID,
                subjectDID: mockState.founderDID,
                signer: mockState.issuerKey
            )
            let redeemed = try await groupClient.redeemAdmission(token: admissionJWT, mode: .directServiceAuth)
            #expect(redeemed.issuer.didString() == mockState.issuerDID)

            let provisioned = try await groupClient.provisionGroup(provisionReq)
            #expect(provisioned.did.hasPrefix("did:plc:"))
            #expect(provisioned.did != mockState.founderDID)
            #expect(provisioned.metaSpace == "at:space/\(provisioned.did)/org.atgrp.meta/self")
            #expect(provisioned.membersSpace == "at:space/\(provisioned.did)/org.atgrp.members/self")
            #expect(provisioned.approvingMemberDID == mockState.founderDID)
            #expect(await client.getCurrentAccount()?.did == provisioned.did)
            #expect(await client.approvingMemberDID(for: provisioned.did) == mockState.founderDID)
            #expect(provisioned.grantedScopes.spacePermissions.count == 2)
            #expect(try provisioned.grantedScopes.covers(ATProtoScopeSet(strict: Self.requestedScope), forAccount: provisioned.did))
            return provisioned
        }

        private func verifyGroupSpaceAndRefresh(
            provisioned: ProvisionedGroup,
            client: ATProtoClient,
            founderDID: String
        ) async throws {
            let (sessionStatus, sessionOut) = try await client.com.atproto.server.getSession()
            #expect(sessionStatus == 200)
            #expect(sessionOut?.did.didString() == provisioned.did)

            let policy = try OrgAtgrpPolicy.builder()
                .publicRead(false)
                .unlisted(true)
                .grant(role: "admin", read: true, write: true)
                .grant(role: "member", read: true, write: false)
                .build()
            let (createSpaceStatus, createSpaceOut) = try await client.com.atproto.space.createSpace(
                input: .init(
                    spaceType: NSID(nsidString: "online.tidder.communitySpace"),
                    skey: RecordKey(keyString: "general"),
                    policy: policy.toCreateSpacePolicyUnion()
                )
            )
            #expect(createSpaceStatus == 200)
            #expect(createSpaceOut?.space.description == "at:space/\(provisioned.did)/online.tidder.communitySpace/general")

            let authManager = try #require(await client.networkService.authenticationProvider as? AuthManager)
            try await authManager.attemptRecoveryFromServerFailures(for: provisioned.did)
            #expect(await client.approvingMemberDID(for: provisioned.did) == founderDID)
            let (postRefreshStatus, postRefreshSession) = try await client.com.atproto.server.getSession()
            #expect(postRefreshStatus == 200)
            #expect(postRefreshSession?.did.didString() == provisioned.did)
        }

        private func verifyProxyHelpersAndRevoke(
            provisioned: ProvisionedGroup,
            groupClient: GroupHostClient,
            client: ATProtoClient,
            founderDID: String
        ) async throws {
            try await client.switchToAccount(did: founderDID)
            let groupDID = try DID(didString: provisioned.did)
            let spaceURI = "at:space/\(provisioned.did)/online.tidder.communitySpace/general"

            let detailsDirect = try await groupClient.getGroup(group: groupDID, mode: .directServiceAuth)
            #expect(detailsDirect.group.did == groupDID)
            #expect(detailsDirect.group.displayName == "Alpha Team")
            #expect(detailsDirect.spaces?.contains(where: { $0.uri.description == spaceURI }) == true)

            let detailsProxied = try await groupClient.getGroup(group: groupDID, mode: .pdsProxy)
            #expect(detailsProxied.group.did == groupDID)

            let actorGroups = try await groupClient.getActorGroups(
                actor: ATIdentifier(string: founderDID),
                mode: .directServiceAuth
            )
            #expect(actorGroups.groups.contains(where: { $0.did == groupDID }))

            let members = try await groupClient.listMembers(group: groupDID, mode: .directServiceAuth)
            #expect(members.members.contains(where: { $0.actor.did.didString() == founderDID }))

            let groupAuth = try await groupClient.getGroupAuth(group: groupDID, space: spaceURI)
            #expect(groupAuth.did == groupDID)
            #expect(!groupAuth.accessJwt.isEmpty)

            try await client.switchToAccount(did: provisioned.did)
            try await client.logout(did: provisioned.did)
            #expect(await client.approvingMemberDID(for: provisioned.did) == nil)
        }
    }
#endif
