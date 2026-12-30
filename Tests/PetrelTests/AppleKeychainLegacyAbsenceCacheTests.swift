#if os(macOS)
    import Foundation
    @testable import Petrel
    import Security
    import Testing

    @Suite("Apple Keychain Store macOS Legacy Absence Cache", .serialized)
    struct AppleKeychainLegacyAbsenceCacheTests {
        @Test("macOS second store for same generic password skips legacy delete")
        func macOSSecondStoreSkipsLegacyDelete() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let recorder = KeychainOperationRecorder(
                updateStatuses: [errSecItemNotFound, errSecSuccess],
                addStatuses: [errSecSuccess],
                deleteStatuses: [errSecSuccess]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            try store.store(key: "dpopNonces.did:plc:alice", value: Data("v1".utf8), namespace: "test", accessGroup: accessGroup)
            try store.store(key: "dpopNonces.did:plc:alice", value: Data("v2".utf8), namespace: "test", accessGroup: accessGroup)

            let legacyDeletes = recorder.deleteQueries.filter {
                $0[kSecUseDataProtectionKeychain as String] as? Bool == false
            }
            #expect(legacyDeletes.count == 1)
            #expect(legacyDeletes[0][kSecAttrAccount as String] as? String == "test.dpopNonces.did:plc:alice")
        }

        @Test("macOS second delete for same generic password skips legacy delete")
        func macOSSecondDeleteSkipsLegacyDelete() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let recorder = KeychainOperationRecorder(
                deleteStatuses: [errSecSuccess, errSecSuccess, errSecItemNotFound]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            try store.delete(key: "session.temp.did:plc:alice", namespace: "test", accessGroup: accessGroup)
            try store.delete(key: "session.temp.did:plc:alice", namespace: "test", accessGroup: accessGroup)

            let dpDeletes = recorder.deleteQueries.filter {
                $0[kSecUseDataProtectionKeychain as String] as? Bool == true
            }
            let legacyDeletes = recorder.deleteQueries.filter {
                $0[kSecUseDataProtectionKeychain as String] as? Bool == false
            }
            #expect(dpDeletes.count == 2)
            #expect(legacyDeletes.count == 1)
        }

        @Test("macOS legacy read miss marks key absent so subsequent store and delete skip legacy delete")
        func macOSLegacyReadMissSkipsLaterLegacyDeletes() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let recorder = KeychainOperationRecorder(
                copyMatchingStatuses: [errSecItemNotFound, errSecItemNotFound],
                copyMatchingResults: [nil, nil],
                updateStatuses: [errSecItemNotFound],
                addStatuses: [errSecSuccess],
                deleteStatuses: [errSecSuccess]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            #expect(throws: KeychainError.self) {
                _ = try store.retrieve(key: "session.did:plc:alice", namespace: "test", accessGroup: accessGroup)
            }
            try store.store(key: "session.did:plc:alice", value: Data("v1".utf8), namespace: "test", accessGroup: accessGroup)
            try store.delete(key: "session.did:plc:alice", namespace: "test", accessGroup: accessGroup)

            let legacyDeletes = recorder.deleteQueries.filter {
                $0[kSecUseDataProtectionKeychain as String] as? Bool == false
            }
            let dpDeletes = recorder.deleteQueries.filter {
                $0[kSecUseDataProtectionKeychain as String] as? Bool == true
            }
            #expect(legacyDeletes.isEmpty)
            #expect(dpDeletes.count == 1)
        }

        @Test("macOS deleteAll clears legacy absence cache for affected namespace only")
        func macOSDeleteAllClearsLegacyAbsenceCacheForNamespace() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let recorder = KeychainOperationRecorder(
                copyMatchingStatuses: [errSecItemNotFound, errSecItemNotFound, errSecItemNotFound, errSecItemNotFound],
                copyMatchingResults: [nil, nil, nil, nil],
                updateStatuses: [errSecSuccess, errSecSuccess, errSecSuccess, errSecSuccess],
                deleteStatuses: [errSecItemNotFound, errSecItemNotFound, errSecItemNotFound]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            try store.store(key: "item", value: Data("a".utf8), namespace: "nsA", accessGroup: accessGroup)
            try store.store(key: "item", value: Data("b".utf8), namespace: "nsB", accessGroup: accessGroup)
            try store.deleteAll(namespace: "nsA", accessGroup: accessGroup)

            try store.store(key: "item", value: Data("a2".utf8), namespace: "nsA", accessGroup: accessGroup)
            try store.store(key: "item", value: Data("b2".utf8), namespace: "nsB", accessGroup: accessGroup)

            let legacyAccounts = recorder.deleteQueries
                .filter { $0[kSecUseDataProtectionKeychain as String] as? Bool == false }
                .compactMap { $0[kSecAttrAccount as String] as? String }
            #expect(legacyAccounts == ["nsA.item", "nsB.item", "nsA.item"])
        }

        @Test("macOS legacy absence cache is bounded at 500 entries")
        func macOSLegacyAbsenceCacheIsBounded() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let recorder = KeychainOperationRecorder(
                updateStatuses: Array(repeating: errSecSuccess, count: 502),
                deleteStatuses: Array(repeating: errSecItemNotFound, count: 502)
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            for idx in 0 ..< 501 {
                try store.store(key: "k\(idx)", value: Data("v".utf8), namespace: "ns", accessGroup: accessGroup)
            }
            // The 501st distinct key reset the bounded set; re-storing k0 must re-check legacy once.
            try store.store(key: "k0", value: Data("v2".utf8), namespace: "ns", accessGroup: accessGroup)

            let legacyDeletes = recorder.deleteQueries.filter {
                $0[kSecUseDataProtectionKeychain as String] as? Bool == false
            }
            #expect(legacyDeletes.count == 502)
        }

        @Test("macOS failed legacy cleanup on store is retried until it succeeds")
        func macOSFailedLegacyCleanupOnStoreIsRetried() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let recorder = KeychainOperationRecorder(
                updateStatuses: [errSecItemNotFound, errSecSuccess, errSecSuccess],
                addStatuses: [errSecSuccess],
                deleteStatuses: [errSecInteractionNotAllowed, errSecSuccess]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            // First store fails legacy cleanup; key must NOT be marked absent.
            try store.store(key: "session.did:plc:alice", value: Data("v1".utf8), namespace: "test", accessGroup: accessGroup)
            // Second store retries legacy cleanup and succeeds; key is now marked absent.
            try store.store(key: "session.did:plc:alice", value: Data("v2".utf8), namespace: "test", accessGroup: accessGroup)
            // Third store skips legacy cleanup now that absence is confirmed.
            try store.store(key: "session.did:plc:alice", value: Data("v3".utf8), namespace: "test", accessGroup: accessGroup)

            let legacyDeletes = recorder.deleteQueries.filter {
                $0[kSecUseDataProtectionKeychain as String] as? Bool == false
            }
            #expect(legacyDeletes.count == 2)
            #expect(legacyDeletes.allSatisfy {
                $0[kSecClass as String] as? String == kSecClassGenericPassword as String
                    && $0[kSecAttrAccount as String] as? String == "test.session.did:plc:alice"
                    && $0[kSecAttrAccessGroup as String] == nil
            })
        }

        @Test("macOS failed legacy cleanup on delete is retried until it succeeds")
        func macOSFailedLegacyCleanupOnDeleteIsRetried() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let recorder = KeychainOperationRecorder(
                deleteStatuses: [
                    errSecSuccess, errSecInteractionNotAllowed,
                    errSecItemNotFound, errSecItemNotFound,
                    errSecItemNotFound,
                ]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            // First delete fails legacy cleanup and throws; key must NOT be marked absent.
            #expect(throws: KeychainError.self) {
                try store.delete(key: "session.temp.did:plc:alice", namespace: "test", accessGroup: accessGroup)
            }
            // Second delete retries legacy cleanup and gets errSecItemNotFound; key is now marked absent.
            try store.delete(key: "session.temp.did:plc:alice", namespace: "test", accessGroup: accessGroup)
            // Third delete skips legacy cleanup now that absence is confirmed.
            try store.delete(key: "session.temp.did:plc:alice", namespace: "test", accessGroup: accessGroup)

            let dpDeletes = recorder.deleteQueries.filter {
                $0[kSecUseDataProtectionKeychain as String] as? Bool == true
            }
            let legacyDeletes = recorder.deleteQueries.filter {
                $0[kSecUseDataProtectionKeychain as String] as? Bool == false
            }
            #expect(dpDeletes.count == 3)
            #expect(legacyDeletes.count == 2)
            #expect(legacyDeletes.allSatisfy {
                $0[kSecClass as String] as? String == kSecClassGenericPassword as String
                    && $0[kSecAttrAccount as String] as? String == "test.session.temp.did:plc:alice"
                    && $0[kSecAttrAccessGroup as String] == nil
            })
        }
    }
#endif
