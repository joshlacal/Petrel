import Foundation
@testable import Petrel
#if os(iOS) || os(macOS)
    import Dispatch
    import Security
#endif

func makeStartupTestOAuthConfig() -> OAuthConfig {
    OAuthConfig(
        clientId: "https://client.example/client-metadata.json",
        redirectUri: "https://client.example/oauth/callback",
        scope: "atproto"
    )
}

func makeStartupTestGatewayConfig() -> GatewayConfiguration {
    .legacyEquivalent(gatewayURL: URL(string: "https://gateway.example")!)
}

func makeStartupTestAccount(did: String, handle: String) -> Account {
    Account(
        did: did,
        handle: handle,
        pdsURL: URL(string: "https://pds.example")!
    )
}

func makeStartupTestFreshSession(did: String) -> Session {
    Session(
        accessToken: "access-token-\(did)",
        refreshToken: "refresh-token-\(did)",
        createdAt: Date(),
        expiresIn: 3600,
        tokenType: .bearer,
        did: did
    )
}

final class CountingSecureStorage: SecureStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var dpopKeys: [String: Data] = [:]
    private var retrievalCounts: [String: Int] = [:]
    private var deleteCounts: [String: Int] = [:]
    private var dpopRetrieveCounts: [String: Int] = [:]
    private var retrieveHook: (@Sendable (String, String, Int) -> Void)?

    private func fullKey(_ key: String, _ namespace: String, _ accessGroup: String?) -> String {
        "\(namespace)|\(accessGroup ?? "")|\(key)"
    }

    func setRetrieveHook(_ hook: (@Sendable (String, String, Int) -> Void)?) {
        lock.withLock {
            retrieveHook = hook
        }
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

    private struct RetrieveSnapshot {
        let data: Data?
        let count: Int
        let hook: (@Sendable (String, String, Int) -> Void)?
    }

    func retrieve(key: String, namespace: String, accessGroup: String?) throws -> Data {
        let storageKey = fullKey(key, namespace, accessGroup)
        let snapshot: RetrieveSnapshot = lock.withLock {
            let nextCount = (retrievalCounts[storageKey] ?? 0) + 1
            retrievalCounts[storageKey] = nextCount
            return RetrieveSnapshot(data: items[storageKey], count: nextCount, hook: retrieveHook)
        }
        snapshot.hook?(key, namespace, snapshot.count)
        guard let data = snapshot.data else {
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

#if os(iOS) || os(macOS)
    final class InstrumentedAppleKeychain: @unchecked Sendable {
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
            let useDataProtectionKeychain: Bool?
            let queueLabel: String
        }

        private struct StorageKeyInfo {
            let isKey: Bool
            let key: String
            let account: String?
            let tag: String?
            let useDataProtectionKeychain: Bool?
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

        private func storageKey(from dict: [String: Any]) -> StorageKeyInfo {
            let useDataProtection = dict[kSecUseDataProtectionKeychain as String] as? Bool
            let dpBucket = useDataProtection.map { $0 ? "dp" : "legacy" } ?? "default"
            let group = dict[kSecAttrAccessGroup as String] as? String ?? ""
            if let secClass = dict[kSecClass as String] as? String, secClass == (kSecClassKey as String) {
                let tagData = dict[kSecAttrApplicationTag as String] as? Data
                let tag = tagData.flatMap { String(data: $0, encoding: .utf8) }
                return StorageKeyInfo(
                    isKey: true,
                    key: "\(dpBucket)|\(group)|\(tag ?? "")",
                    account: nil,
                    tag: tag,
                    useDataProtectionKeychain: useDataProtection
                )
            }
            let account = dict[kSecAttrAccount as String] as? String
            return StorageKeyInfo(
                isKey: false,
                key: "\(dpBucket)|\(group)|\(account ?? "")",
                account: account,
                tag: nil,
                useDataProtectionKeychain: useDataProtection
            )
        }

        private func handleCopyMatching(query: CFDictionary, result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
            let dict = (query as? [String: Any]) ?? [:]
            let info = storageKey(from: dict)
            let label = currentQueueLabel()
            return lock.withLock {
                recordedOps.append(
                    RecordedOp(
                        kind: .copyMatching,
                        account: info.account,
                        tag: info.tag,
                        useDataProtectionKeychain: info.useDataProtectionKeychain,
                        queueLabel: label
                    )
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
        }

        private func handleUpdate(query: CFDictionary, attributes: CFDictionary) -> OSStatus {
            let dict = (query as? [String: Any]) ?? [:]
            let attrs = (attributes as? [String: Any]) ?? [:]
            let info = storageKey(from: dict)
            let label = currentQueueLabel()
            return lock.withLock {
                recordedOps.append(
                    RecordedOp(
                        kind: .update,
                        account: info.account,
                        tag: info.tag,
                        useDataProtectionKeychain: info.useDataProtectionKeychain,
                        queueLabel: label
                    )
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
        }

        private func handleAdd(query: CFDictionary) -> OSStatus {
            let dict = (query as? [String: Any]) ?? [:]
            let info = storageKey(from: dict)
            let label = currentQueueLabel()
            return lock.withLock {
                recordedOps.append(
                    RecordedOp(
                        kind: .add,
                        account: info.account,
                        tag: info.tag,
                        useDataProtectionKeychain: info.useDataProtectionKeychain,
                        queueLabel: label
                    )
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
        }

        private func handleDelete(query: CFDictionary) -> OSStatus {
            let dict = (query as? [String: Any]) ?? [:]
            let info = storageKey(from: dict)
            let label = currentQueueLabel()
            return lock.withLock {
                recordedOps.append(
                    RecordedOp(
                        kind: .delete,
                        account: info.account,
                        tag: info.tag,
                        useDataProtectionKeychain: info.useDataProtectionKeychain,
                        queueLabel: label
                    )
                )
                let removed = info.isKey ? keyItems.removeValue(forKey: info.key) : genericItems.removeValue(forKey: info.key)
                return removed != nil ? errSecSuccess : errSecItemNotFound
            }
        }

        var operations: AppleKeychainStore.Operations {
            AppleKeychainStore.Operations(
                copyMatching: { [self] query, result in
                    handleCopyMatching(query: query, result: result)
                },
                update: { [self] query, attributes in
                    handleUpdate(query: query, attributes: attributes)
                },
                add: { [self] query, _ in
                    handleAdd(query: query)
                },
                delete: { [self] query in
                    handleDelete(query: query)
                }
            )
        }
    }
#endif
