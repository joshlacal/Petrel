#if os(macOS)
    import Foundation
    @testable import Petrel
    import Security
    import Testing

    func makeInMemoryP256SecKeyForTests() throws -> (secKey: SecKey, externalRepresentation: Data) {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var createError: Unmanaged<CFError>?
        let secKey = try #require(SecKeyCreateRandomKey(attributes as CFDictionary, &createError))
        var exportError: Unmanaged<CFError>?
        let data = try #require(SecKeyCopyExternalRepresentation(secKey, &exportError)) as Data
        return (secKey, data)
    }

    @Suite("Apple Keychain Store macOS Migration", .serialized)
    struct AppleKeychainStoreMigrationTests {
        @Test("macOS primary generic password queries set Data Protection Keychain and legacy cleanup sets false")
        func macOSPrimaryGenericPasswordQueriesSetKeychainFlags() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let sampleData = Data("session-payload".utf8)
            let recorder = KeychainOperationRecorder(
                copyMatchingStatuses: [errSecSuccess],
                copyMatchingResults: [sampleData as CFData],
                updateStatuses: [errSecItemNotFound],
                addStatuses: [errSecSuccess],
                deleteStatuses: [errSecItemNotFound, errSecSuccess, errSecItemNotFound]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            try store.store(key: "session", value: sampleData, namespace: "test", accessGroup: accessGroup)
            let retrieved = try store.retrieve(key: "session", namespace: "test", accessGroup: accessGroup)
            #expect(retrieved == sampleData)
            try store.delete(key: "session", namespace: "test", accessGroup: accessGroup)

            let storeUpdateQuery = try #require(recorder.updateQueries.first?.0)
            #expect(storeUpdateQuery[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(storeUpdateQuery[kSecAttrSynchronizable as String] as? Bool == false)
            #expect(storeUpdateQuery[kSecAttrAccessGroup as String] as? String == accessGroup)

            let storeAddQuery = try #require(recorder.addQueries.first)
            #expect(storeAddQuery[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(storeAddQuery[kSecAttrSynchronizable as String] as? Bool == false)
            #expect(storeAddQuery[kSecAttrAccessGroup as String] as? String == accessGroup)

            let readQuery = try #require(recorder.copyMatchingQueries.first)
            #expect(readQuery[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(readQuery[kSecAttrSynchronizable as String] as? Bool == false)
            #expect(readQuery[kSecAttrAccessGroup as String] as? String == accessGroup)

            #expect(recorder.deleteQueries.count == 2)
            #expect(recorder.deleteQueries[0][kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(recorder.deleteQueries[1][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(recorder.deleteQueries[1][kSecAttrAccessGroup as String] as? String == accessGroup)
        }

        @Test("macOS primary DPoP queries set Data Protection Keychain and legacy cleanup sets false")
        func macOSPrimaryDPoPQueriesSetKeychainFlags() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let keyTag = "test.dpop.did:plc:alice"
            let tagData = try #require(keyTag.data(using: .utf8))
            let (dpopKey, dpopData) = try makeInMemoryP256SecKeyForTests()
            let recorder = KeychainOperationRecorder(
                copyMatchingStatuses: [errSecSuccess],
                copyMatchingResults: [dpopKey],
                addStatuses: [errSecSuccess],
                deleteStatuses: Array(repeating: errSecItemNotFound, count: 8)
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            try store.storeDPoPKeyRepresentation(dpopData, keyTag: keyTag, accessGroup: accessGroup)
            let retrievedDPoP = try store.retrieveDPoPKeyRepresentation(keyTag: keyTag, accessGroup: accessGroup)
            #expect(retrievedDPoP == dpopData)
            try store.deleteDPoPKey(keyTag: keyTag, accessGroup: accessGroup)

            // Store: pre-store delete (DP/legacy SecKey + DP/legacy password), DP SecKey add, post-add legacy SecKey cleanup.
            // Retrieve: DP SecKey copyMatching.
            // Delete: DP/legacy SecKey + DP password (second legacy password delete skipped via absence cache).
            #expect(recorder.calls == [
                .delete, .delete, .delete, .delete,
                .add, .delete,
                .copyMatching,
                .delete, .delete, .delete,
            ])

            let dpAdd = try #require(recorder.addQueries.first)
            #expect(dpAdd[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(dpAdd[kSecAttrSynchronizable as String] as? Bool == false)
            #expect(dpAdd[kSecAttrAccessGroup as String] as? String == accessGroup)

            let readQuery = try #require(recorder.copyMatchingQueries.first)
            #expect(readQuery[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(readQuery[kSecAttrSynchronizable as String] as? Bool == false)
            #expect(readQuery[kSecAttrAccessGroup as String] as? String == accessGroup)

            assertPrimaryDPoPCleanupDeletes(
                recorder.deleteQueries,
                tagData: tagData,
                passwordAccount: "dpopkeys.\(keyTag).password",
                accessGroup: accessGroup
            )
        }

        private func assertPrimaryDPoPCleanupDeletes(
            _ deleteQueries: [[String: Any]],
            tagData: Data,
            passwordAccount: String,
            accessGroup: String
        ) {
            let dpDeletes = deleteQueries.filter { $0[kSecUseDataProtectionKeychain as String] as? Bool == true }
            let legacyDeletes = deleteQueries.filter { $0[kSecUseDataProtectionKeychain as String] as? Bool == false }
            #expect(dpDeletes.count == 4)
            #expect(legacyDeletes.count == 4)

            for query in dpDeletes {
                #expect(query[kSecAttrSynchronizable as String] as? Bool == false)
                #expect(query[kSecAttrAccessGroup as String] as? String == accessGroup)
            }
            for query in legacyDeletes {
                #expect(query[kSecAttrAccessGroup as String] == nil)
            }

            let dpSecKeyDeletes = dpDeletes.filter { $0[kSecClass as String] as? String == kSecClassKey as String }
            let dpPasswordDeletes = dpDeletes.filter {
                $0[kSecClass as String] as? String == kSecClassGenericPassword as String
            }
            #expect(dpSecKeyDeletes.count == 2)
            #expect(dpPasswordDeletes.count == 2)
            #expect(dpSecKeyDeletes.allSatisfy { $0[kSecAttrApplicationTag as String] as? Data == tagData })
            #expect(dpPasswordDeletes.allSatisfy { $0[kSecAttrAccount as String] as? String == passwordAccount })

            let legacySecKeyDeletes = legacyDeletes.filter { $0[kSecClass as String] as? String == kSecClassKey as String }
            let legacyPasswordDeletes = legacyDeletes.filter {
                $0[kSecClass as String] as? String == kSecClassGenericPassword as String
            }
            #expect(legacySecKeyDeletes.count == 3)
            #expect(legacyPasswordDeletes.count == 1)
            #expect(legacySecKeyDeletes.allSatisfy { $0[kSecAttrApplicationTag as String] as? Data == tagData })
            #expect(legacyPasswordDeletes.first?[kSecAttrAccount as String] as? String == passwordAccount)
        }

        @Test("macOS retrieve migrates legacy generic password to Data Protection Keychain and deletes legacy copy")
        func macOSRetrieveMigratesLegacyGenericPassword() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let legacyPayload = Data("legacy-gateway-session".utf8)
            let recorder = KeychainOperationRecorder(
                copyMatchingStatuses: [errSecItemNotFound, errSecSuccess],
                copyMatchingResults: [nil, legacyPayload as CFData],
                addStatuses: [errSecSuccess],
                deleteStatuses: [errSecSuccess]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            let retrieved = try store.retrieve(
                key: "gatewaySession.did:plc:alice",
                namespace: "blue.catbird",
                accessGroup: accessGroup
            )

            #expect(retrieved == legacyPayload)
            #expect(recorder.calls == [.copyMatching, .copyMatching, .add, .delete])

            let dpRead = recorder.copyMatchingQueries[0]
            #expect(dpRead[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(dpRead[kSecAttrSynchronizable as String] as? Bool == false)
            #expect(dpRead[kSecAttrAccessGroup as String] as? String == accessGroup)

            let legacyRead = recorder.copyMatchingQueries[1]
            #expect(legacyRead[kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(legacyRead[kSecAttrAccessGroup as String] == nil)

            let dpAdd = try #require(recorder.addQueries.first)
            #expect(dpAdd[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(dpAdd[kSecAttrSynchronizable as String] as? Bool == false)
            #expect(dpAdd[kSecAttrAccessGroup as String] as? String == accessGroup)
            #expect(dpAdd[kSecValueData as String] as? Data == legacyPayload)

            let legacyDelete = try #require(recorder.deleteQueries.first)
            #expect(legacyDelete[kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(legacyDelete[kSecAttrAccessGroup as String] == nil)
            #expect(legacyDelete[kSecAttrAccount as String] as? String == "blue.catbird.gatewaySession.did:plc:alice")
        }

        @Test("macOS failed Data Protection write during migration returns error and preserves legacy item")
        func macOSMigrationWriteFailurePreservesLegacyItem() {
            let legacyPayload = Data("legacy-oauth-session".utf8)
            let recorder = KeychainOperationRecorder(
                copyMatchingStatuses: [errSecItemNotFound, errSecSuccess],
                copyMatchingResults: [nil, legacyPayload as CFData],
                addStatuses: [errSecInteractionNotAllowed]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "test.group")

            #expect(throws: KeychainError.self) {
                _ = try store.retrieve(key: "session.did:plc:alice", namespace: "test", accessGroup: "group.shared")
            }
            #expect(recorder.calls == [.copyMatching, .copyMatching, .add])
            #expect(recorder.copyMatchingQueries[1][kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(recorder.deleteQueries.isEmpty)
        }

        @Test("macOS concurrent migration race deletes legacy item and returns authoritative Data Protection value")
        func macOSConcurrentMigrationRaceReturnsAuthoritativeValue() throws {
            let legacyPayload = Data("stale-legacy-token".utf8)
            let authoritativePayload = Data("authoritative-dp-token".utf8)
            let recorder = KeychainOperationRecorder(
                copyMatchingStatuses: [errSecItemNotFound, errSecSuccess, errSecSuccess],
                copyMatchingResults: [nil, legacyPayload as CFData, authoritativePayload as CFData],
                addStatuses: [errSecDuplicateItem],
                deleteStatuses: [errSecSuccess]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "test.group")

            let retrieved = try store.retrieve(key: "session.did:plc:alice", namespace: "test", accessGroup: "group.shared")

            #expect(retrieved == authoritativePayload)
            #expect(recorder.calls == [.copyMatching, .copyMatching, .add, .delete, .copyMatching])
            #expect(recorder.copyMatchingQueries[1][kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(recorder.deleteQueries.count == 1)
            #expect(recorder.deleteQueries[0][kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(recorder.copyMatchingQueries[2][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(recorder.copyMatchingQueries[2][kSecAttrAccessGroup as String] as? String == "group.shared")
        }

        @Test("macOS retrieveDPoPKeyRepresentation migrates legacy SecKey and deletes legacy copy")
        func macOSRetrieveDPoPMigratesLegacySecKey() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let (legacySecKey, expectedData) = try makeInMemoryP256SecKeyForTests()
            let recorder = KeychainOperationRecorder(
                copyMatchingStatuses: [errSecItemNotFound, errSecSuccess],
                copyMatchingResults: [nil, legacySecKey],
                addStatuses: [errSecSuccess],
                deleteStatuses: [errSecSuccess]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            let retrieved = try store.retrieveDPoPKeyRepresentation(
                keyTag: "test.dpop.did:plc:alice",
                accessGroup: accessGroup
            )

            #expect(retrieved == expectedData)
            #expect(recorder.calls == [.copyMatching, .copyMatching, .add, .delete])
            #expect(recorder.copyMatchingQueries[1][kSecUseDataProtectionKeychain as String] as? Bool == false)
            let dpAdd = try #require(recorder.addQueries.first)
            #expect(dpAdd[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(dpAdd[kSecAttrSynchronizable as String] as? Bool == false)
            #expect(dpAdd[kSecAttrAccessGroup as String] as? String == accessGroup)
            let legacyDelete = try #require(recorder.deleteQueries.first)
            #expect(legacyDelete[kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(legacyDelete[kSecClass as String] as? String == kSecClassKey as String)
        }

        @Test("macOS DPoP SecKey migration write failure returns error and leaves legacy key intact")
        func macOSDPoPMigrationWriteFailurePreservesLegacyKey() throws {
            let (legacySecKey, _) = try makeInMemoryP256SecKeyForTests()
            let recorder = KeychainOperationRecorder(
                copyMatchingStatuses: [errSecItemNotFound, errSecSuccess],
                copyMatchingResults: [nil, legacySecKey],
                addStatuses: [errSecInteractionNotAllowed]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "test.group")

            #expect(throws: KeychainError.self) {
                _ = try store.retrieveDPoPKeyRepresentation(keyTag: "test.dpop.did:plc:alice", accessGroup: "group.shared")
            }
            #expect(recorder.calls == [.copyMatching, .copyMatching, .add])
            #expect(recorder.copyMatchingQueries[1][kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(recorder.deleteQueries.isEmpty)
        }

        @Test("macOS DPoP SecKey concurrent migration race returns authoritative Data Protection key")
        func macOSDPoPConcurrentMigrationRaceReturnsAuthoritativeKey() throws {
            let (legacySecKey, _) = try makeInMemoryP256SecKeyForTests()
            let (dpSecKey, authoritativeData) = try makeInMemoryP256SecKeyForTests()
            let recorder = KeychainOperationRecorder(
                copyMatchingStatuses: [errSecItemNotFound, errSecSuccess, errSecSuccess],
                copyMatchingResults: [nil, legacySecKey, dpSecKey],
                addStatuses: [errSecDuplicateItem],
                deleteStatuses: [errSecSuccess]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "test.group")

            let retrieved = try store.retrieveDPoPKeyRepresentation(
                keyTag: "test.dpop.did:plc:alice",
                accessGroup: "group.shared"
            )

            #expect(retrieved == authoritativeData)
            #expect(recorder.calls == [.copyMatching, .copyMatching, .add, .delete, .copyMatching])
            #expect(recorder.copyMatchingQueries[1][kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(recorder.deleteQueries.count == 1)
            #expect(recorder.deleteQueries[0][kSecUseDataProtectionKeychain as String] as? Bool == false)
            #expect(recorder.copyMatchingQueries[2][kSecUseDataProtectionKeychain as String] as? Bool == true)
        }
    }
#endif
