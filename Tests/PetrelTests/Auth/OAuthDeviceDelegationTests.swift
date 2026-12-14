#if DEBUG
#if canImport(CryptoKit)
    import CryptoKit
#else
    @preconcurrency import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
@testable import Petrel
import Testing

@Suite("OAuth device delegation client support", .serialized)
struct OAuthDeviceDelegationTests {
    private static let aliceDID = "did:plc:delegationalice"

    // MARK: - Metadata discovery & validation

    @Test("Metadata parses optional device-delegation fields and stays graceful when absent")
    func metadataOptionalParsingAndValidation() async throws {
        // 1. Standard non-delegating AS: validates cleanly with supportsDeviceDelegation == false.
        let standardServer = FakeOAuthServer()
        try await withOAuthTestNetwork([standardServer]) {
            let client = await OAuthTestClient.make(namespace: "deleg.meta.standard", server: standardServer)
            let metadata = try await client.core.fetchAuthorizationServerMetadata(issuer: standardServer.issuer)
            #expect(metadata.atprotoDeviceDelegationEndpoint == nil)
            #expect(!metadata.supportsDeviceDelegation)
            #expect(metadata.validatedDeviceDelegationEndpoint == nil)
        }

        // 2. Delegating AS: advertises endpoint + grant -> supportsDeviceDelegation == true.
        let delegatingServer = FakeOAuthServer()
        delegatingServer.supportsDeviceDelegation = true
        try await withOAuthTestNetwork([delegatingServer]) {
            let client = await OAuthTestClient.make(namespace: "deleg.meta.enabled", server: delegatingServer)
            let metadata = try await client.core.fetchAuthorizationServerMetadata(issuer: delegatingServer.issuer)
            #expect(metadata.atprotoDeviceDelegationEndpoint == delegatingServer.deviceDelegationEndpoint)
            #expect(metadata.grantTypesSupported?.contains(OAuthDeviceDelegation.grantType) == true)
            #expect(metadata.supportsDeviceDelegation)
            #expect(metadata.validatedDeviceDelegationEndpoint == delegatingServer.deviceDelegationEndpoint)
        }

        // 3. Endpoint advertised WITHOUT grant_type in grant_types_supported -> treated as unsupported.
        let halfServer = FakeOAuthServer()
        halfServer.authorizationServerMetadataOverrides[OAuthDeviceDelegation.metadataEndpointField] = halfServer.deviceDelegationEndpoint
        try await withOAuthTestNetwork([halfServer]) {
            let client = await OAuthTestClient.make(namespace: "deleg.meta.nogrant", server: halfServer)
            let metadata = try await client.core.fetchAuthorizationServerMetadata(issuer: halfServer.issuer)
            #expect(metadata.atprotoDeviceDelegationEndpoint == halfServer.deviceDelegationEndpoint)
            #expect(!metadata.supportsDeviceDelegation)
        }

        // 4. Malformed endpoint (query string or cleartext http) rejected by metadata validation.
        let badServer = FakeOAuthServer()
        badServer.authorizationServerMetadataOverrides[OAuthDeviceDelegation.metadataEndpointField] = "\(badServer.issuer)/as/device-delegation?foo=bar"
        try await withOAuthTestNetwork([badServer]) {
            let client = await OAuthTestClient.make(namespace: "deleg.meta.badurl", server: badServer)
            await #expect(throws: OAuthMetadataError.invalidEndpoint(
                field: OAuthDeviceDelegation.metadataEndpointField,
                value: "\(badServer.issuer)/as/device-delegation?foo=bar"
            )) {
                _ = try await client.core.fetchAuthorizationServerMetadata(issuer: badServer.issuer)
            }
        }
    }

    // MARK: - Ephemeral DPoP key helper

    @Test("Pre-login ephemeral DPoP key generates valid 43-char RFC 7638 jkt and roundtrips")
    func preLoginDPoPKeyGeneration() throws {
        let key = try DeviceDelegationDPoPKey.generate()
        #expect(key.rawRepresentation.count == 32)
        #expect(key.jkt.count == 43)
        #expect(OAuthDeviceDelegation.isValidJKT(key.jkt))

        let restored = try DeviceDelegationDPoPKey(rawRepresentation: key.rawRepresentation)
        #expect(restored == key)
        #expect(!OAuthDeviceDelegation.isValidJKT("not-a-valid-jkt"))
        #expect(!OAuthDeviceDelegation.isValidJKT(key.jkt + "="))
    }

    // MARK: - End-to-end roundtrip & session isolation

    @Test("End-to-end device delegation issues independent session surviving delegator logout")
    func endToEndDeviceDelegationRoundtrip() async throws {
        let server = FakeOAuthServer()
        server.supportsDeviceDelegation = true
        try await withOAuthTestNetwork([server], storage: GroupAwareInMemorySecureStorage()) {
            // Device A signs in via normal OAuth.
            let deviceA = await OAuthTestClient.make(
                namespace: "deleg.e2e.deviceA",
                accessGroup: "deleg.e2e.deviceA",
                server: server
            )
            try await deviceA.signIn(handle: "alice.test", did: Self.aliceDID, server: server)
            #expect(await deviceA.strategy.supportsDeviceDelegation())

            // Device B generates a fresh pre-login DPoP keypair + jkt.
            let keyB = try DeviceDelegationDPoPKey.generate()

            // Device A rotates nonce first so we also exercise the 401 use_dpop_nonce retry path.
            server.rotateAuthorizationServerNonce()
            let delegation = try await deviceA.strategy.requestDeviceDelegation(
                jkt: keyB.jkt,
                scope: "atproto",
                clientId: OAuthTestClient.clientID,
                deviceLabel: "MacBook Pro"
            )
            #expect(!delegation.code.isEmpty)
            #expect(delegation.expiresIn == 60)
            #expect(delegation.scope == "atproto")
            #expect(delegation.jkt == keyB.jkt)
            #expect(delegation.issuer == server.issuer)
            #expect(delegation.tokenEndpoint == server.tokenEndpoint)

            // Confirm the nonce challenge retry occurred (401 -> 201) with ath bound to Device A's token.
            let delegRequests = server.requests(to: .deviceDelegation)
            #expect(delegRequests.count == 2)
            #expect(delegRequests[0].status == 401)
            #expect(delegRequests[1].status == 201)
            #expect(delegRequests[1].proof?.ath != nil)

            // Device B redeems the single-use code directly at /as/token with keyB.
            let deviceB = await OAuthTestClient.make(
                namespace: "deleg.e2e.deviceB",
                accessGroup: "deleg.e2e.deviceB",
                server: server
            )
            deviceB.resolver.register(did: Self.aliceDID, handle: "alice.test", pds: server.pdsURL)
            let result = try await deviceB.strategy.redeemDeviceDelegation(
                code: delegation.code,
                issuer: delegation.issuer,
                tokenEndpoint: delegation.tokenEndpoint,
                dpopKey: keyB,
                clientId: OAuthTestClient.clientID
            )
            #expect(result.did == Self.aliceDID)
            #expect(result.handle == "alice.test")
            #expect(result.pdsURL == server.pdsURL)

            // Device B's session is persisted with the narrowed scope and works against the PDS.
            let sessionB = try #require(try await deviceB.storage.getSession(for: Self.aliceDID))
            #expect(sessionB.grantedScopes == ["atproto"])
            let (_, pdsRespBefore) = try await deviceB.getSession()
            #expect(pdsRespBefore.statusCode == 200)

            // Revoking Device A MUST NOT revoke Device B's independent session.
            try await deviceA.strategy.logout()
            #expect(server.activeGrantCount == 1)
            let (_, pdsRespAfter) = try await deviceB.getSession()
            #expect(pdsRespAfter.statusCode == 200)
        }
    }

    // MARK: - Error & fallback paths

    @Test("Unsupported authorization server fails gracefully with zero delegation POSTs")
    func unsupportedASFallback() async throws {
        let server = FakeOAuthServer()
        server.supportsDeviceDelegation = false
        try await withOAuthTestNetwork([server]) {
            let deviceA = await OAuthTestClient.make(namespace: "deleg.unsup.a", server: server)
            try await deviceA.signIn(handle: "alice.test", did: Self.aliceDID, server: server)
            #expect(!(await deviceA.strategy.supportsDeviceDelegation()))

            let keyB = try DeviceDelegationDPoPKey.generate()
            await #expect(throws: DeviceDelegationError.unsupportedByAuthorizationServer(issuer: server.issuer)) {
                _ = try await deviceA.strategy.requestDeviceDelegation(jkt: keyB.jkt, scope: "atproto")
            }
            #expect(server.requests(to: .deviceDelegation).isEmpty)

            let deviceB = await OAuthTestClient.make(namespace: "deleg.unsup.b", server: server)
            let tokenCountBefore = server.requests(to: .token).count
            await #expect(throws: DeviceDelegationError.unsupportedByAuthorizationServer(issuer: server.issuer)) {
                _ = try await deviceB.strategy.redeemDeviceDelegation(
                    code: "unused-code",
                    issuer: server.issuer,
                    dpopKey: keyB
                )
            }
            #expect(server.requests(to: .token).count == tokenCountBefore)
        }
    }

    @Test("Wrong DPoP key at redemption is rejected as invalidGrant and burns the code")
    func wrongJKTBurnsCode() async throws {
        let server = FakeOAuthServer()
        server.supportsDeviceDelegation = true
        try await withOAuthTestNetwork([server]) {
            let deviceA = await OAuthTestClient.make(namespace: "deleg.wrongjkt.a", server: server)
            try await deviceA.signIn(handle: "alice.test", did: Self.aliceDID, server: server)

            let keyB = try DeviceDelegationDPoPKey.generate()
            let attackerKey = try DeviceDelegationDPoPKey.generate()

            let delegation = try await deviceA.strategy.requestDeviceDelegation(jkt: keyB.jkt, scope: "atproto")

            // Attacker tries to redeem code with wrong DPoP key -> rejected as invalidGrant.
            let attacker = await OAuthTestClient.make(namespace: "deleg.wrongjkt.attacker", server: server)
            attacker.resolver.register(did: Self.aliceDID, handle: "alice.test", pds: server.pdsURL)
            do {
                _ = try await attacker.strategy.redeemDeviceDelegation(
                    code: delegation.code,
                    issuer: delegation.issuer,
                    tokenEndpoint: delegation.tokenEndpoint,
                    dpopKey: attackerKey
                )
                Issue.record("expected invalidGrant when presenting wrong DPoP key")
            } catch let error as DeviceDelegationError {
                guard case .invalidGrant = error else {
                    Issue.record("expected .invalidGrant, got \(error)")
                    return
                }
            }
            #expect(try await attacker.storage.getSession(for: Self.aliceDID) == nil)

            // Code is now permanently burned, so even Device B cannot redeem it anymore.
            let deviceB = await OAuthTestClient.make(namespace: "deleg.wrongjkt.b", server: server)
            deviceB.resolver.register(did: Self.aliceDID, handle: "alice.test", pds: server.pdsURL)
            do {
                _ = try await deviceB.strategy.redeemDeviceDelegation(
                    code: delegation.code,
                    issuer: delegation.issuer,
                    tokenEndpoint: delegation.tokenEndpoint,
                    dpopKey: keyB
                )
                Issue.record("expected burned code to fail redemption")
            } catch let error as DeviceDelegationError {
                guard case .invalidGrant = error else {
                    Issue.record("expected .invalidGrant, got \(error)")
                    return
                }
            }
        }
    }

    @Test("Expired delegator access token refreshes once and completes delegation")
    func delegatorExpiredTokenRefreshesAndRetries() async throws {
        let server = FakeOAuthServer()
        server.supportsDeviceDelegation = true
        try await withOAuthTestNetwork([server]) {
            let deviceA = await OAuthTestClient.make(namespace: "deleg.refresh.a", server: server)
            try await deviceA.signIn(handle: "alice.test", did: Self.aliceDID, server: server)

            // Expire Device A's access token while keeping its refresh token valid.
            server.expireAccessTokens()
            let keyB = try DeviceDelegationDPoPKey.generate()
            let delegation = try await deviceA.strategy.requestDeviceDelegation(jkt: keyB.jkt, scope: "atproto")
            #expect(delegation.jkt == keyB.jkt)
            #expect(server.requests(to: .token).count >= 2)
        }
    }

    @Test("Client validates jkt, scope, device_label, client_id, token_endpoint, and maps slow_down")
    func clientValidationAndErrorMapping() async throws {
        let server = FakeOAuthServer()
        server.supportsDeviceDelegation = true
        try await withOAuthTestNetwork([server]) {
            let deviceA = await OAuthTestClient.make(namespace: "deleg.val.a", server: server)
            try await deviceA.signIn(handle: "alice.test", did: Self.aliceDID, server: server)

            let keyB = try DeviceDelegationDPoPKey.generate()

            // Invalid jkt rejected before network I/O.
            await #expect(throws: DeviceDelegationError.invalidJKT) {
                _ = try await deviceA.strategy.requestDeviceDelegation(jkt: "short", scope: "atproto")
            }
            // Missing atproto scope rejected before network I/O.
            do {
                _ = try await deviceA.strategy.requestDeviceDelegation(jkt: keyB.jkt, scope: "transition:generic")
                Issue.record("expected invalidScope when atproto is missing")
            } catch let error as DeviceDelegationError {
                guard case .invalidScope = error else {
                    Issue.record("expected .invalidScope, got \(error)")
                    return
                }
            }
            // Control characters in device_label rejected before network I/O.
            await #expect(throws: DeviceDelegationError.invalidDeviceLabel) {
                _ = try await deviceA.strategy.requestDeviceDelegation(jkt: keyB.jkt, scope: "atproto", deviceLabel: "bad\nlabel")
            }
            // Mismatched tokenEndpoint rejected before sending code to token endpoint.
            await #expect(throws: DeviceDelegationError.tokenEndpointMismatch(
                expected: server.tokenEndpoint,
                actual: "https://evil.example/oauth/token"
            )) {
                _ = try await deviceA.strategy.redeemDeviceDelegation(
                    code: "code-1",
                    issuer: server.issuer,
                    tokenEndpoint: "https://evil.example/oauth/token",
                    dpopKey: keyB
                )
            }
            // Mismatched clientId rejected locally.
            await #expect(throws: DeviceDelegationError.invalidClientID) {
                _ = try await deviceA.strategy.redeemDeviceDelegation(
                    code: "code-1",
                    issuer: server.issuer,
                    dpopKey: keyB,
                    clientId: "https://other.example/client.json"
                )
            }
            // Server 429 slow_down maps Retry-After cleanly.
            server.forcedErrors[.deviceDelegation] = (429, "slow_down")
            await #expect(throws: DeviceDelegationError.slowDown(retryAfter: 42)) {
                _ = try await deviceA.strategy.requestDeviceDelegation(jkt: keyB.jkt, scope: "atproto")
            }
        }
    }
}
#endif
