import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import PetrelNetGuard
import Testing

@Suite("PetrelNetGuard DNS cache and bounded session", .serialized)
struct PetrelNetGuardSessionTests {
    @Test("DNS cache coalesces within TTL and never caches private addresses")
    func dnsCacheBehavior() async throws {
        let clock = TestClock()
        let cache = NetGuardDNSResolutionCache(ttl: .seconds(20), maxEntries: 2, now: { clock.now })
        let counter = CallCounter()
        let publicAddr = NetGuardResolvedAddress.v4(NetGuardIPv4Address(bytes: [93, 184, 216, 34]))
        let privateAddr = NetGuardResolvedAddress.v4(NetGuardIPv4Address(bytes: [192, 88, 99, 1]))

        let first = try await cache.resolve("example.com") { _ in
            _ = await counter.increment()
            return [publicAddr]
        }
        #expect(first == [publicAddr])
        clock.advance(by: .seconds(10))
        let second = try await cache.resolve("EXAMPLE.COM.") { _ in
            _ = await counter.increment()
            return [publicAddr]
        }
        #expect(second == [publicAddr])
        #expect(await counter.value() == 1)

        clock.advance(by: .seconds(15))
        _ = try await cache.resolve("example.com") { _ in
            _ = await counter.increment()
            return [publicAddr]
        }
        #expect(await counter.value() == 2)

        let privateCounter = CallCounter()
        for _ in 0 ..< 2 {
            _ = try await cache.resolve("relay.example") { _ in
                _ = await privateCounter.increment()
                return [privateAddr]
            }
        }
        #expect(await privateCounter.value() == 2)
    }

    @Test("validateResolvedHost rejects non-canonical IPv4 literals before invoking resolver")
    func nonCanonicalIPv4RejectedBeforeDNS() throws {
        let invoked = LockedFlag()
        #expect(throws: NetGuardError.blockedHost("0177.0.0.1")) {
            try NetGuardDNSResolver.validateResolvedHostSync("0177.0.0.1") { _ in
                invoked.set()
                return [.v4(NetGuardIPv4Address(bytes: [8, 8, 8, 8]))]
            }
        }
        #expect(!invoked.value)
    }

    @Test("Deadline race enforces timeout on stalled async operation")
    func deadlineRaceTimesOut() async {
        struct TimeoutMarker: Error, Equatable {}
        await #expect(throws: TimeoutMarker.self) {
            try await NetGuardDeadlineRace.runAsync(timeout: 0.05, timeoutError: TimeoutMarker()) {
                try await Task.sleep(for: .seconds(5))
                return 42
            }
        }
    }

    #if canImport(Darwin)
        @Test("Bounded session strips Authorization and Cookie headers on redirects")
        func redirectStripsSensitiveHeaders() async throws {
            StubProtocol.install(host: "hop1.example", route: .redirect(destination: "https://hop2.example/final"))
            StubProtocol.install(host: "hop2.example", route: .body(mime: "text/plain", chunks: [Data("ok".utf8)]))
            let session = makeSession(peer: "93.184.216.34")
            var request = try URLRequest(url: #require(URL(string: "https://hop1.example/start")))
            request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
            request.setValue("sid=abc", forHTTPHeaderField: "Cookie")

            let policy = NetGuardHTTPRequestPolicy(
                maximumBytes: 1024,
                redirectPolicy: .follow(maxRedirects: 2, validateHop: { $0 }),
                requireSuccessStatus: true
            )
            let result = try await session.perform(request, policy: policy)
            #expect(result.response.statusCode == 200)
            #expect(result.data == Data("ok".utf8))
            let headers = StubProtocol.lastHeaders(host: "hop2.example")
            #expect(headers["Authorization"] == nil)
            #expect(headers["Cookie"] == nil)
        }

        @Test("Bounded session enforces fail and truncate byte caps")
        func byteCapsWork() async throws {
            let chunks = [Data(repeating: 1, count: 64), Data(repeating: 2, count: 64)]
            StubProtocol.install(host: "size.example", route: .body(mime: "application/octet-stream", chunks: chunks))
            let session = makeSession(peer: "93.184.216.34")
            let request = try URLRequest(url: #require(URL(string: "https://size.example/blob")))

            let truncated = try await session.perform(
                request,
                policy: NetGuardHTTPRequestPolicy(maximumBytes: 80, oversizeBehavior: .truncate)
            )
            #expect(truncated.data.count == 80)
            #expect(truncated.wasTruncated)

            do {
                _ = try await session.perform(
                    request,
                    policy: NetGuardHTTPRequestPolicy(maximumBytes: 80, oversizeBehavior: .fail)
                )
                Issue.record("Expected tooLarge error")
            } catch let NetGuardHTTPFetchError.tooLarge(limit) {
                #expect(limit == 80)
            }
        }

        @Test("Bounded session rejects non-public connected peers")
        func rejectsNonPublicPeer() async throws {
            StubProtocol.install(host: "peer.example", route: .body(mime: "application/json", chunks: [Data("{}".utf8)]))
            let badSession = makeSession(peer: "192.88.99.1")
            let request = try URLRequest(url: #require(URL(string: "https://peer.example/x")))

            do {
                _ = try await badSession.perform(request, policy: NetGuardHTTPRequestPolicy(maximumBytes: 1024))
                Issue.record("Expected blockedHost error")
            } catch let NetGuardHTTPFetchError.blockedHost(host) {
                #expect(host == "peer.example")
            }
        }

        private func makeSession(peer: String) -> NetGuardBoundedSession {
            let guards = NetGuardSessionGuards(
                resolver: .sync { _ in [.v4(NetGuardIPv4Address(bytes: [93, 184, 216, 34]))] },
                peerObserver: { _ in [NetGuardPeerObservation(isProxyConnection: false, remoteAddress: peer)] },
                metricsTimeout: 0.5
            )
            return NetGuardBoundedSession(protocolClasses: [StubProtocol.self], guards: guards)
        }
    #endif
}

private actor CallCounter {
    private var count = 0

    func increment() -> Int {
        count += 1
        return count
    }

    func value() -> Int {
        count
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = ContinuousClock.now

    var now: ContinuousClock.Instant {
        lock.withLock { current }
    }

    func advance(by duration: Duration) {
        lock.withLock { current += duration }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var state = false

    var value: Bool {
        lock.withLock { state }
    }

    func set() {
        lock.withLock { state = true }
    }
}

#if canImport(Darwin)
    private final class StubProtocol: URLProtocol, @unchecked Sendable {
        enum Route: Sendable {
            case body(mime: String, chunks: [Data])
            case redirect(destination: String)
        }

        private struct Entry {
            var route: Route
            var headers: [String: String] = [:]
        }

        private static let lock = NSLock()
        private nonisolated(unsafe) static var entries: [String: Entry] = [:]

        static func install(host: String, route: Route) {
            lock.withLock { entries[host] = Entry(route: route) }
        }

        static func lastHeaders(host: String) -> [String: String] {
            lock.withLock { entries[host]?.headers ?? [:] }
        }

        override static func canInit(with _: URLRequest) -> Bool {
            true
        }

        override static func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let url = request.url, let host = url.host else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let route = Self.lock.withLock { () -> Route? in
                Self.entries[host]?.headers = request.allHTTPHeaderFields ?? [:]
                return Self.entries[host]?.route
            }
            switch route {
            case let .redirect(target)?:
                guard let targetURL = URL(string: target),
                      let response = HTTPURLResponse(
                          url: url,
                          statusCode: 302,
                          httpVersion: "HTTP/1.1",
                          headerFields: ["Location": target]
                      )
                else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                    return
                }
                var next = URLRequest(url: targetURL)
                next.httpMethod = "GET"
                next.allHTTPHeaderFields = request.allHTTPHeaderFields
                client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            case let .body(mime, chunks)?:
                guard let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": mime]
                ) else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                for chunk in chunks {
                    client?.urlProtocol(self, didLoad: chunk)
                }
                client?.urlProtocolDidFinishLoading(self)
            case nil:
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            }
        }

        override func stopLoading() {}
    }
#endif
