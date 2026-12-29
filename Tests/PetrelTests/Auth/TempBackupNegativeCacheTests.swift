import Foundation
@testable import Petrel
import Testing

@Suite("Temp Backup Negative Cache", .serialized)
struct TempBackupNegativeCacheTests {
    @Test("Deleted temp and backup keys stay negatively cached and skip subsequent cleanupTemporaryFiles deletes")
    func deletedTempAndBackupKeysSkipSubsequentCleanupDeletes() async throws {
        let backend = CountingSecureStorage()
        try await withSerializedStorageOverrideTest {
            KeychainManager._setStorageOverride(backend)
            defer { KeychainManager._setStorageOverride(nil) }

            let namespace = "test.temp.negcache.\(UUID().uuidString)"
            let did = "did:plc:tempnegcache00000000000"
            let storage = KeychainStorage(namespace: namespace)
            try await storage.saveAccount(
                makeStartupTestAccount(did: did, handle: "temp.example"),
                for: did
            )
            try await storage.saveSession(makeStartupTestFreshSession(did: did), for: did)

            let tempAndBackupKeys = [
                "session.temp.\(did)",
                "account.temp.\(did)",
                "session.backup.\(did)",
                "account.backup.\(did)",
            ]
            for key in tempAndBackupKeys {
                try KeychainManager.store(key: key, value: Data("transient".utf8), namespace: namespace)
                #expect(!KeychainManager.isNegativelyCached(key: key, namespace: namespace))
                try KeychainManager.delete(key: key, namespace: namespace)
                #expect(KeychainManager.isNegativelyCached(key: key, namespace: namespace))
            }

            backend.resetCounts()
            _ = await storage.validateAndRepairAuthenticationState(authMode: .legacy)

            for key in tempAndBackupKeys {
                #expect(backend.deleteCount(key: key, namespace: namespace) == 0)
            }

            // Rewriting a temp/backup key clears its negative cache entry.
            let rewrittenKey = "session.temp.\(did)"
            try KeychainManager.store(key: rewrittenKey, value: Data("rewritten".utf8), namespace: namespace)
            #expect(!KeychainManager.isNegativelyCached(key: rewrittenKey, namespace: namespace))

            // Deleting live session and gatewaySession keys must not leave them negatively cached.
            for liveKey in ["session.\(did)", "gatewaySession.\(did)"] {
                try KeychainManager.store(key: liveKey, value: Data("live".utf8), namespace: namespace)
                try KeychainManager.delete(key: liveKey, namespace: namespace)
                #expect(!KeychainManager.isNegativelyCached(key: liveKey, namespace: namespace))
            }
        }
    }

    @Test("KeychainManager.delete does not mark key absent if a concurrent store lands before delete finishes")
    func deleteDoesNotMarkAbsentAfterConcurrentStore() async throws {
        let backend = DeleteRaceSecureStorage()
        try await withSerializedStorageOverrideTest {
            KeychainManager._setStorageOverride(backend)
            defer { KeychainManager._setStorageOverride(nil) }

            let namespace = "test.delete.race.\(UUID().uuidString)"
            let key = "session.temp.did:plc:deleterace000000000000"
            let initial = Data("initial".utf8)
            let concurrentValue = Data("concurrent-store".utf8)

            try KeychainManager.store(key: key, value: initial, namespace: namespace)
            backend.onAfterDelete = { deletedKey, deletedNamespace in
                guard deletedKey == key, deletedNamespace == namespace else { return }
                try? KeychainManager.store(key: key, value: concurrentValue, namespace: namespace)
            }

            try KeychainManager.delete(key: key, namespace: namespace)
            backend.onAfterDelete = nil

            #expect(!KeychainManager.isNegativelyCached(key: key, namespace: namespace))
            let retrieved = try KeychainManager.retrieve(key: key, namespace: namespace)
            #expect(retrieved == concurrentValue)
        }
    }
}

private final class DeleteRaceSecureStorage: SecureStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    var onAfterDelete: (@Sendable (String, String) -> Void)?

    func store(key: String, value: Data, namespace: String, accessGroup: String?) throws {
        lock.withLock { items["\(namespace)|\(accessGroup ?? "")|\(key)"] = value }
    }

    func retrieve(key: String, namespace: String, accessGroup: String?) throws -> Data {
        guard let data = lock.withLock({ items["\(namespace)|\(accessGroup ?? "")|\(key)"] }) else {
            throw KeychainError.itemRetrievalError(status: KeychainManager.itemNotFoundStatus)
        }
        return data
    }

    func delete(key: String, namespace: String, accessGroup: String?) throws {
        let hook: (@Sendable (String, String) -> Void)? = lock.withLock {
            items.removeValue(forKey: "\(namespace)|\(accessGroup ?? "")|\(key)")
            return onAfterDelete
        }
        hook?(key, namespace)
    }

    func deleteAll(namespace: String, accessGroup: String?) throws {
        let prefix = "\(namespace)|\(accessGroup ?? "")|"
        lock.withLock { items = items.filter { !$0.key.hasPrefix(prefix) } }
    }

    func storeDPoPKeyRepresentation(_: Data, keyTag _: String, accessGroup _: String?) throws {}

    func retrieveDPoPKeyRepresentation(keyTag _: String, accessGroup _: String?) throws -> Data {
        throw KeychainError.itemRetrievalError(status: KeychainManager.itemNotFoundStatus)
    }

    func deleteDPoPKey(keyTag _: String, accessGroup _: String?) throws {}
}
