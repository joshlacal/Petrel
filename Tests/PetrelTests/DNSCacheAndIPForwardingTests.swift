#if DEBUG
    import Crypto
    import Foundation
    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif
    @testable import Petrel
    import Synchronization
    import Testing

    @Suite("DNS cache, coalescing, and single-pass IP forwarding", .serialized)
    struct DNSCacheAndIPForwardingTests {
        // MARK: - Helpers

        private final class FakeClock: @unchecked Sendable {
            private let lock = NSLock()
            private var current: ContinuousClock.Instant

            init(start: ContinuousClock.Instant = ContinuousClock.now) {
                current = start
            }

            func now() -> ContinuousClock.Instant {
                lock.lock()
                defer { lock.unlock() }
                return current
            }

            func advance(by duration: Duration) {
                lock.lock()
                defer { lock.unlock() }
                current = current.advanced(by: duration)
            }
        }

        private final class Counter: Sendable {
            private let value = Mutex(0)

            func increment() {
                value.withLock { $0 += 1 }
            }

            var count: Int {
                value.withLock { $0 }
            }
        }

        private final class ClosedWebSocketTask: WebSocketTaskProtocol, @unchecked Sendable {
            func resume() {}
            func receive() async throws -> URLSessionWebSocketTask.Message {
                throw URLError(.networkConnectionLost)
            }

            func cancel(with _: URLSessionWebSocketTask.CloseCode, reason _: Data?) {}
        }

        private final class StubHTTPURLProtocol: URLProtocol {
            private static let lock = NSLock()
            private nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data))?

            static func setHandler(_ newHandler: (@Sendable (URLRequest) -> (Int, Data))?) {
                lock.lock()
                defer { lock.unlock() }
                handler = newHandler
            }

            override class func canInit(with _: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                let currentHandler: (@Sendable (URLRequest) -> (Int, Data))? = {
                    Self.lock.lock()
                    defer { Self.lock.unlock() }
                    return Self.handler
                }()
                guard let url = request.url else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                    return
                }
                let (statusCode, body) = currentHandler?(request) ?? (200, Data("{}".utf8))
                guard let response = HTTPURLResponse(
                    url: url,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                ) else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            }

            override func stopLoading() {}
        }

        // MARK: - DNSResolutionCache unit tests

        @Test("DNSResolutionCache caches positive public answers for TTL and re-resolves after expiry")
        func cacheColdWarmAndExpiry() async throws {
            let clock = FakeClock()
            let cache = NetworkService.DNSResolutionCache(ttl: .seconds(20), maxEntries: 256, now: { clock.now() })
            let calls = Counter()

            let resolver: @Sendable (String) async throws -> [String] = { _ in
                calls.increment()
                return ["93.184.216.34"]
            }

            let first = try await cache.resolve("API.Example.Test.", using: resolver)
            #expect(first == ["93.184.216.34"])
            #expect(calls.count == 1)

            // Normalized host hits warm cache within TTL.
            clock.advance(by: .seconds(19))
            let second = try await cache.resolve("api.example.test", using: resolver)
            #expect(second == ["93.184.216.34"])
            #expect(calls.count == 1)

            // Past 20s TTL triggers fresh lookup.
            clock.advance(by: .seconds(2))
            let third = try await cache.resolve("api.example.test", using: resolver)
            #expect(third == ["93.184.216.34"])
            #expect(calls.count == 2)
        }

        @Test("DNSResolutionCache enforces 256-entry LRU eviction")
        func cacheEnforcesLRUEviction() async throws {
            let clock = FakeClock()
            let cache = NetworkService.DNSResolutionCache(ttl: .seconds(20), maxEntries: 256, now: { clock.now() })
            let calls = Counter()
            let resolver: @Sendable (String) async throws -> [String] = { _ in
                calls.increment()
                return ["93.184.216.34"]
            }

            for i in 0 ..< 256 {
                _ = try await cache.resolve("host-\(i).example.test", using: resolver)
            }
            #expect(calls.count == 256)

            // Touch host-0 so host-1 becomes the least recently used entry.
            _ = try await cache.resolve("host-0.example.test", using: resolver)
            #expect(calls.count == 256)

            // Adding host-256 evicts host-1, not host-0.
            _ = try await cache.resolve("host-256.example.test", using: resolver)
            #expect(calls.count == 257)

            _ = try await cache.resolve("host-0.example.test", using: resolver)
            #expect(calls.count == 257)

            _ = try await cache.resolve("host-1.example.test", using: resolver)
            #expect(calls.count == 258)
        }

        @Test("DNSResolutionCache never caches private, loopback, link-local, reserved, empty, or failed lookups")
        func cacheNeverCachesUnsafeOrEmptyOrFailedResults() async throws {
            let clock = FakeClock()
            let cache = NetworkService.DNSResolutionCache(ttl: .seconds(20), maxEntries: 256, now: { clock.now() })

            let uncacheableCases: [(String, [String])] = [
                ("private.example.test", ["10.0.0.1"]),
                ("loopback4.example.test", ["127.0.0.1"]),
                ("loopback6.example.test", ["::1"]),
                ("linklocal.example.test", ["169.254.1.1"]),
                ("reserved.example.test", ["198.18.0.7"]),
                ("mixed.example.test", ["93.184.216.34", "192.168.1.1"]),
                ("mapped.example.test", ["::ffff:10.0.0.1"]),
                ("empty.example.test", []),
            ]

            for (host, ips) in uncacheableCases {
                let calls = Counter()
                let resolver: @Sendable (String) async throws -> [String] = { _ in
                    calls.increment()
                    return ips
                }
                _ = try await cache.resolve(host, using: resolver)
                _ = try await cache.resolve(host, using: resolver)
                #expect(calls.count == 2, "Expected \(host) (\(ips)) not to be cached")
            }

            let failureCalls = Counter()
            let failingResolver: @Sendable (String) async throws -> [String] = { _ in
                failureCalls.increment()
                throw NetworkError.requestFailed
            }
            for _ in 0 ..< 2 {
                do {
                    _ = try await cache.resolve("fail.example.test", using: failingResolver)
                    Issue.record("Expected failure")
                } catch {}
            }
            #expect(failureCalls.count == 2)
        }

        // MARK: - NetworkService integrated cache, coalescing, and override tests

        @Test("20-way concurrent lookups coalesce into a single BlockOperation on dnsResolutionQueue")
        func twentyWayConcurrentCoalescing() async throws {
            try await withSerializedStorageOverrideTest {
                await NetworkService.clearDNSCache()
                let hookCalls = Counter()
                let started = Mutex(false)
                let release = Mutex(false)
                let host = "coalesce-20.example.test"

                NetworkService.dnsCachedResolverOverride = { target in
                    target == host ? ["93.184.216.34"] : nil
                }
                NetworkService.dnsResolutionHook = { target, _ in
                    guard target == host else { return }
                    hookCalls.increment()
                    started.withLock { $0 = true }
                    while !release.withLock({ $0 }) {
                        Thread.sleep(forTimeInterval: 0.002)
                    }
                }
                defer {
                    release.withLock { $0 = true }
                    NetworkService.dnsResolutionHook = nil
                    NetworkService.dnsCachedResolverOverride = nil
                }

                let url = try #require(URL(string: "https://\(host)/xrpc/app.bsky.feed.getTimeline"))
                let results = try await withThrowingTaskGroup(of: Set<String>.self) { group in
                    for _ in 0 ..< 20 {
                        group.addTask {
                            try await NetworkService.validateAndResolveURL(url)
                        }
                    }

                    // Wait briefly until the single BlockOperation is running, then release it.
                    let releaseTask = Task {
                        for _ in 0 ..< 500 {
                            if started.withLock({ $0 }) { break }
                            try? await Task.sleep(nanoseconds: 2_000_000)
                        }
                        try? await Task.sleep(nanoseconds: 20_000_000)
                        release.withLock { $0 = true }
                    }

                    var all: [Set<String>] = []
                    for try await ips in group {
                        all.append(ips)
                    }
                    await releaseTask.value
                    return all
                }

                #expect(results.count == 20)
                #expect(results.allSatisfy { $0 == ["93.184.216.34"] })
                #expect(hookCalls.count == 1)

                // Subsequent warm lookup does 0 operations.
                let warm = try await NetworkService.validateAndResolveURL(url)
                #expect(warm == ["93.184.216.34"])
                #expect(hookCalls.count == 1)

                // clearDNSCache() evicts immediately so next lookup runs again.
                await NetworkService.clearDNSCache()
                let afterClear = try await NetworkService.validateAndResolveURL(url)
                #expect(afterClear == ["93.184.216.34"])
                #expect(hookCalls.count == 2)
                await NetworkService.clearDNSCache()
            }
        }

        @Test("Private and reserved resolutions throw securityViolation and never populate NetworkService cache")
        func privateResolutionNeverCachedInNetworkService() async throws {
            try await withSerializedStorageOverrideTest {
                await NetworkService.clearDNSCache()
                let calls = Counter()
                let host = "private-check.example.test"

                NetworkService.dnsCachedResolverOverride = { target in
                    guard target == host else { return nil }
                    calls.increment()
                    return ["10.0.0.42"]
                }
                defer {
                    NetworkService.dnsCachedResolverOverride = nil
                }

                let url = try #require(URL(string: "https://\(host)/xrpc/test"))
                for _ in 0 ..< 2 {
                    do {
                        _ = try await NetworkService.validateAndResolveURL(url)
                        Issue.record("Expected securityViolation")
                    } catch NetworkError.securityViolation {
                        // expected
                    }
                }
                #expect(calls.count == 2)
                await NetworkService.clearDNSCache()
            }
        }

        @Test("Setting NetworkService.dnsResolverOverride automatically bypasses the DNS cache")
        func dnsResolverOverrideBypassesCache() async throws {
            try await withSerializedStorageOverrideTest {
                await NetworkService.clearDNSCache()
                let calls = Counter()
                let host = "override-bypass.example.test"

                NetworkService.dnsResolverOverride = { target in
                    guard target == host else { return nil }
                    calls.increment()
                    return ["93.184.216.34"]
                }
                defer {
                    NetworkService.dnsResolverOverride = nil
                }

                let url = try #require(URL(string: "https://\(host)/xrpc/test"))
                let first = try await NetworkService.validateAndResolveURL(url)
                let second = try await NetworkService.validateAndResolveURL(url)
                #expect(first == ["93.184.216.34"])
                #expect(second == ["93.184.216.34"])
                #expect(calls.count == 2)
            }
        }

        @Test("Exempt https/wss hosts bypass blocking getaddrinfo in resolveApprovedAddresses")
        func exemptHostBypassesGetAddrInfo() async throws {
            try await withSerializedStorageOverrideTest {
                await NetworkService.clearDNSCache()
                let calls = Counter()
                let host = "api.catbird.example.test"

                NetworkService.dnsResolverOverride = { target in
                    if target == host { calls.increment() }
                    return ["198.18.0.7"]
                }
                defer {
                    NetworkService.dnsResolverOverride = nil
                }

                let httpsURL = try #require(URL(string: "https://\(host)/xrpc/app.bsky.feed.getTimeline"))
                let wssURL = try #require(URL(string: "wss://\(host)/xrpc/com.atproto.sync.subscribeRepos"))
                let exempt: Set<String> = [host]

                let httpsApproved = try await NetworkService.validateAndResolveURL(httpsURL, addressPolicyExemptHosts: exempt)
                let wssApproved = try await NetworkService.validateAndResolveURL(wssURL, addressPolicyExemptHosts: exempt)
                #expect(httpsApproved.isEmpty)
                #expect(wssApproved.isEmpty)
                #expect(calls.count == 0)
            }
        }

        @Test("createURLRequest runs synchronous validation without invoking DNS")
        func createURLRequestDoesNotInvokeDNS() async throws {
            try await withSerializedStorageOverrideTest {
                let calls = Counter()
                NetworkService.dnsResolverOverride = { _ in
                    calls.increment()
                    return ["93.184.216.34"]
                }
                defer {
                    NetworkService.dnsResolverOverride = nil
                }

                let service = try NetworkService(baseURL: #require(URL(string: "https://api.example.test")))
                let request = try await service.createURLRequest(
                    endpoint: "/xrpc/app.bsky.feed.getTimeline",
                    method: "GET",
                    headers: [:],
                    body: nil,
                    queryItems: nil
                )
                #expect(request.url?.host == "api.example.test")
                #expect(calls.count == 0)
            }
        }

        // MARK: - Single-pass IP forwarding across transports (with cache bypassed via dnsResolverOverride)

        @Test("NetworkService send paths resolve target host at most once per call")
        func networkServiceSendPathsSinglePass() async throws {
            try await withSerializedStorageOverrideTest {
                let host = "single-pass-ns.example.test"
                let calls = Counter()

                StubHTTPURLProtocol.setHandler { _ in (200, Data("{\"feed\":[]}".utf8)) }
                NetworkService.setNetworkTestProtocolClasses([StubHTTPURLProtocol.self])
                NetworkService.dnsResolverOverride = { target in
                    guard target == host else { return nil }
                    calls.increment()
                    return ["93.184.216.34"]
                }
                NetworkService.webSocketTaskOverride = { _ in ClosedWebSocketTask() }
                defer {
                    NetworkService.webSocketTaskOverride = nil
                    NetworkService.dnsResolverOverride = nil
                    NetworkService.setNetworkTestProtocolClasses(nil)
                    StubHTTPURLProtocol.setHandler(nil)
                }

                let service = try NetworkService(baseURL: #require(URL(string: "https://\(host)")))

                // 1. Generated XRPC path: createURLRequest + request(_:skipTokenRefresh:additionalHeaders:)
                let xrpcReq = try await service.createURLRequest(
                    endpoint: "/xrpc/app.bsky.feed.getTimeline",
                    method: "GET",
                    headers: [:],
                    body: nil,
                    queryItems: nil
                )
                #expect(calls.count == 0)
                _ = try await service.request(xrpcReq, skipTokenRefresh: true, additionalHeaders: nil)
                #expect(calls.count == 1)

                // 2. Simple request(_:)
                _ = try await service.request(xrpcReq)
                #expect(calls.count == 2)

                // 3. executeUnauthenticatedRequest
                _ = try await service.executeUnauthenticatedRequest(xrpcReq)
                #expect(calls.count == 3)

                // 4. WebSocket subscribe
                let stream: AsyncThrowingStream<Data, Error> = try await service.subscribe(
                    endpoint: "com.atproto.sync.subscribeRepos",
                    parameters: nil
                )
                do {
                    for try await _ in stream {}
                } catch {}
                #expect(calls.count == 4)
            }
        }

        @Test("HardenedIdentityHTTPTransport.send resolves target host once per call")
        func identityTransportSinglePass() async throws {
            try await withSerializedStorageOverrideTest {
                let host = "identity-single-pass.example.test"
                let calls = Counter()

                StubHTTPURLProtocol.setHandler { _ in (200, Data("did:plc:abc123".utf8)) }
                NetworkService.setNetworkTestProtocolClasses([StubHTTPURLProtocol.self])
                NetworkService.dnsResolverOverride = { target in
                    guard target == host else { return nil }
                    calls.increment()
                    return ["93.184.216.34"]
                }
                defer {
                    NetworkService.dnsResolverOverride = nil
                    NetworkService.setNetworkTestProtocolClasses(nil)
                    StubHTTPURLProtocol.setHandler(nil)
                }

                let transport = HardenedIdentityHTTPTransport()
                let response = try await transport.send(
                    IdentityHTTPRequest(
                        url: try #require(URL(string: "https://\(host)/.well-known/atproto-did")),
                        accept: "text/plain",
                        timeout: 5,
                        maximumResponseBytes: 4096,
                        followsRedirects: false
                    )
                )
                #expect(response.statusCode == 200)
                #expect(calls.count == 1)
            }
        }

        @Test("SpaceHostResolver.fetchDIDDocument and fetchBoundedPublicJSON resolve target host once per call")
        func spaceHostResolverSinglePass() async throws {
            try await withSerializedStorageOverrideTest {
                let host = "space-single-pass.example.test"
                let did = "did:web:\(host)"
                let calls = Counter()

                let didDocJSON = """
                {
                  "id": "\(did)",
                  "service": [
                    {
                      "id": "#atproto_pds",
                      "type": "AtprotoPersonalDataServer",
                      "serviceEndpoint": "https://\(host)"
                    }
                  ]
                }
                """

                StubHTTPURLProtocol.setHandler { _ in (200, Data(didDocJSON.utf8)) }
                NetworkService.setNetworkTestProtocolClasses([StubHTTPURLProtocol.self])
                NetworkService.dnsResolverOverride = { target in
                    guard target == host else { return nil }
                    calls.increment()
                    return ["93.184.216.34"]
                }
                defer {
                    NetworkService.dnsResolverOverride = nil
                    NetworkService.setNetworkTestProtocolClasses(nil)
                    StubHTTPURLProtocol.setHandler(nil)
                }

                let doc = try await SpaceHostResolver.fetchDIDDocument(for: did)
                #expect(doc.id == did)
                #expect(calls.count == 1)

                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [StubHTTPURLProtocol.self]
                let delegate = HardenedURLSessionDelegate(allowsRedirects: false, limits: .default)
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                defer { session.invalidateAndCancel() }
                let docWithSession = try await SpaceHostResolver.fetchDIDDocument(for: did, urlSession: session)
                #expect(docWithSession.id == did)
                #expect(calls.count == 2)
            }
        }

        @Test("SpaceCredentialManager resolves target host once per call")
        func spaceCredentialManagerSinglePass() async throws {
            try await withSerializedStorageOverrideTest {
                let host = "space-cred-single-pass.example.test"
                let calls = Counter()

                StubHTTPURLProtocol.setHandler { _ in (500, Data("{\"error\":\"TestStop\"}".utf8)) }
                NetworkService.setNetworkTestProtocolClasses([StubHTTPURLProtocol.self])
                NetworkService.dnsResolverOverride = { target in
                    guard target == host else { return nil }
                    calls.increment()
                    return ["93.184.216.34"]
                }
                defer {
                    NetworkService.dnsResolverOverride = nil
                    NetworkService.setNetworkTestProtocolClasses(nil)
                    StubHTTPURLProtocol.setHandler(nil)
                }

                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [StubHTTPURLProtocol.self]
                let delegate = HardenedURLSessionDelegate(allowsRedirects: false, limits: .default)
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                defer { session.invalidateAndCancel() }

                let client = try await ATProtoClient(baseURL: #require(URL(string: "https://pds.example.test")))
                let space = try SpaceRef(uriString: "at:space/did:web:\(host)/app.bsky.feed/main")
                let spaceHostURL = try #require(URL(string: "https://\(host)"))
                let manager = SpaceCredentialManager(
                    client: client,
                    authorityHostProvider: { _ in spaceHostURL },
                    urlSession: session,
                    delegationTokenProvider: { _ in "test-delegation-token" }
                )

                do {
                    _ = try await manager.credential(for: space)
                    Issue.record("Expected exchange error from 500 stub")
                } catch {}
                #expect(calls.count == 1)
            }
        }
    }
#endif
