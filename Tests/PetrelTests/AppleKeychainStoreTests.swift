#if os(iOS) || os(macOS)

import Foundation
import Security
import Testing
@_spi(Fixtures) @testable import Petrel

@Suite("Apple Keychain Store", .serialized)
struct AppleKeychainStoreTests {
    @Test("replacement failure preserves the existing item without deleting")
    func replacementFailureIsAtomic() {
        let recorder = KeychainOperationRecorder(updateStatuses: [-50])
        let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "test.group")

        #expect(throws: KeychainError.self) {
            try store.store(key: "session", value: Data("new".utf8), namespace: "test", accessGroup: "group.test")
        }
        #expect(recorder.calls == [.update])
        #expect(recorder.lastUpdateData == Data("new".utf8))
    }

    @Test("absent item uses add")
    func absentItemUsesAdd() throws {
        let recorder = KeychainOperationRecorder(updateStatuses: [errSecItemNotFound], addStatuses: [errSecSuccess])
        let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "test.group")

        try store.store(key: "session", value: Data("new".utf8), namespace: "test", accessGroup: nil)

        #if os(macOS)
            #expect(recorder.calls == [.update, .add, .delete])
        #else
            #expect(recorder.calls == [.update, .add])
        #endif
    }

    @Test("duplicate add retries update")
    func duplicateAddRetriesUpdate() throws {
        let recorder = KeychainOperationRecorder(updateStatuses: [errSecItemNotFound, errSecSuccess], addStatuses: [errSecDuplicateItem])
        let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "test.group")

        try store.store(key: "session", value: Data("new".utf8), namespace: "test", accessGroup: nil)

        #if os(macOS)
            #expect(recorder.calls == [.update, .add, .update, .delete])
        #else
            #expect(recorder.calls == [.update, .add, .update])
        #endif
    }

    @Test("successful replacement only updates")
    func successfulReplacementOnlyUpdates() throws {
        let recorder = KeychainOperationRecorder(updateStatuses: [errSecSuccess])
        let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "test.group")

        try store.store(key: "session", value: Data("new".utf8), namespace: "test", accessGroup: nil)

        #if os(macOS)
            #expect(recorder.calls == [.update, .delete])
        #else
            #expect(recorder.calls == [.update])
        #endif
    }

    @Test("queries include named access group explicitly")
    func queriesIncludeNamedAccessGroup() throws {
        let testData = Data("sample-value".utf8)
        let recorder = KeychainOperationRecorder(
            copyMatchingStatuses: [errSecSuccess],
            copyMatchingResults: [testData as CFData],
            updateStatuses: [errSecSuccess]
        )
        let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "test.group")

        try store.store(key: "item", value: testData, namespace: "test", accessGroup: "group.test.named")
        _ = try store.retrieve(key: "item", namespace: "test", accessGroup: "group.test.named")
        try store.delete(key: "item", namespace: "test", accessGroup: "group.test.named")

        #expect(recorder.updateQueries.first?.0[kSecAttrAccessGroup as String] as? String == "group.test.named")
        #expect(recorder.copyMatchingQueries.first?[kSecAttrAccessGroup as String] as? String == "group.test.named")
        #if os(macOS)
            let primaryDeleteQuery = recorder.deleteQueries.first {
                ($0[kSecUseDataProtectionKeychain as String] as? Bool) == true
            }
            #expect(primaryDeleteQuery?[kSecAttrAccessGroup as String] as? String == "group.test.named")
        #else
            #expect(recorder.deleteQueries.first?[kSecAttrAccessGroup as String] as? String == "group.test.named")
        #endif
    }

    @Test("queries include resolved default access group when accessGroup is nil")
    func queriesIncludeResolvedDefaultAccessGroupWhenNil() throws {
        let testData = Data("sample-value".utf8)
        let recorder = KeychainOperationRecorder(
            copyMatchingStatuses: [errSecSuccess],
            copyMatchingResults: [testData as CFData],
            updateStatuses: [errSecSuccess]
        )
        let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "TEAM12345.blue.catbird.default")

        try store.store(key: "item", value: testData, namespace: "test", accessGroup: nil)
        _ = try store.retrieve(key: "item", namespace: "test", accessGroup: nil)
        try store.delete(key: "item", namespace: "test", accessGroup: nil)

        #expect(recorder.updateQueries.first?.0[kSecAttrAccessGroup as String] as? String == "TEAM12345.blue.catbird.default")
        #expect(recorder.copyMatchingQueries.first?[kSecAttrAccessGroup as String] as? String == "TEAM12345.blue.catbird.default")
        #if os(macOS)
            let primaryDeleteQuery = recorder.deleteQueries.first {
                ($0[kSecUseDataProtectionKeychain as String] as? Bool) == true
            }
            #expect(primaryDeleteQuery?[kSecAttrAccessGroup as String] as? String == "TEAM12345.blue.catbird.default")
        #else
            #expect(recorder.deleteQueries.first?[kSecAttrAccessGroup as String] as? String == "TEAM12345.blue.catbird.default")
        #endif
    }

    @Test("retrieve routes through operations seam")
    func retrieveRoutesThroughOperationsSeam() throws {
        let testData = Data("sample-payload".utf8)
        let recorder = KeychainOperationRecorder(
            copyMatchingStatuses: [errSecSuccess],
            copyMatchingResults: [testData as CFData]
        )
        let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "test.group")

        let retrieved = try store.retrieve(key: "item", namespace: "test", accessGroup: "group.test")
        #expect(retrieved == testData)
        #expect(recorder.calls == [.copyMatching])
    }

    @Test("non-fixture mode fails closed with storageUnavailable when access group cannot be resolved")
    func nonFixtureBuildFailsClosedWhenAccessGroupCannotBeResolved() {
        let recorder = KeychainOperationRecorder(
            copyMatchingStatuses: [errSecInteractionNotAllowed],
            addStatuses: [errSecInteractionNotAllowed]
        )
        let store = AppleKeychainStore(operations: recorder.operations)
        #if DEBUG && canImport(Network) && canImport(Security)
        #expect(DebugFixtureTransport.current == nil, "Test assumes non-fixture execution")
        #endif
        #expect(throws: KeychainError.self) {
            try store.store(key: "secret", value: Data([1, 2, 3]), namespace: "test", accessGroup: nil)
        }
    }

    @Test("failed default access group resolution fails closed without emitting unscoped query")
    func failedDefaultAccessGroupResolutionFailsClosed() {
        let recorder = KeychainOperationRecorder(
            copyMatchingStatuses: [errSecInteractionNotAllowed],
            addStatuses: [errSecInteractionNotAllowed]
        )
        let store = AppleKeychainStore(operations: recorder.operations)

        #expect(throws: KeychainError.self) {
            try store.store(key: "item", value: Data("sample".utf8), namespace: "test", accessGroup: nil)
        }
        #expect(throws: KeychainError.self) {
            _ = try store.retrieve(key: "item", namespace: "test", accessGroup: nil)
        }
        #expect(throws: KeychainError.self) {
            try store.delete(key: "item", namespace: "test", accessGroup: nil)
        }

        // Verify no query was emitted without kSecAttrAccessGroup
        for query in recorder.updateQueries {
            #expect(query.0[kSecAttrAccessGroup as String] != nil)
        }
        for query in recorder.copyMatchingQueries {
            if (query[kSecAttrAccount as String] as? String)?.hasPrefix("petrel.defaultGroupProbe.") != true {
                #expect(query[kSecAttrAccessGroup as String] != nil)
            }
        }
        for query in recorder.deleteQueries {
            if (query[kSecAttrAccount as String] as? String)?.hasPrefix("petrel.defaultGroupProbe.") != true {
                #expect(query[kSecAttrAccessGroup as String] != nil)
            }
        }
    }

    @Test("default access group resolution retries after initial failure")
    func defaultAccessGroupResolutionRetriesAfterInitialFailure() throws {
        let probeAttrs: [String: Any] = [kSecAttrAccessGroup as String: "TEAM12345.blue.catbird.retry"]
        let recorder = KeychainOperationRecorder(
            copyMatchingStatuses: [errSecSuccess, errSecSuccess],
            copyMatchingResults: [probeAttrs as CFDictionary, Data("sample".utf8) as CFData],
            updateStatuses: [errSecSuccess],
            addStatuses: [errSecInteractionNotAllowed, errSecSuccess]
        )
        let store = AppleKeychainStore(operations: recorder.operations)

        #expect(throws: KeychainError.self) {
            _ = try store.retrieve(key: "item", namespace: "test", accessGroup: nil)
        }

        let testData = Data("sample".utf8)
        let retrieved = try store.retrieve(key: "item", namespace: "test", accessGroup: nil)
        #expect(retrieved == testData)
    }

    @Test("failed first probe does not poison subsequent resolutions")
    func failedFirstProbeDoesNotPoisonSubsequentResolutions() throws {
        let probeAttrs: [String: Any] = [kSecAttrAccessGroup as String: "TEAM12345.blue.catbird.retry-success"]
        let recorder = KeychainOperationRecorder(
            copyMatchingStatuses: [errSecAuthFailed, errSecSuccess, errSecSuccess, errSecSuccess],
            copyMatchingResults: [nil, probeAttrs as CFDictionary, Data("first-read".utf8) as CFData, Data("second-read".utf8) as CFData],
            updateStatuses: [errSecSuccess, errSecSuccess],
            addStatuses: [errSecInteractionNotAllowed, errSecSuccess, errSecSuccess],
            deleteStatuses: [errSecSuccess, errSecSuccess]
        )
        let store = AppleKeychainStore(operations: recorder.operations)

        // Attempt 1: Add probe fails with interactionNotAllowed -> fail closed
        #expect(throws: KeychainError.self) {
            _ = try store.retrieve(key: "item", namespace: "test", accessGroup: nil)
        }

        // Attempt 2: Add probe succeeds, but copyMatching probe fails with authFailed -> fail closed
        #expect(throws: KeychainError.self) {
            _ = try store.retrieve(key: "item", namespace: "test", accessGroup: nil)
        }

        // Attempt 3: Probe succeeds completely -> access group resolved and cached, retrieve succeeds
        let firstRead = try store.retrieve(key: "item", namespace: "test", accessGroup: nil)
        #expect(firstRead == Data("first-read".utf8))

        // Attempt 4: Success is cached -> subsequent operation succeeds without re-probing
        let secondRead = try store.retrieve(key: "item", namespace: "test", accessGroup: nil)
        #expect(secondRead == Data("second-read".utf8))
    }

    @Test("default access group cache is instance-isolated")
    func defaultAccessGroupCacheIsInstanceIsolated() throws {
        // Store A fails closed
        let recorderA = KeychainOperationRecorder(
            copyMatchingStatuses: [errSecInteractionNotAllowed],
            addStatuses: [errSecInteractionNotAllowed]
        )
        let storeA = AppleKeychainStore(operations: recorderA.operations)

        // Store B succeeds
        let probeAttrs: [String: Any] = [kSecAttrAccessGroup as String: "TEAM12345.blue.catbird.isolated"]
        let recorderB = KeychainOperationRecorder(
            copyMatchingStatuses: [errSecSuccess, errSecSuccess],
            copyMatchingResults: [probeAttrs as CFDictionary, Data("isolated-data".utf8) as CFData],
            updateStatuses: [errSecSuccess],
            addStatuses: [errSecSuccess]
        )
        let storeB = AppleKeychainStore(operations: recorderB.operations)

        // Store B can retrieve and resolves group
        let retrievedB = try storeB.retrieve(key: "item", namespace: "test", accessGroup: nil)
        #expect(retrievedB == Data("isolated-data".utf8))

        // Store A still fails closed without cross-instance cache contamination
        #expect(throws: KeychainError.self) {
            _ = try storeA.retrieve(key: "item", namespace: "test", accessGroup: nil)
        }
    }

    @Test("probe cleanup failure does not prevent successful access group resolution")
    func probeCleanupFailureDoesNotPreventSuccessfulResolution() throws {
        let probeAttrs: [String: Any] = [kSecAttrAccessGroup as String: "TEAM12345.blue.catbird.deletefail"]
        let recorder = KeychainOperationRecorder(
            copyMatchingStatuses: [errSecSuccess, errSecSuccess],
            copyMatchingResults: [probeAttrs as CFDictionary, Data("sample-cleanup".utf8) as CFData],
            updateStatuses: [errSecSuccess],
            addStatuses: [errSecSuccess],
            deleteStatuses: [errSecAuthFailed]
        )
        let store = AppleKeychainStore(operations: recorder.operations)

        let retrieved = try store.retrieve(key: "item", namespace: "test", accessGroup: nil)
        #expect(retrieved == Data("sample-cleanup".utf8))
        #expect(recorder.calls.contains(.delete))
    }

    #if os(macOS)
        private static func makeInMemoryP256SecKey() throws -> (secKey: SecKey, externalRepresentation: Data) {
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

        @Test("macOS primary CRUD and DPoP queries set Data Protection Keychain and access group")
        func macOSPrimaryQueriesUseDataProtectionKeychainAndAccessGroup() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let sampleData = Data("session-payload".utf8)
            let (dpopKey, dpopData) = try Self.makeInMemoryP256SecKey()

            let recorder = KeychainOperationRecorder(
                copyMatchingStatuses: [errSecSuccess, errSecSuccess],
                copyMatchingResults: [sampleData as CFData, dpopKey],
                updateStatuses: [errSecItemNotFound],
                addStatuses: [errSecSuccess, errSecSuccess],
                deleteStatuses: [
                    errSecItemNotFound, // store() legacy cleanup
                    errSecSuccess,      // delete() DP
                    errSecItemNotFound, // delete() legacy
                    errSecItemNotFound, // storeDPoP pre-delete DP key
                    errSecItemNotFound, // storeDPoP pre-delete legacy key
                    errSecItemNotFound, // storeDPoP pre-delete DP password
                    errSecItemNotFound, // storeDPoP pre-delete legacy password
                    errSecItemNotFound, // storeDPoP post-add legacy key cleanup
                    errSecSuccess,      // deleteDPoP DP key
                    errSecItemNotFound, // deleteDPoP legacy key
                    errSecItemNotFound, // deleteDPoP DP password
                    errSecItemNotFound, // deleteDPoP legacy password
                ]
            )
            let store = AppleKeychainStore(operations: recorder.operations, defaultAccessGroup: "fallback.group")

            try store.store(key: "session", value: sampleData, namespace: "test", accessGroup: accessGroup)
            let retrieved = try store.retrieve(key: "session", namespace: "test", accessGroup: accessGroup)
            #expect(retrieved == sampleData)
            try store.delete(key: "session", namespace: "test", accessGroup: accessGroup)

            try store.storeDPoPKeyRepresentation(dpopData, keyTag: "test.dpop.did:plc:alice", accessGroup: accessGroup)
            let retrievedDPoP = try store.retrieveDPoPKeyRepresentation(
                keyTag: "test.dpop.did:plc:alice",
                accessGroup: accessGroup
            )
            #expect(retrievedDPoP == dpopData)
            try store.deleteDPoPKey(keyTag: "test.dpop.did:plc:alice", accessGroup: accessGroup)

            // Verify store update & add queries
            let storeUpdateQuery = try #require(recorder.updateQueries.first?.0)
            #expect(storeUpdateQuery[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(storeUpdateQuery[kSecAttrSynchronizable as String] as? Bool == false)
            #expect(storeUpdateQuery[kSecAttrAccessGroup as String] as? String == accessGroup)

            #expect(recorder.addQueries.count == 2)
            for addQuery in recorder.addQueries {
                #expect(addQuery[kSecUseDataProtectionKeychain as String] as? Bool == true)
                #expect(addQuery[kSecAttrSynchronizable as String] as? Bool == false)
                #expect(addQuery[kSecAttrAccessGroup as String] as? String == accessGroup)
            }

            // Verify retrieve & retrieveDPoP queries
            #expect(recorder.copyMatchingQueries.count == 2)
            for readQuery in recorder.copyMatchingQueries {
                #expect(readQuery[kSecUseDataProtectionKeychain as String] as? Bool == true)
                #expect(readQuery[kSecAttrSynchronizable as String] as? Bool == false)
                #expect(readQuery[kSecAttrAccessGroup as String] as? String == accessGroup)
            }

            // Verify primary DP delete queries all carry Data Protection + access group
            let dpDeletes = recorder.deleteQueries.filter {
                ($0[kSecUseDataProtectionKeychain as String] as? Bool) == true
            }
            #expect(dpDeletes.count == 5)
            for deleteQuery in dpDeletes {
                #expect(deleteQuery[kSecAttrSynchronizable as String] as? Bool == false)
                #expect(deleteQuery[kSecAttrAccessGroup as String] as? String == accessGroup)
            }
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
            #expect(legacyRead[kSecUseDataProtectionKeychain as String] == nil)
            #expect(legacyRead[kSecAttrAccessGroup as String] == nil)

            let dpAdd = try #require(recorder.addQueries.first)
            #expect(dpAdd[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(dpAdd[kSecAttrSynchronizable as String] as? Bool == false)
            #expect(dpAdd[kSecAttrAccessGroup as String] as? String == accessGroup)
            #expect(dpAdd[kSecValueData as String] as? Data == legacyPayload)

            let legacyDelete = try #require(recorder.deleteQueries.first)
            #expect(legacyDelete[kSecUseDataProtectionKeychain as String] == nil)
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
            #expect(recorder.deleteQueries.isEmpty)
        }

        @Test("macOS concurrent migration race deletes legacy item and returns authoritative Data Protection value")
        func macOSConcurrentMigrationRaceReturnsAuthoritativeDataProtectionValue() throws {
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
            #expect(recorder.deleteQueries.count == 1)
            #expect(recorder.deleteQueries[0][kSecUseDataProtectionKeychain as String] == nil)
            #expect(recorder.copyMatchingQueries[2][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(recorder.copyMatchingQueries[2][kSecAttrAccessGroup as String] as? String == "group.shared")
        }

        @Test("macOS retrieveDPoPKeyRepresentation migrates legacy SecKey and deletes legacy copy")
        func macOSRetrieveDPoPMigratesLegacySecKey() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"
            let (legacySecKey, expectedData) = try Self.makeInMemoryP256SecKey()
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
            let dpAdd = try #require(recorder.addQueries.first)
            #expect(dpAdd[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(dpAdd[kSecAttrSynchronizable as String] as? Bool == false)
            #expect(dpAdd[kSecAttrAccessGroup as String] as? String == accessGroup)
            let legacyDelete = try #require(recorder.deleteQueries.first)
            #expect(legacyDelete[kSecUseDataProtectionKeychain as String] == nil)
            #expect(legacyDelete[kSecClass as String] as? String == (kSecClassKey as String))
        }

        @Test("macOS DPoP SecKey migration write failure returns error and leaves legacy key intact")
        func macOSDPoPMigrationWriteFailurePreservesLegacyKey() throws {
            let (legacySecKey, _) = try Self.makeInMemoryP256SecKey()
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
            #expect(recorder.deleteQueries.isEmpty)
        }

        @Test("macOS DPoP SecKey concurrent migration race returns authoritative Data Protection key")
        func macOSDPoPConcurrentMigrationRaceReturnsAuthoritativeKey() throws {
            let (legacySecKey, _) = try Self.makeInMemoryP256SecKey()
            let (dpSecKey, authoritativeData) = try Self.makeInMemoryP256SecKey()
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
            #expect(recorder.deleteQueries.count == 1)
            #expect(recorder.deleteQueries[0][kSecUseDataProtectionKeychain as String] == nil)
            #expect(recorder.copyMatchingQueries[2][kSecUseDataProtectionKeychain as String] as? Bool == true)
        }

        @Test("macOS delete, deleteAll, and deleteDPoPKey remove items from both Data Protection and legacy keychains")
        func macOSDualStoreDeletionRemovesDataProtectionAndLegacyItems() throws {
            let accessGroup = "TEAM12345.blue.catbird.shared"

            // 1. Single generic password delete removes DP then legacy
            let deleteRecorder = KeychainOperationRecorder(deleteStatuses: [errSecSuccess, errSecSuccess])
            let deleteStore = AppleKeychainStore(operations: deleteRecorder.operations, defaultAccessGroup: "fallback.group")
            try deleteStore.delete(key: "session", namespace: "ns", accessGroup: accessGroup)
            #expect(deleteRecorder.deleteQueries.count == 2)
            #expect(deleteRecorder.deleteQueries[0][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(deleteRecorder.deleteQueries[0][kSecAttrAccessGroup as String] as? String == accessGroup)
            #expect(deleteRecorder.deleteQueries[1][kSecUseDataProtectionKeychain as String] == nil)
            #expect(deleteRecorder.deleteQueries[1][kSecAttrAccount as String] as? String == "ns.session")

            // 2. deleteAll lists and deletes both DP and legacy generic passwords and crypto keys
            let dpAccounts: [[String: Any]] = [[kSecAttrAccount as String: "ns.dpItem"]]
            let legacyAccounts: [[String: Any]] = [[kSecAttrAccount as String: "ns.legacyItem"]]
            let dpKeys: [[String: Any]] = [[kSecAttrApplicationTag as String: Data("ns.dpKey".utf8)]]
            let legacyKeys: [[String: Any]] = [[kSecAttrApplicationTag as String: Data("ns.legacyKey".utf8)]]
            let deleteAllRecorder = KeychainOperationRecorder(
                copyMatchingStatuses: [errSecSuccess, errSecSuccess, errSecSuccess, errSecSuccess],
                copyMatchingResults: [
                    dpAccounts as NSArray,
                    legacyAccounts as NSArray,
                    dpKeys as NSArray,
                    legacyKeys as NSArray,
                ],
                deleteStatuses: [errSecSuccess, errSecSuccess, errSecSuccess, errSecSuccess]
            )
            let deleteAllStore = AppleKeychainStore(operations: deleteAllRecorder.operations, defaultAccessGroup: "fallback.group")
            try deleteAllStore.deleteAll(namespace: "ns", accessGroup: accessGroup)

            #expect(deleteAllRecorder.copyMatchingQueries.count == 4)
            #expect(deleteAllRecorder.copyMatchingQueries[0][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(deleteAllRecorder.copyMatchingQueries[1][kSecUseDataProtectionKeychain as String] == nil)
            #expect(deleteAllRecorder.copyMatchingQueries[2][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(deleteAllRecorder.copyMatchingQueries[3][kSecUseDataProtectionKeychain as String] == nil)

            #expect(deleteAllRecorder.deleteQueries.count == 4)
            #expect(deleteAllRecorder.deleteQueries[0][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(deleteAllRecorder.deleteQueries[0][kSecAttrAccount as String] as? String == "ns.dpItem")
            #expect(deleteAllRecorder.deleteQueries[1][kSecUseDataProtectionKeychain as String] == nil)
            #expect(deleteAllRecorder.deleteQueries[1][kSecAttrAccount as String] as? String == "ns.legacyItem")
            #expect(deleteAllRecorder.deleteQueries[2][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(deleteAllRecorder.deleteQueries[2][kSecAttrApplicationTag as String] as? Data == Data("ns.dpKey".utf8))
            #expect(deleteAllRecorder.deleteQueries[3][kSecUseDataProtectionKeychain as String] == nil)
            #expect(deleteAllRecorder.deleteQueries[3][kSecAttrApplicationTag as String] as? Data == Data("ns.legacyKey".utf8))

            // 3. deleteDPoPKey deletes DP SecKey, legacy SecKey, DP password fallback, and legacy password fallback
            let dpopRecorder = KeychainOperationRecorder(
                deleteStatuses: [errSecSuccess, errSecSuccess, errSecSuccess, errSecSuccess]
            )
            let dpopStore = AppleKeychainStore(operations: dpopRecorder.operations, defaultAccessGroup: "fallback.group")
            try dpopStore.deleteDPoPKey(keyTag: "ns.dpop.did:plc:alice", accessGroup: accessGroup)

            #expect(dpopRecorder.deleteQueries.count == 4)
            #expect(dpopRecorder.deleteQueries[0][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(dpopRecorder.deleteQueries[0][kSecClass as String] as? String == (kSecClassKey as String))
            #expect(dpopRecorder.deleteQueries[1][kSecUseDataProtectionKeychain as String] == nil)
            #expect(dpopRecorder.deleteQueries[1][kSecClass as String] as? String == (kSecClassKey as String))
            #expect(dpopRecorder.deleteQueries[2][kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(dpopRecorder.deleteQueries[2][kSecClass as String] as? String == (kSecClassGenericPassword as String))
            #expect(dpopRecorder.deleteQueries[3][kSecUseDataProtectionKeychain as String] == nil)
            #expect(dpopRecorder.deleteQueries[3][kSecClass as String] as? String == (kSecClassGenericPassword as String))
        }
    #endif
}

private final class KeychainOperationRecorder: @unchecked Sendable {
    enum Call: Equatable { case copyMatching, update, add, delete }

    private(set) var calls: [Call] = []
    private(set) var lastUpdateData: Data?
    private(set) var copyMatchingQueries: [[String: Any]] = []
    private(set) var updateQueries: [([String: Any], [String: Any])] = []
    private(set) var addQueries: [[String: Any]] = []
    private(set) var deleteQueries: [[String: Any]] = []

    private var copyMatchingStatuses: [OSStatus]
    private var copyMatchingResults: [CFTypeRef?]
    private var updateStatuses: [OSStatus]
    private var addStatuses: [OSStatus]
    private var deleteStatuses: [OSStatus]

    init(
        copyMatchingStatuses: [OSStatus] = [],
        copyMatchingResults: [CFTypeRef?] = [],
        updateStatuses: [OSStatus] = [],
        addStatuses: [OSStatus] = [],
        deleteStatuses: [OSStatus] = []
    ) {
        self.copyMatchingStatuses = copyMatchingStatuses
        self.copyMatchingResults = copyMatchingResults
        self.updateStatuses = updateStatuses
        self.addStatuses = addStatuses
        self.deleteStatuses = deleteStatuses
    }

    var operations: AppleKeychainStore.Operations {
        AppleKeychainStore.Operations(
            copyMatching: { [self] query, result in
                calls.append(.copyMatching)
                if let dict = query as? [String: Any] {
                    copyMatchingQueries.append(dict)
                }
                if let result {
                    result.pointee = copyMatchingResults.isEmpty ? nil : copyMatchingResults.removeFirst()
                }
                return copyMatchingStatuses.isEmpty ? errSecSuccess : copyMatchingStatuses.removeFirst()
            },
            update: { [self] query, attributes in
                calls.append(.update)
                let qDict = (query as? [String: Any]) ?? [:]
                let aDict = (attributes as? [String: Any]) ?? [:]
                updateQueries.append((qDict, aDict))
                lastUpdateData = (attributes as NSDictionary)[kSecValueData as String] as? Data
                return updateStatuses.isEmpty ? errSecSuccess : updateStatuses.removeFirst()
            },
            add: { [self] query, _ in
                calls.append(.add)
                if let dict = query as? [String: Any] {
                    addQueries.append(dict)
                }
                return addStatuses.isEmpty ? errSecSuccess : addStatuses.removeFirst()
            },
            delete: { [self] query in
                calls.append(.delete)
                if let dict = query as? [String: Any] {
                    deleteQueries.append(dict)
                }
                return deleteStatuses.isEmpty ? errSecSuccess : deleteStatuses.removeFirst()
            }
        )
    }
}

#endif
