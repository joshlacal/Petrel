import Dispatch
import Foundation
@testable import Petrel
import XCTest

final class KeychainStorageSerializationTests: XCTestCase {
    private var testNamespace: String!
    private var testDID: String!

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
        let otherDID = "did:plc:other\(UUID().uuidString.prefix(16))"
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
        let pdsURL = try XCTUnwrap(URL(string: "https://pds.example.com"))
        let baseDate = Date()
        let accountA = Account(
            did: testDID,
            handle: "first.example.com",
            pdsURL: pdsURL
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
            pdsURL: pdsURL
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
