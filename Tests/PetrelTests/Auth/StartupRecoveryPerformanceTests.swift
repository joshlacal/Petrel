import Foundation
@testable import Petrel
import Testing

@Suite("Startup Recovery Performance and Negative Cache", .serialized)
struct StartupRecoveryPerformanceTests {
    @Test("KeychainManager caches misses for session and gatewaySession prefixes, invalidates on store/delete, and respects bypassCache")
    func negativeCacheForSessionAndGatewayKeys() async throws {
        let backend = CountingSecureStorage()
        try await withSerializedStorageOverrideTest {
            KeychainManager._setStorageOverride(backend)
            defer { KeychainManager._setStorageOverride(nil) }

            let namespace = "test.negcache.\(UUID().uuidString)"
            let did = "did:plc:negcachetest000000000000"
            let keys = [
                "session.\(did)",
                "session.pending.\(did)",
                "session.temp.\(did)",
                "session.backup.\(did)",
                "gatewaySession.\(did)",
                "account.temp.\(did)",
                "account.backup.\(did)",
            ]

            for key in keys {
                try verifyNegativeCacheLifecycle(key: key, namespace: namespace, backend: backend)
            }
        }
    }

    @Test("Concurrent retrieve missing a session while store completes does not poison the negative cache")
    func concurrentRetrieveRacingStoreDoesNotPoisonNegativeCache() async throws {
        let backend = CountingSecureStorage()
        try await withSerializedStorageOverrideTest {
            KeychainManager._setStorageOverride(backend)
            defer { KeychainManager._setStorageOverride(nil) }

            let namespace = "test.negcache.race.\(UUID().uuidString)"
            let did = "did:plc:negcacherace000000000000"
            for key in ["session.\(did)", "gatewaySession.\(did)"] {
                let savedValue = Data("fresh-\(key)".utf8)
                backend.setRetrieveHook { hookedKey, hookedNamespace, callCount in
                    guard hookedKey == key, hookedNamespace == namespace, callCount == 1 else {
                        return
                    }
                    // Simulate sign-in storing the session after storage.retrieve missed
                    // but before retrieve records the negative-cache entry.
                    try? KeychainManager.store(key: key, value: savedValue, namespace: namespace)
                }

                #expect(throws: KeychainError.self) {
                    _ = try KeychainManager.retrieve(key: key, namespace: namespace)
                }
                backend.setRetrieveHook(nil)

                #expect(!KeychainManager.isNegativelyCached(key: key, namespace: namespace))
                let readBack = try KeychainManager.retrieve(key: key, namespace: namespace)
                #expect(readBack == savedValue)
            }
        }
    }

    @Test("Deferred background validation detects orphaned sessions and cleans existing temp/backup files while skipping negatively cached keys")
    func deferredValidationCleansOrphansAndTempFiles() async throws {
        let backend = CountingSecureStorage()
        try await withSerializedStorageOverrideTest {
            KeychainManager._setStorageOverride(backend)
            defer { KeychainManager._setStorageOverride(nil) }

            let namespace = "test.deferred.cleanup.\(UUID().uuidString)"
            let activeDID = "did:plc:active000000000000000000"
            let orphanDID = "did:plc:orphan000000000000000000"
            try await seedDeferredCleanupFixture(
                namespace: namespace,
                activeDID: activeDID,
                orphanDID: orphanDID
            )
            backend.resetCounts()

            let client = try await ATProtoClient(
                oauthConfig: makeStartupTestOAuthConfig(),
                namespace: namespace,
                authMode: .legacy
            )
            await client.waitForDeferredMaintenanceForTesting()

            #expect(!backend.hasItem(key: "session.\(orphanDID)", namespace: namespace))
            #expect(!backend.hasItem(key: "session.temp.\(activeDID)", namespace: namespace))
            #expect(!backend.hasItem(key: "account.backup.\(activeDID)", namespace: namespace))
            #expect(backend.deleteCount(key: "session.temp.\(activeDID)", namespace: namespace) == 1)
            #expect(backend.deleteCount(key: "account.backup.\(activeDID)", namespace: namespace) == 1)
            #expect(backend.deleteCount(key: "session.backup.\(activeDID)", namespace: namespace) == 0)
            #expect(backend.deleteCount(key: "account.temp.\(activeDID)", namespace: namespace) == 0)
            #expect(backend.retrievalCount(key: "gatewaySession.\(activeDID)", namespace: namespace) == 0)
            #expect(backend.totalDPoPRetrievals() == 0)
        }
    }

    @Test("Background validation skips deleting session if concurrent sign-in creates account before deletion")
    func backgroundValidationReChecksAccountBeforeDeletingOrphanSession() async throws {
        let backend = CountingSecureStorage()
        try await withSerializedStorageOverrideTest {
            KeychainManager._setStorageOverride(backend)
            defer { KeychainManager._setStorageOverride(nil) }

            let namespace = "test.orphan.race.\(UUID().uuidString)"
            let did = "did:plc:signinrace00000000000000"
            let storage = KeychainStorage(namespace: namespace)
            let session = makeStartupTestFreshSession(did: did)
            let account = makeStartupTestAccount(did: did, handle: "signin.example")

            try await storage.saveSession(session, for: did)
            let didListData = try JSONEncoder().encode([did])
            try KeychainManager.store(key: "accountDIDs", value: didListData, namespace: namespace)
            KeychainManager.clearCache(forNamespace: namespace)

            let encodedAccount = try JSONEncoder().encode(account)
            backend.setRetrieveHook { hookedKey, hookedNamespace, callCount in
                guard hookedKey == "account.\(did)", hookedNamespace == namespace, callCount == 1 else {
                    return
                }
                // Initial account read missed; simulate concurrent sign-in persisting the account
                // before validateAndRepairAuthenticationState deletes the session.
                try? KeychainManager.store(
                    key: "account.\(did)",
                    value: encodedAccount,
                    namespace: namespace
                )
            }

            let result = await storage.validateAndRepairAuthenticationState(authMode: .legacy)
            backend.setRetrieveHook(nil)

            #expect(result.cleanedOrphanedSessions.isEmpty)
            #expect(backend.hasItem(key: "session.\(did)", namespace: namespace))
            #expect(try await storage.getSession(for: did)?.accessToken == session.accessToken)
        }
    }

    @Test("AccountManager skips clearing session if concurrent sign-in persists account before cleanup")
    func accountManagerReChecksAccountBeforeDeletingSession() async throws {
        let backend = CountingSecureStorage()
        try await withSerializedStorageOverrideTest {
            KeychainManager._setStorageOverride(backend)
            defer { KeychainManager._setStorageOverride(nil) }

            let namespace = "test.acctmgr.race.\(UUID().uuidString)"
            let did = "did:plc:acctmgrrace0000000000000"
            let storage = KeychainStorage(namespace: namespace)
            let session = makeStartupTestFreshSession(did: did)
            let account = makeStartupTestAccount(did: did, handle: "racing.example")

            try await storage.saveCurrentDID(did)
            try await storage.saveSession(session, for: did)
            KeychainManager.clearCache(forNamespace: namespace)

            let encodedAccount = try JSONEncoder().encode(account)
            backend.setRetrieveHook { hookedKey, hookedNamespace, callCount in
                guard hookedKey == "account.\(did)", hookedNamespace == namespace, callCount == 1 else {
                    return
                }
                // First account read in performStartupRecovery misses; sign-in finishes immediately after.
                try? KeychainManager.store(
                    key: "account.\(did)",
                    value: encodedAccount,
                    namespace: namespace
                )
            }

            _ = await AccountManager(storage: storage, authMode: .legacy)
            backend.setRetrieveHook(nil)

            #expect(backend.hasItem(key: "session.\(did)", namespace: namespace))
            #expect(try await storage.getSession(for: did)?.accessToken == session.accessToken)
        }
    }

    @Test("Mode-aware validateAndRepairAuthenticationState skips irrelevant session types")
    func modeAwareValidationSkipsIrrelevantSessions() async throws {
        let backend = CountingSecureStorage()
        try await withSerializedStorageOverrideTest {
            KeychainManager._setStorageOverride(backend)
            defer { KeychainManager._setStorageOverride(nil) }

            let namespace = "test.modeaware.validation.\(UUID().uuidString)"
            let did = "did:plc:gatewayonly000000000000"
            let storage = KeychainStorage(namespace: namespace)
            try await storage.saveAccount(makeStartupTestAccount(did: did, handle: "gw.example"), for: did)
            try await storage.saveGatewaySession("gw-session-token", for: did)

            KeychainManager.clearCache(forNamespace: namespace)
            backend.resetCounts()

            let result = await storage.validateAndRepairAuthenticationState(
                authMode: .gateway(makeStartupTestGatewayConfig())
            )
            #expect(!result.hasIssues)
            #expect(backend.retrievalCount(key: "session.\(did)", namespace: namespace) == 0)
            #expect(backend.retrievalCount(key: "session.pending.\(did)", namespace: namespace) == 0)
            #expect(backend.retrievalCount(key: "session.temp.\(did)", namespace: namespace) == 0)
            #expect(backend.retrievalCount(key: "session.backup.\(did)", namespace: namespace) == 0)
        }
    }

    private func verifyNegativeCacheLifecycle(
        key: String,
        namespace: String,
        backend: CountingSecureStorage
    ) throws {
        #expect(throws: KeychainError.self) {
            _ = try KeychainManager.retrieve(key: key, namespace: namespace)
        }
        #expect(KeychainManager.isNegativelyCached(key: key, namespace: namespace))

        #expect(throws: KeychainError.self) {
            _ = try KeychainManager.retrieve(key: key, namespace: namespace)
        }
        #expect(backend.retrievalCount(key: key, namespace: namespace) == 1)

        let externalPayload = Data("external-\(key)".utf8)
        backend.plant(key: key, value: externalPayload, namespace: namespace)

        let bypassed = try KeychainManager.retrieve(
            key: key,
            namespace: namespace,
            bypassCache: true
        )
        #expect(bypassed == externalPayload)
        #expect(backend.retrievalCount(key: key, namespace: namespace) == 2)
        #expect(!KeychainManager.isNegativelyCached(key: key, namespace: namespace))

        try KeychainManager.delete(key: key, namespace: namespace)
        let isTempOrBackup = key.hasPrefix("session.temp.")
            || key.hasPrefix("account.temp.")
            || key.hasPrefix("session.backup.")
            || key.hasPrefix("account.backup.")
        #expect(KeychainManager.isNegativelyCached(key: key, namespace: namespace) == isTempOrBackup)

        if !isTempOrBackup {
            #expect(throws: KeychainError.self) {
                _ = try KeychainManager.retrieve(key: key, namespace: namespace)
            }
            #expect(KeychainManager.isNegativelyCached(key: key, namespace: namespace))
        }

        let storedPayload = Data("stored-\(key)".utf8)
        try KeychainManager.store(key: key, value: storedPayload, namespace: namespace)
        #expect(!KeychainManager.isNegativelyCached(key: key, namespace: namespace))
        let readBack = try KeychainManager.retrieve(key: key, namespace: namespace)
        #expect(readBack == storedPayload)
    }

    private func seedDeferredCleanupFixture(
        namespace: String,
        activeDID: String,
        orphanDID: String
    ) async throws {
        let storage = KeychainStorage(namespace: namespace)
        try await storage.saveAccount(
            makeStartupTestAccount(did: activeDID, handle: "active.example"),
            for: activeDID
        )
        try await storage.saveSession(makeStartupTestFreshSession(did: activeDID), for: activeDID)
        try await storage.saveCurrentDID(activeDID)

        try await storage.saveSession(makeStartupTestFreshSession(did: orphanDID), for: orphanDID)
        let didListData = try JSONEncoder().encode([activeDID, orphanDID])
        try KeychainManager.store(key: "accountDIDs", value: didListData, namespace: namespace)

        try KeychainManager.store(
            key: "session.temp.\(activeDID)",
            value: Data("stale-temp".utf8),
            namespace: namespace
        )
        try KeychainManager.store(
            key: "account.backup.\(activeDID)",
            value: Data("stale-backup".utf8),
            namespace: namespace
        )

        KeychainManager.clearCache(forNamespace: namespace)
        _ = try? KeychainManager.retrieve(key: "session.backup.\(activeDID)", namespace: namespace)
        _ = try? KeychainManager.retrieve(key: "account.temp.\(activeDID)", namespace: namespace)
        #expect(KeychainManager.isNegativelyCached(key: "session.backup.\(activeDID)", namespace: namespace))
        #expect(KeychainManager.isNegativelyCached(key: "account.temp.\(activeDID)", namespace: namespace))
    }
}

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
}
