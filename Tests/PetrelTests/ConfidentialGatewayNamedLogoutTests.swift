#if DEBUG
#if canImport(Dispatch)
    import Dispatch
#endif
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
@testable import Petrel
import Testing

private final class NamedLogoutTestURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?
    private nonisolated(unsafe) static var requests: [URLRequest] = []

    static func reset() {
        lock.lock()
        handler = nil
        requests = []
        lock.unlock()
    }

    static func setHandler(_ newHandler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    static func recordedRequests() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        NamedLogoutTestURLProtocol.lock.lock()
        let currentHandler = NamedLogoutTestURLProtocol.handler
        NamedLogoutTestURLProtocol.requests.append(request)
        NamedLogoutTestURLProtocol.lock.unlock()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("Confidential Gateway Named Logout", .serialized)
struct ConfidentialGatewayNamedLogoutTests {
    private static let gatewayURL = URL(string: "https://gateway.catbird.test")!
    private static let aliceDID = "did:plc:alice123456789012345678"
    private static let bobDID = "did:plc:bob9876543210987654321"

    private func withHarness(
        _ body: (ATProtoClient, KeychainStorage, String, String) async throws -> Void
    ) async throws {
        try await withSerializedStorageOverrideTest {
            let backend = InMemorySecureStorage()
            KeychainManager._setStorageOverride(backend)
            NamedLogoutTestURLProtocol.reset()
            _ = URLProtocol.registerClass(NamedLogoutTestURLProtocol.self)
            NetworkService.setNetworkTestProtocolClasses([NamedLogoutTestURLProtocol.self])
            NetworkService.dnsResolverOverride = { _ in ["93.184.216.34"] }
            defer {
                NetworkService.dnsResolverOverride = nil
                URLProtocol.unregisterClass(NamedLogoutTestURLProtocol.self)
                NetworkService.setNetworkTestProtocolClasses(nil)
                NamedLogoutTestURLProtocol.reset()
                KeychainManager._setStorageOverride(nil)
            }

            NamedLogoutTestURLProtocol.setHandler { request in
                let response = HTTPURLResponse(
                    url: request.url ?? Self.gatewayURL,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(#"{"ok":true}"#.utf8))
            }

            let namespace = "test.gateway.namedlogout.\(UUID().uuidString)"
            let storage = KeychainStorage(namespace: namespace)
            let client = try await ATProtoClient(
                oauthConfig: OAuthConfig(
                    clientId: "https://catbird.blue/oauth/client-metadata.json",
                    redirectUri: "https://catbird.blue/oauth/callback",
                    scope: "atproto transition:generic"
                ),
                namespace: namespace,
                authMode: .gateway(.legacyEquivalent(gatewayURL: Self.gatewayURL))
            )

            let aliceSession = UUID().uuidString.lowercased()
            let bobSession = UUID().uuidString.lowercased()
            try await storage.saveAccount(
                Account(did: Self.aliceDID, handle: "alice.test", pdsURL: Self.gatewayURL),
                for: Self.aliceDID
            )
            try await storage.saveAccount(
                Account(did: Self.bobDID, handle: "bob.test", pdsURL: Self.gatewayURL),
                for: Self.bobDID
            )
            try await storage.saveGatewaySession(aliceSession, for: Self.aliceDID)
            try await storage.saveGatewaySession(bobSession, for: Self.bobDID)
            try await client.switchToAccount(did: Self.aliceDID)

            try await body(client, storage, aliceSession, bobSession)
        }
    }

    @Test func namedLogoutOfNonCurrentAccountLeavesCurrentAccountAlone() async throws {
        try await withHarness { client, storage, aliceSession, bobSession in
            try await client.logout(did: Self.bobDID)

            let logoutRequests = NamedLogoutTestURLProtocol.recordedRequests().filter {
                $0.url?.path.hasSuffix("/auth/logout") == true
            }
            #expect(logoutRequests.count == 1)
            #expect(logoutRequests.first?.httpMethod == "POST")
            #expect(logoutRequests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer \(bobSession)")

            #expect(try await storage.getGatewaySession(for: Self.bobDID) == nil)
            #expect(try await storage.getGatewaySession(for: Self.aliceDID) == aliceSession)
            #expect(await client.getCurrentAccount()?.did == Self.aliceDID)
        }
    }

    @Test func namedLogoutOfCurrentAccountBehavesLikeLogout() async throws {
        try await withHarness { client, storage, aliceSession, bobSession in
            try await client.logout(did: Self.aliceDID)

            let logoutRequests = NamedLogoutTestURLProtocol.recordedRequests().filter {
                $0.url?.path.hasSuffix("/auth/logout") == true
            }
            #expect(logoutRequests.count == 1)
            #expect(logoutRequests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer \(aliceSession)")

            #expect(try await storage.getGatewaySession(for: Self.aliceDID) == nil)
            #expect(try await storage.getGatewaySession(for: Self.bobDID) == bobSession)
            #expect(await client.getCurrentAccount() == nil)
        }
    }

    @Test func namedLogoutWithNoStoredSessionSendsNothing() async throws {
        try await withHarness { client, storage, aliceSession, _ in
            let ghostDID = "did:plc:ghost000000000000000000"
            try await client.logout(did: ghostDID)

            let logoutRequests = NamedLogoutTestURLProtocol.recordedRequests().filter {
                $0.url?.path.hasSuffix("/auth/logout") == true
            }
            #expect(logoutRequests.isEmpty)
            #expect(try await storage.getGatewaySession(for: Self.aliceDID) == aliceSession)
            #expect(await client.getCurrentAccount()?.did == Self.aliceDID)
        }
    }

    @Test func accountSwitchedJustBeforeNamedLogoutIsNotRevoked() async throws {
        try await withHarness { client, storage, aliceSession, bobSession in
            try await client.switchToAccount(did: Self.bobDID)
            try await client.logout(did: Self.aliceDID)

            let logoutRequests = NamedLogoutTestURLProtocol.recordedRequests().filter {
                $0.url?.path.hasSuffix("/auth/logout") == true
            }
            #expect(logoutRequests.count == 1)
            #expect(logoutRequests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer \(aliceSession)")

            #expect(try await storage.getGatewaySession(for: Self.aliceDID) == nil)
            #expect(try await storage.getGatewaySession(for: Self.bobDID) == bobSession)
            #expect(await client.getCurrentAccount()?.did == Self.bobDID)
        }
    }

    @Test func namedLogoutRetiresPendingUpgradeCandidateOfThatAccountOnly() async throws {
        try await withHarness { client, storage, aliceSession, bobSession in
            let aliceCandidate = UUID().uuidString.lowercased()
            let bobCandidate = UUID().uuidString.lowercased()
            let callbackURL = GatewayConfiguration.legacyPermissionCallbackURL

            let alicePendingJSON = """
            {
              "oldSession": "\(aliceSession)",
              "expectedDID": "\(Self.aliceDID)",
              "requestedScopes": ["atproto"],
              "priorScopes": ["atproto"],
              "browserNonce": "nonce-alice",
              "callbackURL": "\(callbackURL.absoluteString)",
              "candidateSession": "\(aliceCandidate)"
            }
            """
            let bobPendingJSON = """
            {
              "oldSession": "\(bobSession)",
              "expectedDID": "\(Self.bobDID)",
              "requestedScopes": ["atproto"],
              "priorScopes": ["atproto"],
              "browserNonce": "nonce-bob",
              "callbackURL": "\(callbackURL.absoluteString)",
              "candidateSession": "\(bobCandidate)"
            }
            """
            try await storage.savePendingGatewayUpgradeData(Data(alicePendingJSON.utf8), for: Self.aliceDID)
            try await storage.savePendingGatewayUpgradeData(Data(bobPendingJSON.utf8), for: Self.bobDID)

            try await client.logout(did: Self.bobDID)

            let authHeaders = NamedLogoutTestURLProtocol.recordedRequests()
                .filter { $0.url?.path.hasSuffix("/auth/logout") == true }
                .compactMap { $0.value(forHTTPHeaderField: "Authorization") }
            #expect(Set(authHeaders) == Set(["Bearer \(bobCandidate)", "Bearer \(bobSession)"]))
            #expect(try await storage.getPendingGatewayUpgradeData(for: Self.bobDID) == nil)
            #expect(try await storage.getPendingGatewayUpgradeData(for: Self.aliceDID) != nil)
            #expect(try await storage.getGatewaySession(for: Self.aliceDID) == aliceSession)
            #expect(await client.getCurrentAccount()?.did == Self.aliceDID)
        }
    }

    @Test func logoutWithoutArgumentIsUnchanged() async throws {
        try await withHarness { client, storage, aliceSession, bobSession in
            try await client.logout()

            let logoutRequests = NamedLogoutTestURLProtocol.recordedRequests().filter {
                $0.url?.path.hasSuffix("/auth/logout") == true
            }
            #expect(logoutRequests.count == 1)
            #expect(logoutRequests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer \(aliceSession)")
            #expect(try await storage.getGatewaySession(for: Self.aliceDID) == nil)
            #expect(try await storage.getGatewaySession(for: Self.bobDID) == bobSession)
            #expect(await client.getCurrentAccount() == nil)
        }
    }

    @Test func nonGatewayNamedLogoutRejectsNonCurrentAccount() async throws {
        try await withSerializedStorageOverrideTest {
            let backend = InMemorySecureStorage()
            KeychainManager._setStorageOverride(backend)
            defer { KeychainManager._setStorageOverride(nil) }

            let namespace = "test.legacy.namedlogout.\(UUID().uuidString)"
            let storage = KeychainStorage(namespace: namespace)
            let pdsURL = URL(string: "https://pds.example.test")!
            let client = try await ATProtoClient(
                oauthConfig: OAuthConfig(
                    clientId: "https://catbird.blue/oauth/client-metadata.json",
                    redirectUri: "https://catbird.blue/oauth/callback",
                    scope: "atproto transition:generic"
                ),
                namespace: namespace,
                authMode: .legacy
            )
            try await storage.saveAccount(
                Account(did: Self.aliceDID, handle: "alice.test", pdsURL: pdsURL),
                for: Self.aliceDID
            )
            try await client.switchToAccount(did: Self.aliceDID)

            do {
                try await client.logout(did: Self.bobDID)
                Issue.record("Expected OAuthConfigurationError.unsupportedByAuthMode")
            } catch OAuthConfigurationError.unsupportedByAuthMode {
                // Expected
            }
            #expect(await client.getCurrentAccount()?.did == Self.aliceDID)
        }
    }

    @Test func removingNonCurrentGatewayAccountRevokesItAtTheGateway() async throws {
        try await withHarness { client, _, _, bobSession in
            try await client.removeAccount(did: Self.bobDID)

            let logoutRequests = NamedLogoutTestURLProtocol.recordedRequests().filter {
                $0.url?.path.hasSuffix("/auth/logout") == true
            }
            #expect(logoutRequests.count == 1)
            #expect(logoutRequests.first?.httpMethod == "POST")
            #expect(logoutRequests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer \(bobSession)")
        }
    }

    @Test func removingGatewayAccountDeletesItsStoredSession() async throws {
        try await withHarness { client, storage, aliceSession, bobSession in
            let bobCandidate = UUID().uuidString.lowercased()
            let callbackURL = GatewayConfiguration.legacyPermissionCallbackURL
            let bobPendingJSON = """
            {
              "oldSession": "\(bobSession)",
              "expectedDID": "\(Self.bobDID)",
              "requestedScopes": ["atproto"],
              "priorScopes": ["atproto"],
              "browserNonce": "nonce-bob",
              "callbackURL": "\(callbackURL.absoluteString)",
              "candidateSession": "\(bobCandidate)"
            }
            """
            try await storage.savePendingGatewayUpgradeData(Data(bobPendingJSON.utf8), for: Self.bobDID)

            try await client.removeAccount(did: Self.bobDID)

            #expect(try await storage.getGatewaySession(for: Self.bobDID) == nil)
            #expect(try await storage.getPendingGatewayUpgradeData(for: Self.bobDID) == nil)
            #expect(try await storage.getGatewaySession(for: Self.aliceDID) == aliceSession)
            let authHeaders = NamedLogoutTestURLProtocol.recordedRequests()
                .filter { $0.url?.path.hasSuffix("/auth/logout") == true }
                .compactMap { $0.value(forHTTPHeaderField: "Authorization") }
            #expect(Set(authHeaders) == Set(["Bearer \(bobCandidate)", "Bearer \(bobSession)"]))
        }
    }

    @Test func removingGatewayAccountLeavesTheCurrentAccountSignedIn() async throws {
        try await withHarness { client, storage, aliceSession, _ in
            try await client.removeAccount(did: Self.bobDID)

            #expect(await client.getCurrentAccount()?.did == Self.aliceDID)
            #expect(try await storage.getAccount(for: Self.aliceDID)?.did == Self.aliceDID)
            #expect(try await storage.getAccount(for: Self.bobDID) == nil)
            #expect(try await storage.getGatewaySession(for: Self.aliceDID) == aliceSession)
        }
    }

    @Test func revokeSessionLeavesLocalStateUntouchedAndReportsHTTPStatus() async throws {
        try await withHarness { client, storage, _, bobSession in
            let manager = try #require(await client.networkService.authenticationProvider as? AuthManager)

            let confirmed = await manager.revokeSession(for: Self.bobDID)
            #expect(confirmed)
            #expect(try await storage.getGatewaySession(for: Self.bobDID) == bobSession)
            #expect(await client.getCurrentAccount()?.did == Self.aliceDID)

            NamedLogoutTestURLProtocol.setHandler { request in
                let response = HTTPURLResponse(
                    url: request.url ?? Self.gatewayURL,
                    statusCode: 500,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(#"{"error":"server_error"}"#.utf8))
            }
            let failed = await manager.revokeSession(for: Self.bobDID)
            #expect(!failed)
            #expect(try await storage.getGatewaySession(for: Self.bobDID) == bobSession)

            let missing = await manager.revokeSession(for: "did:plc:ghost000000000000000000")
            #expect(!missing)
        }
    }

    @Test func namedLogoutOverlappingAccountSwitchDoesNotClearNewlySelectedAccount() async throws {
        try await withHarness { client, storage, aliceSession, bobSession in
            let requestEntered = DispatchSemaphore(value: 0)
            let releaseRequest = DispatchSemaphore(value: 0)
            defer { releaseRequest.signal() }

            NamedLogoutTestURLProtocol.setHandler { request in
                if request.url?.path.hasSuffix("/auth/logout") == true {
                    requestEntered.signal()
                    _ = releaseRequest.wait(timeout: .now() + 5)
                }
                let response = HTTPURLResponse(
                    url: request.url ?? Self.gatewayURL,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(#"{"ok":true}"#.utf8))
            }

            let logoutTask = Task {
                try await client.logout(did: Self.aliceDID)
            }

            let entered = await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(returning: requestEntered.wait(timeout: .now() + 5) == .success)
                }
            }
            #expect(entered)

            try await client.switchToAccount(did: Self.bobDID)
            releaseRequest.signal()
            try await logoutTask.value

            let logoutRequests = NamedLogoutTestURLProtocol.recordedRequests().filter {
                $0.url?.path.hasSuffix("/auth/logout") == true
            }
            #expect(logoutRequests.count == 1)
            #expect(logoutRequests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer \(aliceSession)")
            #expect(try await storage.getGatewaySession(for: Self.aliceDID) == nil)
            #expect(try await storage.getGatewaySession(for: Self.bobDID) == bobSession)
            #expect(await client.getCurrentAccount()?.did == Self.bobDID)
            #expect(try await storage.getCurrentDID() == Self.bobDID)
        }
    }

    @Test func keychainStorageClearCurrentDIDIfMatchesIsAtomic() async throws {
        try await withSerializedStorageOverrideTest {
            let backend = InMemorySecureStorage()
            KeychainManager._setStorageOverride(backend)
            defer { KeychainManager._setStorageOverride(nil) }

            let storage = KeychainStorage(namespace: "test.clearcurrentdid.\(UUID().uuidString)")
            try await storage.saveCurrentDID(Self.aliceDID)

            let wrongCleared = try await storage.clearCurrentDID(ifMatches: Self.bobDID)
            #expect(!wrongCleared)
            #expect(try await storage.getCurrentDID() == Self.aliceDID)

            let rightCleared = try await storage.clearCurrentDID(ifMatches: Self.aliceDID)
            #expect(rightCleared)
            #expect(try await storage.getCurrentDID() == "")
        }
    }

    @Test func accountManagerKeepsSelectionWhenPersistedSelectorDoesNotMatch() async throws {
        try await withSerializedStorageOverrideTest {
            let backend = InMemorySecureStorage()
            KeychainManager._setStorageOverride(backend)
            defer { KeychainManager._setStorageOverride(nil) }

            let storage = KeychainStorage(namespace: "test.selector.mismatch.\(UUID().uuidString)")
            let accountManager = await AccountManager(storage: storage)
            let pdsURL = URL(string: "https://pds.example.test")!
            try await storage.saveAccount(
                Account(did: Self.aliceDID, handle: "alice.test", pdsURL: pdsURL),
                for: Self.aliceDID
            )
            try await accountManager.setCurrentAccount(did: Self.aliceDID)
            try await storage.saveCurrentDID(Self.bobDID)

            await accountManager.clearCurrentAccount(ifMatches: Self.aliceDID)

            #expect(await accountManager.getCurrentAccount()?.did == Self.aliceDID)
            #expect(try await storage.getCurrentDID() == Self.bobDID)
        }
    }

    @Test func legacyNamedLogoutPreservesTargetDIDAcrossConcurrentSwitch() async throws {
        try await withSerializedStorageOverrideTest {
            let backend = InMemorySecureStorage()
            KeychainManager._setStorageOverride(backend)
            NamedLogoutTestURLProtocol.reset()
            _ = URLProtocol.registerClass(NamedLogoutTestURLProtocol.self)
            NetworkService.setNetworkTestProtocolClasses([NamedLogoutTestURLProtocol.self])
            NetworkService.dnsResolverOverride = { _ in ["93.184.216.34"] }
            defer {
                NetworkService.dnsResolverOverride = nil
                URLProtocol.unregisterClass(NamedLogoutTestURLProtocol.self)
                NetworkService.setNetworkTestProtocolClasses(nil)
                NamedLogoutTestURLProtocol.reset()
                KeychainManager._setStorageOverride(nil)
            }

            let requestEntered = DispatchSemaphore(value: 0)
            let releaseRequest = DispatchSemaphore(value: 0)
            defer { releaseRequest.signal() }
            let pdsURL = URL(string: "https://pds.example.test")!

            NamedLogoutTestURLProtocol.setHandler { request in
                if request.url?.path.hasSuffix("/xrpc/com.atproto.server.deleteSession") == true {
                    requestEntered.signal()
                    _ = releaseRequest.wait(timeout: .now() + 5)
                }
                let response = HTTPURLResponse(
                    url: request.url ?? pdsURL,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(#"{}"#.utf8))
            }

            let namespace = "test.legacy.namedlogout.race.\(UUID().uuidString)"
            let storage = KeychainStorage(namespace: namespace)
            let client = try await ATProtoClient(
                oauthConfig: OAuthConfig(
                    clientId: "https://catbird.blue/oauth/client-metadata.json",
                    redirectUri: "https://catbird.blue/oauth/callback",
                    scope: "atproto transition:generic"
                ),
                namespace: namespace,
                authMode: .legacy
            )

            try await storage.saveAccount(
                Account(did: Self.aliceDID, handle: "alice.test", pdsURL: pdsURL),
                for: Self.aliceDID
            )
            try await storage.saveAccount(
                Account(did: Self.bobDID, handle: "bob.test", pdsURL: pdsURL),
                for: Self.bobDID
            )
            try await storage.saveSession(
                Session(
                    accessToken: "alice-access",
                    refreshToken: "alice-refresh",
                    createdAt: Date(),
                    expiresIn: 3600,
                    tokenType: .bearer,
                    did: Self.aliceDID
                ),
                for: Self.aliceDID
            )
            try await storage.saveSession(
                Session(
                    accessToken: "bob-access",
                    refreshToken: "bob-refresh",
                    createdAt: Date(),
                    expiresIn: 3600,
                    tokenType: .bearer,
                    did: Self.bobDID
                ),
                for: Self.bobDID
            )
            try await client.switchToAccount(did: Self.aliceDID)

            let logoutTask = Task {
                try await client.logout(did: Self.aliceDID)
            }

            let entered = await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(returning: requestEntered.wait(timeout: .now() + 5) == .success)
                }
            }
            #expect(entered)

            try await client.switchToAccount(did: Self.bobDID)
            releaseRequest.signal()
            try await logoutTask.value

            let deleteRequests = NamedLogoutTestURLProtocol.recordedRequests().filter {
                $0.url?.path.hasSuffix("/xrpc/com.atproto.server.deleteSession") == true
            }
            #expect(deleteRequests.count == 1)
            #expect(deleteRequests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer alice-refresh")
            #expect(try await storage.getSession(for: Self.aliceDID) == nil)
            #expect(try await storage.getSession(for: Self.bobDID)?.refreshToken == "bob-refresh")
            #expect(await client.getCurrentAccount()?.did == Self.bobDID)
            #expect(try await storage.getCurrentDID() == Self.bobDID)
        }
    }
}
#endif
