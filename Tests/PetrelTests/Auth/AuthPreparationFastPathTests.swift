#if DEBUG
    import Foundation
    @testable import Petrel
    import Testing
    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif

    @Suite("Auth Preparation Fast Path Tests", .serialized)
    struct AuthPreparationFastPathTests {
        @Test("NetworkService uses single-pass auth preparation while keeping post-attach account drift checks")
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

                #expect(await provider.singlePassCalls == 1)
                #expect(await provider.legacyPrepareCalls == 0)
                #expect(await provider.refreshCalls == 0)
                #expect(await provider.currentDIDCalls == 2)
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

        @Test(
            "NetworkService aborts when the active account changes before or after signing",
            arguments: [true, false], [true, false]
        )
        func networkServiceAbortsWhenAccountSwitchesDuringPreparation(
            initiallySignedIn: Bool,
            switchAfterSigning: Bool
        ) async throws {
            let host = "localhost"
            let baseURL = try #require(URL(string: "https://\(host):8446"))
            let provider = SinglePassCountingAuthProvider(
                did: initiallySignedIn ? "did:plc:alice" : nil,
                token: "token-alice",
                switchDuringPreparationTo: ("did:plc:bob", "token-bob"),
                switchAfterSigning: switchAfterSigning
            )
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
                    URL(string: "https://\(host):8446/xrpc/app.bsky.actor.getPreferences")
                )
                do {
                    _ = try await service.request(URLRequest(url: requestURL), skipTokenRefresh: false)
                    Issue.record("Expected account switch during preparation to throw NetworkError.authenticationRequired")
                } catch NetworkError.authenticationRequired {
                    // Expected
                }

                #expect(await provider.singlePassCalls == 1)
                #expect(await transport.attemptCount == 0)
            }
        }

        @Test("NetworkService aborts 401 retry when account switches mid-flight")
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
                #expect(await provider.currentDIDCalls == 3)
            }
        }

        @Test("NetworkService retries unauthenticated requests on 5xx while signed in")
        func networkServiceRetriesUnauthenticatedRequestWhileSignedIn() async throws {
            let baseHost = "pds.example"
            let thirdPartyHost = "localhost"
            let baseURL = try #require(URL(string: "https://\(baseHost)"))
            let provider = SinglePassCountingAuthProvider(did: "did:plc:alice", token: "token-alice")
            let transport = FastPathStubTransport { attempt in
                if attempt == 1 {
                    return (500, Data(#"{"error":"InternalServerError"}"#.utf8))
                }
                return (200, Data(#"{"ok":true}"#.utf8))
            }

            try await withSerializedStorageOverrideTest {
                FastPathStubURLProtocol.install(transport, forHost: thirdPartyHost)
                NetworkService.setNetworkTestProtocolClasses([FastPathStubURLProtocol.self])
                defer {
                    NetworkService.setNetworkTestProtocolClasses(nil)
                    FastPathStubURLProtocol.uninstall(forHost: thirdPartyHost)
                }

                let service = NetworkService(baseURL: baseURL)
                await service.setAuthenticationProvider(provider)

                let requestURL = try #require(
                    URL(string: "https://\(thirdPartyHost):8447/xrpc/com.atproto.identity.resolveHandle")
                )
                let (_, response) = try await service.request(
                    URLRequest(url: requestURL),
                    skipTokenRefresh: false
                )
                let httpResponse = try #require(response as? HTTPURLResponse)
                #expect(httpResponse.statusCode == 200)
                #expect(await transport.attemptCount == 2)
                #expect(await provider.singlePassCalls == 0)
            }
        }
    }

    private actor SinglePassCountingAuthProvider: AuthenticationProvider {
        private var did: String?
        private var token: String
        private var switchDuringPreparationTo: (did: String?, token: String)?
        private let switchAfterSigning: Bool
        private(set) var singlePassCalls = 0
        private(set) var legacyPrepareCalls = 0
        private(set) var refreshCalls = 0
        private(set) var currentDIDCalls = 0
        private(set) var unauthorizedCalls = 0

        init(
            did: String?,
            token: String,
            switchDuringPreparationTo: (did: String?, token: String)? = nil,
            switchAfterSigning: Bool = false
        ) {
            self.switchAfterSigning = switchAfterSigning
            self.did = did
            self.token = token
            self.switchDuringPreparationTo = switchDuringPreparationTo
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
            let initialDID = did
            let initialToken = token
            if let nextAccount = switchDuringPreparationTo {
                did = nextAccount.did
                token = nextAccount.token
                switchDuringPreparationTo = nil
            }
            var copy = request
            let signingToken = switchAfterSigning ? initialToken : token
            copy.setValue("Bearer \(signingToken)", forHTTPHeaderField: "Authorization")
            return (copy, AuthContext(did: switchAfterSigning ? initialDID : did, jkt: nil))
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
        private(set) var attemptCount = 0

        init(handler: @escaping @Sendable (Int) async -> (Int, Data)) {
            self.handler = handler
        }

        func handle(_ box: FastPathStubProtocolBox) async {
            attemptCount += 1
            let (status, body) = await handler(attemptCount)
            guard let url = box.request.url,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: status,
                      httpVersion: "HTTP/1.1",
                      headerFields: ["Content-Type": "application/json"]
                  )
            else {
                return
            }
            box.protocolInstance.client?.urlProtocol(
                box.protocolInstance,
                didReceive: response,
                cacheStoragePolicy: .notAllowed
            )
            box.protocolInstance.client?.urlProtocol(box.protocolInstance, didLoad: body)
            box.protocolInstance.client?.urlProtocolDidFinishLoading(box.protocolInstance)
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

        override static func canInit(with request: URLRequest) -> Bool {
            guard let host = request.url?.host else { return false }
            return lock.withLock { transports[host] != nil }
        }

        override static func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let host = request.url?.host,
                  let transport = Self.lock.withLock({ Self.transports[host] })
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            let box = FastPathStubProtocolBox(protocolInstance: self, request: request)
            loadingTask = Task {
                await transport.handle(box)
            }
        }

        override func stopLoading() {
            loadingTask?.cancel()
            loadingTask = nil
        }
    }

    private final class FastPathStubProtocolBox: @unchecked Sendable {
        let protocolInstance: FastPathStubURLProtocol
        let request: URLRequest

        init(protocolInstance: FastPathStubURLProtocol, request: URLRequest) {
            self.protocolInstance = protocolInstance
            self.request = request
        }
    }
#endif
