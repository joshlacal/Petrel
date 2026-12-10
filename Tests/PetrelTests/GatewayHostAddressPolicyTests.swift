import Foundation
@testable import Petrel
import Testing
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The app's own gateway host is exempt from the private/reserved address policy.
///
/// Proxy and VPN apps that answer DNS with placeholder addresses (198.18.0.0/15) made every
/// gateway request fail before it was sent. The gateway host is fixed by the app and is
/// authenticated by TLS, so its DNS answer is not attacker-chosen input.
@Suite("Gateway host address-policy exemption", .serialized)
struct GatewayHostAddressPolicyTests {
    /// What a "fake IP" proxy app answers for every hostname.
    private let placeholderAddress = "198.18.0.7"
    private let gatewayURL = URL(string: "https://gateway.example.test")!

    // MARK: - Which hosts are exempt

    @Test("An https hostname is exempt, lowercased")
    func httpsHostnameIsExempt() throws {
        let url = try #require(URL(string: "https://Gateway.Example.Test:8443/base"))
        #expect(AddressPolicyExemption.hosts(forFirstPartyOrigin: url) == ["gateway.example.test"])
    }

    @Test(
        "Cleartext, loopback and IP-literal gateways are never exempt",
        arguments: [
            "http://gateway.example.test",
            "https://localhost",
            "http://localhost:3000",
            "http://127.0.0.1:3000",
            "https://127.0.0.1",
            "https://10.0.0.1",
            "https://198.18.0.7",
            "https://[::1]",
            "https://[fd00::1]",
            "https://2130706433",
            "https://0x7f.1",
            "https://gateway.example.test.",
        ]
    )
    func nonHostnameOriginsAreNotExempt(_ origin: String) throws {
        let url = try #require(URL(string: origin))
        #expect(AddressPolicyExemption.hosts(forFirstPartyOrigin: url).isEmpty)
    }

    @Test("A gateway configuration exempts exactly its gateway host")
    func configurationExemptsItsGatewayHost() {
        let configuration = GatewayConfiguration.legacyEquivalent(gatewayURL: gatewayURL)
        #expect(configuration.addressPolicyExemptHosts == ["gateway.example.test"])
    }

    @Test("An exemption covers only https and wss URLs on an exempt host")
    func exemptionCoversSecureSchemesOnly() {
        let hosts: Set = ["gateway.example.test"]
        #expect(AddressPolicyExemption.covers(URL(string: "https://GATEWAY.example.test/xrpc/a"), hosts: hosts))
        #expect(AddressPolicyExemption.covers(URL(string: "wss://gateway.example.test/xrpc/a"), hosts: hosts))
        #expect(!AddressPolicyExemption.covers(URL(string: "http://gateway.example.test/xrpc/a"), hosts: hosts))
        #expect(!AddressPolicyExemption.covers(URL(string: "https://other.example.test/xrpc/a"), hosts: hosts))
        #expect(!AddressPolicyExemption.covers(nil, hosts: hosts))
    }

    // MARK: - Checkpoint 1: before the request is sent

    private enum Outcome: Equatable { case returned, securityViolation, requestFailed, otherError }

    private func outcome(of body: () async throws -> Void) async -> Outcome {
        do {
            try await body()
            return .returned
        } catch NetworkError.securityViolation {
            return .securityViolation
        } catch NetworkError.requestFailed {
            return .requestFailed
        } catch {
            return .otherError
        }
    }

    @Test("Pre-flight accepts a reserved DNS answer for an exempt host and refuses it for any other")
    func preflightHonoursTheExemption() async throws {
        let placeholder = placeholderAddress
        try await withSerializedStorageOverrideTest {
            NetworkService.dnsResolverOverride = { _ in [placeholder] }
            defer { NetworkService.dnsResolverOverride = nil }

            let exempt: Set<String> = ["gateway.example.test"]
            let approved = try await NetworkService.resolveApprovedAddresses(
                host: "gateway.example.test", isLocal: false, exemptHosts: exempt
            )
            #expect(approved == [placeholder])
            let gateway = try #require(URL(string: "https://gateway.example.test/auth/exchange"))
            #expect(try await NetworkService.validateURL(gateway, addressPolicyExemptHosts: exempt))

            #expect(await outcome {
                _ = try await NetworkService.resolveApprovedAddresses(
                    host: "pds.example.test", isLocal: false, exemptHosts: exempt
                )
            } == .securityViolation)
            #expect(await outcome {
                _ = try await NetworkService.resolveApprovedAddresses(host: "gateway.example.test", isLocal: false)
            } == .securityViolation)
            #expect(await outcome { _ = try await NetworkService.validateURL(gateway) } == .securityViolation)
        }
    }

    @Test("Pre-flight still refuses cleartext to an exempt host and a private IP literal named as exempt")
    func preflightExemptionStaysNarrow() async throws {
        try await withSerializedStorageOverrideTest {
            NetworkService.dnsResolverOverride = { _ in ["198.18.0.7"] }
            defer { NetworkService.dnsResolverOverride = nil }

            let cleartext = try #require(URL(string: "http://gateway.example.test/auth/exchange"))
            #expect(try await !NetworkService.validateURL(cleartext, addressPolicyExemptHosts: ["gateway.example.test"]))
            #expect(await outcome {
                _ = try await NetworkService.resolveApprovedAddresses(
                    host: "10.0.0.1", isLocal: false, exemptHosts: ["10.0.0.1"]
                )
            } == .securityViolation)
            let literal = try #require(URL(string: "https://10.0.0.1/auth/exchange"))
            #expect(await outcome {
                _ = try await NetworkService.validateURL(literal, addressPolicyExemptHosts: ["10.0.0.1"])
            } == .securityViolation)
        }
    }

    @Test("Pre-flight still fails an exempt host that does not resolve")
    func preflightStillNeedsAnAnswer() async {
        await withSerializedStorageOverrideTest {
            NetworkService.dnsResolverOverride = { _ in [] }
            defer { NetworkService.dnsResolverOverride = nil }
            #expect(await outcome {
                _ = try await NetworkService.resolveApprovedAddresses(
                    host: "gateway.example.test", isLocal: false, exemptHosts: ["gateway.example.test"]
                )
            } == .requestFailed)
        }
    }

    // MARK: - Checkpoint 2: during the TLS handshake

    @Test("Handshake re-check passes an exempt host whatever DNS now says, and still fails other hosts")
    func handshakeRecheckHonoursTheExemption() async throws {
        let resolvers: [@Sendable (String) async throws -> [String]] = [
            { _ in ["198.18.0.7"] },
            { _ in ["10.0.0.1"] },
            { _ in throw URLError(.cannotFindHost) },
        ]
        for resolver in resolvers {
            let delegate = HardenedURLSessionDelegate(
                addressPolicyExemptHosts: ["gateway.example.test"], resolver: resolver
            )
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            let gatewayTask = try session.dataTask(with: #require(URL(string: "https://gateway.example.test/auth/exchange")))
            delegate.contextManager.register(gatewayTask) { _ in }
            delegate.contextManager.setApprovedAddresses(["198.18.0.7"], for: gatewayTask)
            #expect(await delegate.serverTrustIsApproved(for: gatewayTask, host: "gateway.example.test"))

            let otherTask = try session.dataTask(with: #require(URL(string: "https://pds.example.test/xrpc/test")))
            delegate.contextManager.register(otherTask) { _ in }
            delegate.contextManager.setApprovedAddresses(["93.184.216.34"], for: otherTask)
            #expect(await !delegate.serverTrustIsApproved(for: otherTask, host: "pds.example.test"))
        }
    }

    @Test("Exempt hosts can be set after the delegate is created")
    func exemptHostsCanBeSetLater() async throws {
        let delegate = HardenedURLSessionDelegate(resolver: { _ in ["198.18.0.7"] })
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = try session.dataTask(with: #require(URL(string: "https://gateway.example.test/auth/exchange")))
        delegate.contextManager.register(task) { _ in }
        delegate.contextManager.setApprovedAddresses(["198.18.0.7"], for: task)

        #expect(await !delegate.serverTrustIsApproved(for: task, host: "gateway.example.test"))
        delegate.setAddressPolicyExemptHosts(["gateway.example.test"])
        #expect(await delegate.serverTrustIsApproved(for: task, host: "gateway.example.test"))
        delegate.setAddressPolicyExemptHosts([])
        #expect(await !delegate.serverTrustIsApproved(for: task, host: "gateway.example.test"))
    }

    // MARK: - Checkpoint 3: after the connection, from the transport's own record

    private typealias Peer = (url: URL?, remoteAddress: String?)

    private func evaluate(
        _ peers: [Peer],
        isLocalTarget: Bool = false,
        approved: Set<String> = [],
        exempt: Set<String> = [],
        pinned: Bool = false
    ) -> HardenedURLSessionDelegate.PeerAddressEvaluation {
        HardenedURLSessionDelegate.evaluatePeerAddresses(
            peers,
            isLocalTarget: isLocalTarget,
            approvedAddresses: approved,
            exemptHosts: exempt,
            requirePinnedPeerVerification: pinned
        )
    }

    @Test(
        "A connection to an exempt host through a proxy or placeholder address is verified",
        arguments: ["198.18.0.7:443", "127.0.0.1:7890", "10.8.0.1:443", "[fd00::1]:443"], [false, true]
    )
    func exemptPeerIsVerified(remoteAddress: String, pinned: Bool) {
        let gateway = URL(string: "https://gateway.example.test/auth/exchange")
        let result = evaluate(
            [(gateway, remoteAddress)],
            approved: ["198.18.0.7"],
            exempt: ["gateway.example.test"],
            pinned: pinned
        )
        #expect(result == .verified)
    }

    @Test("Without an exemption the same connections are violations, as before")
    func unexemptPrivatePeerIsAViolation() {
        let gateway = URL(string: "https://gateway.example.test/auth/exchange")
        #expect(evaluate([(gateway, "198.18.0.7:443")]) == .privateOrReservedPeer("198.18.0.7:443"))
        #expect(evaluate([(gateway, "127.0.0.1:7890")]) == .privateOrReservedPeer("127.0.0.1:7890"))
    }

    @Test("A redirect hop to a host that is not exempt is still checked")
    func redirectHopOutsideTheExemptionIsStillChecked() {
        let gateway = URL(string: "https://gateway.example.test/auth/exchange")
        let elsewhere = URL(string: "https://internal.example.test/steal")
        let result = evaluate(
            [(gateway, "198.18.0.7:443"), (elsewhere, "10.0.0.1:443")],
            exempt: ["gateway.example.test"]
        )
        #expect(result == .privateOrReservedPeer("10.0.0.1:443"))
    }

    @Test("Peer evaluation for hosts that are not exempt is unchanged")
    func unexemptPeerEvaluationIsUnchanged() {
        let pds = URL(string: "https://pds.example.test/xrpc/test")
        let approved: Set = ["93.184.216.34"]
        // Approved public peer.
        #expect(evaluate([(pds, "93.184.216.34:443")], approved: approved) == .verified)
        // No approved set recorded: any public peer counts.
        #expect(evaluate([(pds, "93.184.216.35:443")]) == .verified)
        // A different public peer: unverified unless pinning is required, then a violation.
        #expect(evaluate([(pds, "93.184.216.35:443")], approved: approved) == .unverified)
        #expect(evaluate([(pds, "93.184.216.35:443")], approved: approved, pinned: true) == .unapprovedPeer("93.184.216.35:443"))
        // No transport record at all.
        #expect(evaluate([(pds, nil)], approved: approved) == .unverified)
        #expect(evaluate([], approved: approved) == .unverified)
        // Loopback targets are verified and may connect to loopback.
        let local = URL(string: "http://localhost:3000/xrpc/test")
        #expect(evaluate([(local, "127.0.0.1:3000")], isLocalTarget: true) == .verified)
        #expect(evaluate([], isLocalTarget: true) == .verified)
    }

    // MARK: - Network service and auth manager

    @Test("A service reaches an exempt host behind a placeholder address, and nothing else")
    func serviceReachesOnlyItsExemptHost() async throws {
        let placeholder = placeholderAddress
        let gatewayURL = self.gatewayURL
        try await withSerializedStorageOverrideTest {
            GatewayHostStubURLProtocol.reset()
            NetworkService.setNetworkTestProtocolClasses([GatewayHostStubURLProtocol.self])
            NetworkService.dnsResolverOverride = { _ in [placeholder] }
            defer {
                NetworkService.dnsResolverOverride = nil
                NetworkService.setNetworkTestProtocolClasses(nil)
                GatewayHostStubURLProtocol.reset()
            }

            let service = NetworkService(baseURL: gatewayURL)
            let gatewayRequest = URLRequest(url: gatewayURL.appendingPathComponent("xrpc/com.example.ping"))
            let otherRequest = try URLRequest(url: #require(URL(string: "https://pds.example.test/xrpc/com.example.ping")))

            // Being the base URL earns no exemption: only the configuration the app supplies does.
            #expect(await outcome { _ = try await service.request(gatewayRequest) } == .securityViolation)
            await service.setGatewayMode(true)
            #expect(await outcome { _ = try await service.request(gatewayRequest) } == .securityViolation)

            service.setAddressPolicyExemptHosts(["gateway.example.test"])
            let (data, response) = try await service.request(gatewayRequest)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: data, as: UTF8.self) == "{\"ok\":true}")
            #expect(await outcome { _ = try await service.request(otherRequest) } == .securityViolation)

            // Moving the base URL does not move the exemption to the new host.
            try await service.setBaseURL(#require(URL(string: "https://pds.example.test")))
            #expect(await outcome { _ = try await service.request(otherRequest) } == .securityViolation)

            service.setAddressPolicyExemptHosts([])
            #expect(await outcome { _ = try await service.request(gatewayRequest) } == .securityViolation)
            #expect(GatewayHostStubURLProtocol.requestCount() == 1)
        }
    }

    @Test("The auth manager exempts the configured gateway host, and only while in gateway mode")
    func authManagerAppliesTheGatewayExemption() async throws {
        let gatewayURL = self.gatewayURL
        try await withSerializedStorageOverrideTest {
            KeychainManager._setStorageOverride(InMemorySecureStorage())
            defer { KeychainManager._setStorageOverride(nil) }
            let storage = KeychainStorage(namespace: "test.gateway.address-policy.\(UUID().uuidString)")
            let service = NetworkService(baseURL: gatewayURL)
            #expect(service.sessionDelegate.addressPolicyExemptHosts.isEmpty)

            let manager = try await AuthManager(
                mode: .gateway(.legacyEquivalent(gatewayURL: gatewayURL)),
                storage: storage,
                accountManager: AccountManager(storage: storage),
                networkService: service,
                oauthConfig: OAuthConfig(
                    clientId: "https://client.example/client-metadata.json",
                    redirectUri: "https://client.example/oauth/callback",
                    scope: "atproto"
                ),
                didResolver: DIDResolutionService(networkService: service)
            )
            #expect(service.sessionDelegate.addressPolicyExemptHosts == ["gateway.example.test"])
            #expect(service.exactAuthSessionDelegate.addressPolicyExemptHosts == ["gateway.example.test"])

            try await manager.switchMode(.legacy)
            #expect(service.sessionDelegate.addressPolicyExemptHosts.isEmpty)
            #expect(service.exactAuthSessionDelegate.addressPolicyExemptHosts.isEmpty)
        }
    }
}

/// Answers every request with `200 {"ok":true}` and counts them.
private final class GatewayHostStubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var count = 0

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        count = 0
    }

    static func requestCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.lock.lock()
        Self.count += 1
        Self.lock.unlock()
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "application/json"]
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"ok\":true}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
