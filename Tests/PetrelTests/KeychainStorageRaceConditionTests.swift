//
//  KeychainStorageRaceConditionTests.swift
//  PetrelTests
//
//  Created by Claude on September 20, 2025.
//

import Dispatch
import Foundation
@testable import Petrel
import XCTest

final class KeychainStorageRaceConditionTests: XCTestCase {
    var keychainStorage: KeychainStorage!
    private var backend: GroupAwareInMemorySecureStorage!
    let testNamespace = "test.keychain.raceCondition"
    let testDID = "did:plc:test123456789"

    override func setUp() async throws {
        try await super.setUp()
        // The override is process-wide; hold it for the whole test.
        await acquireStorageOverrideTestLock()
        backend = GroupAwareInMemorySecureStorage()
        KeychainManager._setStorageOverride(backend)
        keychainStorage = KeychainStorage(namespace: testNamespace)

        // Clean up any existing test data (including temp/backup copies, which
        // deleteSession does not remove and getSession would otherwise auto-recover)
        try? await keychainStorage.deleteAccount(for: testDID)
        try? await keychainStorage.deleteSession(for: testDID)
        try? await keychainStorage.deleteSessionTemp(for: testDID)
        try? await keychainStorage.deleteSessionBackup(for: testDID)
        try? await keychainStorage.deleteGatewaySession(for: testDID)
    }

    override func tearDown() async throws {
        // Clean up test data
        try? await keychainStorage.deleteAccount(for: testDID)
        try? await keychainStorage.deleteSession(for: testDID)
        try? await keychainStorage.deleteSessionTemp(for: testDID)
        try? await keychainStorage.deleteSessionBackup(for: testDID)
        try? await keychainStorage.deleteGatewaySession(for: testDID)
        KeychainManager._setStorageOverride(nil)
        backend = nil
        await releaseStorageOverrideTestLock()
        try await super.tearDown()
    }

    // MARK: - Atomic Save Tests

    func testAtomicAccountSessionSave() async throws {
        let account = createTestAccount()
        let session = createTestSession()

        // Test atomic save
        try await keychainStorage.saveAccountAndSession(account, session: session, for: testDID)

        // Verify both were saved
        let retrievedAccount = try await keychainStorage.getAccount(for: testDID)
        let retrievedSession = try await keychainStorage.getSession(for: testDID)

        XCTAssertNotNil(retrievedAccount)
        XCTAssertNotNil(retrievedSession)
        XCTAssertEqual(retrievedAccount?.did, testDID)
        XCTAssertEqual(retrievedSession?.did, testDID)
        XCTAssertEqual(retrievedSession?.accessToken, session.accessToken)
    }

    // MARK: - Race Condition Simulation Tests

    func testSessionValidationDetectsInconsistentState() async throws {
        let account = createTestAccount()

        // Simulate race condition: save account but not session
        try await keychainStorage.saveAccount(account, for: testDID)
        // Intentionally NOT saving session to simulate race condition

        // Run validation
        let result = await keychainStorage.validateAndRepairAuthenticationState()

        // Should detect inconsistent state
        XCTAssertTrue(result.hasIssues)
        XCTAssertTrue(result.inconsistentStates.contains(testDID))

        // Current policy: the account is intentionally NOT deleted when the session
        // can't be recovered (aggressive cleanup broke gateway-auth users); the DID
        // is flagged for re-authentication instead.
        XCTAssertTrue(result.requiresReauth.contains(testDID))
        let retrievedAccount = try await keychainStorage.getAccount(for: testDID)
        XCTAssertNotNil(retrievedAccount)
    }

    func testSessionRecoveryFromTemporaryLocation() async throws {
        let account = createTestAccount()
        let session = createTestSession()

        // Save the account, then manually place the session only in the temporary
        // location (simulating a save interrupted before the atomic move).
        // KeychainManager prepends the namespace itself, so keys must not include it.
        try await keychainStorage.saveAccount(account, for: testDID)
        let tempKey = "session.temp.\(testDID)"
        let sessionData = try JSONEncoder().encode(session)
        try KeychainManager.store(key: tempKey, value: sessionData, namespace: testNamespace)

        // getSession transparently recovers from the temporary location and
        // promotes the session back to the primary location.
        let retrievedSession = try await keychainStorage.getSession(for: testDID)
        XCTAssertNotNil(retrievedSession)
        XCTAssertEqual(retrievedSession?.accessToken, session.accessToken)

        // State should now be fully consistent.
        let result = await keychainStorage.validateAndRepairAuthenticationState()
        XCTAssertFalse(result.inconsistentStates.contains(testDID))
        XCTAssertFalse(result.cleanedOrphanedAccounts.contains(testDID))
    }

    func testSessionRecoveryFromBackupLocation() async throws {
        let account = createTestAccount()
        let session = createTestSession()

        // Save the account, then manually place the session only in the backup
        // location (simulating an interrupted save).
        // KeychainManager prepends the namespace itself, so keys must not include it.
        try await keychainStorage.saveAccount(account, for: testDID)
        let backupKey = "session.backup.\(testDID)"
        let sessionData = try JSONEncoder().encode(session)
        try KeychainManager.store(key: backupKey, value: sessionData, namespace: testNamespace)

        // getSession transparently recovers from the backup location and
        // promotes the session back to the primary location.
        let retrievedSession = try await keychainStorage.getSession(for: testDID)
        XCTAssertNotNil(retrievedSession)
        XCTAssertEqual(retrievedSession?.accessToken, session.accessToken)

        // State should now be fully consistent.
        let result = await keychainStorage.validateAndRepairAuthenticationState()
        XCTAssertFalse(result.inconsistentStates.contains(testDID))
        XCTAssertFalse(result.cleanedOrphanedAccounts.contains(testDID))
    }

    // MARK: - Error Handling Tests

    func testSessionSaveWithInvalidData() async throws {
        let invalidSession = Session(
            accessToken: "", // Invalid empty token
            refreshToken: "refresh123",
            createdAt: Date(),
            expiresIn: 3600,
            tokenType: .bearer,
            did: testDID
        )

        // Should throw error for invalid session
        do {
            try await keychainStorage.saveSession(invalidSession, for: testDID)
            XCTFail("Should have thrown error for invalid session")
        } catch {
            XCTAssertTrue(error is KeychainError)
        }
    }

    func testOrphanedSessionCleanup() async throws {
        let session = createTestSession()

        // Save session without account (simulating orphaned state).
        // Validation only visits DIDs in the accounts list, so register the DID
        // there to model an account whose record was lost mid-write.
        try await keychainStorage.saveSession(session, for: testDID)
        let accountDIDsData = try JSONEncoder().encode([testDID])
        try KeychainManager.store(key: "accountDIDs", value: accountDIDsData, namespace: testNamespace)

        // Run validation
        let result = await keychainStorage.validateAndRepairAuthenticationState()

        // Should have cleaned up orphaned session
        XCTAssertTrue(result.cleanedOrphanedSessions.contains(testDID))

        // Session should be gone
        let retrievedSession = try await keychainStorage.getSession(for: testDID)
        XCTAssertNil(retrievedSession)
    }

    func testGatewaySessionPreventsAccountCleanup() async throws {
        let account = createTestAccount()

        // Save account without standard session, but with gateway session
        try await keychainStorage.saveAccount(account, for: testDID)
        try await keychainStorage.saveGatewaySession("gateway-session-123", for: testDID)

        let result = await keychainStorage.validateAndRepairAuthenticationState()

        // Gateway session should count as a valid auth session
        XCTAssertFalse(result.cleanedOrphanedAccounts.contains(testDID))
        let retrievedAccount = try await keychainStorage.getAccount(for: testDID)
        XCTAssertNotNil(retrievedAccount)
    }

    func testLegacyGatewaySessionMigration() async throws {
        let account = createTestAccount()

        try await keychainStorage.saveAccount(account, for: testDID)
        try backend.store(
            key: "gatewaySession",
            value: Data("legacy-gateway-session".utf8),
            namespace: testNamespace,
            accessGroup: nil
        )

        let migrated = try await keychainStorage.getGatewaySession(for: testDID)
        XCTAssertEqual(migrated, "legacy-gateway-session")

        let legacyData = try? await KeychainManager.retrieveAsync(key: "gatewaySession", namespace: testNamespace, accessGroup: nil)
        XCTAssertNil(legacyData)
    }

    // MARK: - Concurrency Tests

    func testConcurrentAtomicSaves() async throws {
        let account = createTestAccount()
        let sessions = (1 ... 5).map { i in
            Session(
                accessToken: "token\(i)",
                refreshToken: "refresh\(i)",
                createdAt: Date(),
                expiresIn: 3600,
                tokenType: .bearer,
                did: testDID
            )
        }

        // Perform concurrent atomic saves
        let storage = try XCTUnwrap(keychainStorage)
        let did = testDID
        await withTaskGroup(of: Void.self) { group in
            for session in sessions {
                group.addTask {
                    try? await storage.saveAccountAndSession(account, session: session, for: did)
                }
            }
        }

        // Should have ended up with one consistent state
        let retrievedAccount = try await keychainStorage.getAccount(for: testDID)
        let retrievedSession = try await keychainStorage.getSession(for: testDID)

        XCTAssertNotNil(retrievedAccount)
        XCTAssertNotNil(retrievedSession)
        XCTAssertEqual(retrievedAccount?.did, testDID)
        XCTAssertEqual(retrievedSession?.did, testDID)

        // Session should be one of the ones we tried to save
        let sessionTokens = sessions.map { $0.accessToken }
        XCTAssertTrue(try sessionTokens.contains(XCTUnwrap(retrievedSession?.accessToken)))
    }

    func testConcurrentSaveSessionSerializesAndEnforcesNewestWins() async throws {
        let gateBackend = BlockingCommitSecureStorage()
        KeychainManager._setStorageOverride(gateBackend)
        defer { gateBackend.releasePause() }
        let storage = KeychainStorage(namespace: testNamespace)
        let otherDID = "did:plc:otherdid000000000000000"
        let baseDate = Date()
        let newerSession = Session(
            accessToken: "newer-token",
            refreshToken: "newer-refresh",
            createdAt: baseDate.addingTimeInterval(10),
            expiresIn: 3600,
            tokenType: .dpop,
            did: testDID
        )
        let olderSession = Session(
            accessToken: "older-token",
            refreshToken: "older-refresh",
            createdAt: baseDate,
            expiresIn: 3600,
            tokenType: .dpop,
            did: testDID
        )
        let otherSession = Session(
            accessToken: "other-token",
            refreshToken: "other-refresh",
            createdAt: baseDate,
            expiresIn: 3600,
            tokenType: .dpop,
            did: otherDID
        )

        gateBackend.armPause(onStoreKey: "session.temp.\(testDID)")

        let firstTask = Task {
            try await storage.saveSession(newerSession, for: testDID)
        }
        await gateBackend.waitUntilPaused()

        let opsBeforeSecond = gateBackend.operationCount(forDID: testDID)
        let secondTask = Task {
            try await storage.saveSession(olderSession, for: testDID)
        }

        // A different DID must not be blocked by testDID's per-DID gate.
        try await storage.saveSession(otherSession, for: otherDID)
        let savedOther = try await storage.getSession(for: otherDID)
        XCTAssertEqual(savedOther?.accessToken, "other-token")

        // While the first commit is paused mid-flight, the second same-DID save must not
        // have issued any Keychain operations (not even isStaleSessionWrite).
        XCTAssertEqual(gateBackend.operationCount(forDID: testDID), opsBeforeSecond)

        gateBackend.releasePause()
        try await firstTask.value
        try await secondTask.value

        let finalSession = try await storage.getSession(for: testDID)
        XCTAssertEqual(finalSession?.accessToken, "newer-token")
    }

    func testConcurrentSaveAccountAndSessionSerializesPerDID() async throws {
        let gateBackend = BlockingCommitSecureStorage()
        KeychainManager._setStorageOverride(gateBackend)
        defer { gateBackend.releasePause() }
        let storage = KeychainStorage(namespace: testNamespace)
        let baseDate = Date()
        let accountA = Account(
            did: testDID,
            handle: "first.example.com",
            pdsURL: URL(string: "https://pds.example.com")!
        )
        let sessionA = Session(
            accessToken: "token-a",
            refreshToken: "refresh-a",
            createdAt: baseDate,
            expiresIn: 3600,
            tokenType: .dpop,
            did: testDID
        )
        let accountB = Account(
            did: testDID,
            handle: "second.example.com",
            pdsURL: URL(string: "https://pds.example.com")!
        )
        let sessionB = Session(
            accessToken: "token-b",
            refreshToken: "refresh-b",
            createdAt: baseDate.addingTimeInterval(10),
            expiresIn: 3600,
            tokenType: .dpop,
            did: testDID
        )

        gateBackend.armPause(onStoreKey: "session.temp.\(testDID)")

        let firstTask = Task {
            try await storage.saveAccountAndSession(accountA, session: sessionA, for: testDID)
        }
        await gateBackend.waitUntilPaused()

        let opsBeforeSecond = gateBackend.operationCount(forDID: testDID)
        let secondTask = Task {
            try await storage.saveAccountAndSession(accountB, session: sessionB, for: testDID)
        }

        // Give the second task a chance to attempt entry; it must remain blocked on the gate.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(gateBackend.operationCount(forDID: testDID), opsBeforeSecond)

        gateBackend.releasePause()
        try await firstTask.value
        try await secondTask.value

        let finalAccount = try await storage.getAccount(for: testDID)
        let finalSession = try await storage.getSession(for: testDID)
        XCTAssertEqual(finalAccount?.handle, "second.example.com")
        XCTAssertEqual(finalSession?.accessToken, "token-b")
    }

    // MARK: - Helper Methods

    private func createTestAccount() -> Account {
        return Account(
            did: testDID,
            handle: "test.example.com",
            pdsURL: URL(string: "https://pds.example.com")!
        )
    }

    private func createTestSession() -> Session {
        return Session(
            accessToken: "test_access_token_123",
            refreshToken: "test_refresh_token_456",
            createdAt: Date(),
            expiresIn: 3600,
            tokenType: .bearer,
            did: testDID
        )
    }
}

private final class BlockingCommitSecureStorage: SecureStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var dpopKeys: [String: Data] = [:]
    private var opCountsByKey: [String: Int] = [:]
    private var armedKey: String?
    private var isPaused = false
    private var pauseWaiter: CheckedContinuation<Void, Never>?
    private var releaseSemaphore: DispatchSemaphore?

    private func fullKey(_ key: String, _ namespace: String, _ accessGroup: String?) -> String {
        "\(namespace)|\(accessGroup ?? "")|\(key)"
    }

    func armPause(onStoreKey key: String) {
        lock.withLock {
            armedKey = key
            isPaused = false
            releaseSemaphore = DispatchSemaphore(value: 0)
        }
    }

    func waitUntilPaused() async {
        await withCheckedContinuation { continuation in
            let alreadyPaused = lock.withLock { () -> Bool in
                if isPaused {
                    return true
                }
                pauseWaiter = continuation
                return false
            }
            if alreadyPaused {
                continuation.resume()
            }
        }
    }

    func releasePause() {
        let semaphore = lock.withLock { () -> DispatchSemaphore? in
            let sem = releaseSemaphore
            releaseSemaphore = nil
            armedKey = nil
            return sem
        }
        semaphore?.signal()
    }

    func operationCount(forDID did: String) -> Int {
        lock.withLock {
            opCountsByKey.reduce(0) { partial, entry in
                entry.key.contains(did) ? partial + entry.value : partial
            }
        }
    }

    func store(key: String, value: Data, namespace: String, accessGroup: String?) throws {
        let storageKey = fullKey(key, namespace, accessGroup)
        let (waiter, semaphore): (CheckedContinuation<Void, Never>?, DispatchSemaphore?) = lock.withLock {
            opCountsByKey[key, default: 0] += 1
            items[storageKey] = value
            if armedKey == key {
                armedKey = nil
                isPaused = true
                let continuation = pauseWaiter
                pauseWaiter = nil
                return (continuation, releaseSemaphore)
            }
            return (nil, nil)
        }
        waiter?.resume()
        semaphore?.wait()
    }

    func retrieve(key: String, namespace: String, accessGroup: String?) throws -> Data {
        let storageKey = fullKey(key, namespace, accessGroup)
        let data: Data? = lock.withLock {
            opCountsByKey[key, default: 0] += 1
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
            opCountsByKey[key, default: 0] += 1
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
        let data: Data? = lock.withLock { dpopKeys[storageKey] }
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
