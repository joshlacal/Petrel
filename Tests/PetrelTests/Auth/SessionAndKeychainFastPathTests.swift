#if DEBUG
    import Foundation
    @testable import Petrel
    import Testing

    @Suite("Session and Keychain Fast Path Tests", .serialized)
    struct SessionAndKeychainFastPathTests {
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

        @Test("KeychainStorage caches decoded Session and invalidates on writes, deletes, and bypassCache")
        func keychainStorageSessionCacheHitsInvalidatesAndBypasses() async throws {
            let backend = InMemorySecureStorage()
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(backend)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.session.cache.\(UUID().uuidString)"
                let did = "did:plc:sessioncache"
                let storage = KeychainStorage(namespace: namespace)
                let sessionKey = "session.\(did)"
                let now = Date()

                try await storage.saveSession(makeSession(did: did, suffix: "1", createdAt: now), for: did)
                let retrievalsAfterSave = backend.retrievals(key: sessionKey, namespace: namespace)

                let read1 = try await storage.getSession(for: did)
                let read2 = try await storage.getSession(for: did)
                #expect(read1?.accessToken == "access-1")
                #expect(read2?.accessToken == "access-1")
                #expect(backend.retrievals(key: sessionKey, namespace: namespace) == retrievalsAfterSave)

                // Simulate external cross-process write directly to backend
                let session2 = makeSession(did: did, suffix: "2-external", createdAt: now.addingTimeInterval(10))
                try backend.plant(key: sessionKey, namespace: namespace, data: JSONEncoder().encode(session2))

                // Warm cache returns cached session until bypassed or invalidated
                let cachedRead = try await storage.getSession(for: did)
                #expect(cachedRead?.accessToken == "access-1")
                #expect(backend.retrievals(key: sessionKey, namespace: namespace) == retrievalsAfterSave)

                // Authoritative bypassCache read observes external rotation and refreshes cache
                let bypassedRead = try await storage.getSession(for: did, bypassCache: true)
                #expect(bypassedRead?.accessToken == "access-2-external")
                #expect(backend.retrievals(key: sessionKey, namespace: namespace) == retrievalsAfterSave + 1)

                let postBypassCachedRead = try await storage.getSession(for: did)
                #expect(postBypassCachedRead?.accessToken == "access-2-external")
                #expect(backend.retrievals(key: sessionKey, namespace: namespace) == retrievalsAfterSave + 1)

                // Subsequent saveSession updates cache immediately
                try await storage.saveSession(
                    makeSession(did: did, suffix: "3", createdAt: now.addingTimeInterval(20)),
                    for: did
                )
                #expect(try await storage.getSession(for: did)?.accessToken == "access-3")

                // deleteSession invalidates cache
                try await storage.deleteSession(for: did)
                #expect(try await storage.getSession(for: did) == nil)
            }
        }

        @Test("Transient pending-session read failure does not cache a stale primary")
        func keychainStorageRetriesUnreadablePendingSession() async throws {
            let backend = InMemorySecureStorage()
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(backend)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.session.pending.\(UUID().uuidString)"
                let did = "did:plc:pendingretry"
                let storage = KeychainStorage(namespace: namespace)
                let now = Date()
                let primary = makeSession(did: did, suffix: "old", createdAt: now)
                let pending = makeSession(did: did, suffix: "new", createdAt: now.addingTimeInterval(10))
                let pendingKey = "session.pending.\(did)"
                try backend.plant(key: "session.\(did)", namespace: namespace, data: JSONEncoder().encode(primary))
                try backend.plant(key: pendingKey, namespace: namespace, data: JSONEncoder().encode(pending))

                backend.failRetrieveMatching = { $0 == pendingKey }
                #expect(try await storage.getSession(for: did)?.accessToken == "access-old")
                let retrievalsAfterTransientFailure = backend.retrievals(key: pendingKey, namespace: namespace)
                #expect(retrievalsAfterTransientFailure == 1)

                backend.failRetrieveMatching = nil
                #expect(try await storage.getSession(for: did)?.accessToken == "access-new")
                let retrievalsAfterPromotion = backend.retrievals(key: pendingKey, namespace: namespace)
                #expect(retrievalsAfterPromotion > retrievalsAfterTransientFailure)

                #expect(try await storage.getSession(for: did)?.accessToken == "access-new")
                #expect(backend.retrievals(key: pendingKey, namespace: namespace) == retrievalsAfterPromotion)
            }
        }

        @Test("KeychainManager cache clears and nukes invalidate KeychainStorage sessionCache and fail closed")
        func keychainStorageSessionCacheInvalidatesOnClearAndNuke() async throws {
            let backend = InMemorySecureStorage()
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(backend)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.session.clear.\(UUID().uuidString)"
                let did = "did:plc:sessionclear"
                let storage = KeychainStorage(namespace: namespace)
                let now = Date()

                try await storage.saveSession(makeSession(did: did, suffix: "initial", createdAt: now), for: did)
                #expect(try await storage.getSession(for: did)?.accessToken == "access-initial")

                // Cache clear must force a backend read that fails closed on storage error
                backend.failRetrieveMatching = { $0.hasPrefix("session") }
                KeychainManager.clearCache()
                await #expect(throws: (any Error).self) {
                    _ = try await storage.getSession(for: did)
                }

                // Recover, warm cache again, then nuke namespace — cache must not resurrect deleted session
                backend.failRetrieveMatching = nil
                #expect(try await storage.getSession(for: did)?.accessToken == "access-initial")
                #expect(KeychainManager.nukeAllKeychainItems(forNamespace: namespace))
                #expect(try await storage.getSession(for: did) == nil)
            }
        }

        @Test("Authoritative bypassCache rotation and deletion invalidate peer KeychainStorage sessionCache")
        func keychainStorageBypassCacheInvalidatesPeerSessionCache() async throws {
            let backend = InMemorySecureStorage()
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(backend)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.session.peer.\(UUID().uuidString)"
                let did = "did:plc:sessionpeer"
                let storageA = KeychainStorage(namespace: namespace)
                let storageB = KeychainStorage(namespace: namespace)
                let sessionKey = "session.\(did)"
                let now = Date()

                try await storageA.saveSession(makeSession(did: did, suffix: "v1", createdAt: now), for: did)
                #expect(try await storageB.getSession(for: did)?.accessToken == "access-v1")

                // External rotation observed by storageA via bypassCache must invalidate storageB
                let rotated = makeSession(did: did, suffix: "v2-ext", createdAt: now.addingTimeInterval(10))
                try backend.plant(key: sessionKey, namespace: namespace, data: JSONEncoder().encode(rotated))
                #expect(try await storageA.getSession(for: did, bypassCache: true)?.accessToken == "access-v2-ext")
                #expect(try await storageB.getSession(for: did)?.accessToken == "access-v2-ext")

                // Direct KeychainManager deletion must invalidate both actors
                try KeychainManager.delete(key: sessionKey, namespace: namespace)
                #expect(try await storageA.getSession(for: did) == nil)
                #expect(try await storageB.getSession(for: did) == nil)
            }
        }

        @Test("KeychainManager.retrieveAsync hits positive and negative caches synchronously without backend calls")
        func keychainManagerRetrieveAsyncCacheFastPath() async throws {
            let backend = InMemorySecureStorage()
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(backend)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.keychain.async.fastpath.\(UUID().uuidString)"
                let positiveKey = "session.did:plc:fastpath"
                let payload = Data("cached-payload".utf8)

                try KeychainManager.store(key: positiveKey, value: payload, namespace: namespace)
                #expect(backend.retrievals(key: positiveKey, namespace: namespace) == 0)

                // Warm positive hit returns without touching backend
                let hit = try await KeychainManager.retrieveAsync(key: positiveKey, namespace: namespace)
                #expect(hit == payload)
                #expect(backend.retrievals(key: positiveKey, namespace: namespace) == 0)

                // bypassCache forces a backend read
                let bypassed = try await KeychainManager.retrieveAsync(
                    key: positiveKey,
                    namespace: namespace,
                    bypassCache: true
                )
                #expect(bypassed == payload)
                #expect(backend.retrievals(key: positiveKey, namespace: namespace) == 1)

                // Negative-cacheable key caches absence after first miss
                let negativeKey = "pendingGatewayUpgrade.did:plc:fastpath"
                await #expect(throws: KeychainError.self) {
                    _ = try await KeychainManager.retrieveAsync(key: negativeKey, namespace: namespace)
                }
                #expect(backend.retrievals(key: negativeKey, namespace: namespace) == 1)

                // Second read hits negative cache synchronously without touching backend
                await #expect(throws: KeychainError.self) {
                    _ = try await KeychainManager.retrieveAsync(key: negativeKey, namespace: namespace)
                }
                #expect(backend.retrievals(key: negativeKey, namespace: namespace) == 1)
            }
        }

        @Test("AccountManager.getAccount reads cache using nonisolated accountScopeDID")
        func accountManagerGetAccountUsesNonisolatedScopeDID() async throws {
            let backend = InMemorySecureStorage()
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(backend)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.account.nonisolated.\(UUID().uuidString)"
                let did = "did:plc:nonisolatedscope"
                let storage = KeychainStorage(namespace: namespace)
                let pdsURL = try #require(URL(string: "https://pds.example"))
                let account = Account(did: did, handle: "alice.test", pdsURL: pdsURL)

                // accountScopeDID is callable synchronously without await
                let scopeDID = storage.accountScopeDID(for: did)
                #expect(scopeDID.did == did)

                try await storage.saveAccount(account, for: did)
                let accountManager = await AccountManager(storage: storage)

                let first = await accountManager.getAccount(did: did)
                let retrievalsAfterFirst = backend.retrievals(key: "account.\(did)", namespace: namespace)
                let second = await accountManager.getAccount(did: did)

                #expect(first?.did == did)
                #expect(second?.did == did)
                #expect(backend.retrievals(key: "account.\(did)", namespace: namespace) == retrievalsAfterFirst)
            }
        }
    }
#endif
