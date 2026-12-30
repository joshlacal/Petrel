import Foundation
@testable import Petrel
import Testing

private actor NonCancellableGate {
    private var started = false
    private var opened = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func suspend() async {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        guard !opened else { return }
        await withCheckedContinuation { continuation in
            openWaiters.append(continuation)
        }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func open() {
        opened = true
        let waiters = openWaiters
        openWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

private actor DelayedIdentityCache: IdentityCache {
    private var documents: [String: IdentityCacheEntry<DIDDocument>] = [:]
    private var handles: [String: IdentityCacheEntry<String>] = [:]
    private var didReadCounts: [String: Int] = [:]
    private var handleReadCounts: [String: Int] = [:]
    private var didReadGates: [String: [NonCancellableGate]] = [:]
    private var handleReadGates: [String: [NonCancellableGate]] = [:]
    private var forcedMissDIDs: Set<String> = []

    func delayDIDRead(for did: String, gate: NonCancellableGate) {
        didReadGates[did, default: []].append(gate)
    }

    func delayHandleRead(for handle: String, gate: NonCancellableGate) {
        handleReadGates[handle, default: []].append(gate)
    }

    func forceMissForDID(_ did: String) {
        forcedMissDIDs.insert(did)
    }

    func didReadCount(for did: String) -> Int {
        didReadCounts[did, default: 0]
    }

    func handleReadCount(for handle: String) -> Int {
        handleReadCounts[handle, default: 0]
    }

    func didDocument(for did: String) async -> IdentityCacheEntry<DIDDocument>? {
        didReadCounts[did, default: 0] += 1
        let snapshot = forcedMissDIDs.contains(did) ? nil : documents[did]
        if var gates = didReadGates[did], !gates.isEmpty {
            let gate = gates.removeFirst()
            didReadGates[did] = gates.isEmpty ? nil : gates
            await gate.suspend()
        }
        return snapshot
    }

    func setDIDDocument(_ document: DIDDocument, for did: String, storedAt: Date) async {
        documents[did] = IdentityCacheEntry(value: document, storedAt: storedAt)
    }

    func removeDIDDocument(for did: String) async {
        documents[did] = nil
    }

    func did(forHandle handle: String) async -> IdentityCacheEntry<String>? {
        handleReadCounts[handle, default: 0] += 1
        let snapshot = handles[handle]
        if var gates = handleReadGates[handle], !gates.isEmpty {
            let gate = gates.removeFirst()
            handleReadGates[handle] = gates.isEmpty ? nil : gates
            await gate.suspend()
        }
        return snapshot
    }

    func setDID(_ did: String, forHandle handle: String, storedAt: Date) async {
        handles[handle] = IdentityCacheEntry(value: did, storedAt: storedAt)
    }

    func removeHandle(_ handle: String) async {
        handles[handle] = nil
    }

    func removeAll() async {
        documents.removeAll()
        handles.removeAll()
    }
}

@Suite("IdentityResolver: cache-read progress and cancellation")
struct DIDResolutionCoalescingProgressTests {
    private let alice = "did:plc:z72i7hdynmk6r22z27h6tvur"
    private let bob = "did:plc:ragtjsm2j2vknwkz3zp4oxrd"
    private let aliceHandle = "alice.example.com"
    private let bobHandle = "bob.example.com"

    @Test("Table tracks cache writes per key and cleans up after active reads complete")
    func tableTracksPerKeyCacheWrites() {
        var table = IdentityInFlightTable<String>()
        let aliceToken1 = table.beginCacheRead(for: alice)
        table.recordCacheWrite(for: bob)
        let changedAfterUnrelated = table.endCacheRead(for: alice, token: aliceToken1)
        #expect(!changedAfterUnrelated)

        let reader1 = table.beginCacheRead(for: alice)
        table.recordCacheWrite(for: alice)
        let reader2 = table.beginCacheRead(for: alice)
        let reader1Changed = table.endCacheRead(for: alice, token: reader1)
        let reader2Changed = table.endCacheRead(for: alice, token: reader2)
        #expect(reader1Changed)
        #expect(!reader2Changed)

        let cleanToken = table.beginCacheRead(for: alice)
        let cleanChanged = table.endCacheRead(for: alice, token: cleanToken)
        #expect(!cleanChanged)
    }

    @Test("Unrelated DID writes during a delayed cache read do not retry the cold DID lookup")
    func unrelatedDIDWritesDoNotRetryDelayedRead() async throws {
        let http = MockIdentityHTTP()
        http.on("plc.directory/\(alice)", body: IdentityFixtures.document(did: alice, handles: [aliceHandle]))
        http.on("plc.directory/\(bob)", body: IdentityFixtures.document(did: bob, handles: [bobHandle]))

        let cache = DelayedIdentityCache()
        let gate = NonCancellableGate()
        await cache.delayDIDRead(for: alice, gate: gate)

        let resolver = IdentityResolver(options: .stubbed, cache: cache, httpTransport: http, dnsResolver: MockIdentityDNS())
        let aliceTask = Task { try await resolver.resolveDIDDocument(alice) }
        await gate.waitUntilStarted()

        for _ in 0 ..< 5 {
            _ = try await resolver.resolveDIDDocument(bob, forceRefresh: true)
        }

        await gate.open()
        let doc = try await aliceTask.value
        #expect(doc.id == alice)
        #expect(await cache.didReadCount(for: alice) == 1)
        #expect(http.requestCount(containing: "plc.directory/\(alice)") == 1)
    }

    @Test("Cancelled DID lookup during a delayed cache read stops without retrying or fetching")
    func cancelledDIDLookupDuringDelayedReadStopsImmediately() async throws {
        let http = MockIdentityHTTP()
        http.on("plc.directory/\(alice)", body: IdentityFixtures.document(did: alice, handles: [aliceHandle]))
        http.on("plc.directory/\(bob)", body: IdentityFixtures.document(did: bob, handles: [bobHandle]))

        let cache = DelayedIdentityCache()
        let gate = NonCancellableGate()
        await cache.delayDIDRead(for: alice, gate: gate)

        let resolver = IdentityResolver(options: .stubbed, cache: cache, httpTransport: http, dnsResolver: MockIdentityDNS())
        let aliceTask = Task { try await resolver.resolveDIDDocument(alice) }
        await gate.waitUntilStarted()

        for _ in 0 ..< 5 {
            _ = try await resolver.resolveDIDDocument(bob, forceRefresh: true)
        }

        aliceTask.cancel()
        await gate.open()

        await #expect(throws: CancellationError.self) { try await aliceTask.value }
        #expect(await cache.didReadCount(for: alice) == 1)
        #expect(http.requestCount(containing: "plc.directory/\(alice)") == 0)
    }

    @Test("Unrelated handle writes during a delayed cache read do not retry the cold handle lookup")
    func unrelatedHandleWritesDoNotRetryDelayedRead() async throws {
        let http = MockIdentityHTTP()
        let dns = MockIdentityDNS()
        http.on("plc.directory/\(alice)", body: IdentityFixtures.document(did: alice, handles: [aliceHandle]))
        http.on("plc.directory/\(bob)", body: IdentityFixtures.document(did: bob, handles: [bobHandle]))
        http.on("\(aliceHandle)/.well-known/atproto-did", status: 404, body: "")
        http.on("\(bobHandle)/.well-known/atproto-did", status: 404, body: "")
        dns.set("_atproto.\(aliceHandle)", ["did=\(alice)"])
        dns.set("_atproto.\(bobHandle)", ["did=\(bob)"])

        let cache = DelayedIdentityCache()
        let gate = NonCancellableGate()
        await cache.delayHandleRead(for: aliceHandle, gate: gate)

        let resolver = IdentityResolver(options: .stubbed, cache: cache, httpTransport: http, dnsResolver: dns)
        let aliceTask = Task { try await resolver.resolveHandle(aliceHandle) }
        await gate.waitUntilStarted()

        for _ in 0 ..< 5 {
            _ = try await resolver.resolveHandle(bobHandle, forceRefresh: true)
        }

        await gate.open()
        let resolvedDID = try await aliceTask.value
        #expect(resolvedDID.didString() == alice)
        #expect(await cache.handleReadCount(for: aliceHandle) == 1)
        #expect(dns.queries.filter { $0 == "_atproto.\(aliceHandle)" }.count == 1)
    }

    @Test("Cancelled handle lookup during a delayed cache read stops without retrying or fetching")
    func cancelledHandleLookupDuringDelayedReadStopsImmediately() async throws {
        let http = MockIdentityHTTP()
        let dns = MockIdentityDNS()
        http.on("plc.directory/\(alice)", body: IdentityFixtures.document(did: alice, handles: [aliceHandle]))
        http.on("plc.directory/\(bob)", body: IdentityFixtures.document(did: bob, handles: [bobHandle]))
        http.on("\(aliceHandle)/.well-known/atproto-did", status: 404, body: "")
        http.on("\(bobHandle)/.well-known/atproto-did", status: 404, body: "")
        dns.set("_atproto.\(aliceHandle)", ["did=\(alice)"])
        dns.set("_atproto.\(bobHandle)", ["did=\(bob)"])

        let cache = DelayedIdentityCache()
        let gate = NonCancellableGate()
        await cache.delayHandleRead(for: aliceHandle, gate: gate)

        let resolver = IdentityResolver(options: .stubbed, cache: cache, httpTransport: http, dnsResolver: dns)
        let aliceTask = Task { try await resolver.resolveHandle(aliceHandle) }
        await gate.waitUntilStarted()

        for _ in 0 ..< 5 {
            _ = try await resolver.resolveHandle(bobHandle, forceRefresh: true)
        }

        aliceTask.cancel()
        await gate.open()

        await #expect(throws: CancellationError.self) { try await aliceTask.value }
        #expect(await cache.handleReadCount(for: aliceHandle) == 1)
        #expect(dns.queries.filter { $0 == "_atproto.\(aliceHandle)" }.isEmpty)
        #expect(http.requestCount(containing: "plc.directory/\(alice)") == 0)
    }

    @Test("Same-key write during a delayed DID read rechecks cache once and avoids a duplicate fetch")
    func sameKeyWriteDuringDelayedDIDReadRechecksCacheOnce() async throws {
        let http = MockIdentityHTTP()
        http.on("plc.directory/\(alice)", body: IdentityFixtures.document(did: alice, handles: [aliceHandle]))

        let cache = DelayedIdentityCache()
        let gate = NonCancellableGate()
        await cache.delayDIDRead(for: alice, gate: gate)

        let resolver = IdentityResolver(options: .stubbed, cache: cache, httpTransport: http, dnsResolver: MockIdentityDNS())
        let aliceTask = Task { try await resolver.resolveDIDDocument(alice) }
        await gate.waitUntilStarted()

        _ = try await resolver.resolveDIDDocument(alice, forceRefresh: true)
        await gate.open()

        let doc = try await aliceTask.value
        #expect(doc.id == alice)
        #expect(await cache.didReadCount(for: alice) == 2)
        #expect(http.requestCount(containing: "plc.directory/\(alice)") == 1)
    }

    @Test("Repeated same-key writes against persistent cache misses are bounded to one recheck")
    func repeatedSameKeyWritesAreBoundedToOneRecheck() async throws {
        let http = MockIdentityHTTP()
        http.on("plc.directory/\(alice)", body: IdentityFixtures.document(did: alice, handles: [aliceHandle]))

        let cache = DelayedIdentityCache()
        await cache.forceMissForDID(alice)
        let firstGate = NonCancellableGate()
        let secondGate = NonCancellableGate()
        await cache.delayDIDRead(for: alice, gate: firstGate)
        await cache.delayDIDRead(for: alice, gate: secondGate)

        let resolver = IdentityResolver(options: .stubbed, cache: cache, httpTransport: http, dnsResolver: MockIdentityDNS())
        let aliceTask = Task { try await resolver.resolveDIDDocument(alice) }

        await firstGate.waitUntilStarted()
        _ = try await resolver.resolveDIDDocument(alice, forceRefresh: true)
        await firstGate.open()

        await secondGate.waitUntilStarted()
        _ = try await resolver.resolveDIDDocument(alice, forceRefresh: true)
        await secondGate.open()

        let doc = try await aliceTask.value
        #expect(doc.id == alice)
        #expect(await cache.didReadCount(for: alice) == 2)
        #expect(http.requestCount(containing: "plc.directory/\(alice)") == 3)
    }

    @Test("Cancelled DID lookup during a same-key write skips the bounded recheck")
    func cancelledDIDLookupDuringSameKeyWriteSkipsRecheck() async throws {
        let http = MockIdentityHTTP()
        http.on("plc.directory/\(alice)", body: IdentityFixtures.document(did: alice, handles: [aliceHandle]))

        let cache = DelayedIdentityCache()
        let gate = NonCancellableGate()
        await cache.delayDIDRead(for: alice, gate: gate)

        let resolver = IdentityResolver(options: .stubbed, cache: cache, httpTransport: http, dnsResolver: MockIdentityDNS())
        let aliceTask = Task { try await resolver.resolveDIDDocument(alice) }
        await gate.waitUntilStarted()

        _ = try await resolver.resolveDIDDocument(alice, forceRefresh: true)
        aliceTask.cancel()
        await gate.open()

        await #expect(throws: CancellationError.self) { try await aliceTask.value }
        #expect(await cache.didReadCount(for: alice) == 1)
        #expect(http.requestCount(containing: "plc.directory/\(alice)") == 1)
    }
}
