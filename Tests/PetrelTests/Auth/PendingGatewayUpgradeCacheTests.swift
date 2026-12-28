import Foundation
@testable import Petrel
import Testing

private func withPendingUpgradeBackend<T>(
    _ backend: InMemorySecureStorage,
    _ body: () async throws -> T
) async rethrows -> T {
    try await withSerializedStorageOverrideTest {
        KeychainManager._setStorageOverride(backend)
        defer { KeychainManager._setStorageOverride(nil) }
        return try await body()
    }
}

private final class GroupCountingSecureStorage: SecureStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var retrievalCounts: [String: Int] = [:]
    var failRetrieveMatching: (@Sendable (String) -> Bool)?

    private func fullKey(_ key: String, _ namespace: String, _ accessGroup: String?) -> String {
        "\(namespace)|\(accessGroup ?? "")|\(key)"
    }

    func retrievalCount(key: String, namespace: String, accessGroup: String?) -> Int {
        lock.withLock {
            retrievalCounts[fullKey(key, namespace, accessGroup)] ?? 0
        }
    }

    func store(key: String, value: Data, namespace: String, accessGroup: String?) throws {
        lock.withLock {
            items[fullKey(key, namespace, accessGroup)] = value
        }
    }

    func retrieve(key: String, namespace: String, accessGroup: String?) throws -> Data {
        let shouldFail: Bool = lock.withLock {
            retrievalCounts[fullKey(key, namespace, accessGroup), default: 0] += 1
            return failRetrieveMatching?(key) ?? false
        }
        if shouldFail {
            throw KeychainError.itemRetrievalError(status: -25308)
        }
        let data = lock.withLock { items[fullKey(key, namespace, accessGroup)] }
        guard let data else {
            throw KeychainError.itemRetrievalError(status: KeychainManager.itemNotFoundStatus)
        }
        return data
    }

    func delete(key: String, namespace: String, accessGroup: String?) throws {
        _ = lock.withLock {
            items.removeValue(forKey: fullKey(key, namespace, accessGroup))
        }
    }

    func deleteAll(namespace: String, accessGroup: String?) throws {
        let prefix = "\(namespace)|\(accessGroup ?? "")|"
        lock.withLock {
            items = items.filter { !$0.key.hasPrefix(prefix) }
        }
    }

    func storeDPoPKeyRepresentation(_: Data, keyTag _: String, accessGroup _: String?) throws {}
    func retrieveDPoPKeyRepresentation(keyTag _: String, accessGroup _: String?) throws -> Data {
        throw KeychainError.itemRetrievalError(status: KeychainManager.itemNotFoundStatus)
    }
    func deleteDPoPKey(keyTag _: String, accessGroup _: String?) throws {}
}

@Suite("Pending Gateway Upgrade Cache", .serialized)
struct PendingGatewayUpgradeCacheTests {
    @Test("Repeated steady-state misses hit backend once and writes/deletes update cache immediately")
    func steadyStateMissesAndMutations() async throws {
        let backend = InMemorySecureStorage()
        try await withPendingUpgradeBackend(backend) {
            let namespace = "test.pending.cache.steady.\(UUID().uuidString)"
            let did = "did:plc:pendingcachesteady"
            let storage = KeychainStorage(namespace: namespace)
            let key = "pendingGatewayUpgrade.\(did)"

            // First miss hits backend; subsequent misses serve from cache
            let miss1 = try await storage.getPendingGatewayUpgradeData(for: did)
            let miss2 = try await storage.getPendingGatewayUpgradeData(for: did)
            let miss3 = try await storage.getPendingGatewayUpgradeData(for: did)
            #expect(miss1 == nil)
            #expect(miss2 == nil)
            #expect(miss3 == nil)
            #expect(backend.retrievals(key: key, namespace: namespace) == 1)

            // Writing immediately updates cache without stale negative hits
            let payload1 = Data("{\"step\":1}".utf8)
            try await storage.savePendingGatewayUpgradeData(payload1, for: did)
            let hit1 = try await storage.getPendingGatewayUpgradeData(for: did)
            let hit2 = try await storage.getPendingGatewayUpgradeData(for: did)
            #expect(hit1 == payload1)
            #expect(hit2 == payload1)
            #expect(backend.retrievals(key: key, namespace: namespace) == 1)

            // Deleting immediately evicts positive cache and caches absence
            try await storage.deletePendingGatewayUpgradeData(for: did)
            let afterDelete1 = try await storage.getPendingGatewayUpgradeData(for: did)
            let afterDelete2 = try await storage.getPendingGatewayUpgradeData(for: did)
            #expect(afterDelete1 == nil)
            #expect(afterDelete2 == nil)
            #expect(backend.retrievals(key: key, namespace: namespace) == 1)
        }
    }

    @Test("invalidateGatewaySessionCache, AccountMutationHub bump, and bypassCache force fresh reads")
    func invalidationAndAuthoritativeBypass() async throws {
        let backend = InMemorySecureStorage()
        try await withPendingUpgradeBackend(backend) {
            let namespace = "test.pending.cache.invalidate.\(UUID().uuidString)"
            let did = "did:plc:pendingcacheinvalidate"
            let storage = KeychainStorage(namespace: namespace)
            let key = "pendingGatewayUpgrade.\(did)"

            // Populate negative cache
            let initial = try await storage.getPendingGatewayUpgradeData(for: did)
            #expect(initial == nil)
            #expect(backend.retrievals(key: key, namespace: namespace) == 1)

            // Plant data directly in backend (simulating external process write)
            let externalPayload = Data("{\"external\":true}".utf8)
            backend.plant(key: key, namespace: namespace, data: externalPayload)

            // Cached read still sees nil until invalidated or bypassed
            let stillCached = try await storage.getPendingGatewayUpgradeData(for: did)
            #expect(stillCached == nil)
            #expect(backend.retrievals(key: key, namespace: namespace) == 1)

            // Authoritative recovery read bypasses both KeychainStorage and KeychainManager caches
            let authoritative = try await storage.getPendingGatewayUpgradeData(for: did, bypassCache: true)
            #expect(authoritative == externalPayload)
            #expect(backend.retrievals(key: key, namespace: namespace) == 2)

            // AccountMutationHub generation bump invalidates KeychainStorage cache
            let scopeDID = await storage.accountScopeDID(for: did)
            let updatedPayload = Data("{\"external\":2}".utf8)
            backend.plant(key: key, namespace: namespace, data: updatedPayload)
            KeychainManager.clearCache(forNamespace: namespace)
            AccountMutationHub.shared.bumpGeneration(for: scopeDID)

            let afterGenBump = try await storage.getPendingGatewayUpgradeData(for: did)
            #expect(afterGenBump == updatedPayload)
            #expect(backend.retrievals(key: key, namespace: namespace) == 3)

            // invalidateGatewaySessionCache invalidates pendingGatewayUpgrade cache too
            let finalPayload = Data("{\"external\":3}".utf8)
            backend.plant(key: key, namespace: namespace, data: finalPayload)
            KeychainManager.clearCache(forNamespace: namespace)
            await storage.invalidateGatewaySessionCache(for: did)

            let afterInvalidate = try await storage.getPendingGatewayUpgradeData(for: did)
            #expect(afterInvalidate == finalPayload)
            #expect(backend.retrievals(key: key, namespace: namespace) == 4)
        }
    }

    @Test("Non-not-found errors propagate without populating negative cache")
    func nonNotFoundErrorsAreNotNegativeCached() async throws {
        let backend = InMemorySecureStorage()
        try await withPendingUpgradeBackend(backend) {
            let namespace = "test.pending.cache.failclosed.\(UUID().uuidString)"
            let did = "did:plc:pendingcachefailclosed"
            let storage = KeychainStorage(namespace: namespace)
            let key = "pendingGatewayUpgrade.\(did)"
            let payload = Data("{\"live\":true}".utf8)
            backend.plant(key: key, namespace: namespace, data: payload)

            // Simulate locked keychain (-25308)
            backend.failRetrieveMatching = { $0 == key }
            await #expect(throws: (any Error).self) {
                try await storage.getPendingGatewayUpgradeData(for: did)
            }
            #expect(backend.retrievals(key: key, namespace: namespace) == 1)

            // Second call while still locked must hit backend again (never negative-cached)
            await #expect(throws: (any Error).self) {
                try await storage.getPendingGatewayUpgradeData(for: did)
            }
            #expect(backend.retrievals(key: key, namespace: namespace) == 2)

            // Once unlocked, next read succeeds and returns stored payload
            backend.failRetrieveMatching = nil
            let recovered = try await storage.getPendingGatewayUpgradeData(for: did)
            #expect(recovered == payload)
            #expect(backend.retrievals(key: key, namespace: namespace) == 3)
        }
    }

    @Test("KeychainManager negative cache for pendingGatewayUpgrade is scoped by (namespace, accessGroup, key) and cleared on store/delete/clearCache")
    func keychainManagerNegativeCacheIsolationAndClearing() async throws {
        let backend = GroupCountingSecureStorage()
        try await withSerializedStorageOverrideTest {
            KeychainManager._setStorageOverride(backend)
            defer { KeychainManager._setStorageOverride(nil) }

            let nsA = "test.km.neg.a.\(UUID().uuidString)"
            let nsB = "test.km.neg.b.\(UUID().uuidString)"
            let key = "pendingGatewayUpgrade.did:plc:scoped"
            let group1 = "group.test.one"
            let group2 = "group.test.two"

            // Store in (nsA, group2) and (nsB, group1) only
            let valGroup2 = Data("group2".utf8)
            let valNsB = Data("nsB".utf8)
            try backend.store(key: key, value: valGroup2, namespace: nsA, accessGroup: group2)
            try backend.store(key: key, value: valNsB, namespace: nsB, accessGroup: group1)

            // Miss in (nsA, group1) populates negative cache for (nsA, group1, key) only
            #expect(throws: (any Error).self) {
                try KeychainManager.retrieve(key: key, namespace: nsA, accessGroup: group1)
            }
            #expect(throws: (any Error).self) {
                try KeychainManager.retrieve(key: key, namespace: nsA, accessGroup: group1)
            }
            #expect(backend.retrievalCount(key: key, namespace: nsA, accessGroup: group1) == 1)

            // Different accessGroup and different namespace are unaffected
            let readGroup2 = try KeychainManager.retrieve(key: key, namespace: nsA, accessGroup: group2)
            let readNsB = try KeychainManager.retrieve(key: key, namespace: nsB, accessGroup: group1)
            #expect(readGroup2 == valGroup2)
            #expect(readNsB == valNsB)

            // clearCache(forNamespace: nsA) clears negative entry for nsA
            KeychainManager.clearCache(forNamespace: nsA)
            #expect(throws: (any Error).self) {
                try KeychainManager.retrieve(key: key, namespace: nsA, accessGroup: group1)
            }
            #expect(backend.retrievalCount(key: key, namespace: nsA, accessGroup: group1) == 2)

            // store clears negative entry immediately
            let valGroup1 = Data("group1".utf8)
            try KeychainManager.store(key: key, value: valGroup1, namespace: nsA, accessGroup: group1)
            let readGroup1 = try KeychainManager.retrieve(key: key, namespace: nsA, accessGroup: group1)
            #expect(readGroup1 == valGroup1)

            // delete clears both positive and negative cache entries for pendingGatewayUpgrade.
            // Other suites call `KeychainManager.clearCache()`, which also drops the entry
            // stored above, so only the read that follows the delete can be counted exactly.
            try KeychainManager.delete(key: key, namespace: nsA, accessGroup: group1)
            let beforeDeletedRead = backend.retrievalCount(key: key, namespace: nsA, accessGroup: group1)
            #expect(throws: (any Error).self) {
                try KeychainManager.retrieve(key: key, namespace: nsA, accessGroup: group1)
            }
            #expect(
                backend.retrievalCount(key: key, namespace: nsA, accessGroup: group1)
                    == beforeDeletedRead + 1)
        }
    }
}
