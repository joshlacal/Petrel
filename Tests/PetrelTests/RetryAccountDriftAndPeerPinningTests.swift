#if DEBUG
import Foundation
@testable import Petrel
import Testing
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite("Retry account drift and pinned peer verification", .serialized)
struct RetryAccountDriftAndPeerPinningTests {
    @Test("LegacyPasswordStrategy refuses to attach Bearer token when request origin differs from account PDS")
    func legacyPasswordStrategyRejectsCrossOriginRequest() async throws {
        let backend = InMemorySecureStorage()
        try await withSerializedStorageOverrideTest {
            KeychainManager._setStorageOverride(backend)
            defer { KeychainManager._setStorageOverride(nil) }

            let storage = KeychainStorage(namespace: "test.legacy.origin.guard")
            let accountManager = await AccountManager(storage: storage)
            let pdsURL = URL(string: "https://pds-alice.example")!
            let attackerURL = URL(string: "https://pds-bob.example/xrpc/com.atproto.repo.createRecord")!
            let did = "did:plc:aliceorigin"

            try await storage.saveAccountAndSession(
                Account(did: did, handle: "alice.test", pdsURL: pdsURL),
                session: Session(
                    accessToken: "alice-secret-bearer",
                    refreshToken: "alice-refresh",
                    createdAt: Date(),
                    expiresIn: 3600,
                    tokenType: .bearer,
                    did: did
                ),
                for: did
            )
            try await accountManager.setCurrentAccount(did: did)

            let networkService = NetworkService(baseURL: pdsURL)
            let resolver = OAuthTestDIDResolver()
            let strategy = LegacyPasswordStrategy(
                storage: storage,
                accountManager: accountManager,
                networkService: networkService,
                didResolver: resolver
            )

            // Matching PDS origin attaches token normally.
            let matchingReq = URLRequest(url: URL(string: "https://pds-alice.example/xrpc/com.atproto.server.getSession")!)
            let (prepared, ctx) = try await strategy.prepareAuthenticatedRequestWithContext(matchingReq)
            #expect(prepared.value(forHTTPHeaderField: "Authorization") == "Bearer alice-secret-bearer")
            #expect(ctx.did == did)

            // Cross-origin request is refused before credentials are attached.
            do {
                _ = try await strategy.prepareAuthenticatedRequestWithContext(URLRequest(url: attackerURL))
                Issue.record("Expected cross-origin request to fail with NetworkError.securityViolation")
            } catch NetworkError.securityViolation {
                // Expected
            }
        }
    }

    @Test("OAuthCore refuses to attach DPoP/access token when resource request origin differs from account PDS")
    func oauthCoreRejectsCrossOriginResourceRequest() async throws {
        let server = FakeOAuthServer()
        let foreignPDS = FakePasswordPDS(origin: "https://foreign-pds.example")
        try await withOAuthTestNetwork([server, foreignPDS]) {
            let resolver = OAuthTestDIDResolver()
            let aliceDID = "did:plc:oauthaliceorigin"
            resolver.register(did: aliceDID, handle: "alice.test", pds: server.pdsURL)
            let client = try await ATProtoClient(
                baseURL: server.pdsURL,
                oauthConfig: OAuthConfig(
                    clientId: OAuthTestClient.clientID,
                    redirectUri: OAuthTestClient.redirectURI,
                    scope: "atproto"
                ),
                namespace: "test.oauth.origin.guard",
                authMode: .publicOAuth,
                didResolver: resolver
            )
            let authURL = try await client.startOAuthFlow(identifier: "alice.test")
            let callback = try server.approve(authURL, as: aliceDID)
            try await client.handleOAuthCallback(url: callback)

            // Even if baseURL is repointed to a foreign host, OAuthCore refuses to attach Alice's PDS credentials.
            await client.networkService.setBaseURL(foreignPDS.url)
            let crossOriginRequest = URLRequest(url: URL(string: "https://foreign-pds.example/xrpc/com.atproto.server.getSession")!)
            do {
                _ = try await client.networkService.request(crossOriginRequest, skipTokenRefresh: false)
                Issue.record("Expected cross-origin resource request to fail with NetworkError.securityViolation")
            } catch NetworkError.securityViolation {
                // Expected
            }
            #expect(foreignPDS.requests.isEmpty)
        }
    }

    @Test("NetworkService aborts 401 retry when active account DID or baseURL drifts mid-flight")
    func networkServiceAbortsRetryOnAccountOrDestinationDrift() async throws {
        let host = "localhost"
        let baseURL = try #require(URL(string: "https://\(host):8443"))
        let provider = MutableDIDAuthProvider(did: "did:plc:alice", token: "token-alice")
        let transport = DriftRetryTransport { attempt in
            if attempt == 1 {
                await provider.switchAccount(did: "did:plc:bob", token: "token-bob")
                return (401, Data(#"{"error":"InvalidToken"}"#.utf8))
            }
            return (200, Data(#"{"ok":true}"#.utf8))
        }

        // The protocol hook is process-wide: hold the lock the other stubbed suites hold,
        // or clearing it below pulls the stub out from under a test running in parallel.
        try await withSerializedStorageOverrideTest {
            DriftRetryURLProtocol.install(transport, forHost: host)
            NetworkService.setNetworkTestProtocolClasses([DriftRetryURLProtocol.self])
            defer {
                NetworkService.setNetworkTestProtocolClasses(nil)
                DriftRetryURLProtocol.uninstall(forHost: host)
            }

            let service = NetworkService(baseURL: baseURL)
            await service.setAuthenticationProvider(provider)

            let req = try URLRequest(url: #require(URL(string: "https://\(host):8443/xrpc/app.bsky.actor.getPreferences")))
            do {
                _ = try await service.request(req, skipTokenRefresh: false)
                Issue.record("Expected 401 retry after account switch to fail with NetworkError.authenticationRequired")
            } catch NetworkError.authenticationRequired {
                // Expected
            }

            let recorded = await transport.requests
            #expect(recorded.count == 1)
            #expect(recorded[0].value(forHTTPHeaderField: "Authorization") == "Bearer token-alice")
            let unauthorizedCalls = await provider.unauthorizedCount
            #expect(unauthorizedCalls == 0)
        }
    }

    @Test("requirePinnedPeerVerification wires through HardenedURLSessionDelegate, NetworkService, and IdentityResolver.Options")
    func pinnedPeerVerificationFlagWiring() throws {
        let defaultDelegate = HardenedURLSessionDelegate()
        #expect(!defaultDelegate.requirePinnedPeerVerification)

        let strictDelegate = HardenedURLSessionDelegate(requirePinnedPeerVerification: true)
        #expect(strictDelegate.requirePinnedPeerVerification)

        let defaultOptions = IdentityResolver.Options()
        #expect(!defaultOptions.requirePinnedPeerVerification)

        let strictOptions = IdentityResolver.Options(requirePinnedPeerVerification: true)
        #expect(strictOptions.requirePinnedPeerVerification)

        let strictTransport = HardenedIdentityHTTPTransport(requirePinnedPeerVerification: true)
        _ = IdentityResolver(options: strictOptions, httpTransport: strictTransport)
        _ = try NetworkService(baseURL: #require(URL(string: "https://bsky.social")), requirePinnedPeerVerification: true)
    }
}

private actor MutableDIDAuthProvider: AuthenticationProvider {
    private var did: String?
    private var token: String
    private(set) var unauthorizedCount = 0

    init(did: String?, token: String) {
        self.did = did
        self.token = token
    }

    func switchAccount(did: String?, token: String) {
        self.did = did
        self.token = token
    }

    func currentAuthenticatedAccountDID() async -> String? {
        did
    }

    func prepareAuthenticatedRequest(_ request: URLRequest) async throws -> URLRequest {
        try await prepareAuthenticatedRequestWithContext(request).0
    }

    func prepareAuthenticatedRequestWithContext(_ request: URLRequest) async throws -> (URLRequest, AuthContext) {
        var copy = request
        copy.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return (copy, AuthContext(did: did, jkt: nil))
    }

    func refreshTokenIfNeeded() async throws -> TokenRefreshResult {
        .stillValid
    }

    func handleUnauthorizedResponse(
        _ response: HTTPURLResponse,
        data: Data,
        for request: URLRequest
    ) async throws -> (Data, HTTPURLResponse) {
        try await handleUnauthorizedResponse(response, data: data, for: request, context: nil)
    }

    func handleUnauthorizedResponse(
        _ response: HTTPURLResponse,
        data: Data,
        for _: URLRequest,
        context _: AuthContext?
    ) async throws -> (Data, HTTPURLResponse) {
        unauthorizedCount += 1
        return (data, response)
    }

    func updateDPoPNonce(for _: URL, from _: [String: String], did _: String?, jkt _: String?) async {}
}

private actor DriftRetryTransport {
    private let handler: @Sendable (Int) async -> (Int, Data)
    private(set) var requests: [URLRequest] = []

    init(handler: @escaping @Sendable (Int) async -> (Int, Data)) {
        self.handler = handler
    }

    func handle(_ request: URLRequest, protocolInstance: DriftRetryURLProtocol) async {
        requests.append(request)
        let attempt = requests.count
        let (status, body) = await handler(attempt)
        guard let url = request.url else { return }
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        protocolInstance.client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
        protocolInstance.client?.urlProtocol(protocolInstance, didLoad: body)
        protocolInstance.client?.urlProtocolDidFinishLoading(protocolInstance)
    }
}

private final class DriftRetryURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var transports: [String: DriftRetryTransport] = [:]
    private var loadingTask: Task<Void, Never>?

    static func install(_ transport: DriftRetryTransport, forHost host: String) {
        lock.withLock { transports[host] = transport }
    }

    static func uninstall(forHost host: String) {
        _ = lock.withLock { transports.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        lock.withLock { transports[request.url?.host ?? ""] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host,
              let transport = Self.lock.withLock({ Self.transports[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let box = DriftRetryProtocolBox(protocolInstance: self, request: request)
        loadingTask = Task {
            await transport.handle(box.request, protocolInstance: box.protocolInstance)
        }
    }

    override func stopLoading() {
        loadingTask?.cancel()
        loadingTask = nil
    }
}

private final class DriftRetryProtocolBox: @unchecked Sendable {
    let protocolInstance: DriftRetryURLProtocol
    let request: URLRequest

    init(protocolInstance: DriftRetryURLProtocol, request: URLRequest) {
        self.protocolInstance = protocolInstance
        self.request = request
    }
}
#endif
