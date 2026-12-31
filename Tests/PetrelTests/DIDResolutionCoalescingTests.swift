import Foundation
@testable import Petrel
import Synchronization
import Testing

/// Async gate used by identity coalescing tests to pause upstream mocks deterministically.
actor CoalescingTestGate {
    private var isOpen = false
    private var started = false
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func markStarted() {
        started = true
        let pending = startWaiters
        startWaiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func wait() async throws {
        try Task.checkCancellation()
        if isOpen { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if isOpen {
                    continuation.resume()
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func open() {
        isOpen = true
        let pending = Array(waiters.values)
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    private func cancelWaiter(_ id: UUID) {
        if let continuation = waiters.removeValue(forKey: id) {
            continuation.resume(throwing: CancellationError())
        }
    }
}

/// DNS mock supporting async handler closures for deterministic coalescing tests.
final class GatedIdentityDNS: IdentityDNSResolver, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var handlers: [String: @Sendable () async throws -> [String]] = [:]

    var queries: [String] {
        lock.withLock { recorded }
    }

    func on(_ name: String, _ handler: @escaping @Sendable () async throws -> [String]) {
        lock.withLock { handlers[name] = handler }
    }

    func queryTXT(name: String) async throws -> [String] {
        let handler = lock.withLock { () -> (@Sendable () async throws -> [String])? in
            recorded.append(name)
            return handlers[name]
        }
        if let handler {
            return try await handler()
        }
        return []
    }
}

@Suite("IdentityResolver: concurrent coalescing")
struct DIDResolutionCoalescingTests {
    private let alice = "did:plc:z72i7hdynmk6r22z27h6tvur"
    private let handle = "alice.example.com"
    private let verificationMultibase = "zDnaerx9CtbPJ1q36T5Ln5wYt3MQYeGRG5ehnPAmxcf5mDZpv"

    private func aliceDocument(pds: String = "https://pds.example.com") -> String {
        IdentityFixtures.document(
            did: alice,
            handles: [handle],
            pds: pds,
            verificationMethods: [
                [
                    "id": "\(alice)#atproto",
                    "type": "Multikey",
                    "controller": alice,
                    "publicKeyMultibase": verificationMultibase,
                ],
            ]
        )
    }

    private func runConcurrent<T: Sendable>(
        count: Int,
        gate: CoalescingTestGate,
        alsoOpen extraGate: CoalescingTestGate? = nil,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> [T] {
        try await withThrowingTaskGroup(of: T.self) { group in
            for _ in 0 ..< count {
                group.addTask { try await operation() }
            }
            await gate.waitUntilStarted()
            try await Task.sleep(nanoseconds: 20_000_000)
            if let extraGate {
                await extraGate.open()
            }
            await gate.open()
            var results: [T] = []
            for try await value in group {
                results.append(value)
            }
            return results
        }
    }

    @Test("10 concurrent resolveDIDDocument calls on cold and expired cache issue 1 HTTP request each")
    func concurrentDIDDocumentCoalescingColdAndExpired() async throws {
        let http = MockIdentityHTTP()
        let clock = IdentityTestClock()
        let coldGate = CoalescingTestGate()
        let body = aliceDocument()

        http.on("plc.directory/\(alice)") { _ in
            await coldGate.markStarted()
            try await coldGate.wait()
            return IdentityHTTPResponse(statusCode: 200, body: Data(body.utf8))
        }

        let resolver = IdentityResolver.forTesting(
            http: http,
            dns: MockIdentityDNS(),
            options: .init(
                timeout: IdentityResolver.Options.stubbed.timeout,
                cachePolicy: IdentityCachePolicy(freshFor: 600, maximumAge: 3600)
            ),
            clock: clock
        )

        let coldDocs = try await runConcurrent(count: 10, gate: coldGate) {
            try await resolver.resolveDIDDocument(alice)
        }
        #expect(coldDocs.count == 10)
        #expect(coldDocs.allSatisfy { $0.id == alice })
        #expect(http.requestCount(containing: "plc.directory") == 1)

        clock.advance(by: 601)
        let expiredGate = CoalescingTestGate()
        let updatedBody = aliceDocument(pds: "https://pds-v2.example.com")
        http.on("plc.directory/\(alice)") { _ in
            await expiredGate.markStarted()
            try await expiredGate.wait()
            return IdentityHTTPResponse(statusCode: 200, body: Data(updatedBody.utf8))
        }

        let refreshedDocs = try await runConcurrent(count: 10, gate: expiredGate) {
            try await resolver.resolveDIDDocument(alice)
        }
        #expect(refreshedDocs.count == 10)
        #expect(refreshedDocs.allSatisfy { $0.pdsEndpoint?.absoluteString == "https://pds-v2.example.com" })
        #expect(http.requestCount(containing: "plc.directory") == 2)
    }

    @Test("10 concurrent resolveHandle calls under .direct strategy coalesce DNS, well-known, and PLC requests")
    func concurrentHandleCoalescingDirect() async throws {
        let http = MockIdentityHTTP()
        let dns = MockIdentityDNS()
        let clock = IdentityTestClock()
        let wellKnownGate = CoalescingTestGate()
        let plcGate = CoalescingTestGate()
        let body = aliceDocument()

        dns.delay("_atproto.\(handle)", seconds: 0.03)
        dns.set("_atproto.\(handle)", ["did=\(alice)"])
        http.on("\(handle)/.well-known/atproto-did") { _ in
            await wellKnownGate.markStarted()
            try await wellKnownGate.wait()
            return IdentityHTTPResponse(statusCode: 200, body: Data(alice.utf8))
        }
        http.on("plc.directory/\(alice)") { _ in
            await plcGate.markStarted()
            try await plcGate.wait()
            return IdentityHTTPResponse(statusCode: 200, body: Data(body.utf8))
        }

        let resolver = IdentityResolver.forTesting(
            http: http,
            dns: dns,
            options: .init(
                timeout: IdentityResolver.Options.stubbed.timeout,
                cachePolicy: IdentityCachePolicy(freshFor: 600, maximumAge: 3600)
            ),
            clock: clock
        )

        let resolved = try await runConcurrent(count: 10, gate: plcGate, alsoOpen: wellKnownGate) {
            try await resolver.resolveHandle(handle).didString()
        }
        #expect(resolved.count == 10)
        #expect(resolved.allSatisfy { $0 == alice })
        #expect(dns.queries.count == 1)
        #expect(http.requestCount(containing: ".well-known/atproto-did") <= 1)
        #expect(http.requestCount(containing: "plc.directory") == 1)

        clock.advance(by: 601)
        let expiredPLCGate = CoalescingTestGate()
        http.on("plc.directory/\(alice)") { _ in
            await expiredPLCGate.markStarted()
            try await expiredPLCGate.wait()
            return IdentityHTTPResponse(statusCode: 200, body: Data(body.utf8))
        }

        let refreshed = try await runConcurrent(count: 10, gate: expiredPLCGate) {
            try await resolver.resolveHandle(handle).didString()
        }
        #expect(refreshed.count == 10)
        #expect(refreshed.allSatisfy { $0 == alice })
        #expect(dns.queries.count == 2)
        #expect(http.requestCount(containing: ".well-known/atproto-did") <= 2)
        #expect(http.requestCount(containing: "plc.directory") == 2)
    }

    @Test("Concurrent resolveIdentity, resolveSigningKey, and resolveServiceEndpoint share 1 PLC fetch")
    func concurrentHighLevelMethodsCoalesce() async throws {
        let http = MockIdentityHTTP()
        let dns = MockIdentityDNS()
        let gate = CoalescingTestGate()
        let body = aliceDocument()

        dns.set("_atproto.\(handle)", ["did=\(alice)"])
        http.on("plc.directory/\(alice)") { _ in
            await gate.markStarted()
            try await gate.wait()
            return IdentityHTTPResponse(statusCode: 200, body: Data(body.utf8))
        }

        let resolver = IdentityResolver.forTesting(http: http, dns: dns)
        async let identityTask = resolver.resolveIdentity(alice)
        async let keyTask = resolver.resolveSigningKey(for: alice)
        async let serviceTask = resolver.resolveServiceEndpoint(for: alice, service: .pds)

        await gate.waitUntilStarted()
        try await Task.sleep(nanoseconds: 20_000_000)
        await gate.open()

        let identity = try await identityTask
        _ = try await keyTask
        let pds = try await serviceTask

        #expect(identity.did.didString() == alice)
        #expect(pds.absoluteString == "https://pds.example.com")
        #expect(http.requestCount(containing: "plc.directory") == 1)
    }
}
