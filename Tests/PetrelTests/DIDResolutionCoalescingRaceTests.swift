import Foundation
@testable import Petrel
import Synchronization
import Testing

@Suite("IdentityResolver: per-waiter cancellation isolation")
struct DIDResolutionCoalescingCancellationTests {
    private let alice = "did:plc:z72i7hdynmk6r22z27h6tvur"
    private let handle = "alice.example.com"

    private func aliceDocument(pds: String = "https://pds.example.com") -> String {
        IdentityFixtures.document(did: alice, handles: [handle], pds: pds)
    }

    @Test("Cancelling 1 of 2 waiters on a DID fetch fails only the cancelled waiter")
    func partialCancellationDIDFetch() async throws {
        let http = MockIdentityHTTP()
        let gate = CoalescingTestGate()
        let body = aliceDocument()

        http.on("plc.directory/\(alice)") { _ in
            await gate.markStarted()
            try await gate.wait()
            return IdentityHTTPResponse(statusCode: 200, body: Data(body.utf8))
        }

        let resolver = IdentityResolver.forTesting(http: http, dns: MockIdentityDNS())
        let first = Task { try await resolver.resolveDIDDocument(alice) }
        await gate.waitUntilStarted()
        let second = Task { try await resolver.resolveDIDDocument(alice) }
        try await Task.sleep(nanoseconds: 20_000_000)

        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }

        await gate.open()
        let doc = try await second.value
        #expect(doc.id == alice)
        #expect(http.requestCount(containing: "plc.directory") == 1)
    }

    @Test("Cancelling 1 of 2 waiters on a handle fetch fails only the cancelled waiter")
    func partialCancellationHandleFetch() async throws {
        let http = MockIdentityHTTP()
        let dns = GatedIdentityDNS()
        let dnsGate = CoalescingTestGate()

        dns.on("_atproto.\(handle)") {
            await dnsGate.markStarted()
            try await dnsGate.wait()
            return ["did=\(alice)"]
        }
        http.on("\(handle)/.well-known/atproto-did", status: 404, body: "")
        http.on("plc.directory/\(alice)", body: aliceDocument())

        let resolver = IdentityResolver(options: .stubbed, cache: nil, httpTransport: http, dnsResolver: dns)
        let first = Task { try await resolver.resolveHandle(handle) }
        await dnsGate.waitUntilStarted()
        let second = Task { try await resolver.resolveHandle(handle) }
        try await Task.sleep(nanoseconds: 20_000_000)

        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }

        await dnsGate.open()
        let did = try await second.value
        #expect(did.didString() == alice)
        #expect(dns.queries.count == 1)
    }

    @Test("Cancelling all waiters cancels the underlying hanging HTTP and DNS tasks promptly")
    func cancellingAllWaitersCancelsUpstreamTasks() async throws {
        let http = MockIdentityHTTP()
        let dns = MockIdentityDNS()
        let httpStarted = CoalescingTestGate()
        let httpCancelled = Mutex(false)

        http.on("plc.directory/\(alice)") { _ in
            await httpStarted.markStarted()
            do {
                while true {
                    try await Task.sleep(nanoseconds: 3_600_000_000_000)
                }
            } catch {
                httpCancelled.withLock { $0 = true }
                throw error
            }
        }
        dns.hang("_atproto.\(handle)")
        http.on("\(handle)/.well-known/atproto-did") { _ in
            while true {
                try await Task.sleep(nanoseconds: 3_600_000_000_000)
            }
        }

        let resolver = IdentityResolver.forTesting(http: http, dns: dns)
        let didWaiter1 = Task { try await resolver.resolveDIDDocument(alice) }
        await httpStarted.waitUntilStarted()
        let didWaiter2 = Task { try await resolver.resolveDIDDocument(alice) }
        try await Task.sleep(nanoseconds: 20_000_000)

        didWaiter1.cancel()
        didWaiter2.cancel()
        await #expect(throws: CancellationError.self) { try await didWaiter1.value }
        await #expect(throws: CancellationError.self) { try await didWaiter2.value }
        while !httpCancelled.withLock({ $0 }) {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(httpCancelled.withLock { $0 })

        let handleWaiter1 = Task { try await resolver.resolveHandle(handle) }
        let handleWaiter2 = Task { try await resolver.resolveHandle(handle) }
        while dns.queries.isEmpty {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        try await Task.sleep(nanoseconds: 20_000_000)

        handleWaiter1.cancel()
        handleWaiter2.cancel()
        await #expect(throws: CancellationError.self) { try await handleWaiter1.value }
        await #expect(throws: CancellationError.self) { try await handleWaiter2.value }
        try await dns.waitUntilCancelled("_atproto.\(handle)")
        #expect(dns.queries.count == 1)
    }
}

@Suite("IdentityResolver: forceRefresh lanes, invalidation guards, and error fallbacks")
struct DIDResolutionCoalescingRaceTests {
    private let alice = "did:plc:z72i7hdynmk6r22z27h6tvur"
    private let bob = "did:plc:ragtjsm2j2vknwkz3zp4oxrd"
    private let handle = "alice.example.com"

    private func aliceDocument(pds: String = "https://pds.example.com") -> String {
        IdentityFixtures.document(did: alice, handles: [handle], pds: pds)
    }

    @Test("forceRefresh: true starts a separate lane and older non-refresh fetch cannot overwrite cache")
    func forceRefreshSeparateLaneAndWriteGuard() async throws {
        let http = MockIdentityHTTP()
        let callIndex = Mutex(0)
        let normalGate = CoalescingTestGate()
        let refreshGate = CoalescingTestGate()
        let oldBody = aliceDocument(pds: "https://old-pds.example.com")
        let newBody = aliceDocument(pds: "https://new-pds.example.com")

        http.on("plc.directory/\(alice)") { _ in
            let current = callIndex.withLock { value -> Int in
                value += 1
                return value
            }
            if current == 1 {
                await normalGate.markStarted()
                try await normalGate.wait()
                return IdentityHTTPResponse(statusCode: 200, body: Data(oldBody.utf8))
            }
            await refreshGate.markStarted()
            try await refreshGate.wait()
            return IdentityHTTPResponse(statusCode: 200, body: Data(newBody.utf8))
        }

        let resolver = IdentityResolver.forTesting(http: http, dns: MockIdentityDNS())
        let normalTask = Task { try await resolver.resolveDIDDocument(alice, forceRefresh: false) }
        await normalGate.waitUntilStarted()
        let refreshTask = Task { try await resolver.resolveDIDDocument(alice, forceRefresh: true) }
        await refreshGate.waitUntilStarted()

        await refreshGate.open()
        #expect(try await refreshTask.value.pdsEndpoint?.absoluteString == "https://new-pds.example.com")

        await normalGate.open()
        #expect(try await normalTask.value.pdsEndpoint?.absoluteString == "https://old-pds.example.com")

        #expect(try await resolver.resolveDIDDocument(alice).pdsEndpoint?.absoluteString == "https://new-pds.example.com")
        #expect(http.requestCount(containing: "plc.directory") == 2)
    }

    @Test("invalidate(did:) prevents stale in-flight DID fetch from repopulating cache")
    func invalidateDIDPreventsStaleInFlightWrite() async throws {
        let http = MockIdentityHTTP()
        let gate = CoalescingTestGate()
        let attempt = Mutex(0)
        let staleDoc = aliceDocument(pds: "https://stale-pds.example.com")
        let freshDoc = aliceDocument(pds: "https://fresh-pds.example.com")

        http.on("plc.directory/\(alice)") { _ in
            let count = attempt.withLock { value -> Int in
                value += 1
                return value
            }
            if count == 1 {
                await gate.markStarted()
                try await gate.wait()
                return IdentityHTTPResponse(statusCode: 200, body: Data(staleDoc.utf8))
            }
            return IdentityHTTPResponse(statusCode: 200, body: Data(freshDoc.utf8))
        }

        let resolver = IdentityResolver.forTesting(http: http, dns: MockIdentityDNS())
        let inFlight = Task { try await resolver.resolveDIDDocument(alice) }
        await gate.waitUntilStarted()
        await resolver.invalidate(did: alice)
        await gate.open()

        #expect(try await inFlight.value.pdsEndpoint?.absoluteString == "https://stale-pds.example.com")
        #expect(try await resolver.resolveDIDDocument(alice).pdsEndpoint?.absoluteString == "https://fresh-pds.example.com")
        #expect(http.requestCount(containing: "plc.directory") == 2)
    }

    @Test("invalidate(handle:) prevents stale in-flight handle fetch from repopulating cache")
    func invalidateHandlePreventsStaleInFlightWrite() async throws {
        let http = MockIdentityHTTP()
        let dns = GatedIdentityDNS()
        let gate = CoalescingTestGate()
        let attempt = Mutex(0)

        http.on("plc.directory/\(alice)", body: aliceDocument())
        http.on("plc.directory/\(bob)", body: IdentityFixtures.document(did: bob, handles: [handle]))
        http.on("\(handle)/.well-known/atproto-did", status: 404, body: "")
        dns.on("_atproto.\(handle)") {
            let count = attempt.withLock { value -> Int in
                value += 1
                return value
            }
            if count == 1 {
                await gate.markStarted()
                try await gate.wait()
                return ["did=\(alice)"]
            }
            return ["did=\(bob)"]
        }

        let resolver = IdentityResolver(options: .stubbed, cache: nil, httpTransport: http, dnsResolver: dns)
        let inFlight = Task { try await resolver.resolveHandle(handle) }
        await gate.waitUntilStarted()
        await resolver.invalidate(handle: "ALICE.EXAMPLE.COM")
        await gate.open()

        #expect(try await inFlight.value.didString() == alice)
        #expect(try await resolver.resolveHandle(handle).didString() == bob)
        #expect(dns.queries.count == 2)
    }

    @Test("clearCache() prevents stale in-flight fetch from repopulating cache")
    func clearCachePreventsStaleInFlightWrite() async throws {
        let http = MockIdentityHTTP()
        let gate = CoalescingTestGate()
        let attempt = Mutex(0)
        let preClearDoc = aliceDocument(pds: "https://pre-clear.example.com")
        let postClearDoc = aliceDocument(pds: "https://post-clear.example.com")

        http.on("plc.directory/\(alice)") { _ in
            let count = attempt.withLock { value -> Int in
                value += 1
                return value
            }
            if count == 1 {
                await gate.markStarted()
                try await gate.wait()
                return IdentityHTTPResponse(statusCode: 200, body: Data(preClearDoc.utf8))
            }
            return IdentityHTTPResponse(statusCode: 200, body: Data(postClearDoc.utf8))
        }

        let resolver = IdentityResolver.forTesting(http: http, dns: MockIdentityDNS())
        let inFlight = Task { try await resolver.resolveDIDDocument(alice) }
        await gate.waitUntilStarted()
        await resolver.clearCache()
        await gate.open()

        #expect(try await inFlight.value.pdsEndpoint?.absoluteString == "https://pre-clear.example.com")
        #expect(try await resolver.resolveDIDDocument(alice).pdsEndpoint?.absoluteString == "https://post-clear.example.com")
        #expect(http.requestCount(containing: "plc.directory") == 2)
    }

    @Test("Shared transient failure returns stale entry to forceRefresh: false and throws to forceRefresh: true")
    func sharedTransientErrorPreservesPerCallerFallback() async throws {
        let http = MockIdentityHTTP()
        let clock = IdentityTestClock()
        let failGate = CoalescingTestGate()
        http.on("plc.directory/\(alice)", body: aliceDocument(pds: "https://cached-pds.example.com"))

        let resolver = IdentityResolver.forTesting(
            http: http,
            dns: MockIdentityDNS(),
            options: .init(
                timeout: IdentityResolver.Options.stubbed.timeout,
                cachePolicy: IdentityCachePolicy(freshFor: 600, maximumAge: 3600)
            ),
            clock: clock
        )

        _ = try await resolver.resolveDIDDocument(alice)
        clock.advance(by: 1200)
        http.on("plc.directory/\(alice)") { request in
            await failGate.markStarted()
            try await failGate.wait()
            throw IdentityError.transport(url: request.url.absoluteString, reason: "transient outage")
        }

        let forcedTask = Task { try await resolver.resolveDIDDocument(alice, forceRefresh: true) }
        await failGate.waitUntilStarted()
        let normalTask = Task { try await resolver.resolveDIDDocument(alice, forceRefresh: false) }
        try await Task.sleep(nanoseconds: 20_000_000)
        await failGate.open()

        #expect(try await normalTask.value.pdsEndpoint?.absoluteString == "https://cached-pds.example.com")
        await #expect(throws: IdentityError.self) { try await forcedTask.value }
        #expect(http.requestCount(containing: "plc.directory") == 2)
    }

    @Test("Shared definitive error removes cached entry once and fails all waiters")
    func sharedDefinitiveErrorDropsCacheAndFailsAllWaiters() async throws {
        let http = MockIdentityHTTP()
        let clock = IdentityTestClock()
        let gate = CoalescingTestGate()
        http.on("plc.directory/\(alice)", body: aliceDocument())

        let resolver = IdentityResolver.forTesting(
            http: http,
            dns: MockIdentityDNS(),
            options: .init(
                timeout: IdentityResolver.Options.stubbed.timeout,
                cachePolicy: IdentityCachePolicy(freshFor: 600, maximumAge: 3600)
            ),
            clock: clock
        )

        _ = try await resolver.resolveDIDDocument(alice)
        clock.advance(by: 601)
        http.on("plc.directory/\(alice)") { _ in
            await gate.markStarted()
            try await gate.wait()
            return IdentityHTTPResponse(statusCode: 410, body: Data())
        }

        let waiter1 = Task { try await resolver.resolveDIDDocument(alice) }
        await gate.waitUntilStarted()
        let waiter2 = Task { try await resolver.resolveDIDDocument(alice) }
        try await Task.sleep(nanoseconds: 20_000_000)
        await gate.open()

        await #expect(throws: IdentityError.didTombstoned(alice)) { try await waiter1.value }
        await #expect(throws: IdentityError.didTombstoned(alice)) { try await waiter2.value }
        #expect(http.requestCount(containing: "plc.directory") == 2)

        http.fail("plc.directory/\(alice)")
        await #expect(throws: IdentityError.self) { try await resolver.resolveDIDDocument(alice) }
    }
}
