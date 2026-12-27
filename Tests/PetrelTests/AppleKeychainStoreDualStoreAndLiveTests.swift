#if os(macOS)
    import Foundation
    @_spi(Fixtures) @testable import Petrel
    import Security
    import Testing

    @Suite("Apple Keychain Store macOS Dual-Store and Live Keychain", .serialized)
    struct AppleKeychainStoreDualStoreAndLiveTests {
        private static var hasDataProtectionKeychainEntitlement: Bool {
            #if DEBUG
                if FixtureLaunch.keychain != nil {
                    return false
                }
            #endif
            guard let task = SecTaskCreateFromSelf(nil) else { return false }
            if let groups = SecTaskCopyValueForEntitlement(
                task,
                "keychain-access-groups" as CFString,
                nil
            ) as? [String], !groups.isEmpty {
                return true
            }
            if let appID = SecTaskCopyValueForEntitlement(
                task,
                "com.apple.application-identifier" as CFString,
                nil
            ) as? String, !appID.isEmpty {
                return true
            }
            return false
        }

        @Test("macOS delete removes items from both Data Protection and legacy keychains")
        func macOSDeleteRemovesDataProtectionAndLegacyItems() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let recorder = KeychainOperationRecorder(deleteStatuses: [errSecSuccess, errSecSuccess])
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            try store.delete(key: "session", namespace: "ns", accessGroup: accessGroup)

            #expect(recorder.deleteQueries.count == 2)
            #expect(recorder.deleteQueries[0][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(recorder.deleteQueries[0][kSecAttrAccessGroup as String] as? String == accessGroup)
            #expect(recorder.deleteQueries[1][kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(recorder.deleteQueries[1][kSecAttrAccount as String] as? String == "ns.session")
        }

        @Test("macOS deleteAll removes both Data Protection and legacy generic passwords and crypto keys")
        func macOSDeleteAllRemovesDataProtectionAndLegacyItems() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let dpAccounts: [[String: Any]] = [[kSecAttrAccount as String: "ns.dpItem"]]
            let legacyAccounts: [[String: Any]] = [[kSecAttrAccount as String: "ns.legacyItem"]]
            let dpKeys: [[String: Any]] = [[kSecAttrApplicationTag as String: Data("ns.dpKey".utf8)]]
            let legacyKeys: [[String: Any]] = [[kSecAttrApplicationTag as String: Data("ns.legacyKey".utf8)]]
            let recorder = KeychainOperationRecorder(
                copyMatchingStatuses: [errSecSuccess, errSecSuccess, errSecSuccess, errSecSuccess],
                copyMatchingResults: [
                    dpAccounts as NSArray,
                    legacyAccounts as NSArray,
                    dpKeys as NSArray,
                    legacyKeys as NSArray,
                ],
                deleteStatuses: [errSecSuccess, errSecSuccess, errSecSuccess, errSecSuccess]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            try store.deleteAll(namespace: "ns", accessGroup: accessGroup)

            #expect(recorder.copyMatchingQueries.count == 4)
            #expect(recorder.copyMatchingQueries[0][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(recorder.copyMatchingQueries[1][kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(recorder.copyMatchingQueries[2][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(recorder.copyMatchingQueries[3][kSecUseDataProtectionKeychain as String] as? Bool == false)

            #expect(recorder.deleteQueries.count == 4)
            #expect(recorder.deleteQueries[0][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(recorder.deleteQueries[0][kSecAttrAccount as String] as? String == "ns.dpItem")
            #expect(recorder.deleteQueries[1][kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(recorder.deleteQueries[1][kSecAttrAccount as String] as? String == "ns.legacyItem")
            #expect(recorder.deleteQueries[2][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(recorder.deleteQueries[2][kSecAttrApplicationTag as String] as? Data == Data("ns.dpKey".utf8))
            #expect(recorder.deleteQueries[3][kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(recorder.deleteQueries[3][kSecAttrApplicationTag as String] as? Data == Data("ns.legacyKey".utf8))
        }

        @Test("macOS deleteDPoPKey removes both Data Protection and legacy SecKey and password items")
        func macOSDeleteDPoPKeyRemovesDataProtectionAndLegacyItems() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let recorder = KeychainOperationRecorder(
                deleteStatuses: [errSecSuccess, errSecSuccess, errSecSuccess, errSecSuccess]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            try store.deleteDPoPKey(keyTag: "ns.dpop.did:plc:alice", accessGroup: accessGroup)

            #expect(recorder.deleteQueries.count == 4)
            #expect(recorder.deleteQueries[0][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(recorder.deleteQueries[0][kSecClass as String] as? String == kSecClassKey as String)
            #expect(recorder.deleteQueries[1][kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(recorder.deleteQueries[1][kSecClass as String] as? String == kSecClassKey as String)
            #expect(recorder.deleteQueries[2][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(recorder.deleteQueries[2][kSecClass as String] as? String == kSecClassGenericPassword as String)
            #expect(recorder.deleteQueries[3][kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(recorder.deleteQueries[3][kSecClass as String] as? String == kSecClassGenericPassword as String)
        }

        @Test(
            "signed macOS store survives cache clear and reads back from real Data Protection Keychain",
            .enabled(if: Self.hasDataProtectionKeychainEntitlement)
        )
        func signedMacOSStoreSurvivesCacheClearAndReadsFromKeychain() async throws {
            try await withSerializedStorageOverrideTest {
                KeychainManager._setStorageOverride(nil)
                KeychainManager.clearCache()

                let namespace = "petrel.live.dpk.\(UUID().uuidString)"
                let key = "session"
                let payload = Data("signed-mac-roundtrip-\(UUID().uuidString)".utf8)
                let dpopTag = "\(namespace).dpop"
                let (_, dpopData) = try makeInMemoryP256SecKeyForTests()

                defer {
                    try? KeychainManager.delete(key: key, namespace: namespace)
                    try? KeychainManager.deleteDPoPKey(keyTag: dpopTag)
                    KeychainManager.clearCache()
                }

                try KeychainManager.store(key: key, value: payload, namespace: namespace)
                KeychainManager.clearCache()
                let retrieved = try KeychainManager.retrieve(key: key, namespace: namespace)
                #expect(retrieved == payload)

                try KeychainManager.storeDPoPKeyRepresentation(dpopData, keyTag: dpopTag)
                let retrievedDPoP = try KeychainManager.retrieveDPoPKeyRepresentation(keyTag: dpopTag)
                #expect(retrievedDPoP == dpopData)
            }
        }
    }
#endif
