import Dispatch
import Foundation
@testable import Petrel
import XCTest

final class KeychainStorageSerializationTests: XCTestCase {
    private var testNamespace = ""
    private var testDID = ""

    override func setUp() async throws {
        try await super.setUp()
        testNamespace = "com.petrel.test.serialization.\(UUID().uuidString)"
        testDID = "did:plc:serialize\(UUID().uuidString.prefix(16))"
    }

    override func tearDown() async throws {
        KeychainManager._setStorageOverride(nil)
        try await super.tearDown()
    }

    func testConcurrentSaveSessionSerializesAndEnforcesNewestWins() async throws {
        let gateBackend = BlockingCommitSecureStorage()
        KeychainManager._setStorageOverride(gateBackend)
        defer { gateBackend.releasePause() }
        let storage = KeychainStorage(namespace: testNamespace)
        let did = testDID
        let otherDID = "did:plc:other\(UUID().uuidString.prefix(16))"
        let baseDate = Date()
        let newerSession = makeSession(token: "newer-token", createdAt: baseDate.addingTimeInterval(10), did: did)
        let olderSession = makeSession(token: "older-token", createdAt: baseDate, did: did)
        let otherSession = makeSession(token: "other-token", createdAt: baseDate, did: otherDID)

        gateBackend.armPause(onStoreKey: "session.temp.\(did)")

        let firstTask = Task { try await storage.saveSession(newerSession, for: did) }
        await gateBackend.waitUntilPaused()

        let opsBeforeSecond = gateBackend.operationCount(forDID: did)
        let secondTask = Task { try await storage.saveSession(olderSession, for: did) }

        // A different DID must not be blocked by did's per-DID gate.
        try await storage.saveSession(otherSession, for: otherDID)
        let savedOther = try await storage.getSession(for: otherDID)
        XCTAssertEqual(savedOther?.accessToken, "other-token")

        // While the first commit is paused mid-flight, the second same-DID save must not
        // have issued any Keychain operations (not even isStaleSessionWrite).
        XCTAssertEqual(gateBackend.operationCount(forDID: did), opsBeforeSecond)

        gateBackend.releasePause()
        try await firstTask.value
        try await secondTask.value

        let finalSession = try await storage.getSession(for: did)
        XCTAssertEqual(finalSession?.accessToken, "newer-token")
    }

    func testConcurrentSaveAccountAndSessionSerializesPerDID() async throws {
        let gateBackend = BlockingCommitSecureStorage()
        KeychainManager._setStorageOverride(gateBackend)
        defer { gateBackend.releasePause() }
        let storage = KeychainStorage(namespace: testNamespace)
        let did = testDID
        let pdsURL = try XCTUnwrap(URL(string: "https://pds.example.com"))
        let baseDate = Date()
        let accountA = Account(did: did, handle: "first.example.com", pdsURL: pdsURL)
        let sessionA = makeSession(token: "token-a", createdAt: baseDate, did: did)
        let accountB = Account(did: did, handle: "second.example.com", pdsURL: pdsURL)
        let sessionB = makeSession(token: "token-b", createdAt: baseDate.addingTimeInterval(10), did: did)

        gateBackend.armPause(onStoreKey: "session.temp.\(did)")

        let firstTask = Task { try await storage.saveAccountAndSession(accountA, session: sessionA, for: did) }
        await gateBackend.waitUntilPaused()

        let opsBeforeSecond = gateBackend.operationCount(forDID: did)
        let secondTask = Task { try await storage.saveAccountAndSession(accountB, session: sessionB, for: did) }

        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(gateBackend.operationCount(forDID: did), opsBeforeSecond)

        gateBackend.releasePause()
        try await firstTask.value
        try await secondTask.value

        let finalAccount = try await storage.getAccount(for: did)
        let finalSession = try await storage.getSession(for: did)
        XCTAssertEqual(finalAccount?.handle, "second.example.com")
        XCTAssertEqual(finalSession?.accessToken, "token-b")
    }

    func testDeleteSessionDuringPausedSaveWaitsForGateAndDeletesSession() async throws {
        let gateBackend = BlockingCommitSecureStorage()
        KeychainManager._setStorageOverride(gateBackend)
        defer { gateBackend.releasePause() }
        let storage = KeychainStorage(namespace: testNamespace)
        let did = testDID
        let session = makeSession(token: "to-be-deleted", createdAt: Date(), did: did)

        gateBackend.armPause(onStoreKey: "session.temp.\(did)")

        let saveTask = Task { try await storage.saveSession(session, for: did) }
        await gateBackend.waitUntilPaused()

        let opsBeforeDelete = gateBackend.operationCount(forDID: did)
        let deleteTask = Task { try await storage.deleteSession(for: did) }

        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(gateBackend.operationCount(forDID: did), opsBeforeDelete)

        gateBackend.releasePause()
        try await saveTask.value
        try await deleteTask.value

        let finalSession = try await storage.getSession(for: did)
        XCTAssertNil(finalSession)
    }

    func testDeleteAccountDuringPausedSaveWaitsForGate() async throws {
        let gateBackend = BlockingCommitSecureStorage()
        KeychainManager._setStorageOverride(gateBackend)
        defer { gateBackend.releasePause() }
        let storage = KeychainStorage(namespace: testNamespace)
        let did = testDID
        let pdsURL = try XCTUnwrap(URL(string: "https://pds.example.com"))
        let account = Account(did: did, handle: "delete-me.example.com", pdsURL: pdsURL)
        let session = makeSession(token: "to-be-deleted", createdAt: Date(), did: did)

        gateBackend.armPause(onStoreKey: "account.temp.\(did)")

        let saveTask = Task { try await storage.saveAccountAndSession(account, session: session, for: did) }
        await gateBackend.waitUntilPaused()

        let opsBeforeDelete = gateBackend.operationCount(forDID: did)
        let deleteTask = Task { try await storage.deleteAccount(for: did) }

        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(gateBackend.operationCount(forDID: did), opsBeforeDelete)

        gateBackend.releasePause()
        try await saveTask.value
        try await deleteTask.value

        let finalAccount = try await storage.getAccount(for: did)
        XCTAssertNil(finalAccount)
        let dids = try await storage.listAccountDIDs()
        XCTAssertFalse(dids.contains(did))
    }

    func testGetSessionRecoveryDuringPausedSaveDoesNotOverwriteSavedSession() async throws {
        let gateBackend = BlockingCommitSecureStorage()
        KeychainManager._setStorageOverride(gateBackend)
        defer { gateBackend.releasePause() }
        let storage = KeychainStorage(namespace: testNamespace)
        let did = testDID
        let baseDate = Date()
        let olderBackup = makeSession(token: "older-backup", createdAt: baseDate, did: did)
        let newerSession = makeSession(token: "newer-fresh", createdAt: baseDate.addingTimeInterval(20), did: did)

        try await storage.saveSessionBackup(olderBackup, for: did)
        gateBackend.armPause(onStoreKey: "session.temp.\(did)")

        let saveTask = Task { try await storage.saveSession(newerSession, for: did) }
        await gateBackend.waitUntilPaused()

        // Start recovery read while primary is still absent and saveSession is paused mid-commit.
        let getTask = Task { try await storage.getSession(for: did) }
        try await Task.sleep(for: .milliseconds(50))

        gateBackend.releasePause()
        try await saveTask.value
        let recovered = try await getTask.value

        XCTAssertEqual(recovered?.accessToken, "newer-fresh")
        let stored = try await storage.getSession(for: did)
        XCTAssertEqual(stored?.accessToken, "newer-fresh")
    }

    func testConcurrentSignInsDoNotDropAccountsFromList() async throws {
        let gateBackend = BlockingCommitSecureStorage()
        KeychainManager._setStorageOverride(gateBackend)
        defer { gateBackend.releasePause() }
        let storage = KeychainStorage(namespace: testNamespace)
        let didA = "did:plc:signina\(UUID().uuidString.prefix(16))"
        let didB = "did:plc:signinb\(UUID().uuidString.prefix(16))"
        let pdsURL = try XCTUnwrap(URL(string: "https://pds.example.com"))
        let now = Date()
        let accountA = Account(did: didA, handle: "a.example.com", pdsURL: pdsURL)
        let sessionA = makeSession(token: "token-a", createdAt: now, did: didA)
        let accountB = Account(did: didB, handle: "b.example.com", pdsURL: pdsURL)
        let sessionB = makeSession(token: "token-b", createdAt: now, did: didB)

        gateBackend.armPause(onStoreKey: "accountDIDs")

        let firstTask = Task { try await storage.saveAccountAndSession(accountA, session: sessionA, for: didA) }
        await gateBackend.waitUntilPaused()

        let secondTask = Task { try await storage.saveAccountAndSession(accountB, session: sessionB, for: didB) }
        try await Task.sleep(for: .milliseconds(50))

        gateBackend.releasePause()
        try await firstTask.value
        try await secondTask.value

        let dids = try await storage.listAccountDIDs()
        XCTAssertEqual(Set(dids), Set([didA, didB]))
    }

    func testConcurrentDPoPNonceSavesSerializePerAccount() async throws {
        let gateBackend = BlockingCommitSecureStorage()
        KeychainManager._setStorageOverride(gateBackend)
        defer { gateBackend.releasePause() }
        let storage = KeychainStorage(namespace: testNamespace)
        let did = testDID

        gateBackend.armPause(onStoreKey: "dpopNonces.\(did)")

        let firstTask = Task { try await storage.saveDPoPNonces(["pds.example": "nonce-1"], for: did) }
        await gateBackend.waitUntilPaused()

        let opsBeforeSecond = gateBackend.operationCount(forDID: did)
        let secondTask = Task { try await storage.saveDPoPNonces(["pds.example": "nonce-2"], for: did) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(gateBackend.operationCount(forDID: did), opsBeforeSecond)

        gateBackend.releasePause()
        try await firstTask.value
        try await secondTask.value

        let stored = try await storage.getDPoPNonces(for: did)
        XCTAssertEqual(stored?["pds.example"], "nonce-2")
    }

    private func makeSession(token: String, createdAt: Date, did: String) -> Session {
        Session(
            accessToken: token,
            refreshToken: "refresh-\(token)",
            createdAt: createdAt,
            expiresIn: 3600,
            tokenType: .dpop,
            did: did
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
