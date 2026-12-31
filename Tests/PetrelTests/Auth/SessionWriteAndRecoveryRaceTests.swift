#if DEBUG
    import Foundation
    @testable import Petrel
    import Synchronization
    import Testing

    @Suite("Session Write and Recovery Race Tests", .serialized)
    struct SessionWriteAndRecoveryRaceTests {
        private func makeSession(did: String, suffix: String, createdAt: Date) -> Session {
            Session(
                accessToken: "access-\(suffix)",
                refreshToken: "refresh-\(suffix)",
                createdAt: createdAt,
                expiresIn: 3600,
                tokenType: .bearer,
                did: did
            )
        }

        private func makeAccount(did: String) throws -> Account {
            let pdsURL = try #require(URL(string: "https://pds.example"))
            return Account(did: did, handle: "alice.test", pdsURL: pdsURL)
        }

        private func expectPersistedSessionToken(
            _ expectedToken: String,
            for did: String,
            namespace: String,
            storage: KeychainStorage,
            backend: InMemorySecureStorage
        ) async throws {
            #expect(try await storage.getSession(for: did)?.accessToken == expectedToken)
            let persistedData = try #require(backend.peek(key: "session.\(did)", namespace: namespace))
            let persisted = try JSONDecoder().decode(Session.self, from: persistedData)
            #expect(persisted.accessToken == expectedToken)
        }

        @Test("saveAccountAndSession does not cache an older session under a newer writer's cache version")
        func saveAccountAndSessionDoesNotCacheOlderSessionUnderNewerVersion() async throws {
            let backend = InMemorySecureStorage()
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(backend)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.session.race.combined.\(UUID().uuidString)"
                let did = "did:plc:combinedsave"
                let storage = KeychainStorage(namespace: namespace)
                let now = Date()
                let account = try makeAccount(did: did)
                let olderSession = makeSession(did: did, suffix: "older", createdAt: now)
                let newerSession = makeSession(did: did, suffix: "newer", createdAt: now.addingTimeInterval(5))
                let newerData = try JSONEncoder().encode(newerSession)
                let sessionKey = "session.\(did)"
                let tempSessionKey = "session.temp.\(did)"

                // Interleave a newer write after Step 3 stored olderSession and Step 4 verified it,
                // right before saveAccountAndSession publishes into sessionCache.
                backend.beforeDelete = { key in
                    guard key == tempSessionKey else { return }
                    try? KeychainManager.store(key: sessionKey, value: newerData, namespace: namespace)
                }

                try await storage.saveAccountAndSession(account, session: olderSession, for: did)
                backend.beforeDelete = nil

                let observed = try await storage.getSession(for: did)
                #expect(observed?.accessToken == "access-newer")
            }
        }

        @Test("saveSession does not cache an older session under a newer writer's cache version")
        func saveSessionDoesNotCacheOlderSessionUnderNewerVersion() async throws {
            let backend = InMemorySecureStorage()
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(backend)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.session.race.sessiononly.\(UUID().uuidString)"
                let did = "did:plc:sessiononlysave"
                let storage = KeychainStorage(namespace: namespace)
                let now = Date()
                let olderSession = makeSession(did: did, suffix: "older", createdAt: now)
                let newerSession = makeSession(did: did, suffix: "newer", createdAt: now.addingTimeInterval(5))
                let newerData = try JSONEncoder().encode(newerSession)
                let sessionKey = "session.\(did)"
                let tempSessionKey = "session.temp.\(did)"

                backend.beforeDelete = { key in
                    guard key == tempSessionKey else { return }
                    try? KeychainManager.store(key: sessionKey, value: newerData, namespace: namespace)
                }

                try await storage.saveSession(olderSession, for: did)
                backend.beforeDelete = nil

                let observed = try await storage.getSession(for: did)
                #expect(observed?.accessToken == "access-newer")
            }
        }

        private func installRecoveryRaceObserver(
            on backend: InMemorySecureStorage,
            namespace: String,
            did: String,
            staleData: Data,
            signInData: Data
        ) -> @Sendable () -> Int {
            let stage = Mutex<Int>(0)
            let sessionKey = "session.\(did)"
            let tempKey = "session.temp.\(did)"
            let backupKey = "session.backup.\(did)"
            backend.setOperationObserver { op, key in
                guard op == .retrieve else { return }
                let transition = stage.withLock { current -> Int in
                    if current == 0, key == backupKey {
                        current = 1
                        return 1
                    }
                    if current == 1, key == tempKey {
                        current = 2
                        return 2
                    }
                    return 0
                }
                if transition == 1 {
                    backend.plant(key: tempKey, namespace: namespace, data: staleData)
                    KeychainManager.clearCache(forNamespace: namespace)
                } else if transition == 2 {
                    try? KeychainManager.store(key: sessionKey, value: signInData, namespace: namespace)
                }
            }
            return { stage.withLock { $0 } }
        }

        @Test("recoverSessionFromBackup rechecks primary and preserves a concurrent sign-in")
        func recoveryPreservesConcurrentSignIn() async throws {
            let backend = InMemorySecureStorage()
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(backend)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.session.race.recovery.\(UUID().uuidString)"
                let did = "did:plc:recoveryrace"
                let storage = KeychainStorage(namespace: namespace)
                let now = Date()
                let account = try makeAccount(did: did)
                let staleData = try JSONEncoder().encode(makeSession(did: did, suffix: "stale-temp", createdAt: now))
                let signInData = try JSONEncoder().encode(
                    makeSession(did: did, suffix: "concurrent-signin", createdAt: now.addingTimeInterval(10))
                )

                try await storage.saveAccount(account, for: did)
                try KeychainManager.store(key: "accountDIDs", value: JSONEncoder().encode([did]), namespace: namespace)

                let readStage = installRecoveryRaceObserver(
                    on: backend,
                    namespace: namespace,
                    did: did,
                    staleData: staleData,
                    signInData: signInData
                )
                let result = await storage.validateAndRepairAuthenticationState(authMode: .legacy)
                backend.setOperationObserver(nil)

                #expect(readStage() == 2)
                #expect(result.recoveredSessions.isEmpty)
                #expect(result.requiresReauth.isEmpty)
                try await expectPersistedSessionToken(
                    "access-concurrent-signin",
                    for: did,
                    namespace: namespace,
                    storage: storage,
                    backend: backend
                )
            }
        }

        @Test("getSession fallback promotion rechecks primary and preserves a concurrent sign-in")
        func getSessionFallbackPromotionPreservesConcurrentSignIn() async throws {
            let backend = InMemorySecureStorage()
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(backend)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.session.race.getsession.fallback.\(UUID().uuidString)"
                let did = "did:plc:getfallbackrace"
                let storage = KeychainStorage(namespace: namespace)
                let now = Date()
                let staleFallback = makeSession(did: did, suffix: "stale-temp", createdAt: now)
                let concurrentSignIn = makeSession(did: did, suffix: "concurrent-signin", createdAt: now.addingTimeInterval(10))
                let staleData = try JSONEncoder().encode(staleFallback)
                let signInData = try JSONEncoder().encode(concurrentSignIn)
                let sessionKey = "session.\(did)"
                let tempKey = "session.temp.\(did)"

                backend.plant(key: tempKey, namespace: namespace, data: staleData)
                backend.setOperationObserver { op, key in
                    guard op == .retrieve, key == tempKey else { return }
                    try? KeychainManager.store(key: sessionKey, value: signInData, namespace: namespace)
                }

                let returned = try await storage.getSession(for: did)
                backend.setOperationObserver(nil)

                #expect(returned?.accessToken == "access-concurrent-signin")
                try await expectPersistedSessionToken(
                    "access-concurrent-signin",
                    for: did,
                    namespace: namespace,
                    storage: storage,
                    backend: backend
                )
            }
        }

        @Test("getSession pending promotion rechecks primary and preserves a newer concurrent write")
        func getSessionPendingPromotionPreservesNewerPrimary() async throws {
            let backend = InMemorySecureStorage()
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(backend)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.session.race.getsession.pending.\(UUID().uuidString)"
                let did = "did:plc:getpendingrace"
                let storage = KeychainStorage(namespace: namespace)
                let now = Date()
                let initialPrimary = makeSession(did: did, suffix: "v1", createdAt: now)
                let stalePending = makeSession(did: did, suffix: "v2-pending", createdAt: now.addingTimeInterval(10))
                let newerPrimary = makeSession(did: did, suffix: "v3-primary", createdAt: now.addingTimeInterval(20))
                let sessionKey = "session.\(did)"
                let pendingKey = "session.pending.\(did)"

                try backend.plant(key: sessionKey, namespace: namespace, data: JSONEncoder().encode(initialPrimary))
                try backend.plant(key: pendingKey, namespace: namespace, data: JSONEncoder().encode(stalePending))
                let newerData = try JSONEncoder().encode(newerPrimary)

                backend.setOperationObserver { op, key in
                    guard op == .retrieve, key == pendingKey else { return }
                    try? KeychainManager.store(key: sessionKey, value: newerData, namespace: namespace)
                }

                let returned = try await storage.getSession(for: did)
                backend.setOperationObserver(nil)

                #expect(returned?.accessToken == "access-v3-primary")
                try await expectPersistedSessionToken(
                    "access-v3-primary",
                    for: did,
                    namespace: namespace,
                    storage: storage,
                    backend: backend
                )
            }
        }
    }
#endif
