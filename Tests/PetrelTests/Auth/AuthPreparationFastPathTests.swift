#if DEBUG
    import Foundation
    @testable import Petrel
    import Testing
    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif

    @Suite("Auth Preparation Fast Path Tests", .serialized)
    struct AuthPreparationFastPathTests {
        @Test("NetworkService uses single-pass auth preparation without redundant DID lookups")
        func singlePassAuthPreparationAvoidsDuplicateCalls() async throws {
            let host = "localhost"
            let baseURL = try #require(URL(string: "https://\(host):8444"))
            let provider = SinglePassCountingAuthProvider(did: "did:plc:singlepass", token: "tok-single")
            let transport = FastPathStubTransport { _ in
                (200, Data(#"{"ok":true}"#.utf8))
            }

            try await withSerializedStorageOverrideTest {
                FastPathStubURLProtocol.install(transport, forHost: host)
                NetworkService.setNetworkTestProtocolClasses([FastPathStubURLProtocol.self])
                defer {
                    NetworkService.setNetworkTestProtocolClasses(nil)
                    FastPathStubURLProtocol.uninstall(forHost: host)
                }

                let service = NetworkService(baseURL: baseURL)
                await service.setAuthenticationProvider(provider)

                let requestURL = try #require(
                    URL(string: "https://\(host):8444/xrpc/app.bsky.actor.getProfile")
                )
                let (_, response) = try await service.request(
                    URLRequest(url: requestURL),
                    skipTokenRefresh: false
                )
                let httpResponse = try #require(response as? HTTPURLResponse)
                #expect(httpResponse.statusCode == 200)

                let singlePassCalls = await provider.singlePassCalls
                let legacyPrepareCalls = await provider.legacyPrepareCalls
                let refreshCalls = await provider.refreshCalls
                let currentDIDCalls = await provider.currentDIDCalls
                #expect(singlePassCalls == 1)
                #expect(legacyPrepareCalls == 0)
                #expect(refreshCalls == 0)
                #expect(currentDIDCalls == 0)
            }
        }

        @Test("AuthenticationProvider default extension falls back to refresh then prepare")
        func defaultProtocolExtensionFallbackCallsRefreshThenPrepare() async throws {
            let provider = LegacyConformingAuthProvider()
            let requestURL = try #require(URL(string: "https://pds.example/xrpc/app.bsky.actor.getProfile"))
            let request = URLRequest(url: requestURL)

            let (authed1, ctx1) = try await provider.prepareAuthenticatedRequestWithContext(
                request,
                skipTokenRefresh: false
            )
            #expect(authed1.value(forHTTPHeaderField: "Authorization") == "Bearer legacy-token")
            #expect(ctx1.did == "did:plc:legacy")
            #expect(await provider.refreshCalls == 1)
            #expect(await provider.prepareCalls == 1)

            let (_, ctx2) = try await provider.prepareAuthenticatedRequestWithContext(
                request,
                skipTokenRefresh: true
            )
            #expect(ctx2.did == "did:plc:legacy")
            #expect(await provider.refreshCalls == 1)
            #expect(await provider.prepareCalls == 2)
        }

        @Test("NetworkService aborts 401 retry when account switches mid-flight without attempt-0 DID lookups")
        func networkServiceAborts401RetryOnAccountDrift() async throws {
            let host = "localhost"
            let baseURL = try #require(URL(string: "https://\(host):8445"))
            let provider = SinglePassCountingAuthProvider(did: "did:plc:alice", token: "token-alice")
            let transport = FastPathStubTransport { attempt in
                if attempt == 1 {
                    await provider.switchAccount(did: "did:plc:bob", token: "token-bob")
                    return (401, Data(#"{"error":"InvalidToken"}"#.utf8))
                }
                return (200, Data(#"{"ok":true}"#.utf8))
            }

            try await withSerializedStorageOverrideTest {
                FastPathStubURLProtocol.install(transport, forHost: host)
                NetworkService.setNetworkTestProtocolClasses([FastPathStubURLProtocol.self])
                defer {
                    NetworkService.setNetworkTestProtocolClasses(nil)
                    FastPathStubURLProtocol.uninstall(forHost: host)
                }

                let service = NetworkService(baseURL: baseURL)
                await service.setAuthenticationProvider(provider)

                let requestURL = try #require(
                    URL(string: "https://\(host):8445/xrpc/app.bsky.actor.getPreferences")
                )
                do {
                    _ = try await service.request(URLRequest(url: requestURL), skipTokenRefresh: false)
                    Issue.record("Expected 401 after account drift to throw NetworkError.authenticationRequired")
                } catch NetworkError.authenticationRequired {
                    // Expected
                }

                #expect(await provider.singlePassCalls == 1)
                #expect(await provider.unauthorizedCalls == 0)
                #expect(await provider.currentDIDCalls == 1)
            }
        }

        @Test("KeychainStorage caches decoded Session and invalidates on writes, deletes, and bypassCache")
        func keychainStorageSessionCacheHitsInvalidatesAndBypasses() async throws {
            let backend = InMemorySecureStorage()
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(backend)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.session.cache.\(UUID().uuidString)"
                let did = "did:plc:sessioncache"
                let storage = KeychainStorage(namespace: namespace)
                let sessionKey = "session.\(did)"
                let now = Date()

                let session1 = Session(
                    accessToken: "access-1",
                    refreshToken: "refresh-1",
                    createdAt: now,
                    expiresIn: 3600,
                    tokenType: .bearer,
                    did: did
                )
                try await storage.saveSession(session1, for: did)
                let retrievalsAfterSave = backend.retrievals(key: sessionKey, namespace: namespace)

                let read1 = try await storage.getSession(for: did)
                let read2 = try await storage.getSession(for: did)
                #expect(read1?.accessToken == "access-1")
                #expect(read2?.accessToken == "access-1")
                #expect(backend.retrievals(key: sessionKey, namespace: namespace) == retrievalsAfterSave)

                // Simulate external cross-process write directly to backend
                let session2 = Session(
                    accessToken: "access-2-external",
                    refreshToken: "refresh-2-external",
                    createdAt: now.addingTimeInterval(10),
                    expiresIn: 3600,
                    tokenType: .bearer,
                    did: did
                )
                let encodedSession2 = try JSONEncoder().encode(session2)
                backend.plant(key: sessionKey, namespace: namespace, data: encodedSession2)

                // Warm cache returns cached session until bypassed or invalidated
                let cachedRead = try await storage.getSession(for: did)
                #expect(cachedRead?.accessToken == "access-1")
                #expect(backend.retrievals(key: sessionKey, namespace: namespace) == retrievalsAfterSave)

                // Authoritative bypassCache read observes external rotation and refreshes cache
                let bypassedRead = try await storage.getSession(for: did, bypassCache: true)
                #expect(bypassedRead?.accessToken == "access-2-external")
                #expect(backend.retrievals(key: sessionKey, namespace: namespace) == retrievalsAfterSave + 1)

                let postBypassCachedRead = try await storage.getSession(for: did)
                #expect(postBypassCachedRead?.accessToken == "access-2-external")
                #expect(backend.retrievals(key: sessionKey, namespace: namespace) == retrievalsAfterSave + 1)

                // Subsequent saveSession updates cache immediately
                let session3 = Session(
                    accessToken: "access-3",
                    refreshToken: "refresh-3",
                    createdAt: now.addingTimeInterval(20),
                    expiresIn: 3600,
                    tokenType: .bearer,
                    did: did
                )
                try await storage.saveSession(session3, for: did)
                let readAfterSave3 = try await storage.getSession(for: did)
                #expect(readAfterSave3?.accessToken == "access-3")

                // deleteSession invalidates cache
                try await storage.deleteSession(for: did)
                let readAfterDelete = try await storage.getSession(for: did)
                #expect(readAfterDelete == nil)
            }
        }

        @Test("KeychainManager.retrieveAsync hits positive and negative caches synchronously without backend calls")
        func keychainManagerRetrieveAsyncCacheFastPath() async throws {
            let backend = InMemorySecureStorage()
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(backend)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.keychain.async.fastpath.\(UUID().uuidString)"
                let positiveKey = "session.did:plc:fastpath"
                let payload = Data("cached-payload".utf8)

                try KeychainManager.store(key: positiveKey, value: payload, namespace: namespace)
                #expect(backend.retrievals(key: positiveKey, namespace: namespace) == 0)

                // Warm positive hit returns without touching backend
                let hit = try await KeychainManager.retrieveAsync(key: positiveKey, namespace: namespace)
                #expect(hit == payload)
                #expect(backend.retrievals(key: positiveKey, namespace: namespace) == 0)

                // bypassCache forces a backend read
                let bypassed = try await KeychainManager.retrieveAsync(
                    key: positiveKey,
                    namespace: namespace,
                    bypassCache: true
                )
                #expect(bypassed == payload)
                #expect(backend.retrievals(key: positiveKey, namespace: namespace) == 1)

                // Negative-cacheable key caches absence after first miss
                let negativeKey = "pendingGatewayUpgrade.did:plc:fastpath"
                await #expect(throws: KeychainError.self) {
                    _ = try await KeychainManager.retrieveAsync(key: negativeKey, namespace: namespace)
                }
                #expect(backend.retrievals(key: negativeKey, namespace: namespace) == 1)

                // Second read hits negative cache synchronously without touching backend
                await #expect(throws: KeychainError.self) {
                    _ = try await KeychainManager.retrieveAsync(key: negativeKey, namespace: namespace)
                }
                #expect(backend.retrievals(key: negativeKey, namespace: namespace) == 1)
            }
        }

        @Test("AccountManager.getAccount reads cache using nonisolated accountScopeDID")
        func accountManagerGetAccountUsesNonisolatedScopeDID() async throws {
            let backend = InMemorySecureStorage()
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(backend)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.account.nonisolated.\(UUID().uuidString)"
                let did = "did:plc:nonisolatedscope"
                let storage = KeychainStorage(namespace: namespace)
                let pdsURL = try #require(URL(string: "https://pds.example"))
                let account = Account(did: did, handle: "alice.test", pdsURL: pdsURL)

                // accountScopeDID is callable synchronously without await
                let scopeDID = storage.accountScopeDID(for: did)
                #expect(scopeDID.did == did)

                try await storage.saveAccount(account, for: did)
                let accountManager = await AccountManager(storage: storage)

                let first = await accountManager.getAccount(did: did)
                let retrievalsAfterFirst = backend.retrievals(key: "account.\(did)", namespace: namespace)
                let second = await accountManager.getAccount(did: did)

                #expect(first?.did == did)
                #expect(second?.did == did)
                #expect(backend.retrievals(key: "account.\(did)", namespace: namespace) == retrievalsAfterFirst)
            }
        }
    }

    private actor SinglePassCountingAuthProvider: AuthenticationProvider {
        private var did: String?
        private var token: String
        private(set) var singlePassCalls = 0
        private(set) var legacyPrepareCalls = 0
        private(set) var refreshCalls = 0
        private(set) var currentDIDCalls = 0
        private(set) var unauthorizedCalls = 0

        init(did: String?, token: String) {
            self.did = did
            self.token = token
        }

        func switchAccount(did: String?, token: String) {
            self.did = did
            self.token = token
        }

        func currentAuthenticatedAccountDID() async -> String? {
            currentDIDCalls += 1
            return did
        }

        func prepareAuthenticatedRequest(_ request: URLRequest) async throws -> URLRequest {
            try await prepareAuthenticatedRequestWithContext(request).0
        }

        func prepareAuthenticatedRequestWithContext(_ request: URLRequest) async throws -> (URLRequest, AuthContext) {
            legacyPrepareCalls += 1
            var copy = request
            copy.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return (copy, AuthContext(did: did, jkt: nil))
        }

        func prepareAuthenticatedRequestWithContext(
            _ request: URLRequest,
            skipTokenRefresh _: Bool
        ) async throws -> (URLRequest, AuthContext) {
            singlePassCalls += 1
            var copy = request
            copy.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return (copy, AuthContext(did: did, jkt: nil))
        }

        func refreshTokenIfNeeded() async throws -> TokenRefreshResult {
            refreshCalls += 1
            return .stillValid
        }

        func handleUnauthorizedResponse(
            _ response: HTTPURLResponse,
            data: Data,
            for _: URLRequest
        ) async throws -> (Data, HTTPURLResponse) {
            unauthorizedCalls += 1
            return (data, response)
        }

        func updateDPoPNonce(for _: URL, from _: [String: String], did _: String?, jkt _: String?) async {}
    }

    private actor LegacyConformingAuthProvider: AuthenticationProvider {
        private(set) var prepareCalls = 0
        private(set) var refreshCalls = 0

        func prepareAuthenticatedRequest(_ request: URLRequest) async throws -> URLRequest {
            try await prepareAuthenticatedRequestWithContext(request).0
        }

        func prepareAuthenticatedRequestWithContext(_ request: URLRequest) async throws -> (URLRequest, AuthContext) {
            prepareCalls += 1
            var copy = request
            copy.setValue("Bearer legacy-token", forHTTPHeaderField: "Authorization")
            return (copy, AuthContext(did: "did:plc:legacy", jkt: nil))
        }

        func refreshTokenIfNeeded() async throws -> TokenRefreshResult {
            refreshCalls += 1
            return .stillValid
        }

        func handleUnauthorizedResponse(
            _ response: HTTPURLResponse,
            data: Data,
            for _: URLRequest
        ) async throws -> (Data, HTTPURLResponse) {
            (data, response)
        }

        func updateDPoPNonce(for _: URL, from _: [String: String], did _: String?, jkt _: String?) async {}
    }

    private actor FastPathStubTransport {
        private let handler: @Sendable (Int) async -> (Int, Data)
        private var attemptCount = 0

        init(handler: @escaping @Sendable (Int) async -> (Int, Data)) {
            self.handler = handler
        }

        func handle(_ request: URLRequest, protocolInstance: FastPathStubURLProtocol) async {
            attemptCount += 1
            let (status, body) = await handler(attemptCount)
            guard let url = request.url,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: status,
                      httpVersion: "HTTP/1.1",
                      headerFields: ["Content-Type": "application/json"]
                  )
            else {
                return
            }
            protocolInstance.client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
            protocolInstance.client?.urlProtocol(protocolInstance, didLoad: body)
            protocolInstance.client?.urlProtocolDidFinishLoading(protocolInstance)
        }
    }

    private final class FastPathStubURLProtocol: URLProtocol {
        private static let lock = NSLock()
        private nonisolated(unsafe) static var transports: [String: FastPathStubTransport] = [:]
        private var loadingTask: Task<Void, Never>?

        static func install(_ transport: FastPathStubTransport, forHost host: String) {
            lock.withLock { transports[host] = transport }
        }

        static func uninstall(forHost host: String) {
            _ = lock.withLock { transports.removeValue(forKey: host) }
        }

        override class func canInit(with request: URLRequest) -> Bool {
            guard let host = request.url?.host else { return false }
            return lock.withLock { transports[host] != nil }
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let host = request.url?.host,
                  let transport = Self.lock.withLock({ Self.transports[host] })
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            let currentRequest = request
            loadingTask = Task {
                await transport.handle(currentRequest, protocolInstance: self)
            }
        }

        override func stopLoading() {
            loadingTask?.cancel()
            loadingTask = nil
        }
    }
#endif
