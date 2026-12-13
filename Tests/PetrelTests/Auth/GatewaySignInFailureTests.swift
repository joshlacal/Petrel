#if DEBUG
    import Foundation
    @testable import Petrel
    import Testing
    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif

    private enum StubbedGatewayAnswer: Sendable {
        case http(status: Int, body: String)
        case failure(URLError.Code)
    }

    private final class SignInFailureURLProtocol: URLProtocol {
        private static let lock = NSLock()
        private nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> StubbedGatewayAnswer)?
        private nonisolated(unsafe) static var requests: [URLRequest] = []

        static func install(_ newHandler: (@Sendable (URLRequest) -> StubbedGatewayAnswer)?) {
            lock.lock()
            defer { lock.unlock() }
            handler = newHandler
            requests.removeAll()
        }

        static func recordedPaths() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return requests.compactMap { $0.url?.path }
        }

        override class func canInit(with _: URLRequest) -> Bool {
            true
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            Self.lock.lock()
            Self.requests.append(request)
            let currentHandler = Self.handler
            Self.lock.unlock()

            switch currentHandler?(request) {
            case let .http(status, body):
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(body.utf8))
                client?.urlProtocolDidFinishLoading(self)
            case let .failure(code):
                client?.urlProtocol(self, didFailWithError: URLError(code))
            case nil:
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            }
        }

        override func stopLoading() {}
    }

    /// Every failure a person can hit between the browser handing back the gateway callback and a
    /// session being stored must come out of `handleOAuthCallback` with a name.
    @Suite("Gateway sign-in failure reasons", .serialized)
    struct GatewaySignInFailureTests {
        private typealias GatewayError = ConfidentialGatewayStrategy.GatewayError

        private static let gatewayURL = URL(string: "https://gateway.catbird.test")!
        private static let gatewayStateKey = "https://gateway.catbird.test"
        private static let privateAddressGatewayURL = URL(string: "https://10.0.0.1")!
        private static let callbackBase = "https://catbird.blue/oauth/callback"
        private static let validCode = "code_1234567890123456789012345678901234567"
        private static let sessionID = "123e4567-e89b-12d3-a456-426614174000"
        private static let publicAddress = "93.184.216.34"

        // MARK: - Mapping

        @Test("A refused callback names what was wrong with it", arguments: [
            (GatewayError.CallbackRefusal.malformed, GatewaySignInFailure.callbackMalformed),
            (.rejected, .callbackRejected),
            (.pendingStateMissing, .pendingStateMissing),
            (.pendingStateExpired, .pendingStateExpired),
            (.pendingStateUnreadable, .pendingStateUnreadable),
        ])
        func refusedCallback(refusal: ConfidentialGatewayStrategy.GatewayError.CallbackRefusal, expected: GatewaySignInFailure) {
            #expect(GatewaySignInFailure(GatewayError.invalidCallbackURL(refusal)) == expected)
        }

        @Test("A wrapped transport error keeps its URLError code")
        func transportErrorKeepsCode() {
            let wrapped = GatewayError.networkError(URLError(.cannotFindHost))
            #expect(GatewaySignInFailure(wrapped) == .transport(urlErrorCode: URLError.Code.cannotFindHost.rawValue))

            let bridged = GatewayError.networkError(NSError(domain: NSURLErrorDomain, code: NSURLErrorSecureConnectionFailed))
            #expect(GatewaySignInFailure(bridged) == .transport(urlErrorCode: NSURLErrorSecureConnectionFailed))

            // The session lookup wraps the error its request already wrapped.
            let nested = GatewayError.networkError(GatewayError.networkError(URLError(.timedOut)))
            #expect(GatewaySignInFailure(nested) == .transport(urlErrorCode: URLError.Code.timedOut.rawValue))

            struct Opaque: Error {}
            #expect(GatewaySignInFailure(GatewayError.networkError(Opaque())) == .transport(urlErrorCode: nil))
            #expect(GatewaySignInFailure(GatewayError.networkError(NetworkError.noData)) == .transport(urlErrorCode: nil))
        }

        @Test("The address safety check is told apart from a transport failure, before and after the first request")
        func addressCheckRefusals() {
            #expect(GatewaySignInFailure(NetworkError.securityViolation) == .preflightAddressRefused)
            #expect(GatewaySignInFailure(GatewayError.networkError(NetworkError.securityViolation)) == .connectionAddressRefused)
            #expect(GatewaySignInFailure(NetworkError.requestFailed) == .hostLookupFailed)
            #expect(GatewaySignInFailure(GatewayError.networkError(NetworkError.requestFailed)) == .hostLookupFailed)
        }

        @Test("A gateway error status keeps its number")
        func statusCodes() {
            #expect(GatewaySignInFailure(GatewayError.sessionExpired) == .httpStatus(401))
            #expect(GatewaySignInFailure(GatewayError.exchangeRejected(statusCode: 403)) == .httpStatus(403))
            #expect(GatewaySignInFailure(GatewayError.temporarilyUnavailable(statusCode: 503)) == .httpStatus(503))
            #expect(GatewaySignInFailure(GatewayError.invalidSession) == .sessionUnusable)
        }

        @Test("A gateway request cancelled in flight is a cancellation, not a transport failure")
        func wrappedCancellationIsNotClassified() {
            #expect(GatewaySignInFailure(GatewayError.networkError(URLError(.cancelled))) == nil)
            // The session lookup wraps the error its request already wrapped.
            #expect(GatewaySignInFailure(GatewayError.networkError(GatewayError.networkError(URLError(.cancelled)))) == nil)
            let bridged = NSError(domain: NSURLErrorDomain, code: URLError.Code.cancelled.rawValue)
            #expect(GatewaySignInFailure(GatewayError.networkError(bridged)) == nil)
            #expect(GatewaySignInFailure(GatewayError.networkError(CancellationError())) == nil)
            // Any other code from the same domain is still a transport failure.
            let timedOut = NSError(domain: NSURLErrorDomain, code: URLError.Code.timedOut.rawValue)
            #expect(GatewaySignInFailure(GatewayError.networkError(timedOut)) == .transport(urlErrorCode: URLError.Code.timedOut.rawValue))
        }

        @Test("Errors with no sign-in reading are not given one")
        func unrelatedErrorsAreNotClassified() {
            #expect(GatewaySignInFailure(CancellationError()) == nil)
            #expect(GatewaySignInFailure(AuthError.cancelled) == nil)
            #expect(GatewaySignInFailure(URLError(.timedOut)) == nil)
            #expect(GatewaySignInFailure(NetworkError.unauthorized) == nil)
            #expect(GatewaySignInFailure(GatewayError.missingSession) == nil)
            #expect(GatewaySignInFailure(GatewayError.upgradeFailed("denied")) == nil)
        }

        // MARK: - The real callback path

        @Test("A callback with no saved sign-in is named, and nothing is sent")
        func missingPendingState() async throws {
            try await withGateway { strategy, _ in
                let failure = await signInFailure(strategy, callback: "\(Self.callbackBase)?code=\(Self.validCode)&state=never_started")
                #expect(failure == .pendingStateMissing)
                #expect(SignInFailureURLProtocol.recordedPaths().isEmpty)
            }
        }

        @Test("A callback that arrives after the saved sign-in expired is named, and nothing is sent")
        func expiredPendingState() async throws {
            try await withGateway { strategy, storage in
                let stale = PendingGatewayLoginState(
                    browserNonce: "nonce",
                    stateToken: "stale_state",
                    redirectURI: Self.callbackBase,
                    createdAt: Date().addingTimeInterval(-601)
                )
                try await storage.savePendingGatewayLogin(stale, for: Self.gatewayStateKey)

                let failure = await signInFailure(strategy, callback: "\(Self.callbackBase)?code=\(Self.validCode)")
                #expect(failure == .pendingStateExpired)
                #expect(SignInFailureURLProtocol.recordedPaths().isEmpty)
            }
        }

        @Test("A URL that is not a usable sign-in callback is named")
        func malformedCallback() async throws {
            try await withGateway { strategy, _ in
                _ = try await strategy.startOAuthFlow(identifier: "alice.test")
                #expect(await signInFailure(strategy, callback: "\(Self.callbackBase)#session_id=\(Self.sessionID)") == .callbackMalformed)
                #expect(await signInFailure(strategy, callback: "\(Self.callbackBase)?code=") == .callbackMalformed)
            }
        }

        @Test("A gateway at a private address is refused before the exchange is sent")
        func preflightAddressRefused() async throws {
            // The gateway is given as an address, not a name, so the refusal does not depend on
            // how the DNS answer for a named gateway is treated.
            try await withGateway(gatewayURL: Self.privateAddressGatewayURL) { strategy, _ in
                _ = try await strategy.startOAuthFlow(identifier: "alice.test")
                let failure = await signInFailure(strategy, callback: "\(Self.callbackBase)?code=\(Self.validCode)")
                #expect(failure == .preflightAddressRefused)
                #expect(SignInFailureURLProtocol.recordedPaths().isEmpty)
            }
        }

        @Test("A non-exempt gateway host that resolves to nothing is named, and nothing is sent")
        func hostLookupFailed() async throws {
            let nonExemptGatewayURL = try #require(URL(string: "http://localhost:8080"))
            try await withGateway(gatewayURL: nonExemptGatewayURL, dns: []) { strategy, _ in
                _ = try await strategy.startOAuthFlow(identifier: "alice.test")
                let failure = await signInFailure(strategy, callback: "\(Self.callbackBase)?code=\(Self.validCode)")
                #expect(failure == .hostLookupFailed)
                #expect(SignInFailureURLProtocol.recordedPaths().isEmpty)
            }
        }

        @Test("A transport failure on the exchange keeps its URLError code", arguments: [
            URLError.Code.notConnectedToInternet, .cannotFindHost, .secureConnectionFailed, .timedOut,
        ])
        func exchangeTransportFailure(code: URLError.Code) async throws {
            try await withGateway(answer: { _ in .failure(code) }) { strategy, _ in
                _ = try await strategy.startOAuthFlow(identifier: "alice.test")
                let failure = await signInFailure(strategy, callback: "\(Self.callbackBase)?code=\(Self.validCode)")
                #expect(failure == .transport(urlErrorCode: code.rawValue))
                #expect(SignInFailureURLProtocol.recordedPaths() == ["/auth/exchange"])
            }
        }

        @Test("An error status from the exchange keeps its number", arguments: [401, 403, 429, 503])
        func exchangeStatus(status: Int) async throws {
            try await withGateway(answer: { _ in .http(status: status, body: "{}") }) { strategy, _ in
                _ = try await strategy.startOAuthFlow(identifier: "alice.test")
                let failure = await signInFailure(strategy, callback: "\(Self.callbackBase)?code=\(Self.validCode)")
                #expect(failure == .httpStatus(status))
            }
        }

        @Test("An error status from the session lookup after a good exchange keeps its number", arguments: [401, 503])
        func sessionLookupStatus(status: Int) async throws {
            let answer: @Sendable (URLRequest) -> StubbedGatewayAnswer = { request in
                request.url?.path.hasSuffix("/auth/exchange") == true
                    ? .http(status: 200, body: "{\"session_id\":\"\(Self.sessionID)\"}")
                    : .http(status: status, body: "{}")
            }
            try await withGateway(answer: answer) { strategy, _ in
                _ = try await strategy.startOAuthFlow(identifier: "alice.test")
                let failure = await signInFailure(strategy, callback: "\(Self.callbackBase)?code=\(Self.validCode)")
                #expect(failure == .httpStatus(status))
                #expect(SignInFailureURLProtocol.recordedPaths() == ["/auth/exchange", "/auth/session"])
            }
        }

        @Test("An exchange answer that cannot be read is named")
        func unusableExchangeAnswer() async throws {
            try await withGateway(answer: { _ in .http(status: 200, body: "not json") }) { strategy, _ in
                _ = try await strategy.startOAuthFlow(identifier: "alice.test")
                let failure = await signInFailure(strategy, callback: "\(Self.callbackBase)?code=\(Self.validCode)")
                #expect(failure == .sessionUnusable)
            }
        }

        // MARK: - Harness

        /// Runs the callback and returns the reason it failed, or `nil` if it did not fail with one.
        private func signInFailure(_ strategy: ConfidentialGatewayStrategy, callback: String) async -> GatewaySignInFailure? {
            do {
                _ = try await strategy.handleOAuthCallback(url: URL(string: callback)!)
                Issue.record("The callback was expected to fail")
                return nil
            } catch {
                return GatewaySignInFailure(error)
            }
        }

        private func withGateway(
            gatewayURL: URL = GatewaySignInFailureTests.gatewayURL,
            dns: [String] = [GatewaySignInFailureTests.publicAddress],
            answer: @escaping @Sendable (URLRequest) -> StubbedGatewayAnswer = { _ in .http(status: 500, body: "{}") },
            _ body: @escaping (ConfidentialGatewayStrategy, KeychainStorage) async throws -> Void
        ) async throws {
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(InMemorySecureStorage())
                SignInFailureURLProtocol.install(answer)
                NetworkService.setNetworkTestProtocolClasses([SignInFailureURLProtocol.self])
                NetworkService.dnsResolverOverride = { _ in dns }
                defer {
                    NetworkService.dnsResolverOverride = nil
                    NetworkService.setNetworkTestProtocolClasses(nil)
                    SignInFailureURLProtocol.install(nil)
                    KeychainManager._setStorageOverride(nil)
                }

                let storage = KeychainStorage(namespace: "test.gateway.sign_in_failure.\(UUID().uuidString)")
                let accountManager = await AccountManager(storage: storage)
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [SignInFailureURLProtocol.self]
                let strategy = ConfidentialGatewayStrategy(
                    configuration: .legacyEquivalent(gatewayURL: gatewayURL),
                    storage: storage,
                    accountManager: accountManager,
                    urlSession: URLSession(configuration: config)
                )
                try await body(strategy, storage)
            }
        }
    }
#endif
