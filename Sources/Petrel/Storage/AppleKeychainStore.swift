//
//  AppleKeychainStore.swift
//  Petrel
//
//  Apple platform keychain storage implementation
//

#if os(iOS) || os(macOS) || os(tvOS)

    import Foundation
    import Security
    import Synchronization

    extension KeychainAccessibility {
        var cfValue: CFString {
            switch self {
            case .afterFirstUnlockThisDeviceOnly: return kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            case .afterFirstUnlock: return kSecAttrAccessibleAfterFirstUnlock
            case .whenUnlockedThisDeviceOnly: return kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            }
        }
    }

    /// Secure storage implementation using Apple's Keychain Services
    final class AppleKeychainStore: SecureStorage {
        // @unchecked Sendable: immutable closures over the thread-safe Security framework calls (tests inject fakes).
        internal struct Operations: @unchecked Sendable {
            let copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
            let update: (CFDictionary, CFDictionary) -> OSStatus
            let add: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
            let delete: (CFDictionary) -> OSStatus
            let isLive: Bool

            init(
                copyMatching: @escaping (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus,
                update: @escaping (CFDictionary, CFDictionary) -> OSStatus,
                add: @escaping (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus,
                delete: @escaping (CFDictionary) -> OSStatus,
                isLive: Bool = false
            ) {
                self.copyMatching = copyMatching
                self.update = update
                self.add = add
                self.delete = delete
                self.isLive = isLive
            }

            static let live = Operations(
                copyMatching: { KeychainSecItem.copyMatching($0, $1) },
                update: { KeychainSecItem.update($0, $1) },
                add: { KeychainSecItem.add($0, $1) },
                delete: { KeychainSecItem.delete($0) },
                isLive: true
            )
        }

        private let operations: Operations
        private let defaultAccessGroup: String?
        private let resolvedDefaultAccessGroupCache = Mutex<String?>(nil)
        #if os(macOS)
            private static let maxLegacyAbsentKeysSize = 500
            private let legacyAbsentGenericPasswordKeys = Mutex<Set<String>>([])
        #endif

        init(operations: Operations = .live, defaultAccessGroup: String? = nil) {
            self.operations = operations
            self.defaultAccessGroup = defaultAccessGroup
        }

        /// Resolves the default team-prefixed access group for the current process via entitlement or probe
        private func resolveDefaultAccessGroup() -> String? {
            if let cached = resolvedDefaultAccessGroupCache.withLock({ $0 }), !cached.isEmpty {
                return cached
            }

            #if os(macOS) || targetEnvironment(macCatalyst)
                if operations.isLive,
                   let task = SecTaskCreateFromSelf(nil),
                   let value = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil),
                   let groups = value as? [String],
                   let first = groups.first, !first.isEmpty {
                    resolvedDefaultAccessGroupCache.withLock { $0 = first }
                    return first
                }
            #endif

            // Live-keychain default access group probe:
            // This probe emits queries without `kSecAttrAccessGroup` intentionally so Keychain Services
            // assigns the system-determined default access group for the calling application.
            // The probe item uses a unique UUID-based account name, requests attribute-only return
            // (kSecReturnAttributes: true, no secret payload), and is immediately deleted.
            let probeAccount = "petrel.defaultGroupProbe.\(UUID().uuidString)"
            let probeData = Data([0])
            var addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: probeAccount,
                kSecValueData as String: probeData,
                kSecAttrAccessible as String: KeychainAccessibility.afterFirstUnlockThisDeviceOnly.cfValue,
            ]
            #if os(macOS)
                addQuery[kSecUseDataProtectionKeychain as String] = true
            #endif
            let status = operations.add(addQuery as CFDictionary, nil)
            guard status == errSecSuccess || status == errSecDuplicateItem else {
                return nil
            }

            var matchQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: probeAccount,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            #if os(macOS)
                matchQuery[kSecUseDataProtectionKeychain as String] = true
            #endif
            var item: CFTypeRef?
            let matchStatus = operations.copyMatching(matchQuery as CFDictionary, &item)

            var deleteQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: probeAccount,
            ]
            #if os(macOS)
                deleteQuery[kSecUseDataProtectionKeychain as String] = true
            #endif
            let deleteStatus = operations.delete(deleteQuery as CFDictionary)
            if deleteStatus != errSecSuccess && deleteStatus != errSecItemNotFound {
                LogManager.logWarning("AppleKeychainStore - Failed to delete probe item \(probeAccount): \(deleteStatus)")
            }

            if matchStatus == errSecSuccess,
               let attrs = item as? [String: Any],
               let group = attrs[kSecAttrAccessGroup as String] as? String,
               !group.isEmpty {
                resolvedDefaultAccessGroupCache.withLock { $0 = group }
                return group
            }
            return nil
        }

        // MARK: - Platform-specific Configuration

        /// Process-wide accessibility setting, configurable via
        /// `KeychainManager.configureAccessibility(_:)`. Items written before a
        /// change keep their old attribute until the next write.
        private static let accessibilityState = Mutex<KeychainAccessibility>(.afterFirstUnlockThisDeviceOnly)

        static func configureAccessibility(_ accessibility: KeychainAccessibility) {
            accessibilityState.withLock { $0 = accessibility }
        }

        /// Returns the configured keychain accessibility for new writes
        private static var defaultAccessibility: CFString {
            accessibilityState.withLock { $0 }.cfValue
        }

        /// Returns platform-specific keychain query attributes
        private static func platformSpecificAttributes() -> [String: Any] {
            var attributes: [String: Any] = [:]

            #if os(macOS)
                // Use the Data Protection Keychain on macOS so kSecAttrAccessGroup scopes items
                // consistently across the main app and companion extensions, and disable iCloud sync.
                attributes[kSecUseDataProtectionKeychain as String] = true
                attributes[kSecAttrSynchronizable as String] = false
            #endif

            return attributes
        }

        #if os(macOS)
            /// Returns true when a DEBUG runtime-fixture keychain is active.
            /// FixtureKeychain stores all items in a single flat JSON file and ignores
            /// kSecUseDataProtectionKeychain, so legacy fallback and legacy cleanup must be skipped.
            private var isFixtureKeychainActive: Bool {
                #if DEBUG
                    return operations.isLive && FixtureLaunch.keychain != nil
                #else
                    return false
                #endif
            }

            private static func legacyScopeAttributes() -> [String: Any] {
                [kSecUseDataProtectionKeychain as String: false]
            }

            private func legacyGenericPasswordQuery(namespacedKey: String) -> [String: Any] {
                [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrAccount as String: namespacedKey,
                    kSecUseDataProtectionKeychain as String: false,
                ]
            }

            private func legacySecKeyQuery(tagData: Data) -> [String: Any] {
                [
                    kSecClass as String: kSecClassKey,
                    kSecAttrApplicationTag as String: tagData,
                    kSecUseDataProtectionKeychain as String: false,
                ]
            }

            private func isKnownAbsentFromLegacyGenericPasswordKeychain(_ namespacedKey: String) -> Bool {
                legacyAbsentGenericPasswordKeys.withLock { $0.contains(namespacedKey) }
            }

            private func markAbsentFromLegacyGenericPasswordKeychain(_ namespacedKey: String) {
                legacyAbsentGenericPasswordKeys.withLock { keys in
                    if keys.count >= Self.maxLegacyAbsentKeysSize, !keys.contains(namespacedKey) {
                        keys.removeAll()
                    }
                    keys.insert(namespacedKey)
                }
            }

            private func clearLegacyAbsentGenericPasswordKeys(forNamespace namespace: String) {
                let prefix = "\(namespace)."
                legacyAbsentGenericPasswordKeys.withLock { keys in
                    keys = keys.filter { !$0.hasPrefix(prefix) }
                }
            }

            private func deleteLegacyGenericPasswordIfNeeded(namespacedKey: String) {
                guard !isFixtureKeychainActive else { return }
                guard !isKnownAbsentFromLegacyGenericPasswordKeychain(namespacedKey) else { return }
                let legacyStatus = operations.delete(
                    legacyGenericPasswordQuery(namespacedKey: namespacedKey) as CFDictionary
                )
                if legacyStatus == errSecSuccess || legacyStatus == errSecItemNotFound {
                    markAbsentFromLegacyGenericPasswordKeychain(namespacedKey)
                } else {
                    LogManager.logWarning(
                        "AppleKeychainStore - Failed to delete legacy item for key \(namespacedKey): \(legacyStatus)"
                    )
                }
            }

            private func deleteLegacySecKeyIfNeeded(tagData: Data, keyTag: String) {
                guard !isFixtureKeychainActive else { return }
                let legacyStatus = operations.delete(legacySecKeyQuery(tagData: tagData) as CFDictionary)
                if legacyStatus != errSecSuccess && legacyStatus != errSecItemNotFound {
                    LogManager.logWarning(
                        "AppleKeychainStore - Failed to delete legacy SecKey for tag \(keyTag): \(legacyStatus)"
                    )
                }
            }
        #endif

        /// Returns access group attributes (explicit group or resolved default group).
        /// Fails closed with KeychainError.storageUnavailable if no access group can be resolved.
        private func accessGroupAttributes(_ accessGroup: String?) throws -> [String: Any] {
            #if DEBUG && os(macOS)
            // A runtime-fixture launch keeps its items in the fixture profile (FixtureLaunch);
            // there is no access group to resolve, probe, or scope by.
            if operations.isLive, FixtureLaunch.keychain != nil {
                return [:]
            }
            #endif
            if let accessGroup, !accessGroup.isEmpty {
                return [kSecAttrAccessGroup as String: accessGroup]
            }
            if let defaultGroup = defaultAccessGroup, !defaultGroup.isEmpty {
                return [kSecAttrAccessGroup as String: defaultGroup]
            }
            if let resolved = resolveDefaultAccessGroup(), !resolved.isEmpty {
                return [kSecAttrAccessGroup as String: resolved]
            }
            #if DEBUG && os(macOS)
            if DebugFixtureTransport.current != nil {
                return [:]
            }
            #endif
            throw KeychainError.storageUnavailable("Could not resolve default keychain access group")
        }

        // MARK: - SecureStorage Implementation

        func store(key: String, value: Data, namespace: String, accessGroup: String?) throws {
            let namespacedKey = "\(namespace).\(key)"

            // Search attributes only: kSecAttrAccessible must NOT scope the
            // update, or items written under a previous accessibility setting
            // never match.
            let searchQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: namespacedKey,
            ]
            .merging(Self.platformSpecificAttributes()) { _, new in new }
            .merging(try accessGroupAttributes(accessGroup)) { _, new in new }

            let updateAttributes: [String: Any] = [
                kSecValueData as String: value,
                kSecAttrAccessible as String: Self.defaultAccessibility,
            ]

            let updateStatus = operations.update(searchQuery as CFDictionary, updateAttributes as CFDictionary)
            if updateStatus == errSecSuccess {
                completeGenericPasswordStore(namespacedKey: namespacedKey, logMessage: "AppleKeychainStore - Successfully updated item for key \(namespacedKey).")
                return
            }
            guard updateStatus == errSecItemNotFound else {
                LogManager.logError("AppleKeychainStore - Failed to update item for key \(namespacedKey). Status: \(updateStatus)")
                throw KeychainError.itemStoreError(status: Int(updateStatus))
            }

            var addQuery = searchQuery
            addQuery[kSecValueData as String] = value
            addQuery[kSecAttrAccessible as String] = Self.defaultAccessibility
            let addStatus = operations.add(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                completeGenericPasswordStore(namespacedKey: namespacedKey, logMessage: "AppleKeychainStore - Successfully stored item for key \(namespacedKey).")
                return
            }
            guard addStatus == errSecDuplicateItem else {
                LogManager.logError("AppleKeychainStore - Failed to store item for key \(namespacedKey). Status: \(addStatus)")
                throw KeychainError.itemStoreError(status: Int(addStatus))
            }

            let retryStatus = operations.update(searchQuery as CFDictionary, updateAttributes as CFDictionary)
            guard retryStatus == errSecSuccess else {
                LogManager.logError("AppleKeychainStore - Duplicate item for key \(namespacedKey); update fallback failed. Status: \(retryStatus)")
                throw KeychainError.itemStoreError(status: Int(retryStatus))
            }
            completeGenericPasswordStore(namespacedKey: namespacedKey, logMessage: "AppleKeychainStore - Updated existing item for key \(namespacedKey) after duplicate add.")
        }

        private func completeGenericPasswordStore(namespacedKey: String, logMessage: String) {
            #if os(macOS)
                deleteLegacyGenericPasswordIfNeeded(namespacedKey: namespacedKey)
            #endif
            LogManager.logDebug(logMessage)
        }

        func retrieve(key: String, namespace: String, accessGroup: String?) throws -> Data {
            let namespacedKey = "\(namespace).\(key)"
            let groupAttributes = try accessGroupAttributes(accessGroup)

            let baseQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: namespacedKey,
            ]
            .merging(Self.platformSpecificAttributes()) { _, new in new }
            .merging(groupAttributes) { _, new in new }

            var query = baseQuery
            query[kSecReturnData as String] = kCFBooleanTrue!
            query[kSecMatchLimit as String] = kSecMatchLimitOne

            var item: CFTypeRef?
            let status = operations.copyMatching(query as CFDictionary, &item)

            if status == errSecItemNotFound {
                #if os(macOS)
                    if !isFixtureKeychainActive {
                        return try migrateLegacyGenericPasswordIfPresent(
                            namespacedKey: namespacedKey,
                            dataProtectionBaseQuery: baseQuery
                        )
                    }
                #endif
                // Item not found is expected in many cases (e.g., gateway mode doesn't use regular sessions)
                // Log at debug level to avoid spamming logs
                LogManager.logDebug("AppleKeychainStore - Item not found for key \(namespacedKey).")
                throw KeychainError.itemRetrievalError(status: Int(status))
            }

            guard status == errSecSuccess else {
                LogManager.logError(
                    "AppleKeychainStore - Failed to retrieve item for key \(namespacedKey). Status: \(status)"
                )
                throw KeychainError.itemRetrievalError(status: Int(status))
            }
            guard let data = item as? Data else {
                LogManager.logError("AppleKeychainStore - Data format error for key \(namespacedKey).")
                throw KeychainError.dataFormatError
            }

            LogManager.logDebug(
                "AppleKeychainStore - Successfully retrieved item for key \(namespacedKey)."
            )
            return data
        }

        #if os(macOS)
            private func migrateLegacyGenericPasswordIfPresent(
                namespacedKey: String,
                dataProtectionBaseQuery: [String: Any]
            ) throws -> Data {
                let legacyBaseQuery = legacyGenericPasswordQuery(namespacedKey: namespacedKey)
                var legacyQuery = legacyBaseQuery
                legacyQuery[kSecReturnData as String] = kCFBooleanTrue!
                legacyQuery[kSecMatchLimit as String] = kSecMatchLimitOne

                var legacyItem: CFTypeRef?
                let legacyStatus = operations.copyMatching(legacyQuery as CFDictionary, &legacyItem)
                if legacyStatus == errSecItemNotFound {
                    markAbsentFromLegacyGenericPasswordKeychain(namespacedKey)
                    LogManager.logDebug("AppleKeychainStore - Item not found for key \(namespacedKey).")
                    throw KeychainError.itemRetrievalError(status: Int(legacyStatus))
                }
                guard legacyStatus == errSecSuccess else {
                    LogManager.logError(
                        "AppleKeychainStore - Failed to retrieve legacy item for key \(namespacedKey). Status: \(legacyStatus)"
                    )
                    throw KeychainError.itemRetrievalError(status: Int(legacyStatus))
                }
                guard let legacyData = legacyItem as? Data else {
                    LogManager.logError("AppleKeychainStore - Legacy data format error for key \(namespacedKey).")
                    throw KeychainError.dataFormatError
                }

                var addAttrs = dataProtectionBaseQuery
                addAttrs[kSecValueData as String] = legacyData
                addAttrs[kSecAttrAccessible as String] = Self.defaultAccessibility
                let addStatus = operations.add(addAttrs as CFDictionary, nil)

                switch addStatus {
                case errSecSuccess:
                    deleteLegacyGenericPasswordIfNeeded(namespacedKey: namespacedKey)
                    LogManager.logDebug(
                        "AppleKeychainStore - Migrated legacy item to Data Protection Keychain for key \(namespacedKey)."
                    )
                    return legacyData
                case errSecDuplicateItem:
                    // Concurrent migration race (e.g., main app and companion extension):
                    // the item is already promoted in the Data Protection Keychain. Remove the legacy copy
                    // and re-read the authoritative Data Protection value.
                    deleteLegacyGenericPasswordIfNeeded(namespacedKey: namespacedKey)
                    return try rereadDataProtectionGenericPassword(
                        namespacedKey: namespacedKey,
                        dataProtectionBaseQuery: dataProtectionBaseQuery
                    )
                default:
                    // Never delete the legacy copy if writing to the Data Protection Keychain failed.
                    LogManager.logError(
                        "AppleKeychainStore - Failed to migrate legacy item to Data Protection Keychain for key \(namespacedKey). Status: \(addStatus)"
                    )
                    throw KeychainError.itemStoreError(status: Int(addStatus))
                }
            }

            private func rereadDataProtectionGenericPassword(
                namespacedKey: String,
                dataProtectionBaseQuery: [String: Any]
            ) throws -> Data {
                var rereadQuery = dataProtectionBaseQuery
                rereadQuery[kSecReturnData as String] = kCFBooleanTrue!
                rereadQuery[kSecMatchLimit as String] = kSecMatchLimitOne
                var rereadItem: CFTypeRef?
                let rereadStatus = operations.copyMatching(rereadQuery as CFDictionary, &rereadItem)
                guard rereadStatus == errSecSuccess else {
                    LogManager.logError(
                        "AppleKeychainStore - Failed to re-read Data Protection item after migration race for key \(namespacedKey). Status: \(rereadStatus)"
                    )
                    throw KeychainError.itemRetrievalError(status: Int(rereadStatus))
                }
                guard let rereadData = rereadItem as? Data else {
                    LogManager.logError(
                        "AppleKeychainStore - Data format error re-reading item after migration race for key \(namespacedKey)."
                    )
                    throw KeychainError.dataFormatError
                }
                return rereadData
            }
        #endif

        func delete(key: String, namespace: String, accessGroup: String?) throws {
            let namespacedKey = "\(namespace).\(key)"
            LogManager.logDebug("AppleKeychainStore: Attempting to delete key: \(namespacedKey)")

            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: namespacedKey,
            ]
            .merging(Self.platformSpecificAttributes()) { _, new in new }
            .merging(try accessGroupAttributes(accessGroup)) { _, new in new }

            let status = operations.delete(query as CFDictionary)
            LogManager.logDebug("AppleKeychainStore: Delete status for key \(namespacedKey): \(status)")

            if status != errSecSuccess, status != errSecItemNotFound {
                LogManager.logError(
                    "AppleKeychainStore - Failed to delete item for key \(namespacedKey). Status: \(status)"
                )
                throw KeychainError.itemStoreError(status: Int(status))
            }

            #if os(macOS)
                if !isFixtureKeychainActive,
                   !isKnownAbsentFromLegacyGenericPasswordKeychain(namespacedKey)
                {
                    let legacyStatus = operations.delete(
                        legacyGenericPasswordQuery(namespacedKey: namespacedKey) as CFDictionary
                    )
                    LogManager.logDebug(
                        "AppleKeychainStore: Legacy delete status for key \(namespacedKey): \(legacyStatus)"
                    )
                    if legacyStatus != errSecSuccess, legacyStatus != errSecItemNotFound {
                        LogManager.logError(
                            "AppleKeychainStore - Failed to delete legacy item for key \(namespacedKey). Status: \(legacyStatus)"
                        )
                        throw KeychainError.itemStoreError(status: Int(legacyStatus))
                    }
                    markAbsentFromLegacyGenericPasswordKeychain(namespacedKey)
                }
            #endif

            LogManager.logDebug(
                "AppleKeychainStore: Successfully deleted item for key \(namespacedKey). Status: \(status)"
            )
        }

        func deleteAll(namespace: String, accessGroup: String?) throws {
            #if os(macOS)
                clearLegacyAbsentGenericPasswordKeys(forNamespace: namespace)
            #endif
            // Handle generic passwords first
            let genericSuccess = try deleteGenericPasswords(
                withNamespacePrefix: namespace,
                accessGroup: accessGroup
            )

            // Then handle crypto keys
            let keysSuccess = try deleteCryptoKeys(
                withNamespacePrefix: namespace,
                accessGroup: accessGroup
            )

            guard genericSuccess, keysSuccess else {
                throw KeychainError.deletionError(status: -1)
            }
        }

        private func deleteGenericPasswords(
            withNamespacePrefix namespace: String,
            accessGroup: String?
        ) throws -> Bool {
            let groupAttributes = try accessGroupAttributes(accessGroup)
            let primaryScope = Self.platformSpecificAttributes().merging(groupAttributes) { _, new in new }
            let primarySucceeded = deleteGenericPasswords(
                withNamespacePrefix: namespace,
                scopeAttributes: primaryScope
            )
            guard primarySucceeded else {
                return false
            }

            #if os(macOS)
                if !isFixtureKeychainActive {
                    return deleteGenericPasswords(
                        withNamespacePrefix: namespace,
                        scopeAttributes: Self.legacyScopeAttributes()
                    )
                }
            #endif

            return true
        }

        private func deleteGenericPasswords(
            withNamespacePrefix namespace: String,
            scopeAttributes: [String: Any]
        ) -> Bool {
            // Query to get all generic passwords
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecMatchLimit as String: kSecMatchLimitAll,
                kSecReturnAttributes as String: true,
            ].merging(scopeAttributes) { _, new in new }

            var result: AnyObject?
            let status = operations.copyMatching(query as CFDictionary, &result)

            if status == errSecSuccess, let items = result as? [[String: Any]] {
                var allSucceeded = true
                var matchedCount = 0

                // Filter and delete items that match our namespace
                for item in items {
                    if let account = item[kSecAttrAccount as String] as? String,
                       account.hasPrefix("\(namespace).")
                    {
                        matchedCount += 1
                        LogManager.logInfo("AppleKeychainStore - Deleting keychain item: \(account)")

                        let deleteQuery: [String: Any] = [
                            kSecClass as String: kSecClassGenericPassword,
                            kSecAttrAccount as String: account,
                        ].merging(scopeAttributes) { _, new in new }

                        let deleteStatus = operations.delete(deleteQuery as CFDictionary)
                        if deleteStatus != errSecSuccess && deleteStatus != errSecItemNotFound {
                            LogManager.logError(
                                "AppleKeychainStore - Failed to delete item \(account): \(deleteStatus)"
                            )
                            allSucceeded = false
                        }
                    }
                }

                LogManager.logInfo(
                    "AppleKeychainStore - Deleted \(matchedCount) generic passwords from keychain for namespace: \(namespace)"
                )
                return allSucceeded
            } else if status == errSecItemNotFound {
                LogManager.logInfo(
                    "AppleKeychainStore - No generic password items found in keychain for namespace: \(namespace)"
                )
                return true
            } else {
                LogManager.logError(
                    "AppleKeychainStore - Failed to query generic password keychain items: \(status)"
                )
                return false
            }
        }

        private func deleteCryptoKeys(
            withNamespacePrefix namespace: String,
            accessGroup: String?
        ) throws -> Bool {
            let groupAttributes = try accessGroupAttributes(accessGroup)
            let primaryScope = Self.platformSpecificAttributes().merging(groupAttributes) { _, new in new }
            let primarySucceeded = deleteCryptoKeys(
                withNamespacePrefix: namespace,
                scopeAttributes: primaryScope
            )
            guard primarySucceeded else {
                return false
            }

            #if os(macOS)
                if !isFixtureKeychainActive {
                    return deleteCryptoKeys(
                        withNamespacePrefix: namespace,
                        scopeAttributes: Self.legacyScopeAttributes()
                    )
                }
            #endif

            return true
        }

        private func deleteCryptoKeys(
            withNamespacePrefix namespace: String,
            scopeAttributes: [String: Any]
        ) -> Bool {
            // Query to get all keys
            let query: [String: Any] = [
                kSecClass as String: kSecClassKey,
                kSecMatchLimit as String: kSecMatchLimitAll,
                kSecReturnAttributes as String: true,
            ].merging(scopeAttributes) { _, new in new }

            var result: AnyObject?
            let status = operations.copyMatching(query as CFDictionary, &result)

            if status == errSecSuccess, let items = result as? [[String: Any]] {
                var allSucceeded = true
                var matchedCount = 0

                // Filter and delete keys
                for item in items {
                    // For keys, check the application tag
                    if let tagData = item[kSecAttrApplicationTag as String] as? Data,
                       let tagString = String(data: tagData, encoding: .utf8),
                       tagString.hasPrefix("\(namespace).")
                    {
                        matchedCount += 1
                        LogManager.logInfo("AppleKeychainStore - Deleting key: \(tagString)")

                        let deleteQuery: [String: Any] = [
                            kSecClass as String: kSecClassKey,
                            kSecAttrApplicationTag as String: tagData,
                        ].merging(scopeAttributes) { _, new in new }

                        let deleteStatus = operations.delete(deleteQuery as CFDictionary)
                        if deleteStatus != errSecSuccess && deleteStatus != errSecItemNotFound {
                            LogManager.logError(
                                "AppleKeychainStore - Failed to delete key \(tagString): \(deleteStatus)"
                            )
                            allSucceeded = false
                        }
                    }
                }

                LogManager.logInfo(
                    "AppleKeychainStore - Deleted \(matchedCount) keys from keychain for namespace: \(namespace)"
                )
                return allSucceeded
            } else if status == errSecItemNotFound {
                LogManager.logInfo(
                    "AppleKeychainStore - No key items found in keychain for namespace: \(namespace)"
                )
                return true
            } else {
                LogManager.logError("AppleKeychainStore - Failed to query key keychain items: \(status)")
                return false
            }
        }

        // MARK: - DPoP Key Methods

        func storeDPoPKeyRepresentation(
            _ representation: Data,
            keyTag: String,
            accessGroup: String?
        ) throws {
            #if os(iOS) || os(tvOS)
                try storeDPoPKeyRepresentationiOS(
                    representation,
                    keyTag: keyTag,
                    accessGroup: accessGroup
                )
            #elseif os(macOS)
                try storeDPoPKeyRepresentationmacOS(
                    representation,
                    keyTag: keyTag,
                    accessGroup: accessGroup
                )
            #endif
        }

        func retrieveDPoPKeyRepresentation(keyTag: String, accessGroup: String?) throws -> Data {
            #if os(iOS) || os(tvOS)
                return try retrieveDPoPKeyRepresentationiOS(keyTag: keyTag, accessGroup: accessGroup)
            #elseif os(macOS)
                return try retrieveDPoPKeyRepresentationmacOS(keyTag: keyTag, accessGroup: accessGroup)
            #endif
        }

        func deleteDPoPKey(keyTag: String, accessGroup: String?) throws {
            #if os(iOS) || os(tvOS)
                try deleteDPoPKeyiOS(keyTag: keyTag, accessGroup: accessGroup)
            #elseif os(macOS)
                try deleteDPoPKeymacOS(keyTag: keyTag, accessGroup: accessGroup)
            #endif
        }

        // MARK: - iOS DPoP Key Implementation

        #if os(iOS) || os(tvOS)
            private func storeDPoPKeyRepresentationiOS(
                _ representation: Data,
                keyTag: String,
                accessGroup: String?
            ) throws {
                guard let tagData = keyTag.data(using: .utf8) else {
                    throw KeychainError.dataFormatError
                }

                var query: [String: Any] = [
                    kSecClass as String: kSecClassKey,
                    kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                    kSecAttrKeySizeInBits as String: 256,
                    kSecAttrApplicationTag as String: tagData,
                    kSecValueData as String: representation,
                    kSecAttrAccessible as String: Self.defaultAccessibility,
                ]
                query.merge(try accessGroupAttributes(accessGroup)) { _, new in new }

                // Delete any existing key first
                let deleteQuery: [String: Any] = [
                    kSecClass as String: kSecClassKey,
                    kSecAttrApplicationTag as String: tagData,
                ].merging(try accessGroupAttributes(accessGroup)) { _, new in new }

                let deleteStatus = operations.delete(deleteQuery as CFDictionary)
                LogManager.logDebug("AppleKeychainStore - iOS delete status: \(deleteStatus)")

                // Add the new key
                let status = operations.add(query as CFDictionary, nil)
                if status == errSecDuplicateItem {
                    // Try update
                    let updateAttributes: [String: Any] = [
                        kSecValueData as String: representation,
                    ]
                    let updateStatus = operations.update(
                        deleteQuery as CFDictionary, updateAttributes as CFDictionary
                    )
                    guard updateStatus == errSecSuccess else {
                        LogManager.logError("AppleKeychainStore - iOS update failed: \(updateStatus)")
                        throw KeychainError.itemStoreError(status: Int(updateStatus))
                    }
                    LogManager.logDebug("AppleKeychainStore - iOS key updated for tag \(keyTag)")
                } else if status != errSecSuccess {
                    LogManager.logError("AppleKeychainStore - iOS add failed: \(status)")
                    throw KeychainError.itemStoreError(status: Int(status))
                } else {
                    LogManager.logDebug("AppleKeychainStore - iOS key added for tag \(keyTag)")
                }
            }

            private func retrieveDPoPKeyRepresentationiOS(
                keyTag: String,
                accessGroup: String?
            ) throws -> Data {
                guard let tagData = keyTag.data(using: .utf8) else {
                    throw KeychainError.dataFormatError
                }

                let query: [String: Any] = [
                    kSecClass as String: kSecClassKey,
                    kSecAttrApplicationTag as String: tagData,
                    kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                    kSecReturnData as String: kCFBooleanTrue!,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                ].merging(try accessGroupAttributes(accessGroup)) { _, new in new }

                var item: CFTypeRef?
                let status = operations.copyMatching(query as CFDictionary, &item)

                guard status == errSecSuccess, let data = item as? Data else {
                    LogManager.logError(
                        "AppleKeychainStore - iOS failed to retrieve DPoP key for tag \(keyTag). Status: \(status)"
                    )
                    throw KeychainError.itemRetrievalError(status: Int(status))
                }

                LogManager.logDebug(
                    "AppleKeychainStore - iOS successfully retrieved DPoP key representation for tag \(keyTag)"
                )
                return data
            }

            private func deleteDPoPKeyiOS(
                keyTag: String,
                accessGroup: String?
            ) throws {
                guard let tagData = keyTag.data(using: .utf8) else {
                    throw KeychainError.dataFormatError
                }

                let query: [String: Any] = [
                    kSecClass as String: kSecClassKey,
                    kSecAttrApplicationTag as String: tagData,
                ].merging(try accessGroupAttributes(accessGroup)) { _, new in new }

                let status = operations.delete(query as CFDictionary)
                if status != errSecSuccess, status != errSecItemNotFound {
                    LogManager.logError(
                        "AppleKeychainStore - iOS failed to delete DPoP key for tag \(keyTag). Status: \(status)"
                    )
                    throw KeychainError.itemStoreError(status: Int(status))
                }

                LogManager.logDebug(
                    "AppleKeychainStore - iOS successfully deleted DPoP key for tag \(keyTag)"
                )
            }
        #endif

        // MARK: - macOS DPoP Key Implementation

        #if os(macOS)
            private func storeDPoPKeyRepresentationmacOS(
                _ representation: Data,
                keyTag: String,
                accessGroup: String?
            ) throws {
                LogManager.logDebug(
                    "AppleKeychainStore - Storing DPoP key on macOS using SecKey approach for tag: \(keyTag)"
                )

                // First, try to delete any existing key (multiple approaches)
                try? deleteDPoPKeymacOS(keyTag: keyTag, accessGroup: accessGroup)

                // Convert CryptoKit key to SecKey
                let keyData = representation
                let attributes: [String: Any] = [
                    kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                    kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
                    kSecAttrKeySizeInBits as String: 256,
                ]

                var error: Unmanaged<CFError>?
                guard
                    let secKey = SecKeyCreateWithData(keyData as CFData, attributes as CFDictionary, &error)
                else {
                    let errorDescription = error?.takeRetainedValue().localizedDescription ?? "unknown error"
                    LogManager.logError(
                        "AppleKeychainStore - Failed to create SecKey from P256 data: \(errorDescription)"
                    )

                    // Fallback: store as generic password
                    LogManager.logDebug(
                        "AppleKeychainStore - Falling back to generic password storage for tag: \(keyTag)"
                    )
                    try storeDPoPKeyRepresentationAsPasswordmacOS(
                        representation,
                        keyTag: keyTag,
                        accessGroup: accessGroup
                    )
                    return
                }

                // Store SecKey in keychain
                guard let tagData = keyTag.data(using: .utf8) else {
                    throw KeychainError.dataFormatError
                }

                let groupAttributes = try accessGroupAttributes(accessGroup)
                let baseQuery: [String: Any] = [
                    kSecClass as String: kSecClassKey,
                    kSecAttrApplicationTag as String: tagData,
                ]
                .merging(Self.platformSpecificAttributes()) { _, new in new }
                .merging(groupAttributes) { _, new in new }

                var query = baseQuery
                query[kSecValueRef as String] = secKey
                query[kSecAttrAccessible as String] = Self.defaultAccessibility

                let status = operations.add(query as CFDictionary, nil)
                if status == errSecDuplicateItem {
                    // Try update
                    let updateAttributes: [String: Any] = [
                        kSecValueRef as String: secKey,
                    ]
                    let updateStatus = operations.update(
                        baseQuery as CFDictionary, updateAttributes as CFDictionary
                    )
                    guard updateStatus == errSecSuccess else {
                        LogManager.logError("AppleKeychainStore - macOS SecKey update failed: \(updateStatus)")
                        // Fallback to password storage
                        try storeDPoPKeyRepresentationAsPasswordmacOS(
                            representation,
                            keyTag: keyTag,
                            accessGroup: accessGroup
                        )
                        return
                    }
                    deleteLegacySecKeyIfNeeded(tagData: tagData, keyTag: keyTag)
                    LogManager.logDebug("AppleKeychainStore - macOS SecKey updated for tag \(keyTag)")
                } else if status != errSecSuccess {
                    LogManager.logError("AppleKeychainStore - macOS SecKey add failed: \(status)")
                    // Fallback to password storage
                    try storeDPoPKeyRepresentationAsPasswordmacOS(
                        representation,
                        keyTag: keyTag,
                        accessGroup: accessGroup
                    )
                    return
                } else {
                    deleteLegacySecKeyIfNeeded(tagData: tagData, keyTag: keyTag)
                    LogManager.logDebug("AppleKeychainStore - macOS SecKey added for tag \(keyTag)")
                }
            }

            private func storeDPoPKeyRepresentationAsPasswordmacOS(
                _ representation: Data,
                keyTag: String,
                accessGroup: String?
            ) throws {
                LogManager.logDebug("AppleKeychainStore - Storing DPoP key as password for tag: \(keyTag)")

                let passwordKey = "\(keyTag).password"
                try store(
                    key: passwordKey,
                    value: representation,
                    namespace: "dpopkeys",
                    accessGroup: accessGroup
                )

                LogManager.logDebug(
                    "AppleKeychainStore - Successfully stored DPoP key as password for tag: \(keyTag)"
                )
            }

            private func retrieveDPoPKeyRepresentationmacOS(
                keyTag: String,
                accessGroup: String?
            ) throws -> Data {
                // First try to retrieve as SecKey
                do {
                    return try retrieveDPoPKeyRepresentationAsSecKeymacOS(
                        keyTag: keyTag,
                        accessGroup: accessGroup
                    )
                } catch let error as KeychainError {
                    // Only fall back to password storage when the SecKey item is genuinely absent.
                    // Propagate migration write errors or storage unavailability instead of masking them.
                    if case let .itemRetrievalError(status) = error, status == Int(errSecItemNotFound) {
                        LogManager.logDebug(
                            "AppleKeychainStore - SecKey not found, trying password fallback for tag: \(keyTag)"
                        )
                    } else {
                        throw error
                    }
                }

                return try retrieveDPoPKeyRepresentationAsPasswordmacOS(
                    keyTag: keyTag,
                    accessGroup: accessGroup
                )
            }

            private func extractExternalRepresentation(from secKeyRef: CFTypeRef) throws -> Data {
                var error: Unmanaged<CFError>?
                guard let keyData = SecKeyCopyExternalRepresentation(secKeyRef as! SecKey, &error) else {
                    let errorDescription = error?.takeRetainedValue().localizedDescription ?? "unknown error"
                    LogManager.logError(
                        "AppleKeychainStore - Failed to extract data from SecKey: \(errorDescription)"
                    )
                    throw KeychainError.unableToCreateKey
                }
                return keyData as Data
            }

            private func retrieveDPoPKeyRepresentationAsSecKeymacOS(
                keyTag: String,
                accessGroup: String?
            ) throws -> Data {
                guard let tagData = keyTag.data(using: .utf8) else {
                    throw KeychainError.dataFormatError
                }

                let groupAttributes = try accessGroupAttributes(accessGroup)
                let baseQuery: [String: Any] = [
                    kSecClass as String: kSecClassKey,
                    kSecAttrApplicationTag as String: tagData,
                ]
                .merging(Self.platformSpecificAttributes()) { _, new in new }
                .merging(groupAttributes) { _, new in new }

                var query = baseQuery
                query[kSecReturnRef as String] = kCFBooleanTrue!
                query[kSecMatchLimit as String] = kSecMatchLimitOne

                var item: CFTypeRef?
                let status = operations.copyMatching(query as CFDictionary, &item)

                if status == errSecItemNotFound, !isFixtureKeychainActive {
                    return try migrateLegacySecKeyIfPresent(
                        keyTag: keyTag,
                        tagData: tagData,
                        dataProtectionBaseQuery: baseQuery
                    )
                }

                guard status == errSecSuccess, let secKey = item else {
                    LogManager.logDebug(
                        "AppleKeychainStore - SecKey not found for tag \(keyTag). Status: \(status)"
                    )
                    throw KeychainError.itemRetrievalError(status: Int(status))
                }

                let keyData = try extractExternalRepresentation(from: secKey)
                LogManager.logDebug(
                    "AppleKeychainStore - Successfully retrieved DPoP key representation as SecKey for tag \(keyTag)"
                )
                return keyData
            }

            private func migrateLegacySecKeyIfPresent(
                keyTag: String,
                tagData: Data,
                dataProtectionBaseQuery: [String: Any]
            ) throws -> Data {
                var legacyQuery = legacySecKeyQuery(tagData: tagData)
                legacyQuery[kSecReturnRef as String] = kCFBooleanTrue!
                legacyQuery[kSecMatchLimit as String] = kSecMatchLimitOne

                var legacyItem: CFTypeRef?
                let legacyStatus = operations.copyMatching(legacyQuery as CFDictionary, &legacyItem)
                if legacyStatus == errSecItemNotFound {
                    LogManager.logDebug(
                        "AppleKeychainStore - SecKey not found for tag \(keyTag). Status: \(legacyStatus)"
                    )
                    throw KeychainError.itemRetrievalError(status: Int(legacyStatus))
                }
                guard legacyStatus == errSecSuccess, let legacySecKey = legacyItem else {
                    LogManager.logError(
                        "AppleKeychainStore - Failed to retrieve legacy SecKey for tag \(keyTag). Status: \(legacyStatus)"
                    )
                    throw KeychainError.itemRetrievalError(status: Int(legacyStatus))
                }

                let legacyKeyData = try extractExternalRepresentation(from: legacySecKey)
                let dpSecKey = try createInMemoryP256SecKey(from: legacyKeyData, keyTag: keyTag)

                var addAttrs = dataProtectionBaseQuery
                addAttrs[kSecValueRef as String] = dpSecKey
                addAttrs[kSecAttrAccessible as String] = Self.defaultAccessibility
                let addStatus = operations.add(addAttrs as CFDictionary, nil)

                switch addStatus {
                case errSecSuccess:
                    deleteLegacySecKeyIfNeeded(tagData: tagData, keyTag: keyTag)
                    LogManager.logDebug(
                        "AppleKeychainStore - Migrated legacy SecKey to Data Protection Keychain for tag \(keyTag)."
                    )
                    return legacyKeyData
                case errSecDuplicateItem:
                    // Concurrent migration race: remove the legacy copy and re-read the authoritative
                    // Data Protection SecKey.
                    deleteLegacySecKeyIfNeeded(tagData: tagData, keyTag: keyTag)
                    return try rereadDataProtectionSecKey(
                        keyTag: keyTag,
                        dataProtectionBaseQuery: dataProtectionBaseQuery
                    )
                default:
                    // Never delete the legacy copy if writing to the Data Protection Keychain failed.
                    LogManager.logError(
                        "AppleKeychainStore - Failed to migrate legacy SecKey to Data Protection Keychain for tag \(keyTag). Status: \(addStatus)"
                    )
                    throw KeychainError.itemStoreError(status: Int(addStatus))
                }
            }

            private func createInMemoryP256SecKey(from keyData: Data, keyTag: String) throws -> SecKey {
                let keyAttributes: [String: Any] = [
                    kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                    kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
                    kSecAttrKeySizeInBits as String: 256,
                ]
                var createError: Unmanaged<CFError>?
                guard
                    let secKey = SecKeyCreateWithData(
                        keyData as CFData,
                        keyAttributes as CFDictionary,
                        &createError
                    )
                else {
                    let errorDescription = createError?.takeRetainedValue().localizedDescription ?? "unknown error"
                    LogManager.logError(
                        "AppleKeychainStore - Failed to recreate SecKey during migration for tag \(keyTag): \(errorDescription)"
                    )
                    throw KeychainError.unableToCreateKey
                }
                return secKey
            }

            private func rereadDataProtectionSecKey(
                keyTag: String,
                dataProtectionBaseQuery: [String: Any]
            ) throws -> Data {
                var rereadQuery = dataProtectionBaseQuery
                rereadQuery[kSecReturnRef as String] = kCFBooleanTrue!
                rereadQuery[kSecMatchLimit as String] = kSecMatchLimitOne
                var rereadItem: CFTypeRef?
                let rereadStatus = operations.copyMatching(rereadQuery as CFDictionary, &rereadItem)
                guard rereadStatus == errSecSuccess, let rereadSecKey = rereadItem else {
                    LogManager.logError(
                        "AppleKeychainStore - Failed to re-read Data Protection SecKey after migration race for tag \(keyTag). Status: \(rereadStatus)"
                    )
                    throw KeychainError.itemRetrievalError(status: Int(rereadStatus))
                }
                return try extractExternalRepresentation(from: rereadSecKey)
            }

            private func retrieveDPoPKeyRepresentationAsPasswordmacOS(
                keyTag: String,
                accessGroup: String?
            ) throws -> Data {
                let passwordKey = "\(keyTag).password"

                do {
                    let data = try retrieve(
                        key: passwordKey,
                        namespace: "dpopkeys",
                        accessGroup: accessGroup
                    )
                    LogManager.logDebug(
                        "AppleKeychainStore - Successfully retrieved DPoP key representation as password for tag \(keyTag)"
                    )
                    return data
                } catch {
                    LogManager.logError(
                        "AppleKeychainStore - Failed to retrieve DPoP key as password for tag \(keyTag): \(error)"
                    )
                    throw error
                }
            }

            private func deleteDPoPKeymacOS(
                keyTag: String,
                accessGroup: String?
            ) throws {
                guard let tagData = keyTag.data(using: .utf8) else {
                    throw KeychainError.dataFormatError
                }

                // Both representations are live key material — retrieval reads either — so
                // attempt both deletions independently and only then report the first
                // failure; a SecKey failure must not strand the password fallback.
                let groupAttributes = try accessGroupAttributes(accessGroup)
                var firstFailure: (any Error)? = deleteDPoPSecKeymacOS(
                    tagData: tagData,
                    keyTag: keyTag,
                    groupAttributes: groupAttributes
                )

                // Delete password fallback (tolerates a missing item)
                let passwordKey = "\(keyTag).password"
                do {
                    try delete(key: passwordKey, namespace: "dpopkeys", accessGroup: accessGroup)
                } catch {
                    LogManager.logError(
                        "AppleKeychainStore - Failed to delete password fallback for tag \(keyTag): \(error)"
                    )
                    if firstFailure == nil {
                        firstFailure = error
                    }
                }

                if let firstFailure {
                    throw firstFailure
                }
            }

            private func deleteDPoPSecKeymacOS(
                tagData: Data,
                keyTag: String,
                groupAttributes: [String: Any]
            ) -> (any Error)? {
                let keyQuery: [String: Any] = [
                    kSecClass as String: kSecClassKey,
                    kSecAttrApplicationTag as String: tagData,
                ]
                .merging(Self.platformSpecificAttributes()) { _, new in new }
                .merging(groupAttributes) { _, new in new }
                let keyStatus = operations.delete(keyQuery as CFDictionary)
                LogManager.logDebug("AppleKeychainStore - macOS SecKey delete status: \(keyStatus)")
                if keyStatus != errSecSuccess, keyStatus != errSecItemNotFound {
                    LogManager.logError(
                        "AppleKeychainStore - Failed to delete macOS SecKey for tag \(keyTag). Status: \(keyStatus)"
                    )
                    return KeychainError.deletionError(status: Int(keyStatus))
                }
                guard !isFixtureKeychainActive else { return nil }
                let legacyKeyStatus = operations.delete(legacySecKeyQuery(tagData: tagData) as CFDictionary)
                LogManager.logDebug("AppleKeychainStore - macOS legacy SecKey delete status: \(legacyKeyStatus)")
                if legacyKeyStatus != errSecSuccess, legacyKeyStatus != errSecItemNotFound {
                    LogManager.logError(
                        "AppleKeychainStore - Failed to delete legacy macOS SecKey for tag \(keyTag). Status: \(legacyKeyStatus)"
                    )
                    return KeychainError.deletionError(status: Int(legacyKeyStatus))
                }
                return nil
            }
        #endif
    }

#endif
