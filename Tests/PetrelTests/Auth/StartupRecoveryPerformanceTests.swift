import Foundation
@testable import Petrel
#if os(iOS) || os(macOS)
    import Dispatch
    import Security
#endif
import Testing

private func makeTestOAuthConfig() -> OAuthConfig {
    OAuthConfig(
        clientId: "https://client.example/client-metadata.json",
        redirectUri: "https://client.example/oauth/callback",
        scope: "atproto"
    )
}

private func makeTestGatewayConfig() -> GatewayConfiguration {
    .legacyEquivalent(gatewayURL: URL(string: "https://gateway.example")!)
}

private func makeTestAccount(did: String, handle: String) -> Account {
    Account(
        did: did,
        handle: handle,
        pdsURL: URL(string: "https://pds.example")!
    )
}

private func makeFreshSession(did: String) -> Session {
    Session(
        accessToken: "access-token-\(did)",
        refreshToken: "refresh-token-\(did)",
        createdAt: Date(),
        expiresIn: 3600,
        tokenType: .bearer,
        did: did
    )
}

private final class CountingSecureStorage: SecureStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var dpopKeys: [String: Data] = [:]
    private var retrievalCounts: [String: Int] = [:]
    private var deleteCounts: [String: Int] = [:]
    private var dpopRetrieveCounts: [String: Int] = [:]

    private func fullKey(_ key: String, _ namespace: String, _ accessGroup: String?) -> String {
        "\(namespace)|\(accessGroup ?? "")|\(key)"
    }

    func plant(key: String, value: Data, namespace: String, accessGroup: String? = nil) {
        lock.withLock {
            items[fullKey(key, namespace, accessGroup)] = value
        }
    }

    func hasItem(key: String, namespace: String, accessGroup: String? = nil) -> Bool {
        lock.withLock {
            items[fullKey(key, namespace, accessGroup)] != nil
        }
    }

    func retrievalCount(key: String, namespace: String, accessGroup: String? = nil) -> Int {
        lock.withLock {
            retrievalCounts[fullKey(key, namespace, accessGroup)] ?? 0
        }
    }

    func deleteCount(key: String, namespace: String, accessGroup: String? = nil) -> Int {
        lock.withLock {
            deleteCounts[fullKey(key, namespace, accessGroup)] ?? 0
        }
    }

    func totalDPoPRetrievals() -> Int {
        lock.withLock {
            dpopRetrieveCounts.values.reduce(0, +)
        }
    }

    func resetCounts() {
        lock.withLock {
            retrievalCounts.removeAll()
            deleteCounts.removeAll()
            dpopRetrieveCounts.removeAll()
        }
    }

    func store(key: String, value: Data, namespace: String, accessGroup: String?) throws {
        lock.withLock {
            items[fullKey(key, namespace, accessGroup)] = value
        }
    }

    func retrieve(key: String, namespace: String, accessGroup: String?) throws -> Data {
        let storageKey = fullKey(key, namespace, accessGroup)
        let data: Data? = lock.withLock {
            retrievalCounts[storageKey, default: 0] += 1
            return items[storageKey]
        }
        guard let data else {
            throw KeychainError.itemRetrievalError(status: KeychainManager.itemNotFoundStatus)
        }
        return data
    }

    func delete(key: String, namespace: String, accessGroup: String?) throws {
        let storageKey = fullKey(key, namespace, accessGroup)
        lock.withLock {
            deleteCounts[storageKey, default: 0] += 1
            items.removeValue(forKey: storageKey)
        }
    }

    func deleteAll(namespace: String, accessGroup: String?) throws {
        let prefix = "\(namespace)|\(accessGroup ?? "")|"
        lock.withLock {
            items = items.filter { !$0.key.hasPrefix(prefix) }
        }
    }

    func storeDPoPKeyRepresentation(_ representation: Data, keyTag: String, accessGroup: String?) throws {
        lock.withLock {
            dpopKeys["\(accessGroup ?? "")|\(keyTag)"] = representation
        }
    }

    func retrieveDPoPKeyRepresentation(keyTag: String, accessGroup: String?) throws -> Data {
        let storageKey = "\(accessGroup ?? "")|\(keyTag)"
        let data: Data? = lock.withLock {
            dpopRetrieveCounts[storageKey, default: 0] += 1
            return dpopKeys[storageKey]
        }
        guard let data else {
            throw KeychainError.itemRetrievalError(status: KeychainManager.itemNotFoundStatus)
        }
        return data
    }

    func deleteDPoPKey(keyTag: String, accessGroup: String?) throws {
        _ = lock.withLock {
            dpopKeys.removeValue(forKey: "\(accessGroup ?? "")|\(keyTag)")
        }
    }
}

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
                #expect(throws: KeychainError.self) {
                    _ = try KeychainManager.retrieve(key: key, namespace: namespace)
                }
                #expect(KeychainManager.isNegativelyCached(key: key, namespace: namespace))

                // Second retrieve hits the negative cache instead of the backend.
                #expect(throws: KeychainError.self) {
                    _ = try KeychainManager.retrieve(key: key, namespace: namespace)
                }
                #expect(backend.retrievalCount(key: key, namespace: namespace) == 1)

                // Plant data externally and verify bypassCache ignores the negative cache.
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

                // Delete and re-miss to populate negative cache, then verify store invalidates it.
                try KeychainManager.delete(key: key, namespace: namespace)
                #expect(!KeychainManager.isNegativelyCached(key: key, namespace: namespace))

                #expect(throws: KeychainError.self) {
                    _ = try KeychainManager.retrieve(key: key, namespace: namespace)
                }
                #expect(KeychainManager.isNegativelyCached(key: key, namespace: namespace))

                let storedPayload = Data("stored-\(key)".utf8)
                try KeychainManager.store(key: key, value: storedPayload, namespace: namespace)
                #expect(!KeychainManager.isNegativelyCached(key: key, namespace: namespace))
                let readBack = try KeychainManager.retrieve(key: key, namespace: namespace)
                #expect(readBack == storedPayload)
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
            let storage = KeychainStorage(namespace: namespace)

            try await storage.saveAccount(makeTestAccount(did: activeDID, handle: "active.example"), for: activeDID)
            try await storage.saveSession(makeFreshSession(did: activeDID), for: activeDID)
            try await storage.saveCurrentDID(activeDID)

            // Seed an orphaned session (listed in accountDIDs, session present, account absent).
            try await storage.saveSession(makeFreshSession(did: orphanDID), for: orphanDID)
            let didListData = try JSONEncoder().encode([activeDID, orphanDID])
            try KeychainManager.store(key: "accountDIDs", value: didListData, namespace: namespace)

            // Plant lingering temp/backup files for activeDID.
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

            // Populate negative cache for session.backup.<activeDID> and account.temp.<activeDID>
            // to confirm cleanupTemporaryFiles skips keys already known absent.
            KeychainManager.clearCache(forNamespace: namespace)
            _ = try? KeychainManager.retrieve(key: "session.backup.\(activeDID)", namespace: namespace)
            _ = try? KeychainManager.retrieve(key: "account.temp.\(activeDID)", namespace: namespace)
            #expect(KeychainManager.isNegativelyCached(key: "session.backup.\(activeDID)", namespace: namespace))
            #expect(KeychainManager.isNegativelyCached(key: "account.temp.\(activeDID)", namespace: namespace))
            backend.resetCounts()

            let client = try await ATProtoClient(
                oauthConfig: makeTestOAuthConfig(),
                namespace: namespace,
                authMode: .legacy
            )

            // Before deferred maintenance runs, orphaned session is still untouched.
            await client.waitForDeferredMaintenanceForTesting()

            // Orphaned session was cleaned up.
            #expect(!backend.hasItem(key: "session.\(orphanDID)", namespace: namespace))
            // Existing temp and backup items were deleted.
            #expect(!backend.hasItem(key: "session.temp.\(activeDID)", namespace: namespace))
            #expect(!backend.hasItem(key: "account.backup.\(activeDID)", namespace: namespace))
            #expect(backend.deleteCount(key: "session.temp.\(activeDID)", namespace: namespace) == 1)
            #expect(backend.deleteCount(key: "account.backup.\(activeDID)", namespace: namespace) == 1)
            // Negatively cached absent keys were skipped without issuing deleteAsync.
            #expect(backend.deleteCount(key: "session.backup.\(activeDID)", namespace: namespace) == 0)
            #expect(backend.deleteCount(key: "account.temp.\(activeDID)", namespace: namespace) == 0)
            // Legacy mode did not probe gatewaySession or DPoP keys.
            #expect(backend.retrievalCount(key: "gatewaySession.\(activeDID)", namespace: namespace) == 0)
            #expect(backend.totalDPoPRetrievals() == 0)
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
            try await storage.saveAccount(makeTestAccount(did: did, handle: "gw.example"), for: did)
            try await storage.saveGatewaySession("gw-session-token", for: did)

            KeychainManager.clearCache(forNamespace: namespace)
            backend.resetCounts()

            let result = await storage.validateAndRepairAuthenticationState(
                authMode: .gateway(makeTestGatewayConfig())
            )
            #expect(!result.hasIssues)
            #expect(backend.retrievalCount(key: "session.\(did)", namespace: namespace) == 0)
            #expect(backend.retrievalCount(key: "session.pending.\(did)", namespace: namespace) == 0)
            #expect(backend.retrievalCount(key: "session.temp.\(did)", namespace: namespace) == 0)
            #expect(backend.retrievalCount(key: "session.backup.\(did)", namespace: namespace) == 0)
        }
    }

    #if os(iOS) || os(macOS)
        @Test("Gateway cold launch runs at most 4 Keychain IPCs for 1 account and 4 critical-path IPCs for 5 accounts")
        func gatewayColdLaunchIPCContract() async throws {
            try await withSerializedStorageOverrideTest {
                let recorder = InstrumentedAppleKeychain()
                let store = AppleKeychainStore(
                    operations: recorder.operations,
                    defaultAccessGroup: "test.startup.group"
                )
                KeychainManager._setStorageOverride(store)
                defer { KeychainManager._setStorageOverride(nil) }

                // 1-account gateway cold launch
                let singleNamespace = "test.gateway.single.\(UUID().uuidString)"
                let singleDID = "did:plc:singlegateway0000000000"
                let singleStorage = KeychainStorage(namespace: singleNamespace)
                try await singleStorage.saveAccount(
                    makeTestAccount(did: singleDID, handle: "single.example"),
                    for: singleDID
                )
                try await singleStorage.saveGatewaySession("gw-single-session", for: singleDID)
                try await singleStorage.saveCurrentDID(singleDID)

                KeychainManager.clearCache()
                recorder.resetRecordedOps()

                let singleClient = try await ATProtoClient(
                    oauthConfig: makeTestOAuthConfig(),
                    namespace: singleNamespace,
                    authMode: .gateway(makeTestGatewayConfig())
                )
                let singleInitOps = recorder.snapshot()
                #expect(singleInitOps.count <= 4)
                #expect(singleInitOps.allSatisfy { !($0.account?.contains(".session.") ?? false) })
                #expect(singleInitOps.allSatisfy { !($0.account?.contains("dpopKey") ?? false) })
                #expect(singleInitOps.allSatisfy { !($0.tag?.contains("dpopKey") ?? false) })
                #expect(singleInitOps.allSatisfy { !$0.queueLabel.contains(".cooperative") })
                await singleClient.waitForDeferredMaintenanceForTesting()

                // 5-account gateway cold launch: critical-path IPCs stay O(1) (<= 4)
                let multiNamespace = "test.gateway.multi.\(UUID().uuidString)"
                let multiStorage = KeychainStorage(namespace: multiNamespace)
                let multiDIDs = (1 ... 5).map { "did:plc:multigateway00000000000\($0)" }
                for (index, did) in multiDIDs.enumerated() {
                    try await multiStorage.saveAccount(
                        makeTestAccount(did: did, handle: "user\(index).example"),
                        for: did
                    )
                    try await multiStorage.saveGatewaySession("gw-session-\(index)", for: did)
                }
                try await multiStorage.saveCurrentDID(multiDIDs[0])

                KeychainManager.clearCache()
                recorder.resetRecordedOps()

                let multiClient = try await ATProtoClient(
                    oauthConfig: makeTestOAuthConfig(),
                    namespace: multiNamespace,
                    authMode: .gateway(makeTestGatewayConfig())
                )
                let multiInitOps = recorder.snapshot()
                #expect(multiInitOps.count <= 4)
                #expect(multiInitOps.allSatisfy { !($0.account?.contains("accountDIDs") ?? false) })
                #expect(multiInitOps.allSatisfy { !$0.queueLabel.contains(".cooperative") })
                await multiClient.waitForDeferredMaintenanceForTesting()
            }
        }

        @Test("Legacy cold launch skips gatewaySession and dpopKey lookups and runs no synchronous Security calls on cooperative threads")
        func legacyColdLaunchSkipsGatewayAndDPoPAndOffloadsSecurityCalls() async throws {
            try await withSerializedStorageOverrideTest {
                let recorder = InstrumentedAppleKeychain()
                let store = AppleKeychainStore(
                    operations: recorder.operations,
                    defaultAccessGroup: "test.startup.group"
                )
                KeychainManager._setStorageOverride(store)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.legacy.coldlaunch.\(UUID().uuidString)"
                let did = "did:plc:legacycoldlaunch00000000"
                let storage = KeychainStorage(namespace: namespace)
                try await storage.saveAccount(makeTestAccount(did: did, handle: "legacy.example"), for: did)
                try await storage.saveSession(makeFreshSession(did: did), for: did)
                try await storage.saveCurrentDID(did)

                KeychainManager.clearCache()
                recorder.resetRecordedOps()

                let client = try await ATProtoClient(
                    oauthConfig: makeTestOAuthConfig(),
                    namespace: namespace,
                    authMode: .legacy
                )
                let initOps = recorder.snapshot()

                #expect(initOps.allSatisfy { !($0.account?.contains("gatewaySession") ?? false) })
                #expect(initOps.allSatisfy { !($0.account?.contains("dpopKey") ?? false) })
                #expect(initOps.allSatisfy { !($0.tag?.contains("dpopKey") ?? false) })
                #expect(
                    initOps
                        .filter { $0.kind == .copyMatching || $0.kind == .delete }
                        .allSatisfy { !$0.queueLabel.contains(".cooperative") }
                )

                await client.waitForDeferredMaintenanceForTesting()
                let allOps = recorder.snapshot()
                #expect(allOps.allSatisfy { !($0.account?.contains("gatewaySession") ?? false) })
                #expect(allOps.allSatisfy { !($0.account?.contains("dpopKey") ?? false) })
                #expect(allOps.allSatisfy { !($0.tag?.contains("dpopKey") ?? false) })
                #expect(
                    allOps
                        .filter { $0.kind == .copyMatching || $0.kind == .delete }
                        .allSatisfy { !$0.queueLabel.contains(".cooperative") }
                )
            }
        }
    #endif
}

#if os(iOS) || os(macOS)
    private final class InstrumentedAppleKeychain: @unchecked Sendable {
        enum OpKind: Sendable, Equatable {
            case copyMatching
            case update
            case add
            case delete
        }

        struct RecordedOp: Sendable {
            let kind: OpKind
            let account: String?
            let tag: String?
            let queueLabel: String
        }

        private let lock = NSLock()
        private var genericItems: [String: Data] = [:]
        private var keyItems: [String: Data] = [:]
        private var recordedOps: [RecordedOp] = []

        func resetRecordedOps() {
            lock.withLock {
                recordedOps.removeAll()
            }
        }

        func snapshot() -> [RecordedOp] {
            lock.withLock { recordedOps }
        }

        private func currentQueueLabel() -> String {
            String(cString: __dispatch_queue_get_label(nil))
        }

        private func storageKey(from dict: [String: Any]) -> (isKey: Bool, key: String, account: String?, tag: String?) {
            let group = dict[kSecAttrAccessGroup as String] as? String ?? ""
            if let secClass = dict[kSecClass as String] as? String, secClass == (kSecClassKey as String) {
                let tagData = dict[kSecAttrApplicationTag as String] as? Data
                let tag = tagData.flatMap { String(data: $0, encoding: .utf8) }
                return (true, "\(group)|\(tag ?? "")", nil, tag)
            }
            let account = dict[kSecAttrAccount as String] as? String
            return (false, "\(group)|\(account ?? "")", account, nil)
        }

        var operations: AppleKeychainStore.Operations {
            AppleKeychainStore.Operations(
                copyMatching: { [self] query, result in
                    let dict = (query as? [String: Any]) ?? [:]
                    let info = storageKey(from: dict)
                    let label = currentQueueLabel()
                    return lock.withLock {
                        recordedOps.append(
                            RecordedOp(kind: .copyMatching, account: info.account, tag: info.tag, queueLabel: label)
                        )
                        let data = info.isKey ? keyItems[info.key] : genericItems[info.key]
                        guard let data else {
                            return errSecItemNotFound
                        }
                        if let result {
                            result.pointee = data as CFData
                        }
                        return errSecSuccess
                    }
                },
                update: { [self] query, attributes in
                    let dict = (query as? [String: Any]) ?? [:]
                    let attrs = (attributes as? [String: Any]) ?? [:]
                    let info = storageKey(from: dict)
                    let label = currentQueueLabel()
                    return lock.withLock {
                        recordedOps.append(
                            RecordedOp(kind: .update, account: info.account, tag: info.tag, queueLabel: label)
                        )
                        let exists = info.isKey ? (keyItems[info.key] != nil) : (genericItems[info.key] != nil)
                        guard exists else {
                            return errSecItemNotFound
                        }
                        if let data = attrs[kSecValueData as String] as? Data {
                            if info.isKey {
                                keyItems[info.key] = data
                            } else {
                                genericItems[info.key] = data
                            }
                        }
                        return errSecSuccess
                    }
                },
                add: { [self] query, _ in
                    let dict = (query as? [String: Any]) ?? [:]
                    let info = storageKey(from: dict)
                    let label = currentQueueLabel()
                    return lock.withLock {
                        recordedOps.append(
                            RecordedOp(kind: .add, account: info.account, tag: info.tag, queueLabel: label)
                        )
                        let exists = info.isKey ? (keyItems[info.key] != nil) : (genericItems[info.key] != nil)
                        guard !exists else {
                            return errSecDuplicateItem
                        }
                        if let data = dict[kSecValueData as String] as? Data {
                            if info.isKey {
                                keyItems[info.key] = data
                            } else {
                                genericItems[info.key] = data
                            }
                        }
                        return errSecSuccess
                    }
                },
                delete: { [self] query in
                    let dict = (query as? [String: Any]) ?? [:]
                    let info = storageKey(from: dict)
                    let label = currentQueueLabel()
                    return lock.withLock {
                        recordedOps.append(
                            RecordedOp(kind: .delete, account: info.account, tag: info.tag, queueLabel: label)
                        )
                        let removed: Data?
                        if info.isKey {
                            removed = keyItems.removeValue(forKey: info.key)
                        } else {
                            removed = genericItems.removeValue(forKey: info.key)
                        }
                        return removed != nil ? errSecSuccess : errSecItemNotFound
                    }
                }
            )
        }
    }
#endif
