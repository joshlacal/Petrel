import Foundation
@testable import Petrel
import Synchronization
import Testing

@Suite("IdentityResolver: overlapping invalidation generations")
struct DIDResolutionCoalescingInvalidationTests {
    private let alice = "did:plc:z72i7hdynmk6r22z27h6tvur"
    private let bob = "did:plc:ragtjsm2j2vknwkz3zp4oxrd"
    private let handle = "alice.example.com"

    private func aliceDocument(pds: String = "https://pds.example.com") -> String {
        IdentityFixtures.document(did: alice, handles: [handle], pds: pds)
    }

    @Test(
        "Table detaches pre-invalidation flights across all invalidation and forceRefresh combinations",
        arguments: [
            (false, false, false),
            (false, true, false),
            (true, false, false),
            (true, true, false),
            (false, false, true),
            (false, true, true),
            (true, false, true),
            (true, true, true),
        ]
    )
    func tableDetachesPreInvalidationFlights(
        invalidateAll: Bool,
        forceRefresh: Bool,
        completeSecondFirst: Bool
    ) throws {
        var table = IdentityInFlightTable<String>()
        let first = table.startFlight(for: alice, forceRefresh: forceRefresh) { _, _ in Task {} }
        let firstJoinedValue = table.joinExisting(lane: first.lane)
        let firstJoined = try #require(firstJoinedValue)
        #expect(firstJoined.flightID == first.flightID)

        if invalidateAll {
            table.invalidateAll()
        } else {
            table.invalidate(key: alice)
        }

        #expect(table.activeLane(for: alice, forceRefresh: forceRefresh) == nil)
        #expect(table.activeLane(for: alice, forceRefresh: false) == nil)
        let joinedAfterInvalidation = table.joinExisting(lane: first.lane)
        #expect(joinedAfterInvalidation == nil)

        let second = table.startFlight(for: alice, forceRefresh: forceRefresh) { _, _ in Task {} }
        #expect(second.flightID != first.flightID)
        let secondJoinedValue = table.joinExisting(lane: second.lane)
        let secondJoined = try #require(secondJoinedValue)
        #expect(secondJoined.flightID == second.flightID)

        if completeSecondFirst {
            let secondDoneValue = table.completeFlight(in: second.lane, flightID: second.flightID, succeeded: true)
            let secondDone = try #require(secondDoneValue)
            #expect(secondDone.shouldUpdateCache)
            #expect(secondDone.waiters.count == 2)

            let firstDoneValue = table.completeFlight(in: first.lane, flightID: first.flightID, succeeded: true)
            let firstDone = try #require(firstDoneValue)
            #expect(!firstDone.shouldUpdateCache)
            #expect(firstDone.waiters.count == 2)
        } else {
            let firstDoneValue = table.completeFlight(in: first.lane, flightID: first.flightID, succeeded: true)
            let firstDone = try #require(firstDoneValue)
            #expect(!firstDone.shouldUpdateCache)
            #expect(firstDone.waiters.count == 2)

            let secondDoneValue = table.completeFlight(in: second.lane, flightID: second.flightID, succeeded: true)
            let secondDone = try #require(secondDoneValue)
            #expect(secondDone.shouldUpdateCache)
            #expect(secondDone.waiters.count == 2)
        }
    }

    @Test("Cancelling detached pre-invalidation waiters leaves second-generation flight intact")
    func cancellingDetachedWaitersPreservesSecondGeneration() throws {
        var table = IdentityInFlightTable<String>()
        let first = table.startFlight(for: alice, forceRefresh: false) { _, _ in Task {} }
        table.invalidate(key: alice)

        let second = table.startFlight(for: alice, forceRefresh: false) { _, _ in Task {} }
        #expect(second.flightID != first.flightID)

        let cancelledTask = table.cancelWaiter(first.waiterID, flightID: first.flightID, in: first.lane)
        #expect(cancelledTask != nil)
        let staleCompletion = table.completeFlight(in: first.lane, flightID: first.flightID, succeeded: true)
        #expect(staleCompletion == nil)
        #expect(table.activeLane(for: alice, forceRefresh: false) == second.lane)

        let secondDoneValue = table.completeFlight(in: second.lane, flightID: second.flightID, succeeded: true)
        let secondDone = try #require(secondDoneValue)
        #expect(secondDone.shouldUpdateCache)
        #expect(secondDone.waiters.count == 1)
    }

    @Test(
        "Overlapping invalidate(did:) starts an independent second-generation DID fetch",
        arguments: [false, true]
    )
    func overlappingInvalidateDIDStartsSecondGeneration(forceRefresh: Bool) async throws {
        let http = MockIdentityHTTP()
        let firstGate = CoalescingTestGate()
        let secondGate = CoalescingTestGate()
        let attempt = Mutex(0)
        let staleDoc = aliceDocument(pds: "https://stale-pds.example.com")
        let freshDoc = aliceDocument(pds: "https://fresh-pds.example.com")

        http.on("plc.directory/\(alice)") { _ in
            let count = attempt.withLock { value -> Int in
                value += 1
                return value
            }
            if count == 1 {
                await firstGate.markStarted()
                try await firstGate.wait()
                return IdentityHTTPResponse(statusCode: 200, body: Data(staleDoc.utf8))
            }
            await secondGate.markStarted()
            try await secondGate.wait()
            return IdentityHTTPResponse(statusCode: 200, body: Data(freshDoc.utf8))
        }

        let resolver = IdentityResolver.forTesting(http: http, dns: MockIdentityDNS())
        let firstWaiter = Task { try await resolver.resolveDIDDocument(alice, forceRefresh: forceRefresh) }
        await firstGate.waitUntilStarted()

        await resolver.invalidate(did: alice)

        let secondWaiter = Task { try await resolver.resolveDIDDocument(alice, forceRefresh: forceRefresh) }
        await secondGate.waitUntilStarted()
        let coalescedSecond = Task { try await resolver.resolveDIDDocument(alice, forceRefresh: forceRefresh) }
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(http.requestCount(containing: "plc.directory") == 2)

        await secondGate.open()
        #expect(try await secondWaiter.value.pdsEndpoint?.absoluteString == "https://fresh-pds.example.com")
        #expect(try await coalescedSecond.value.pdsEndpoint?.absoluteString == "https://fresh-pds.example.com")

        await firstGate.open()
        #expect(try await firstWaiter.value.pdsEndpoint?.absoluteString == "https://stale-pds.example.com")

        #expect(try await resolver.resolveDIDDocument(alice).pdsEndpoint?.absoluteString == "https://fresh-pds.example.com")
        #expect(http.requestCount(containing: "plc.directory") == 2)
    }

    @Test("Overlapping invalidate(handle:) starts an independent second-generation handle fetch")
    func overlappingInvalidateHandleStartsSecondGeneration() async throws {
        let http = MockIdentityHTTP()
        let dns = GatedIdentityDNS()
        let firstGate = CoalescingTestGate()
        let secondGate = CoalescingTestGate()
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
                await firstGate.markStarted()
                try await firstGate.wait()
                return ["did=\(alice)"]
            }
            await secondGate.markStarted()
            try await secondGate.wait()
            return ["did=\(bob)"]
        }

        let resolver = IdentityResolver(options: .stubbed, cache: nil, httpTransport: http, dnsResolver: dns)
        let firstWaiter = Task { try await resolver.resolveHandle(handle) }
        await firstGate.waitUntilStarted()

        await resolver.invalidate(handle: "ALICE.EXAMPLE.COM")

        let secondWaiter = Task { try await resolver.resolveHandle(handle) }
        await secondGate.waitUntilStarted()
        let coalescedSecond = Task { try await resolver.resolveHandle(handle) }
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(dns.queries.count == 2)

        await secondGate.open()
        #expect(try await secondWaiter.value.didString() == bob)
        #expect(try await coalescedSecond.value.didString() == bob)

        await firstGate.open()
        #expect(try await firstWaiter.value.didString() == alice)

        #expect(try await resolver.resolveHandle(handle).didString() == bob)
        #expect(dns.queries.count == 2)
    }

    @Test("Overlapping clearCache() starts an independent second-generation DID fetch")
    func overlappingClearCacheStartsSecondGenerationDID() async throws {
        let http = MockIdentityHTTP()
        let firstGate = CoalescingTestGate()
        let secondGate = CoalescingTestGate()
        let attempt = Mutex(0)
        let staleDoc = aliceDocument(pds: "https://pre-clear.example.com")
        let freshDoc = aliceDocument(pds: "https://post-clear.example.com")

        http.on("plc.directory/\(alice)") { _ in
            let count = attempt.withLock { value -> Int in
                value += 1
                return value
            }
            if count == 1 {
                await firstGate.markStarted()
                try await firstGate.wait()
                return IdentityHTTPResponse(statusCode: 200, body: Data(staleDoc.utf8))
            }
            await secondGate.markStarted()
            try await secondGate.wait()
            return IdentityHTTPResponse(statusCode: 200, body: Data(freshDoc.utf8))
        }

        let resolver = IdentityResolver.forTesting(http: http, dns: MockIdentityDNS())
        let firstDID = Task { try await resolver.resolveDIDDocument(alice) }
        await firstGate.waitUntilStarted()

        await resolver.clearCache()

        let secondDID = Task { try await resolver.resolveDIDDocument(alice) }
        await secondGate.waitUntilStarted()
        #expect(http.requestCount(containing: "plc.directory/\(alice)") == 2)

        await secondGate.open()
        #expect(try await secondDID.value.pdsEndpoint?.absoluteString == "https://post-clear.example.com")

        await firstGate.open()
        #expect(try await firstDID.value.pdsEndpoint?.absoluteString == "https://pre-clear.example.com")

        #expect(try await resolver.resolveDIDDocument(alice).pdsEndpoint?.absoluteString == "https://post-clear.example.com")
        #expect(http.requestCount(containing: "plc.directory/\(alice)") == 2)
    }

    @Test("Overlapping clearCache() starts an independent second-generation handle fetch")
    func overlappingClearCacheStartsSecondGenerationHandle() async throws {
        let http = MockIdentityHTTP()
        let dns = GatedIdentityDNS()
        let firstGate = CoalescingTestGate()
        let secondGate = CoalescingTestGate()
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
                await firstGate.markStarted()
                try await firstGate.wait()
                return ["did=\(alice)"]
            }
            await secondGate.markStarted()
            try await secondGate.wait()
            return ["did=\(bob)"]
        }

        let resolver = IdentityResolver(options: .stubbed, cache: nil, httpTransport: http, dnsResolver: dns)
        let firstHandle = Task { try await resolver.resolveHandle(handle) }
        await firstGate.waitUntilStarted()

        await resolver.clearCache()

        let secondHandle = Task { try await resolver.resolveHandle(handle) }
        await secondGate.waitUntilStarted()
        #expect(dns.queries.count == 2)

        await secondGate.open()
        #expect(try await secondHandle.value.didString() == bob)

        await firstGate.open()
        #expect(try await firstHandle.value.didString() == alice)

        #expect(try await resolver.resolveHandle(handle).didString() == bob)
        #expect(dns.queries.count == 2)
    }
}
