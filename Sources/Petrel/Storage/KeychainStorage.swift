//
//  KeychainStorage.swift
//  Petrel
//
//  Created by Josh LaCalamito on 4/22/2025.
//

import Crypto
import Foundation
import Synchronization
/// State representing an in-flight gateway login with browser nonce and state token.
public struct PendingGatewayLoginState: Codable, Equatable, Sendable {
    public let browserNonce: String
    public let stateToken: String
    public let redirectURI: String
    public let expectedDID: String?
    public let createdAt: Date
    /// AppView service DID the caller chose for this sign-in. `nil` keeps the account's saved value.
    public let bskyAppViewDID: String?
    /// Chat service DID the caller chose for this sign-in. `nil` keeps the account's saved value.
    public let bskyChatDID: String?

    public init(
        browserNonce: String,
        stateToken: String,
        redirectURI: String,
        expectedDID: String? = nil,
        createdAt: Date,
        bskyAppViewDID: String? = nil,
        bskyChatDID: String? = nil
    ) {
        self.browserNonce = browserNonce
        self.stateToken = stateToken
        self.redirectURI = redirectURI
        self.expectedDID = expectedDID
        self.createdAt = createdAt
        self.bskyAppViewDID = bskyAppViewDID
        self.bskyChatDID = bskyChatDID
    }
}

enum AuthContinuityStorageMutationEvent {
    case willMutate(UUID)
    case didMutate(UUID)
}

private actor AuthContinuityObserverMailbox {
    private let observer: @Sendable (AuthContinuityStorageMutationEvent) async -> Void
    private var deliveryTail: (id: UUID, task: Task<Void, Never>)?

    init(observer: @escaping @Sendable (AuthContinuityStorageMutationEvent) async -> Void) {
        self.observer = observer
    }

    func deliver(_ event: AuthContinuityStorageMutationEvent) async {
        await deliver([event])
    }

    func deliver(_ events: [AuthContinuityStorageMutationEvent]) async {
        guard !events.isEmpty else { return }

        var previous = deliveryTail?.task
        var finalID: UUID?
        for event in events {
            let predecessor = previous
            let observer = observer
            let id = UUID()
            let task = Task {
                if let predecessor {
                    await predecessor.value
                }
                await observer(event)
            }
            deliveryTail = (id, task)
            previous = task
            finalID = id
        }
        await previous?.value
        if deliveryTail?.id == finalID {
            deliveryTail = nil
        }
    }
}

private actor AuthContinuityMutationHub {
    struct Scope: Hashable {
        let namespace: String
        let accessGroup: String?
        let backendIdentifier: String
    }

    static let shared = AuthContinuityMutationHub()

    private var observers: [Scope: [UUID: AuthContinuityObserverMailbox]] = [:]
    private var activeTickets: [Scope: [UUID]] = [:]

    func replaceObserver(
        _ previousToken: UUID?,
        for scope: Scope,
        observer: @escaping @Sendable (AuthContinuityStorageMutationEvent) async -> Void
    ) async -> UUID {
        if let previousToken {
            observers[scope]?.removeValue(forKey: previousToken)
        }
        let token = UUID()
        let mailbox = AuthContinuityObserverMailbox(observer: observer)
        observers[scope, default: [:]][token] = mailbox

        // Registration and the active-ticket snapshot are one hub operation.
        // Mailbox isolation preserves will-before-did ordering if completion
        // re-enters this hub while a replay callback is suspended.
        let replay = activeTickets[scope, default: []].map(AuthContinuityStorageMutationEvent.willMutate)
        await mailbox.deliver(replay)
        return token
    }

    func beginMutation(for scope: Scope) async -> UUID {
        let ticket = UUID()
        activeTickets[scope, default: []].append(ticket)
        let mailboxes = Array(observers[scope, default: [:]].values)
        for mailbox in mailboxes {
            await mailbox.deliver(.willMutate(ticket))
        }
        return ticket
    }

    func endMutation(_ ticket: UUID, for scope: Scope) async {
        activeTickets[scope, default: []].removeAll { $0 == ticket }
        let mailboxes = Array(observers[scope, default: [:]].values)
        for mailbox in mailboxes {
            await mailbox.deliver(.didMutate(ticket))
        }
    }
}

/// Mutation hub for synchronous DPoP generation bumps and awaited cache invalidation.
public final class DPoPKeyMutationHub: Sendable {
    private struct State {
        var observers: [UUID: @Sendable (String?) async -> Void] = [:]
        var generations: [String: UInt64] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    @discardableResult
    public func addObserver(_ observer: @escaping @Sendable (String?) async -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0.observers[id] = observer }
        return id
    }

    public func removeObserver(_ id: UUID) {
        state.withLock { _ = $0.observers.removeValue(forKey: id) }
    }

    /// Bumps synchronously, before storage mutation; no suspension is permitted between
    /// this call and the underlying keychain operation.
    public func bumpGeneration(for did: String) {
        state.withLock { $0.generations[did, default: 0] += 1 }
    }

    public func generation(for did: String) -> UInt64 {
        state.withLock { $0.generations[did, default: 0] }
    }

    /// Delivers invalidation after storage has committed so readers cannot retain a
    /// value installed while the mutation was suspended.
    public func notifyKeyMutation(for did: String?) async {
        let currentObservers: [@Sendable (String?) async -> Void] = state.withLock {
            Array($0.observers.values)
        }
        for observer in currentObservers {
            await observer(did)
        }
    }
}

/// Mutation hub for synchronous Account generation bumps and awaited cache invalidation across AccountManager instances.
public final class AccountMutationHub: Sendable {
    public struct ScopeDID: Hashable, Sendable {
        public let namespace: String
        public let accessGroup: String?
        public let did: String
        let backendIdentifier: String

        public init(namespace: String, accessGroup: String? = nil, did: String) {
            self.namespace = namespace
            self.accessGroup = accessGroup
            self.did = did
            self.backendIdentifier = ""
        }

        init(namespace: String, accessGroup: String?, did: String, backendIdentifier: String) {
            self.namespace = namespace
            self.accessGroup = accessGroup
            self.did = did
            self.backendIdentifier = backendIdentifier
        }
    }

    private struct State {
        var observers: [UUID: @Sendable (ScopeDID?) async -> Void] = [:]
        var generations: [ScopeDID: UInt64] = [:]
        var globalEpoch: UInt64 = 0
    }

    private let state = Mutex(State())

    public static let shared = AccountMutationHub()

    public init() {}

    public func nextEpoch() -> UInt64 {
        state.withLock { s in
            s.globalEpoch += 1
            return s.globalEpoch
        }
    }

    @discardableResult
    public func bumpGeneration(for scopeDID: ScopeDID) -> UInt64 {
        state.withLock { s in
            s.globalEpoch += 1
            if s.generations.count >= 500 {
                s.generations.removeAll()
            }
            s.generations[scopeDID] = s.globalEpoch
            return s.globalEpoch
        }
    }

    public func generation(for scopeDID: ScopeDID) -> UInt64 {
        state.withLock { s in
            if let gen = s.generations[scopeDID] {
                return gen
            }
            s.globalEpoch += 1
            if s.generations.count >= 500 {
                s.generations.removeAll()
            }
            s.generations[scopeDID] = s.globalEpoch
            return s.globalEpoch
        }
    }

    @discardableResult
    public func addObserver(_ observer: @escaping @Sendable (ScopeDID?) async -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0.observers[id] = observer }
        return id
    }

    public func removeObserver(_ id: UUID) {
        state.withLock { _ = $0.observers.removeValue(forKey: id) }
    }

    public func notifyMutation(for scopeDID: ScopeDID?) async {
        let currentObservers: [@Sendable (ScopeDID?) async -> Void] = state.withLock {
            Array($0.observers.values)
        }
        for observer in currentObservers {
            await observer(scopeDID)
        }
    }
}

/// Noncopyable RAII lease for `AsyncSerialGate`, guaranteeing release on scope exit.
private struct SerialGateLease: ~Copyable, Sendable {
    private let gate: AsyncSerialGate

    init(gate: AsyncSerialGate) {
        self.gate = gate
    }

    /// Borrows the lease in a `defer` block so `deinit` runs deterministically at scope exit
    /// rather than earlier via lexical lifetime shortening.
    func keepAlive() {}

    deinit {
        gate.release()
    }
}

private final class AsyncSerialGate: Sendable {
    private struct State {
        var waiters: [CheckedContinuation<Void, Never>] = []
        var isLocked = false
    }

    private let state = Mutex(State())

    #if DEBUG
        var waitingCountForTesting: Int {
            state.withLock { $0.waiters.count }
        }
    #endif

    func acquire() async {
        await withCheckedContinuation { continuation in
            let acquiredImmediately = state.withLock { s -> Bool in
                if !s.isLocked {
                    s.isLocked = true
                    return true
                }
                s.waiters.append(continuation)
                return false
            }
            if acquiredImmediately {
                continuation.resume()
            }
        }
    }

    func acquireLease() async -> SerialGateLease {
        await acquire()
        return SerialGateLease(gate: self)
    }

    func release() {
        let next = state.withLock { s -> CheckedContinuation<Void, Never>? in
            if !s.waiters.isEmpty {
                return s.waiters.removeFirst()
            }
            s.isLocked = false
            return nil
        }
        next?.resume()
    }
}

private final class GatewaySessionMutationCoordinator: Sendable {
    private let gates = Mutex<[String: AsyncSerialGate]>([:])

    func gate(for scopeKey: String) -> AsyncSerialGate {
        gates.withLock { gates in
            if let existing = gates[scopeKey] {
                return existing
            }
            let newGate = AsyncSerialGate()
            gates[scopeKey] = newGate
            return newGate
        }
    }
}

/// A centralized storage layer for securely storing all persistent data using the keychain.
public actor KeychainStorage {
    let namespace: String
    private let accessGroup: String?
    private let credentialBackend: CredentialStorageBackend
    nonisolated let keyMutationHub: DPoPKeyMutationHub
    private struct GatewaySessionCacheEntry {
        let session: String
        let generation: UInt64
    }
    private var gatewaySessionCache: [String: GatewaySessionCacheEntry] = [:]
    private struct SessionCacheEntry {
        let session: Session
        let generation: UInt64
        let backendCacheVersion: KeychainManager.CacheVersion
    }
    private var sessionCache: [String: SessionCacheEntry] = [:]
    private struct PendingGatewayUpgradeCacheEntry {
        let data: Data?
        let generation: UInt64
    }
    private var pendingGatewayUpgradeCache: [String: PendingGatewayUpgradeCacheEntry] = [:]
    private static let gatewayMutationCoordinator = GatewaySessionMutationCoordinator()

    #if DEBUG
        private var gatewaySessionFailureValidatedHookForTesting: (@Sendable () async -> Void)?

        func setGatewaySessionFailureValidatedHookForTesting(_ hook: (@Sendable () async -> Void)?) {
            gatewaySessionFailureValidatedHookForTesting = hook
        }

        func gatewayMutationWaitingCountForTesting() -> Int {
            Self.gatewayMutationCoordinator.gate(for: gatewayMutationScopeKey).waitingCountForTesting
        }
    #endif
    /// Observers notified when DPoP key material changes in storage for a DID (or nil for all DIDs).
    public static let dpopKeyMutationHub = DPoPKeyMutationHub()
    private struct WeakMutationHub {
        weak var value: DPoPKeyMutationHub?
    }
    private static let backendMutationHubs = Mutex<[String: WeakMutationHub]>([:])

    private static func mutationHub(for identifier: String) -> DPoPKeyMutationHub {
        backendMutationHubs.withLock { hubs in
            if let hub = hubs[identifier]?.value { return hub }
            hubs = hubs.filter { $0.value.value != nil }
            let hub = DPoPKeyMutationHub()
            hubs[identifier] = WeakMutationHub(value: hub)
            return hub
        }
    }

    private struct PendingSessionState {
        var knownGenerations: [String: UInt64] = [:]
    }
    private static let pendingSessionState = Mutex<PendingSessionState>(PendingSessionState())
    private static let inFlightMigrationClaims = Mutex<Set<String>>([])
    private static let completedMigrationHistory = Mutex<Set<String>>([])
    private static let maxMigrationHistorySize = 200

    private static func retireMigrationClaim(_ gKey: String, completed: Bool) {
        inFlightMigrationClaims.withLock { inFlight in
            completedMigrationHistory.withLock { history in
                inFlight.remove(gKey)
                if completed {
                    if history.count >= maxMigrationHistorySize { history.removeAll() }
                    history.insert(gKey)
                }
            }
        }
    }
    private var authContinuityObserverToken: UUID?
    private let allowLegacyGatewayMigration: Bool
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var checkedPendingDIDs: Set<String> = []
    private func scopeKey(for did: String) -> String {
        "\(credentialBackend.configuration.identifier)|\(namespace)|\(accessGroup ?? "")|\(did)"
    }
    /// The mutation gate is shared by every DID in one keychain storage scope.
    private var gatewayMutationScopeKey: String {
        "\(credentialBackend.configuration.identifier)|\(namespace)|\(accessGroup ?? "")"
    }

    public nonisolated func accountScopeDID(for did: String) -> AccountMutationHub.ScopeDID {
        AccountMutationHub.ScopeDID(namespace: namespace, accessGroup: accessGroup, did: did, backendIdentifier: credentialBackend.configuration.identifier)
    }

    private var authContinuityScope: AuthContinuityMutationHub.Scope {
        AuthContinuityMutationHub.Scope(namespace: namespace, accessGroup: accessGroup, backendIdentifier: credentialBackend.configuration.identifier)
    }
    /// Initializes a new KeychainStorage instance.
    /// - Parameters:
    ///   - namespace: A unique identifier for this application's keychain items
    ///   - accessGroup: Optional access group for keychain sharing between apps
    ///   - accessibility: Keychain accessibility for new writes on Apple platforms.
    ///     Defaults to `.afterFirstUnlockThisDeviceOnly` (no iCloud sync / device
    ///     transfer — DPoP-bound sessions are device-bound regardless).
    public init(namespace: String, accessGroup: String? = nil, accessibility: KeychainAccessibility = .afterFirstUnlockThisDeviceOnly) {
        self.namespace = namespace
        self.accessGroup = accessGroup
        allowLegacyGatewayMigration = true
        credentialBackend = CredentialStorageBackend(configuration: .platformDefault)
        keyMutationHub = Self.dpopKeyMutationHub
        KeychainManager.configureAccessibility(accessibility)
    }

    /// Selects storage for this instance. File storage does not support Keychain
    /// access groups and never changes the process-wide platform backend.
    public init(
        namespace: String,
        accessGroup: String? = nil,
        accessibility: KeychainAccessibility = .afterFirstUnlockThisDeviceOnly,
        credentialStorage: CredentialStorageConfiguration
    ) throws {
        try self.init(
            namespace: namespace,
            accessGroup: accessGroup,
            accessibility: accessibility,
            credentialStorage: credentialStorage,
            allowLegacyGatewayMigration: true
        )
    }

    init(
        namespace: String,
        accessGroup: String? = nil,
        accessibility: KeychainAccessibility = .afterFirstUnlockThisDeviceOnly,
        credentialStorage: CredentialStorageConfiguration,
        allowLegacyGatewayMigration: Bool
    ) throws {
        if credentialStorage.backend != nil, accessGroup != nil {
            throw KeychainError.storageUnavailable("File storage does not support Keychain access groups")
        }
        self.namespace = namespace
        self.accessGroup = accessGroup
        self.allowLegacyGatewayMigration = allowLegacyGatewayMigration
        credentialBackend = CredentialStorageBackend(configuration: credentialStorage)
        if credentialStorage.backend == nil {
            keyMutationHub = Self.dpopKeyMutationHub
            KeychainManager.configureAccessibility(accessibility)
        } else {
            keyMutationHub = Self.mutationHub(for: credentialStorage.identifier)
        }
    }

    func setAuthContinuityObserver(
        _ observer: @escaping @Sendable (AuthContinuityStorageMutationEvent) async -> Void
    ) async {
        let scope = authContinuityScope
        authContinuityObserverToken = await AuthContinuityMutationHub.shared.replaceObserver(
            authContinuityObserverToken,
            for: scope,
            observer: observer
        )
    }

    private func beginAuthContinuityMutation() async -> UUID {
        await AuthContinuityMutationHub.shared.beginMutation(for: authContinuityScope)
    }

    private func endAuthContinuityMutation(_ ticket: UUID) async {
        let scope = authContinuityScope
        if #available(macOS 27, iOS 27, tvOS 27, watchOS 27, visionOS 27, *) {
            await withTaskCancellationShield {
                await AuthContinuityMutationHub.shared.endMutation(ticket, for: scope)
            }
        } else {
            await AuthContinuityMutationHub.shared.endMutation(ticket, for: scope)
        }
    }

    #if DEBUG
        func beginAuthContinuityMutationForTesting() async -> UUID {
            await beginAuthContinuityMutation()
        }

        func endAuthContinuityMutationForTesting(_ ticket: UUID) async {
            await endAuthContinuityMutation(ticket)
        }
    #endif

    // MARK: - Account Management

    /// Saves an account to the keychain.
    /// - Parameters:
    ///   - account: The account to save
    ///   - did: The DID of the account
    public func saveAccount(_ account: Account, for did: String) async throws {
        _ = try await saveAccountReturningGeneration(account, for: did)
    }

    /// Internal helper that saves an account and returns the post-mutation commit generation.
    func saveAccountReturningGeneration(_ account: Account, for did: String) async throws -> UInt64 {
        let scopeDID = accountScopeDID(for: did)
        AccountMutationHub.shared.bumpGeneration(for: scopeDID)
        let key = makeKey("account", did: did)
        let data = try encoder.encode(account)
        do {
            try await credentialBackend.storeAsync(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
            try await addToAccountsList(did)
            let commitGen = AccountMutationHub.shared.bumpGeneration(for: scopeDID)
            await AccountMutationHub.shared.notifyMutation(for: scopeDID)
            return commitGen
        } catch {
            AccountMutationHub.shared.bumpGeneration(for: scopeDID)
            await AccountMutationHub.shared.notifyMutation(for: scopeDID)
            throw error
        }
    }

    /// Atomically saves both account and session data to prevent inconsistent authentication states.
    /// This method ensures that either both account and session are saved successfully, or neither is saved.
    /// - Parameters:
    ///   - account: The account to save
    ///   - session: The session to save
    ///   - did: The DID associated with both account and session
    func saveAccountAndSession(_ account: Account, session: Session, for did: String) async throws {
        let scopeDID = accountScopeDID(for: did)
        sessionCache.removeValue(forKey: did)
        AccountMutationHub.shared.bumpGeneration(for: scopeDID)
        let accountKey = makeKey("account", did: did)
        let sessionKey = makeKey("session", did: did)
        let tempAccountKey = makeKey("account.temp", did: did)
        let tempSessionKey = makeKey("session.temp", did: did)
        let backupAccountKey = makeKey("account.backup", did: did)
        let backupSessionKey = makeKey("session.backup", did: did)

        let accountData = try encoder.encode(account)
        let sessionData = try encoder.encode(session)

        // Newest-wins guard: refresh tokens are single-use and rotate on every refresh,
        // so overwriting a newer session with an older one bricks the account.
        if try isStaleSessionWrite(session, for: did) {
            LogManager.logWarning(
                "Refusing to overwrite newer stored session with stale one (createdAt \(session.createdAt)) for DID: \(LogManager.logDID(did))"
            )
            await AccountMutationHub.shared.notifyMutation(for: scopeDID)
            return
        }

        LogManager.logDebug("Starting atomic account+session save for DID: \(LogManager.logDID(did))")

        // Update the accounts list before the commit sequence: addToAccountsList is the
        // only suspension point, and suspending mid-commit lets other actor calls
        // interleave with a half-written account+session pair. A listed DID without
        // data is harmless (validation treats it as an orphan); the reverse is not.
        try await addToAccountsList(did)

        // Re-check after the suspension above: another save may have committed a
        // newer session while this call was suspended. The commit block below is
        // fully synchronous, so this check cannot be bypassed again.
        if try isStaleSessionWrite(session, for: did) {
            LogManager.logWarning(
                "Newer session committed while suspended; skipping stale save for DID: \(LogManager.logDID(did))"
            )
            await AccountMutationHub.shared.notifyMutation(for: scopeDID)
            return
        }
        do {
            // Step 1: Create backups of existing data if they exist
            if let existingAccountData = try? credentialBackend.retrieve(
                key: accountKey, namespace: namespace, accessGroup: accessGroup
            ) {
                try credentialBackend.store(
                    key: backupAccountKey, value: existingAccountData, namespace: namespace, accessGroup: accessGroup
                )
                LogManager.logDebug("Account backup created for DID: \(LogManager.logDID(did))")
            }

            if let existingSessionData = try? credentialBackend.retrieve(
                key: sessionKey, namespace: namespace, accessGroup: accessGroup
            ) {
                try credentialBackend.store(
                    key: backupSessionKey, value: existingSessionData, namespace: namespace, accessGroup: accessGroup
                )
                LogManager.logDebug("Session backup created for DID: \(LogManager.logDID(did))")
            }

            // Step 2: Save both to temporary locations first
            try credentialBackend.store(key: tempAccountKey, value: accountData, namespace: namespace, accessGroup: accessGroup)
            LogManager.logDebug("Account saved to temporary location for DID: \(LogManager.logDID(did))")

            try credentialBackend.store(key: tempSessionKey, value: sessionData, namespace: namespace, accessGroup: accessGroup)
            LogManager.logDebug("Session saved to temporary location for DID: \(LogManager.logDID(did))")

            // Step 3: Atomic move both to final locations
            try credentialBackend.store(key: accountKey, value: accountData, namespace: namespace, accessGroup: accessGroup)
            LogManager.logDebug("Account moved to final location for DID: \(LogManager.logDID(did))")

            let storedVersion = try credentialBackend.storeWithCacheVersion(
                key: sessionKey, value: sessionData, namespace: namespace, accessGroup: accessGroup
            )
            LogManager.logDebug("Session moved to final location for DID: \(LogManager.logDID(did))")

            // Step 4: Verify both saves were successful by reading them back
            let verificationAccountData = try credentialBackend.retrieve(
                key: accountKey, namespace: namespace, accessGroup: accessGroup
            )
            let verificationSessionData = try credentialBackend.retrieve(
                key: sessionKey, namespace: namespace, accessGroup: accessGroup
            )

            let verifiedAccount = try decoder.decode(Account.self, from: verificationAccountData)
            let verifiedSession = try decoder.decode(Session.self, from: verificationSessionData)

            // Basic verification that both have required fields
            guard !verifiedAccount.did.isEmpty, !verifiedSession.accessToken.isEmpty else {
                throw KeychainError.dataFormatError
            }

            LogManager.logDebug(
                "Account+session save verification successful for DID: \(LogManager.logDID(did))"
            )

            // Step 5: Cleanup temporary and backup files
            try? credentialBackend.delete(key: tempAccountKey, namespace: namespace, accessGroup: accessGroup)
            try? credentialBackend.delete(key: tempSessionKey, namespace: namespace, accessGroup: accessGroup)
            try? credentialBackend.delete(key: backupAccountKey, namespace: namespace, accessGroup: accessGroup)
            try? credentialBackend.delete(key: backupSessionKey, namespace: namespace, accessGroup: accessGroup)

            LogManager.logDebug(
                "Account+session saved atomically and verified for DID: \(LogManager.logDID(did))"
            )
            let pKey = scopeKey(for: did)
            Self.pendingSessionState.withLock { _ = $0.knownGenerations.removeValue(forKey: pKey) }
            checkedPendingDIDs.insert(did)
            let newGen = AccountMutationHub.shared.bumpGeneration(for: scopeDID)
            cacheSessionIfVersioned(
                session,
                for: did,
                generation: newGen,
                key: sessionKey,
                expectedVersion: storedVersion
            )
            await AccountMutationHub.shared.notifyMutation(for: scopeDID)

        } catch {
            LogManager.logError(
                "Atomic account+session save failed for DID: \(LogManager.logDID(did)), error: \(error)"
            )

            // Recovery: Attempt to restore from backups if final saves failed
            let accountRestored = restoreFromBackup(
                backupKey: backupAccountKey, into: accountKey, label: "account", did: did
            )
            let sessionRestored = restoreFromBackup(
                backupKey: backupSessionKey, into: sessionKey, label: "session", did: did
            )

            // Cleanup temporary files in error case
            try? credentialBackend.delete(key: tempAccountKey, namespace: namespace, accessGroup: accessGroup)
            try? credentialBackend.delete(key: tempSessionKey, namespace: namespace, accessGroup: accessGroup)
            // A backup is only redundant once its contents are back in place; deleting
            // one we failed to restore from destroys the very copy recovery needs.
            if accountRestored {
                try? credentialBackend.delete(key: backupAccountKey, namespace: namespace, accessGroup: accessGroup)
            }
            if sessionRestored {
                try? credentialBackend.delete(key: backupSessionKey, namespace: namespace, accessGroup: accessGroup)
            }
            if !accountRestored || !sessionRestored {
                LogManager.logError(
                    "Keeping backup copies for DID: \(LogManager.logDID(did)) because a restore did not complete (account restored: \(accountRestored), session restored: \(sessionRestored))"
                )
            }

            sessionCache.removeValue(forKey: did)
            AccountMutationHub.shared.bumpGeneration(for: scopeDID)
            await AccountMutationHub.shared.notifyMutation(for: scopeDID)

            throw error
        }
    }

    /// Copies a backup entry back over its primary key.
    /// - Returns: True when the primary is known to hold the backed-up value, or when
    ///   there was no backup to restore. False means the backup must be kept.
    private func restoreFromBackup(
        backupKey: String, into primaryKey: String, label: String, did: String
    ) -> Bool {
        let backupData: Data
        do {
            backupData = try credentialBackend.retrieve(
                key: backupKey, namespace: namespace, accessGroup: accessGroup
            )
        } catch {
            if KeychainManager.isItemNotFound(error) { return true }
            LogManager.logError(
                "Could not read \(label) backup for DID: \(LogManager.logDID(did)), error: \(error)"
            )
            return false
        }

        do {
            try credentialBackend.store(
                key: primaryKey, value: backupData, namespace: namespace, accessGroup: accessGroup
            )
            LogManager.logDebug("\(label.capitalized) restored from backup for DID: \(LogManager.logDID(did))")
            return true
        } catch {
            LogManager.logError(
                "Failed to restore \(label) backup for DID: \(LogManager.logDID(did)), error: \(error)"
            )
            return false
        }
    }

    /// Retrieves an account from the keychain.
    /// - Parameter did: The DID of the account to retrieve
    /// - Returns: The account, or nil only when no account is stored for `did`.
    /// - Throws: The underlying storage error when the account could not be read or
    ///   decoded. Absence and failure are deliberately distinct: callers repair or
    ///   delete state based on "no account", and a failed read is not that.
    public func getAccount(for did: String) async throws -> Account? {
        let key = makeKey("account", did: did)
        do {
            let data = try await credentialBackend.retrieveAsync(key: key, namespace: namespace, accessGroup: accessGroup)
            return try decoder.decode(Account.self, from: data)
        } catch {
            if KeychainManager.isItemNotFound(error) { return nil }
            LogManager.logError(
                "KeychainStorage - Failed to read account for DID \(LogManager.logDID(did)): \(error)"
            )
            throw error
        }
    }

    /// Deletes an account from the keychain.
    /// - Parameter did: The DID of the account to delete
    public func deleteAccount(for did: String) async throws {
        let scopeDID = accountScopeDID(for: did)
        sessionCache.removeValue(forKey: did)
        AccountMutationHub.shared.bumpGeneration(for: scopeDID)
        let key = makeKey("account", did: did)
        do {
            try await credentialBackend.deleteAsync(key: key, namespace: namespace, accessGroup: accessGroup)
            try await removeFromAccountsList(did)
            do {
                try await deleteGatewaySession(for: did)
            } catch {
                if !KeychainManager.isItemNotFound(error) {
                    throw error
                }
            }
            try await deletePendingGatewayUpgradeData(for: did)
            sessionCache.removeValue(forKey: did)
            AccountMutationHub.shared.bumpGeneration(for: scopeDID)
            await AccountMutationHub.shared.notifyMutation(for: scopeDID)
        } catch {
            sessionCache.removeValue(forKey: did)
            AccountMutationHub.shared.bumpGeneration(for: scopeDID)
            await AccountMutationHub.shared.notifyMutation(for: scopeDID)
            throw error
        }
    }

    /// Lists all account DIDs stored in the keychain.
    /// - Returns: The stored DIDs, or an empty array only when no list has been stored.
    /// - Throws: The underlying storage error when the list could not be read or
    ///   decoded — an empty array would otherwise read as "no accounts" and let
    ///   `addToAccountsList`/`removeFromAccountsList` overwrite the real list.
    public func listAccountDIDs() async throws -> [String] {
        let key = makeKey("accountDIDs")
        let data: Data
        do {
            data = try await credentialBackend.retrieveAsync(key: key, namespace: namespace, accessGroup: accessGroup)
        } catch {
            if KeychainManager.isItemNotFound(error) { return [] }
            LogManager.logError("KeychainStorage - Failed to read the account DID list: \(error)")
            throw error
        }
        do {
            return try decoder.decode([String].self, from: data)
        } catch {
            // Reported as a distinct error so the write paths can rebuild the list;
            // a storage failure above must never be repaired by overwriting.
            LogManager.logError("KeychainStorage - Stored account DID list could not be decoded: \(error)")
            throw KeychainError.dataFormatError
        }
    }

    /// Saves the current DID to the keychain.
    /// - Parameter did: The DID to save as current
    public func saveCurrentDID(_ did: String) async throws {
        let gateLease = await Self.gatewayMutationCoordinator.gate(for: gatewayMutationScopeKey).acquireLease()
        defer { gateLease.keepAlive() }

        let key = makeKey("currentDID")
        let data = did.data(using: .utf8) ?? Data()
        let continuityTicket = await beginAuthContinuityMutation()
        defer { await endAuthContinuityMutation(continuityTicket) }
        try await credentialBackend.storeAsync(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
    }

    /// Retrieves the current DID from the keychain.
    /// - Returns: The current DID, or nil only when none has been stored.
    /// - Throws: The underlying storage error when the selector could not be read.
    public func getCurrentDID() async throws -> String? {
        let key = makeKey("currentDID")
        do {
            let data = try await credentialBackend.retrieveAsync(key: key, namespace: namespace, accessGroup: accessGroup)
            guard let did = String(data: data, encoding: .utf8) else {
                LogManager.logError("KeychainStorage - Stored current DID is not valid UTF-8")
                throw KeychainError.dataFormatError
            }
            return did
        } catch {
            if KeychainManager.isItemNotFound(error) { return nil }
            LogManager.logError("KeychainStorage - Failed to read the current DID: \(error)")
            throw error
        }
    }

    /// Deletes the current DID from the keychain.
    public func deleteCurrentDID() async throws {
        let gateLease = await Self.gatewayMutationCoordinator.gate(for: gatewayMutationScopeKey).acquireLease()
        defer { gateLease.keepAlive() }

        let key = makeKey("currentDID")
        let continuityTicket = await beginAuthContinuityMutation()
        defer { await endAuthContinuityMutation(continuityTicket) }
        do {
            try await credentialBackend.deleteAsync(key: key, namespace: namespace, accessGroup: accessGroup)
        } catch {
            if KeychainManager.isItemNotFound(error) { return }
            throw error
        }
    }

    /// Clears the stored current DID only if the exact persisted selector still matches `expectedDID`.
    /// Serialized under `gatewayMutationCoordinator` alongside `saveCurrentDID`.
    @discardableResult
    func clearCurrentDID(ifMatches expectedDID: String) async throws -> Bool {
        let gateLease = await Self.gatewayMutationCoordinator.gate(for: gatewayMutationScopeKey).acquireLease()
        defer { gateLease.keepAlive() }

        guard try await readExactCurrentDID() == expectedDID else {
            return false
        }

        let key = makeKey("currentDID")
        let data = Data()
        let continuityTicket = await beginAuthContinuityMutation()
        defer { await endAuthContinuityMutation(continuityTicket) }
        try await credentialBackend.storeAsync(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
        return true
    }

    // MARK: - Gateway Session

    /// Saves the gateway session for a specific account (per-DID storage for multi-account support)
    func saveGatewaySession(_ session: String, for did: String) async throws {
        let gateLease = await Self.gatewayMutationCoordinator.gate(for: gatewayMutationScopeKey).acquireLease()
        defer { gateLease.keepAlive() }

        let gKey = scopeKey(for: did)
        Self.completedMigrationHistory.withLock { _ = $0.remove(gKey) }
        let key = makeKey("gatewaySession", did: did)
        let data = session.data(using: .utf8) ?? Data()
        LogManager.logInfo("KeychainStorage - Saving gateway session with key: \(namespace).\(key) for DID: \(did.prefix(20))...")
        do {
            let continuityTicket = await beginAuthContinuityMutation()
            defer { await endAuthContinuityMutation(continuityTicket) }
            try await credentialBackend.storeAsync(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
        }
        let scopeDID = accountScopeDID(for: did)
        let newGen = AccountMutationHub.shared.bumpGeneration(for: scopeDID)
        gatewaySessionCache[did] = GatewaySessionCacheEntry(session: session, generation: newGen)
        LogManager.logInfo("KeychainStorage - Successfully saved gateway session for DID: \(did.prefix(20))...")
    }

    /// Retrieves the gateway session for a specific account.
    /// - Returns: The session, or nil only when none is stored for `did` (including
    ///   the legacy locations).
    /// - Throws: The underlying storage error when the session could not be read.
    ///   Legacy migration is deliberately not attempted in that case: it would
    ///   overwrite a per-DID session that is present but momentarily unreadable.
    public func getGatewaySession(for did: String) async throws -> String? {
        let scopeDID = accountScopeDID(for: did)
        let currentGen = AccountMutationHub.shared.generation(for: scopeDID)
        if let cached = gatewaySessionCache[did], cached.generation == currentGen {
            return cached.session
        }
        let key = makeKey("gatewaySession", did: did)
        LogManager.logDebug("KeychainStorage - Looking for gateway session with key: \(namespace).\(key)")
        do {
            let data = try await credentialBackend.retrieveAsync(key: key, namespace: namespace, accessGroup: accessGroup)
            LogManager.logDebug("KeychainStorage - Retrieved gateway session for DID: \(did.prefix(20))...")
            guard let session = String(data: data, encoding: .utf8) else {
                LogManager.logError("KeychainStorage - Stored gateway session is not valid UTF-8 for key \(namespace).\(key)")
                throw KeychainError.dataFormatError
            }
            gatewaySessionCache[did] = GatewaySessionCacheEntry(session: session, generation: currentGen)
            return session
        } catch {
            guard KeychainManager.isItemNotFound(error) else {
                LogManager.logError(
                    "KeychainStorage - Failed to read gateway session for key \(namespace).\(key): \(error). Not treating this as a missing session."
                )
                throw error
            }
            guard allowLegacyGatewayMigration else {
                LogManager.logDebug(
                    "KeychainStorage - No gateway session found for DID: \(did.prefix(20))... (legacy migration disabled)"
                )
                return nil
            }
            let gKey = scopeKey(for: did)
            let claimResult: (inFlight: Bool, completed: Bool) = Self.inFlightMigrationClaims.withLock { inFlight in
                Self.completedMigrationHistory.withLock { completed in
                    if completed.contains(gKey) {
                        return (inFlight: false, completed: true)
                    }
                    let inserted = inFlight.insert(gKey).inserted
                    return (inFlight: inserted, completed: false)
                }
            }
            guard !claimResult.completed, claimResult.inFlight else {
                LogManager.logWarning("KeychainStorage - No gateway session found for DID: \(did.prefix(20))... (legacy migration already attempted or in flight)")
                return nil
            }
            LogManager.logWarning("KeychainStorage - Gateway session not found for key \(namespace).\(key). Attempting legacy migration...")
            do {
                if let migratedSession = try await migrateLegacyGatewaySessionIfNeeded(for: did) {
                    LogManager.logInfo("KeychainStorage - Successfully migrated legacy gateway session for DID: \(did.prefix(20))...")
                    gatewaySessionCache[did] = GatewaySessionCacheEntry(session: migratedSession, generation: currentGen)
                    return migratedSession
                }
            } catch {
                Self.retireMigrationClaim(gKey, completed: false)
                throw error
            }
            LogManager.logWarning("KeychainStorage - No gateway session found for DID: \(did.prefix(20))... (including legacy locations)")
            return nil
        }
    }
    /// Deletes the gateway session for a specific account
    func deleteGatewaySession(for did: String) async throws {
        let gate = Self.gatewayMutationCoordinator.gate(for: gatewayMutationScopeKey)
        await gate.acquire()
        defer { gate.release() }

        try await deleteGatewaySessionInternal(for: did)
    }

    /// Deletes the gateway session for a specific account if and only if
    /// the currently stored exact per-DID session matches `expectedSession`.
    ///
    /// Coordination uses a process-local gate combined with authoritative (cache-bypassing)
    /// keychain reads rather than kernel-level CAS primitives.
    /// - Returns: `true` if the session matched and was deleted, `false` if missing or mismatched.
    func deleteGatewaySession(ifMatches expectedSession: String, for did: String) async throws -> Bool {
        let gate = Self.gatewayMutationCoordinator.gate(for: gatewayMutationScopeKey)
        await gate.acquire()
        defer { gate.release() }

        guard let currentSession = try await readExactPerDIDGatewaySession(for: did),
              currentSession == expectedSession else {
            return false
        }
        try await deleteGatewaySessionInternal(for: did)
        return true
    }

    /// Produces an invalidation proof only for the exact selected credential.
    /// Keep the post-mutation generation inside the same gate as the CAS.
    func recordGatewaySessionFailure(
        ifMatches expectedSession: String, for did: String, deleteMatchingSession: Bool
    ) async throws -> GatewaySessionFailureContext? {
        let gate = Self.gatewayMutationCoordinator.gate(for: gatewayMutationScopeKey)
        await gate.acquire()
        defer { gate.release() }
        guard try await readExactCurrentDID() == did,
              try await readExactPerDIDGatewaySession(for: did) == expectedSession else {
            return nil
        }
        if deleteMatchingSession {
            try await deleteGatewaySessionInternal(for: did)
        }
        let scope = accountScopeDID(for: did)
        return GatewaySessionFailureContext(
            did: did, storageScope: scope,
            generation: AccountMutationHub.shared.generation(for: scope),
            expectedSession: deleteMatchingSession ? nil : expectedSession
        )
    }

    func isCurrentGatewaySessionFailure(_ context: GatewaySessionFailureContext) async -> Bool {
        let gate = Self.gatewayMutationCoordinator.gate(for: gatewayMutationScopeKey)
        await gate.acquire()
        defer { gate.release() }
        return await isCurrentGatewaySessionFailureLocked(context)
    }

    /// Keep the same process-local gate held through the MainActor hop and UI callback.
    /// The callback cannot await SDK work or cleanup that would reacquire this gate.
    func withCurrentGatewaySessionFailure(
        _ context: GatewaySessionFailureContext,
        perform: @MainActor @Sendable () -> Void
    ) async -> Bool {
        let gate = Self.gatewayMutationCoordinator.gate(for: gatewayMutationScopeKey)
        await gate.acquire()
        defer { gate.release() }
        guard !Task.isCancelled, await isCurrentGatewaySessionFailureLocked(context) else { return false }
        #if DEBUG
            if let hook = gatewaySessionFailureValidatedHookForTesting { await hook() }
        #endif
        return await MainActor.run {
            // Non-credential account metadata mutations can advance the same generation
            // without taking the gateway gate; catch those before consuming the proof.
            guard !Task.isCancelled,
                  AccountMutationHub.shared.generation(for: context.storageScope) == context.generation
            else { return false }
            perform()
            return true
        }
    }

    private func isCurrentGatewaySessionFailureLocked(_ context: GatewaySessionFailureContext) async -> Bool {
        let scope = accountScopeDID(for: context.did)
        guard scope == context.storageScope,
              AccountMutationHub.shared.generation(for: scope) == context.generation else { return false }
        do {
            guard try await readExactCurrentDID() == context.did else { return false }
            let session = try await readExactPerDIDGatewaySession(for: context.did)
            return context.matchesSession(session)
                && AccountMutationHub.shared.generation(for: scope) == context.generation
        } catch {
            return false
        }
    }

    private func deleteGatewaySessionInternal(for did: String) async throws {
        let key = makeKey("gatewaySession", did: did)
        do {
            let continuityTicket = await beginAuthContinuityMutation()
            defer { await endAuthContinuityMutation(continuityTicket) }
            try await credentialBackend.deleteAsync(key: key, namespace: namespace, accessGroup: accessGroup)
        }
        LogManager.logDebug("KeychainStorage - Deleted gateway session for DID: \(did.prefix(20))...")
        let scopeDID = accountScopeDID(for: did)
        AccountMutationHub.shared.bumpGeneration(for: scopeDID)
        gatewaySessionCache.removeValue(forKey: did)
        let gKey = scopeKey(for: did)
        Self.inFlightMigrationClaims.withLock { inFlight in
            Self.completedMigrationHistory.withLock { history in
                inFlight.remove(gKey)
                history.remove(gKey)
            }
        }
    }

    /// Invalidate in-memory gateway session cache for a specific DID, or all if nil.
    public func invalidateGatewaySessionCache(for did: String? = nil) {
        if let did {
            let scopeDID = accountScopeDID(for: did)
            AccountMutationHub.shared.bumpGeneration(for: scopeDID)
            gatewaySessionCache.removeValue(forKey: did)
            pendingGatewayUpgradeCache.removeValue(forKey: did)
        } else {
            _ = AccountMutationHub.shared.nextEpoch()
            gatewaySessionCache.removeAll()
            pendingGatewayUpgradeCache.removeAll()
        }
    }

    /// Drop only the in-memory gateway session copy, leaving stored state and
    /// the account generation untouched. Use when another process may have
    /// rotated the session: the next read re-reads storage, and nothing that
    /// keys off the account generation (MLS coordination included) is disturbed.
    public func dropCachedGatewaySession(for did: String) {
        gatewaySessionCache.removeValue(forKey: did)
        pendingGatewayUpgradeCache.removeValue(forKey: did)
    }

    /// Saves raw pending gateway upgrade data for a specific account.
    func savePendingGatewayUpgradeData(_ data: Data, for did: String) async throws {
        let key = makeKey("pendingGatewayUpgrade", did: did)
        let scopeDID = accountScopeDID(for: did)
        pendingGatewayUpgradeCache.removeValue(forKey: did)
        try await credentialBackend.storeAsync(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
        let newGen = AccountMutationHub.shared.bumpGeneration(for: scopeDID)
        pendingGatewayUpgradeCache[did] = PendingGatewayUpgradeCacheEntry(data: data, generation: newGen)
    }

    /// Retrieves raw pending gateway upgrade data for a specific account.
    /// - Parameter bypassCache: When true, skips both actor-local and KeychainManager
    ///   in-memory caches and performs an authoritative storage read.
    func getPendingGatewayUpgradeData(for did: String, bypassCache: Bool = false) async throws -> Data? {
        let scopeDID = accountScopeDID(for: did)
        let currentGen = AccountMutationHub.shared.generation(for: scopeDID)
        if !bypassCache,
           let cached = pendingGatewayUpgradeCache[did],
           cached.generation == currentGen
        {
            return cached.data
        }
        let key = makeKey("pendingGatewayUpgrade", did: did)
        do {
            let data = try await credentialBackend.retrieveAsync(
                key: key,
                namespace: namespace,
                accessGroup: accessGroup,
                bypassCache: bypassCache
            )
            if AccountMutationHub.shared.generation(for: scopeDID) == currentGen {
                pendingGatewayUpgradeCache[did] = PendingGatewayUpgradeCacheEntry(data: data, generation: currentGen)
            }
            return data
        } catch {
            if KeychainManager.isItemNotFound(error) {
                if AccountMutationHub.shared.generation(for: scopeDID) == currentGen {
                    pendingGatewayUpgradeCache[did] = PendingGatewayUpgradeCacheEntry(data: nil, generation: currentGen)
                }
                return nil
            }
            throw error
        }
    }

    /// Deletes pending gateway upgrade data for a specific account.
    func deletePendingGatewayUpgradeData(for did: String) async throws {
        let key = makeKey("pendingGatewayUpgrade", did: did)
        let scopeDID = accountScopeDID(for: did)
        pendingGatewayUpgradeCache.removeValue(forKey: did)
        do {
            try await credentialBackend.deleteAsync(key: key, namespace: namespace, accessGroup: accessGroup)
        } catch {
            if KeychainManager.isItemNotFound(error) {
                let newGen = AccountMutationHub.shared.bumpGeneration(for: scopeDID)
                pendingGatewayUpgradeCache[did] = PendingGatewayUpgradeCacheEntry(data: nil, generation: newGen)
                return
            }
            throw error
        }
        let newGen = AccountMutationHub.shared.bumpGeneration(for: scopeDID)
        pendingGatewayUpgradeCache[did] = PendingGatewayUpgradeCacheEntry(data: nil, generation: newGen)
    }
    /// Snapshot the exact stored selector and bearer before pending-candidate recovery.
    /// Cached actor values cannot establish whether the persisted old anchor is usable.
    /// The gate serializes this snapshot with same-process selector/session mutations;
    /// candidate promotion still performs its own authoritative CAS after the request.
    func readGatewayCandidateRecoveryState(
        for did: String
    ) async throws -> (currentDID: String?, session: String?) {
        let gate = Self.gatewayMutationCoordinator.gate(for: gatewayMutationScopeKey)
        await gate.acquire()
        defer { gate.release() }

        // Subsequent recovery checks must not reuse an older actor-cache anchor.
        gatewaySessionCache.removeValue(forKey: did)
        pendingGatewayUpgradeCache.removeValue(forKey: did)
        let currentDID = try await readExactCurrentDID()
        guard currentDID == did else { return (currentDID, nil) }
        return (currentDID, try await readExactPerDIDGatewaySession(for: did))
    }

    /// Reads the selector directly using authoritative (cache-bypassing) keychain reads.
    private func readExactCurrentDID() async throws -> String? {
        let key = makeKey("currentDID")
        do {
            let data = try await credentialBackend.retrieveAsync(
                key: key,
                namespace: namespace,
                accessGroup: accessGroup,
                bypassCache: true
            )
            guard let did = String(data: data, encoding: .utf8) else {
                throw KeychainError.dataFormatError
            }
            return did
        } catch {
            if KeychainManager.isItemNotFound(error) { return nil }
            throw error
        }
    }

    /// Reads the exact per-DID gateway session directly using authoritative (cache-bypassing) keychain reads.
    private func readExactPerDIDGatewaySession(for did: String) async throws -> String? {
        let key = makeKey("gatewaySession", did: did)
        do {
            let data = try await credentialBackend.retrieveAsync(
                key: key,
                namespace: namespace,
                accessGroup: accessGroup,
                bypassCache: true
            )
            guard let session = String(data: data, encoding: .utf8) else {
                LogManager.logError("KeychainStorage - Stored gateway session is not valid UTF-8 for key \(namespace).\(key)")
                throw KeychainError.dataFormatError
            }
            return session
        } catch {
            if KeychainManager.isItemNotFound(error) {
                return nil
            }
            throw error
        }
    }

    /// Serialized compare-and-swap of gateway session.
    /// Verifies current stored session for `did` matches `expectedOldSession`
    /// and current stored DID equals `did` before replacing it.
    ///
    /// Coordination uses a process-local gate combined with authoritative (cache-bypassing)
    /// keychain reads rather than kernel-level CAS primitives.
    func compareAndSwapGatewaySession(
        expectedOldSession: String,
        newSession: String,
        for did: String
    ) async throws -> Bool {
        let gate = Self.gatewayMutationCoordinator.gate(for: gatewayMutationScopeKey)
        await gate.acquire()
        defer { gate.release() }

        guard let currentDID = try await readExactCurrentDID(), currentDID == did else {
            return false
        }
        guard let currentSession = try await readExactPerDIDGatewaySession(for: did),
              currentSession == expectedOldSession else {
            return false
        }
        let gKey = scopeKey(for: did)
        Self.completedMigrationHistory.withLock { _ = $0.remove(gKey) }
        let key = makeKey("gatewaySession", did: did)
        let data = newSession.data(using: .utf8) ?? Data()
        LogManager.logInfo("KeychainStorage - CAS saving gateway session with key: \(namespace).\(key) for DID: \(did.prefix(20))...")
        do {
            let continuityTicket = await beginAuthContinuityMutation()
            defer { await endAuthContinuityMutation(continuityTicket) }
            try await credentialBackend.storeAsync(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
        }
        let scopeDID = accountScopeDID(for: did)
        let newGen = AccountMutationHub.shared.bumpGeneration(for: scopeDID)
        gatewaySessionCache[did] = GatewaySessionCacheEntry(session: newSession, generation: newGen)
        LogManager.logInfo("KeychainStorage - Successfully CAS-promoted gateway session for DID: \(did.prefix(20))...")
        return true
    }

    private func shouldMigrateLegacyGatewaySession(for did: String) async throws -> Bool {
        guard !did.isEmpty else { return false }

        if let currentDID = try await getCurrentDID(), !currentDID.isEmpty {
            return currentDID == did
        }

        let dids = try await listAccountDIDs()
        return dids.count == 1 && dids.first == did
    }

    /// - Throws: The underlying storage error when a legacy location could not be
    ///   read. Swallowing it would report "no gateway session" for an account whose
    private func migrateLegacyGatewaySessionIfNeeded(for did: String) async throws -> String? {
        guard try await shouldMigrateLegacyGatewaySession(for: did) else {
            let gKey = scopeKey(for: did)
            Self.retireMigrationClaim(gKey, completed: false)
            return nil
        }
        let gKey = scopeKey(for: did)

        if let legacySession = try await getLegacyGatewaySession(), !legacySession.isEmpty {
            LogManager.logInfo(
                "KeychainStorage - Migrating legacy gateway session to per-DID storage for DID: \(did.prefix(20))..."
            )
            if await persistMigratedGatewaySession(legacySession, for: did) {
                do {
                    try await deleteLegacyGatewaySession()
                } catch {
                    LogManager.logWarning(
                        "KeychainStorage - Migrated legacy gateway session but failed to remove the source copy: \(error)"
                    )
                }
                Self.retireMigrationClaim(gKey, completed: true)
            } else {
                Self.retireMigrationClaim(gKey, completed: false)
            }
            return legacySession
        }

        if let data = try await readGlobalGatewaySession(),
           let session = String(data: data, encoding: .utf8),
           !session.isEmpty
        {
            LogManager.logInfo(
                "KeychainStorage - Migrating global gateway session to per-DID storage for DID: \(did.prefix(20))..."
            )
            if await persistMigratedGatewaySession(session, for: did) {
                do {
                    try await credentialBackend.deleteAsync(
                        key: "gatewaySession",
                        namespace: Self.legacyGlobalGatewaySessionNamespace,
                        accessGroup: accessGroup
                    )
                } catch {
                    LogManager.logWarning(
                        "KeychainStorage - Migrated global gateway session but failed to remove the source copy: \(error)"
                    )
                }
                Self.retireMigrationClaim(gKey, completed: true)
            } else {
                Self.retireMigrationClaim(gKey, completed: false)
            }
            return session
        }

        Self.retireMigrationClaim(gKey, completed: true)
        return nil
    }

    private func saveLegacyGatewaySession(_ session: String) async throws {
        Self.completedMigrationHistory.withLock { $0.removeAll() }
        let key = makeKey("gatewaySession")
        let data = session.data(using: .utf8) ?? Data()
        let continuityTicket = await beginAuthContinuityMutation()
        defer { await endAuthContinuityMutation(continuityTicket) }
        try await credentialBackend.storeAsync(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
    }


    /// Keychain namespace of the single, pre-multi-account gateway session. Compatibility
    /// constant: it names items already stored on users' devices, which are read once and
    /// migrated to per-DID storage, so the value keeps its historical spelling. Nothing new is
    /// ever written under it.
    static let legacyGlobalGatewaySessionNamespace = "catbird.gateway"

    /// Reads the pre-multi-account gateway session from its global namespace.
    /// - Returns: The raw bytes, or nil only when nothing is stored there.
    private func readGlobalGatewaySession() async throws -> Data? {
        do {
            return try await credentialBackend.retrieveAsync(
                key: "gatewaySession",
                namespace: Self.legacyGlobalGatewaySessionNamespace,
                accessGroup: accessGroup
            )
        } catch {
            if KeychainManager.isItemNotFound(error) { return nil }
            LogManager.logError("KeychainStorage - Failed to read the global gateway session: \(error)")
            throw error
        }
    }

    /// Writes a migrated gateway session to per-DID storage and reads it back.
    /// - Returns: True only when the new copy is verified readable, so the caller
    ///   never deletes the source of a migration that did not land.
    private func persistMigratedGatewaySession(_ session: String, for did: String) async -> Bool {
        do {
            try await saveGatewaySession(session, for: did)
        } catch {
            LogManager.logError(
                "KeychainStorage - Failed to persist migrated gateway session for DID: \(did.prefix(20))...: \(error). Keeping the legacy copy."
            )
            return false
        }

        let key = makeKey("gatewaySession", did: did)
        guard
            let verification = try? await credentialBackend.retrieveAsync(
                key: key, namespace: namespace, accessGroup: accessGroup
            ),
            String(data: verification, encoding: .utf8) == session
        else {
            LogManager.logError(
                "KeychainStorage - Could not verify migrated gateway session for DID: \(did.prefix(20)).... Keeping the legacy copy."
            )
            return false
        }
        return true
    }


    private func getLegacyGatewaySession() async throws -> String? {
        let key = makeKey("gatewaySession")
        do {
            let data = try await credentialBackend.retrieveAsync(key: key, namespace: namespace, accessGroup: accessGroup)
            return String(data: data, encoding: .utf8)
        } catch {
            if KeychainManager.isItemNotFound(error) { return nil }
            LogManager.logError("KeychainStorage - Failed to read the legacy gateway session: \(error)")
            throw error
        }
    }

    private func deleteLegacyGatewaySession() async throws {
        let key = makeKey("gatewaySession")
        let continuityTicket = await beginAuthContinuityMutation()
        defer { await endAuthContinuityMutation(continuityTicket) }
        try await credentialBackend.deleteAsync(key: key, namespace: namespace, accessGroup: accessGroup)
    }

    // MARK: - Session Management

    /// Saves a session to the keychain.
    /// - Parameters:
    ///   - session: The session to save
    ///   - did: The DID associated with the session
    public func saveSession(_ session: Session, for did: String) async throws {
        let scopeDID = accountScopeDID(for: did)
        sessionCache.removeValue(forKey: did)
        let key = makeKey("session", did: did)
        let tempKey = makeKey("session.temp", did: did)
        let backupKey = makeKey("session.backup", did: did)
        // Validate session before attempting to save
        guard !session.accessToken.isEmpty else {
            LogManager.logError(
                "Attempted to save invalid session with empty access token for DID: \(LogManager.logDID(did))"
            )
            throw KeychainError.dataFormatError
        }

        let data: Data
        do {
            data = try encoder.encode(session)
        } catch {
            LogManager.logError(
                "Failed to encode session for DID: \(LogManager.logDID(did)), error: \(error)"
            )
            throw KeychainError.dataFormatError
        }

        // Newest-wins guard: never replace a newer stored session with an older one
        // (single-use rotating refresh tokens make stale overwrites unrecoverable).
        if try isStaleSessionWrite(session, for: did) {
            AccountMutationHub.shared.bumpGeneration(for: scopeDID)
            LogManager.logWarning(
                "Refusing to overwrite newer stored session with stale one (createdAt \(session.createdAt)) for DID: \(LogManager.logDID(did))"
            )
            return
        }

        LogManager.logDebug("Starting session save for DID: \(LogManager.logDID(did))")

        // Enhanced atomic save operation with comprehensive error handling
        do {
            // Step 1: Create backup of existing session if it exists
            if let existingData = try? credentialBackend.retrieve(key: key, namespace: namespace, accessGroup: accessGroup) {
                do {
                    try credentialBackend.store(key: backupKey, value: existingData, namespace: namespace, accessGroup: accessGroup)
                    LogManager.logDebug("Session backup created for DID: \(LogManager.logDID(did))")
                } catch {
                    LogManager.logWarning(
                        "Failed to create session backup for DID: \(LogManager.logDID(did)), continuing without backup: \(error)"
                    )
                }
            }

            // Step 2: Save to temporary location first
            do {
                try credentialBackend.store(key: tempKey, value: data, namespace: namespace, accessGroup: accessGroup)
                LogManager.logDebug(
                    "Session saved to temporary location for DID: \(LogManager.logDID(did))"
                )
            } catch {
                LogManager.logError(
                    "Failed to save session to temporary location for DID: \(LogManager.logDID(did)): \(error)"
                )
                throw SessionSaveError.temporarySaveFailed(underlying: error)
            }

            // Step 3: Atomic move to final location
            let storedVersion: KeychainManager.CacheVersion?
            do {
                storedVersion = try credentialBackend.storeWithCacheVersion(
                    key: key, value: data, namespace: namespace, accessGroup: accessGroup
                )
                LogManager.logDebug("Session moved to final location for DID: \(LogManager.logDID(did))")
            } catch {
                LogManager.logError(
                    "Failed to save session to final location for DID: \(LogManager.logDID(did)): \(error)"
                )
                throw SessionSaveError.finalSaveFailed(underlying: error)
            }

            // Step 4: Verify the save was successful by reading it back
            do {
                let verificationData = try credentialBackend.retrieve(key: key, namespace: namespace, accessGroup: accessGroup)
                let verifiedSession = try decoder.decode(Session.self, from: verificationData)

                // Comprehensive verification that the session has required fields
                guard !verifiedSession.accessToken.isEmpty,
                      verifiedSession.did == session.did,
                      abs(verifiedSession.createdAt.timeIntervalSince(session.createdAt)) < 1.0
                else {
                    throw SessionSaveError.verificationFailed(
                        "Session verification failed: stored session doesn't match expected values"
                    )
                }

                LogManager.logDebug(
                    "Session save verification successful for DID: \(LogManager.logDID(did))"
                )
            } catch let SessionSaveError.verificationFailed(message) {
                LogManager.logError(
                    "Session verification failed for DID: \(LogManager.logDID(did)): \(message)"
                )
                throw SessionSaveError.verificationFailed(message)
            } catch {
                LogManager.logError(
                    "Session verification error for DID: \(LogManager.logDID(did)): \(error)"
                )
                throw SessionSaveError.verificationFailed("Could not verify saved session: \(error)")
            }

            // Step 5: Cleanup temporary files
            try? credentialBackend.delete(key: tempKey, namespace: namespace, accessGroup: accessGroup)
            try? credentialBackend.delete(key: backupKey, namespace: namespace, accessGroup: accessGroup)
            LogManager.logDebug(
                "Session saved atomically and verified for DID: \(LogManager.logDID(did))"
            )
            let pKey = scopeKey(for: did)
            Self.pendingSessionState.withLock { _ = $0.knownGenerations.removeValue(forKey: pKey) }
            checkedPendingDIDs.insert(did)
            let newGen = AccountMutationHub.shared.bumpGeneration(for: scopeDID)
            cacheSessionIfVersioned(
                session,
                for: did,
                generation: newGen,
                key: key,
                expectedVersion: storedVersion
            )

        } catch let sessionSaveError as SessionSaveError {
            sessionCache.removeValue(forKey: did)
            AccountMutationHub.shared.bumpGeneration(for: scopeDID)
            LogManager.logError(
                "Session save failed for DID: \(LogManager.logDID(did)): \(sessionSaveError)"
            )
            await handleSessionSaveFailure(
                sessionSaveError, key: key, tempKey: tempKey, backupKey: backupKey, did: did
            )
            sessionCache.removeValue(forKey: did)
            AccountMutationHub.shared.bumpGeneration(for: scopeDID)
            throw sessionSaveError
        } catch {
            sessionCache.removeValue(forKey: did)
            AccountMutationHub.shared.bumpGeneration(for: scopeDID)
            LogManager.logError(
                "Unexpected session save error for DID: \(LogManager.logDID(did)): \(error)"
            )
            await handleSessionSaveFailure(
                SessionSaveError.unexpectedError(error), key: key, tempKey: tempKey, backupKey: backupKey,
                did: did
            )
            sessionCache.removeValue(forKey: did)
            AccountMutationHub.shared.bumpGeneration(for: scopeDID)
            throw SessionSaveError.unexpectedError(error)
        }
    }

    /// Handles session save failures with appropriate recovery actions
    private func handleSessionSaveFailure(
        _ error: SessionSaveError, key: String, tempKey: String, backupKey: String, did: String
    ) async {
        switch error {
        case .temporarySaveFailed:
            // If we can't even save to temp, just cleanup and fail
            try? credentialBackend.delete(key: tempKey, namespace: namespace, accessGroup: accessGroup)
            try? credentialBackend.delete(key: backupKey, namespace: namespace, accessGroup: accessGroup)

        case .finalSaveFailed, .verificationFailed, .unexpectedError:
            // For final save or verification failures, attempt recovery from backup
            var restored = false
            var backupData: Data?
            do {
                backupData = try credentialBackend.retrieve(key: backupKey, namespace: namespace, accessGroup: accessGroup)
            } catch {
                if KeychainManager.isItemNotFound(error) {
                    // Nothing was backed up, so nothing needs preserving.
                    restored = true
                } else {
                    LogManager.logError(
                        "Could not read session backup for DID: \(LogManager.logDID(did)): \(error)"
                    )
                }
            }

            if let backupData {
                do {
                    try credentialBackend.store(key: key, value: backupData, namespace: namespace, accessGroup: accessGroup)
                    restored = true
                    LogManager.logInfo(
                        "Session restored from backup after save failure for DID: \(LogManager.logDID(did))"
                    )
                } catch {
                    LogManager.logError(
                        "Failed to restore session backup for DID: \(LogManager.logDID(did)): \(error)"
                    )
                }
            }

            // Always cleanup temporary files in error cases
            try? credentialBackend.delete(key: tempKey, namespace: namespace, accessGroup: accessGroup)
            // Only drop the backup once its contents are known to be back in place;
            // deleting the copy we just failed to restore from destroys the session.
            if restored {
                try? credentialBackend.delete(key: backupKey, namespace: namespace, accessGroup: accessGroup)
            } else {
                LogManager.logError(
                    "Keeping the session backup for DID: \(LogManager.logDID(did)) because the restore did not complete; getSession can still recover from it"
                )
            }
        }
    }

    /// Errors that can occur during session save operations
    enum SessionSaveError: Error, LocalizedError {
        case temporarySaveFailed(underlying: Error)
        case finalSaveFailed(underlying: Error)
        case verificationFailed(String)
        case unexpectedError(Error)

        var errorDescription: String? {
            switch self {
            case let .temporarySaveFailed(underlying):
                return "Failed to save session to temporary location: \(underlying.localizedDescription)"
            case let .finalSaveFailed(underlying):
                return "Failed to save session to final location: \(underlying.localizedDescription)"
            case let .verificationFailed(message):
                return "Session verification failed: \(message)"
            case let .unexpectedError(underlying):
                return "Unexpected session save error: \(underlying.localizedDescription)"
            }
        }

        var failureReason: String? {
            switch self {
            case .temporarySaveFailed:
                return "The keychain may be temporarily unavailable or the device may be locked."
            case .finalSaveFailed:
                return "The keychain operation failed during the final save step."
            case .verificationFailed:
                return "The saved session data could not be verified or was corrupted."
            case .unexpectedError:
                return "An unexpected error occurred during the save operation."
            }
        }

        var recoverySuggestion: String? {
            switch self {
            case .temporarySaveFailed, .finalSaveFailed:
                return
                    "Please ensure your device is unlocked and try again. If the problem persists, you may need to restart the app."
            case .verificationFailed:
                return
                    "The authentication state may be corrupted. Please try logging out and logging back in."
            case .unexpectedError:
                return "Please try the operation again. If the problem persists, contact support."
            }
        }
    }

    /// Retrieves a session from the keychain.
    ///
    /// Resolution order is newest-wins: a pending session (written when a post-refresh
    /// save could not complete) is promoted over an older primary; temp/backup copies
    /// are only used when the primary is unreadable, and never resurrect a session
    /// older than the newest readable copy.
    /// - Parameters:
    ///   - did: The DID associated with the session to retrieve
    ///   - bypassCache: When true, reads the keychain directly instead of the
    ///     in-memory cache — required to observe rotations made by other processes
    ///     sharing the access group (e.g. app extensions) before refreshing.
    /// - Returns: The session, or nil only when no copy exists anywhere.
    /// - Throws: The underlying storage error when the primary copy could not be read
    ///   (its freshness is then unknown, so no fallback may be promoted over it), or
    ///   when no copy could be read at all and at least one read failed. A *missing*
    ///   copy still falls through to the next candidate; only absence proven by
    ///   successful reads is reported as nil, because callers delete state on nil.
    private func cachedSessionIfValid(
        for did: String,
        key: String,
        pKey: String,
        generation: UInt64,
        bypassCache: Bool
    ) -> Session? {
        if bypassCache {
            sessionCache.removeValue(forKey: did)
            return nil
        }
        guard let cached = sessionCache[did] else { return nil }
        let hasPendingMarker = Self.pendingSessionState.withLock { $0.knownGenerations[pKey] != nil }
        let currentCacheVersion = credentialBackend.cachedKeyVersion(
            key: key,
            namespace: namespace,
            accessGroup: accessGroup
        )
        if cached.generation == generation,
           let currentCacheVersion,
           cached.backendCacheVersion == currentCacheVersion,
           !hasPendingMarker,
           checkedPendingDIDs.contains(did) {
            return cached.session
        }
        sessionCache.removeValue(forKey: did)
        return nil
    }

    private enum SessionLoadOutcome {
        case primary
        case promotedFallback
        case superseded
        case notFound
    }

    private struct SessionPromotionContext {
        let did: String
        let key: String
        let pKey: String
        let scopeDID: AccountMutationHub.ScopeDID
        let expectedGeneration: UInt64
    }

    private struct SessionCopyRead {
        let data: Data?
        let error: Error?
        let cacheVersion: KeychainManager.CacheVersion?
    }

    private func cacheSessionIfVersioned(
        _ session: Session,
        for did: String,
        generation: UInt64,
        key: String? = nil,
        expectedVersion: KeychainManager.CacheVersion?
    ) {
        let sessionKey = key ?? makeKey("session", did: did)
        guard let expectedVersion,
              let cacheVersion = credentialBackend.cachedKeyVersion(
                  key: sessionKey,
                  namespace: namespace,
                  accessGroup: accessGroup
              ),
              cacheVersion == expectedVersion else {
            sessionCache.removeValue(forKey: did)
            return
        }
        sessionCache[did] = SessionCacheEntry(
            session: session,
            generation: generation,
            backendCacheVersion: cacheVersion
        )
    }

    private func commitPromotedSessionCache(
        _ session: Session,
        context: SessionPromotionContext,
        expectedVersion: KeychainManager.CacheVersion?,
        canCache: Bool
    ) {
        let stillCurrent = AccountMutationHub.shared.generation(for: context.scopeDID) == context.expectedGeneration
        let newGen = AccountMutationHub.shared.bumpGeneration(for: context.scopeDID)
        let hasPendingNow = Self.pendingSessionState.withLock { $0.knownGenerations[context.pKey] != nil }
        if canCache, stillCurrent, !hasPendingNow, checkedPendingDIDs.contains(context.did) {
            cacheSessionIfVersioned(
                session,
                for: context.did,
                generation: newGen,
                key: context.key,
                expectedVersion: expectedVersion
            )
        } else {
            sessionCache.removeValue(forKey: context.did)
        }
    }

    private func clearPendingMarkerIfUnchanged(
        pKey: String,
        knownGen: UInt64?,
        did: String
    ) {
        Self.pendingSessionState.withLock { state in
            if let gen = knownGen, state.knownGenerations[pKey] == gen {
                state.knownGenerations.removeValue(forKey: pKey)
            }
        }
        checkedPendingDIDs.insert(did)
    }

    private func promotePendingSession(
        _ pending: Session,
        pendingRead: SessionCopyRead,
        primaryData: Data?,
        knownGen: UInt64?,
        context: SessionPromotionContext
    ) throws -> (session: Session?, outcome: SessionLoadOutcome) {
        LogManager.logInfo(
            "Promoting pending session to primary for DID: \(LogManager.logDID(context.did))"
        )
        guard let data = try? encoder.encode(pending), let observed = pendingRead.data else {
            sessionCache.removeValue(forKey: context.did)
            return (pending, .notFound)
        }
        let pendingKey = makeKey("session.pending", did: context.did)
        switch try publishFallbackSession(
            data, from: pendingKey, holding: observed, over: primaryData, for: context.did
        ) {
        case let .superseded(current):
            sessionCache.removeValue(forKey: context.did)
            return (decodeSession(current), .superseded)
        case let .stored(storedVersion):
            let discarded = discardSessionCopy(pendingKey, holding: observed)
            if discarded {
                clearPendingMarkerIfUnchanged(pKey: context.pKey, knownGen: knownGen, did: context.did)
            } else {
                checkedPendingDIDs.remove(context.did)
            }
            commitPromotedSessionCache(
                pending,
                context: context,
                expectedVersion: storedVersion,
                canCache: discarded
            )
            return (pending, .promotedFallback)
        case .writeFailed:
            sessionCache.removeValue(forKey: context.did)
            let token = AccountMutationHub.shared.nextEpoch()
            Self.pendingSessionState.withLock { state in
                if state.knownGenerations[context.pKey] == nil {
                    state.knownGenerations[context.pKey] = token
                }
            }
            return (pending, .notFound)
        }
    }

    private func promoteRecoveredFallbackSession(
        _ candidate: FallbackCopy,
        primaryData: Data?,
        canCache: Bool,
        context: SessionPromotionContext
    ) throws -> (session: Session?, outcome: SessionLoadOutcome) {
        let recovered = candidate.session
        LogManager.logInfo(
            "Session recovered from \(candidate.label) location for DID: \(LogManager.logDID(context.did))"
        )
        guard let data = try? encoder.encode(recovered) else {
            sessionCache.removeValue(forKey: context.did)
            return (recovered, .notFound)
        }
        switch try publishFallbackSession(
            data, from: candidate.key, holding: candidate.bytes, over: primaryData, for: context.did
        ) {
        case let .superseded(current):
            sessionCache.removeValue(forKey: context.did)
            return (decodeSession(current), .superseded)
        case let .stored(storedVersion):
            _ = discardSessionCopy(candidate.key, holding: candidate.bytes)
            commitPromotedSessionCache(
                recovered,
                context: context,
                expectedVersion: storedVersion,
                canCache: canCache
            )
            return (recovered, .promotedFallback)
        case .writeFailed:
            sessionCache.removeValue(forKey: context.did)
            return (recovered, .notFound)
        }
    }

    public func getSession(for did: String, bypassCache: Bool = false) async throws -> Session? {
        try await loadSession(for: did, bypassCache: bypassCache).session
    }

    private func loadSession(
        for did: String,
        bypassCache: Bool = false
    ) async throws -> (session: Session?, outcome: SessionLoadOutcome) {
        let scopeDID = accountScopeDID(for: did)
        let key = makeKey("session", did: did)
        let pKey = scopeKey(for: did)
        let currentGen = AccountMutationHub.shared.generation(for: scopeDID)
        if let cached = cachedSessionIfValid(
            for: did,
            key: key,
            pKey: pKey,
            generation: currentGen,
            bypassCache: bypassCache
        ) {
            return (cached, .primary)
        }
        let pendingKey = makeKey("session.pending", did: did)
        var readErrors: [Error] = []

        let primaryRead = await readSessionCopy(key, for: did, bypassCache: bypassCache)
        if let primaryError = primaryRead.error {
            LogManager.logError(
                "KeychainStorage - Primary session unreadable for DID: \(LogManager.logDID(did)); refusing to promote a fallback copy over it: \(primaryError)"
            )
            throw primaryError
        }
        let primary = decodeSession(primaryRead.data)

        let hasChecked = checkedPendingDIDs.contains(did)
        let knownGen = Self.pendingSessionState.withLock { $0.knownGenerations[pKey] }
        let isKnown = knownGen != nil
        let shouldCheckPending = bypassCache || (primary == nil) || isKnown || !hasChecked

        if shouldCheckPending {
            let pendingRead = await readSessionCopy(pendingKey, for: did, bypassCache: bypassCache)
            if let error = pendingRead.error { readErrors.append(error) }
            if let pending = decodeSession(pendingRead.data) {
                if primary == nil || pending.createdAt > primary!.createdAt {
                    let context = SessionPromotionContext(
                        did: did,
                        key: key,
                        pKey: pKey,
                        scopeDID: scopeDID,
                        expectedGeneration: currentGen
                    )
                    return try promotePendingSession(
                        pending,
                        pendingRead: pendingRead,
                        primaryData: primaryRead.data,
                        knownGen: knownGen,
                        context: context
                    )
                } else if let observed = pendingRead.data, discardSessionCopy(pendingKey, holding: observed) {
                    clearPendingMarkerIfUnchanged(pKey: pKey, knownGen: knownGen, did: did)
                } else {
                    checkedPendingDIDs.remove(did)
                    sessionCache.removeValue(forKey: did)
                }
            } else if pendingRead.data == nil && pendingRead.error == nil {
                clearPendingMarkerIfUnchanged(pKey: pKey, knownGen: knownGen, did: did)
            }
        }
        if let primary {
            let hasPendingNow = Self.pendingSessionState.withLock { $0.knownGenerations[pKey] != nil }
            if readErrors.isEmpty,
               !hasPendingNow,
               checkedPendingDIDs.contains(did),
               AccountMutationHub.shared.generation(for: scopeDID) == currentGen,
               let primaryCacheVersion = primaryRead.cacheVersion {
                cacheSessionIfVersioned(
                    primary,
                    for: did,
                    generation: currentGen,
                    key: key,
                    expectedVersion: primaryCacheVersion
                )
            }
            return (primary, .primary)
        }
        return try await recoverFallbackSession(
            for: did,
            primaryData: primaryRead.data,
            bypassCache: bypassCache,
            readErrors: readErrors
        )
    }

    private func recoverFallbackSession(
        for did: String,
        primaryData: Data?,
        bypassCache: Bool,
        readErrors initialReadErrors: [Error]
    ) async throws -> (session: Session?, outcome: SessionLoadOutcome) {
        let tempKey = makeKey("session.temp", did: did)
        let backupKey = makeKey("session.backup", did: did)
        var readErrors = initialReadErrors

        LogManager.logDebug(
            "Failed to retrieve session from primary location for DID: \(LogManager.logDID(did)), attempting recovery"
        )

        // Primary unreadable: recover the NEWEST of temp/backup. Restoring blindly
        // could resurrect an already-rotated (single-use) refresh token, so pick by
        // createdAt and only write back because no readable primary exists.
        let tempRead = await readSessionCopy(tempKey, for: did, bypassCache: bypassCache)
        if let error = tempRead.error { readErrors.append(error) }
        let backupRead = await readSessionCopy(backupKey, for: did, bypassCache: bypassCache)
        if let error = backupRead.error { readErrors.append(error) }
        let temp = decodeSession(tempRead.data)
        let backup = decodeSession(backupRead.data)

        let candidates = [
            temp.flatMap { session in
                tempRead.data.map { FallbackCopy(session: session, bytes: $0, key: tempKey, label: "temporary") }
            },
            backup.flatMap { session in
                backupRead.data.map { FallbackCopy(session: session, bytes: $0, key: backupKey, label: "backup") }
            },
        ]
        .compactMap { $0 }
        .sorted { $0.session.createdAt > $1.session.createdAt }

        guard let candidate = candidates.first else {
            if let firstError = readErrors.first {
                // No copy was readable and at least one read genuinely failed, so
                // "no session" is not a supported conclusion: report the failure.
                LogManager.logError(
                    "KeychainStorage - No session copy could be read for DID: \(LogManager.logDID(did)) (\(readErrors.count) read failure(s)); reporting the read error instead of absence"
                )
                throw firstError
            }
            return (nil, .notFound)
        }

        let scopeDID = accountScopeDID(for: did)
        let recoveryContext = SessionPromotionContext(
            did: did,
            key: makeKey("session", did: did),
            pKey: scopeKey(for: did),
            scopeDID: scopeDID,
            expectedGeneration: AccountMutationHub.shared.generation(for: scopeDID)
        )
        return try promoteRecoveredFallbackSession(
            candidate,
            primaryData: primaryData,
            canCache: readErrors.isEmpty,
            context: recoveryContext
        )
    }

    /// A readable temporary or backup copy, with the bytes that were read.
    private struct FallbackCopy {
        let session: Session
        let bytes: Data
        let key: String
        let label: String
    }

    private enum FallbackPublication {
        case stored(KeychainManager.CacheVersion?)
        case superseded(Data?)
        case writeFailed
    }

    /// Writes a fallback copy (pending, temporary or backup) to the primary session.
    ///
    /// The reads that chose the copy suspend, so a sign-in or sign-out can finish in
    /// between. The write happens only if the primary still holds what the caller read
    /// and the fallback copy still exists unchanged. There is no suspension between the
    /// check and the write, which orders it against other work on this actor. Storage
    /// writes already handed to a background queue, and other processes, can still
    /// interleave because the keychain has no compare-and-swap.
    private func publishFallbackSession(
        _ data: Data, from sourceKey: String, holding observed: Data,
        over original: Data?, for did: String
    ) throws -> FallbackPublication {
        let key = makeKey("session", did: did)
        let current = try authoritativeSessionData(key)
        guard current == original else { return .superseded(current) }
        // Replaced means a writer saved again. Gone leaves whatever the primary holds,
        // which after a sign-out is nothing.
        let source = try authoritativeSessionData(sourceKey)
        guard source == observed else { return .superseded(source ?? current) }
        do {
            let storedVersion = try credentialBackend.storeWithCacheVersion(
                key: key, value: data, namespace: namespace, accessGroup: accessGroup
            )
            return .stored(storedVersion)
        } catch {
            return .writeFailed
        }
    }

    /// Deletes a fallback copy only while it still holds `observed`. A post-refresh
    /// save can replace the pending copy while a read is suspended, and that copy may
    /// hold the only usable refresh token.
    /// - Returns: False when the copy was replaced or could not be re-read.
    private func discardSessionCopy(_ copyKey: String, holding observed: Data) -> Bool {
        do {
            if let stored = try authoritativeSessionData(copyKey), stored != observed { return false }
        } catch {
            return false
        }
        try? credentialBackend.delete(key: copyKey, namespace: namespace, accessGroup: accessGroup)
        return true
    }

    /// Reads a session copy from storage rather than the cache; nil means proven absent.
    private func authoritativeSessionData(_ copyKey: String) throws -> Data? {
        do {
            return try credentialBackend.retrieve(
                key: copyKey, namespace: namespace, accessGroup: accessGroup, bypassCache: true
            )
        } catch {
            if KeychainManager.isItemNotFound(error) { return nil }
            throw error
        }
    }

    /// Reads one stored session copy.
    /// - Returns: The raw bytes when present, plus the storage error when the read
    ///   itself failed. A copy that is simply absent yields `(nil, nil)` so the
    ///   caller can fall through to the next candidate without losing the
    ///   distinction between "not stored" and "could not be read".
    private func readSessionCopy(
        _ copyKey: String, for did: String, bypassCache: Bool = false
    ) async -> SessionCopyRead {
        do {
            let result = try await credentialBackend.retrieveAsyncWithCacheVersion(
                key: copyKey, namespace: namespace, accessGroup: accessGroup, bypassCache: bypassCache
            )
            return SessionCopyRead(data: result.data, error: nil, cacheVersion: result.cacheVersion)
        } catch {
            if KeychainManager.isItemNotFound(error) {
                return SessionCopyRead(data: nil, error: nil, cacheVersion: nil)
            }
            LogManager.logError(
                "KeychainStorage - Failed to read session copy \(namespace).\(copyKey) for DID: \(LogManager.logDID(did)): \(error)"
            )
            return SessionCopyRead(data: nil, error: error, cacheVersion: nil)
        }
    }

    /// Decodes a session from optional raw keychain data, returning nil on any failure.
    private func decodeSession(_ data: Data?) -> Session? {
        guard let data else { return nil }
        return try? decoder.decode(Session.self, from: data)
    }

    /// Returns true if a decodable stored session for `did` is newer than `session`.
    /// Used by save paths so interleaved writers converge on the newest session.
    ///
    /// Fails closed: if the stored session cannot be read, the write is refused by
    /// throwing rather than allowed, because the unreadable copy may be newer and a
    /// single-use refresh token overwritten by an older one is unrecoverable.
    /// Throwing (rather than silently reporting "stale") is what lets the caller
    /// fall back to `savePendingSession` instead of believing the write landed.
    /// A stored session that reads back but cannot be *decoded* is unusable to every
    /// reader, so overwriting it is the repair path, not a loss.
    private func isStaleSessionWrite(_ session: Session, for did: String) throws -> Bool {
        let key = makeKey("session", did: did)
        let data: Data
        do {
            data = try credentialBackend.retrieve(key: key, namespace: namespace, accessGroup: accessGroup)
        } catch {
            if KeychainManager.isItemNotFound(error) { return false }
            LogManager.logError(
                "KeychainStorage - Cannot compare against the stored session for DID: \(LogManager.logDID(did)): \(error). Refusing the write rather than risk overwriting a newer session."
            )
            throw error
        }
        guard let existing = try? decoder.decode(Session.self, from: data) else {
            LogManager.logError(
                "KeychainStorage - Stored session for DID: \(LogManager.logDID(did)) could not be decoded; allowing the write to replace it."
            )
            return false
        }
        return session.createdAt < existing.createdAt
    }

    /// Persists a refreshed session with a single keychain write, for use when the
    public func savePendingSession(_ session: Session, for did: String) async throws {
        let scopeDID = accountScopeDID(for: did)
        sessionCache.removeValue(forKey: did)
        let key = makeKey("session.pending", did: did)
        let data = try encoder.encode(session)
        try await credentialBackend.storeAsync(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
        let pKey = scopeKey(for: did)
        let token = AccountMutationHub.shared.nextEpoch()
        Self.pendingSessionState.withLock { state in
            state.knownGenerations[pKey] = token
        }
        checkedPendingDIDs.remove(did)
        AccountMutationHub.shared.bumpGeneration(for: scopeDID)
        LogManager.logInfo("KeychainStorage - Saved pending session for DID: \(LogManager.logDID(did))")
    }

    /// Deletes a session from the keychain, including pending/temp/backup copies
    public func deleteSession(for did: String) async throws {
        let scopeDID = accountScopeDID(for: did)
        sessionCache.removeValue(forKey: did)
        var failures: [Error] = []
        for suffix in ["session", "session.pending", "session.temp", "session.backup"] {
            do {
                try credentialBackend.delete(key: makeKey(suffix, did: did), namespace: namespace, accessGroup: accessGroup)
            } catch {
                guard KeychainManager.isItemNotFound(error) else {
                    LogManager.logError(
                        "KeychainStorage - Failed to delete \(suffix) for DID: \(LogManager.logDID(did)): \(error)"
                    )
                    failures.append(error)
                    continue
                }
            }
        }

        AccountMutationHub.shared.bumpGeneration(for: scopeDID)

        if let first = failures.first {
            LogManager.logError(
                "KeychainStorage - \(failures.count) session copy/copies survived deletion for DID: \(LogManager.logDID(did)); a later read could resurrect the session"
            )
            throw first
        }

        let pKey = scopeKey(for: did)
        Self.pendingSessionState.withLock { _ = $0.knownGenerations.removeValue(forKey: pKey) }
        checkedPendingDIDs.insert(did)
    }
    // MARK: - Session Backup and Recovery

    /// Saves a backup copy of the session for recovery purposes.
    /// - Parameters:
    ///   - session: The session to backup
    ///   - did: The DID associated with the session
    public func saveSessionBackup(_ session: Session, for did: String) async throws {
        let scopeDID = accountScopeDID(for: did)
        sessionCache.removeValue(forKey: did)
        let key = makeKey("session.backup", did: did)
        let data = try encoder.encode(session)
        try credentialBackend.store(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
        AccountMutationHub.shared.bumpGeneration(for: scopeDID)
        LogManager.logDebug("KeychainStorage - Saved session backup for DID: \(LogManager.logDID(did))")
    }

    /// Saves a session to a temporary location (used during atomic saves).
    /// - Parameters:
    ///   - session: The session to save temporarily
    ///   - did: The DID associated with the session
    public func saveSessionToTemp(_ session: Session, for did: String) async throws {
        let scopeDID = accountScopeDID(for: did)
        sessionCache.removeValue(forKey: did)
        let key = makeKey("session.temp", did: did)
        let data = try encoder.encode(session)
        try credentialBackend.store(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
        AccountMutationHub.shared.bumpGeneration(for: scopeDID)
        LogManager.logDebug("KeychainStorage - Saved session to temp for DID: \(LogManager.logDID(did))")
    }

    /// Attempts to recover a session from backup or temporary locations.
    /// - Parameter did: The DID to recover session for
    /// - Returns: The recovered session if available, nil otherwise
    public func recoverSessionFromBackup(for did: String) async throws -> Session? {
        let backupKey = makeKey("session.backup", did: did)

        // Try backup location first
        do {
            let data = try credentialBackend.retrieve(key: backupKey, namespace: namespace, accessGroup: accessGroup)
            let session = try decoder.decode(Session.self, from: data)
            LogManager.logInfo("KeychainStorage - Recovered session from backup for DID: \(LogManager.logDID(did))")
            return session
        } catch {
            LogManager.logDebug("KeychainStorage - No backup session found for DID: \(LogManager.logDID(did))")
        }

        // Try temporary location as fallback
        let tempKey = makeKey("session.temp", did: did)
        do {
            let data = try credentialBackend.retrieve(key: tempKey, namespace: namespace, accessGroup: accessGroup)
            let session = try decoder.decode(Session.self, from: data)
            LogManager.logInfo("KeychainStorage - Recovered session from temp for DID: \(LogManager.logDID(did))")
            return session
        } catch {
            LogManager.logDebug("KeychainStorage - No temp session found for DID: \(LogManager.logDID(did))")
        }

        return nil
    }

    /// Deletes a session backup from the keychain.
    /// - Parameter did: The DID associated with the session backup to delete
    public func deleteSessionBackup(for did: String) async throws {
        let scopeDID = accountScopeDID(for: did)
        sessionCache.removeValue(forKey: did)
        let key = makeKey("session.backup", did: did)
        try credentialBackend.delete(key: key, namespace: namespace, accessGroup: accessGroup)
        AccountMutationHub.shared.bumpGeneration(for: scopeDID)
    }

    /// Deletes a temporary session from the keychain.
    /// - Parameter did: The DID associated with the temp session to delete
    public func deleteSessionTemp(for did: String) async throws {
        let scopeDID = accountScopeDID(for: did)
        sessionCache.removeValue(forKey: did)
        let key = makeKey("session.temp", did: did)
        try credentialBackend.delete(key: key, namespace: namespace, accessGroup: accessGroup)
        AccountMutationHub.shared.bumpGeneration(for: scopeDID)
    }

    // MARK: - DPoP Key Management

    /// Saves a DPoP key representation without moving CryptoKit key material
    /// across this actor's isolation boundary.
    func saveDPoPKeyRepresentation(_ representation: Data, for did: String) async throws {
        let key = try P256.Signing.PrivateKey(x963Representation: representation)
        let keyTag = makeKey("dpopKey", did: did)
        keyMutationHub.bumpGeneration(for: did)
        do {
            try credentialBackend.storeDPoPKeyRepresentation(
                key.x963Representation,
                keyTag: keyTag,
                accessGroup: accessGroup
            )
            LogManager.logDebug(
                "Successfully saved DPoP key to Keychain for DID \(LogManager.logDID(did))"
            )
        } catch {
            LogManager.logError(
                "Failed to save DPoP key to Keychain (error: \(error)). This will likely cause authentication issues."
            )
            await keyMutationHub.notifyKeyMutation(for: did)
            throw error
        }
        await keyMutationHub.notifyKeyMutation(for: did)
    }




    /// Retrieves a DPoP key as a Sendable representation so callers can
    /// reconstruct it inside their own isolation domain.
    func getDPoPKeyRepresentation(for did: String) async throws -> Data? {
        let keyTag = makeKey("dpopKey", did: did)
        do {
            let representation = try await credentialBackend.retrieveDPoPKeyRepresentationAsync(
                keyTag: keyTag,
                accessGroup: accessGroup
            )
            // Reject malformed or corrupted storage records before exposing bytes.
            return try P256.Signing.PrivateKey(
                x963Representation: representation
            ).x963Representation
        } catch let KeychainError.itemRetrievalError(status) where status == errSecItemNotFound {
            LogManager.logDebug(
                "DPoP key not found in Keychain for DID: \(did). A new key will be generated if needed."
            )
            return nil
        } catch let KeychainError.itemRetrievalError(status) {
            LogManager.logError(
                "Keychain retrieval error for DPoP key (status=\(status)) for DID: \(did). Will NOT rotate key."
            )
            throw KeychainError.itemRetrievalError(status: status)
        } catch {
            LogManager.logError(
                "Failed to retrieve DPoP key from Keychain (error: \(error)). Will NOT rotate key."
            )
            throw error
        }
    }

    /// Saves a DPoP key to the keychain.
    /// - Parameters:
    ///   - key: The private key to save
    ///   - did: The DID associated with the key
    public func saveDPoPKey(_ key: P256.Signing.PrivateKey, for did: String) async throws {
        try await saveDPoPKeyRepresentation(key.x963Representation, for: did)
    }


    /// Retrieves a DPoP key from the keychain.
    /// - Parameter did: The DID associated with the key to retrieve
    /// - Returns: The private key if found, or nil if not found
    public func getDPoPKey(for did: String) async throws -> P256.Signing.PrivateKey? {
        guard let representation = try await getDPoPKeyRepresentation(for: did) else {
            return nil
        }
        return try P256.Signing.PrivateKey(x963Representation: representation)
    }

    /// Checks whether a DPoP key exists without moving private key material
    /// across the storage actor boundary.
    public func containsDPoPKey(for did: String) async throws -> Bool {
        try await getDPoPKeyRepresentation(for: did) != nil
    }

    public func deleteDPoPKey(for did: String) async throws {
        let keyTag = makeKey("dpopKey", did: did)
        keyMutationHub.bumpGeneration(for: did)
        do {
            try credentialBackend.deleteDPoPKey(keyTag: keyTag, accessGroup: accessGroup)
        } catch {
            await keyMutationHub.notifyKeyMutation(for: did)
            throw error
        }
        await keyMutationHub.notifyKeyMutation(for: did)
    }




    // MARK: - DPoP Nonce Management

    /// Saves DPoP nonces to the keychain.
    /// - Parameters:
    ///   - nonces: The nonces to save, keyed by domain
    ///   - did: The DID associated with the nonces
    public func saveDPoPNonces(_ nonces: [String: String], for did: String) async throws {
        let key = makeKey("dpopNonces", did: did)
        let data = try encoder.encode(nonces)
        try credentialBackend.store(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
    }

    /// Retrieves DPoP nonces from the keychain.
    /// - Parameter did: The DID associated with the nonces to retrieve
    /// - Returns: The nonces, or nil when none are stored or the stored map cannot be
    ///   decoded. Callers treat nil as an empty map and rewrite the store, which is
    ///   the only way an undecodable map is ever repaired — throwing here would abort
    ///   every nonce update before it saved, wedging DPoP retries permanently.
    /// - Throws: The underlying storage error when the nonces could not be read.
    public func getDPoPNonces(for did: String) async throws -> [String: String]? {
        let key = makeKey("dpopNonces", did: did)
        let data: Data
        do {
            data = try credentialBackend.retrieve(key: key, namespace: namespace, accessGroup: accessGroup)
        } catch {
            if KeychainManager.isItemNotFound(error) { return nil }
            LogManager.logError(
                "KeychainStorage - Failed to read DPoP nonces for DID: \(LogManager.logDID(did)): \(error)"
            )
            throw error
        }
        do {
            return try decoder.decode([String: String].self, from: data)
        } catch {
            LogManager.logError(
                "KeychainStorage - Stored DPoP nonces for DID: \(LogManager.logDID(did)) could not be decoded (\(error)); treating them as empty so the next update rewrites the store"
            )
            return nil
        }
    }

    /// Saves DPoP nonces scoped by JKT (key thumbprint) to the keychain.
    /// - Parameters:
    ///   - noncesByJKT: Mapping of JKT -> (domain -> nonce)
    ///   - did: The DID associated with these nonces
    public func saveDPoPNoncesByJKT(_ noncesByJKT: [String: [String: String]], for did: String)
        async throws
    {
        let key = makeKey("dpopNoncesByJKT", did: did)
        let data = try encoder.encode(noncesByJKT)
        try credentialBackend.store(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
    }

    /// Retrieves DPoP nonces scoped by JKT (key thumbprint) from the keychain.
    /// - Parameter did: The DID associated with these nonces
    /// - Returns: Mapping of JKT -> (domain -> nonce), or nil when none are stored or
    ///   the stored map cannot be decoded — see `getDPoPNonces` for why an
    ///   undecodable map is reported as absent rather than as an error.
    /// - Throws: The underlying storage error when the nonces could not be read.
    public func getDPoPNoncesByJKT(for did: String) async throws -> [String: [String: String]]? {
        let key = makeKey("dpopNoncesByJKT", did: did)
        let data: Data
        do {
            data = try credentialBackend.retrieve(key: key, namespace: namespace, accessGroup: accessGroup)
        } catch {
            if KeychainManager.isItemNotFound(error) { return nil }
            LogManager.logError(
                "KeychainStorage - Failed to read JKT-scoped DPoP nonces for DID: \(LogManager.logDID(did)): \(error)"
            )
            throw error
        }
        do {
            return try decoder.decode([String: [String: String]].self, from: data)
        } catch {
            LogManager.logError(
                "KeychainStorage - Stored JKT-scoped DPoP nonces for DID: \(LogManager.logDID(did)) could not be decoded (\(error)); treating them as empty so the next update rewrites the store"
            )
            return nil
        }
    }

    // MARK: - OAuth State Management

    /// Saves an OAuth state to the keychain.
    /// - Parameter state: The OAuth state to save
    public func saveOAuthState(_ state: OAuthState) async throws {
        let key = makeKey("oauthState", stateToken: state.stateToken)
        let data = try encoder.encode(state)
        try credentialBackend.store(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
    }

    /// Retrieves an OAuth state from the keychain.
    /// - Parameter stateToken: The state token associated with the OAuth state to retrieve
    /// - Returns: The OAuth state if found, or nil if not found
    public func getOAuthState(for stateToken: String) async throws -> OAuthState? {
        let key = makeKey("oauthState", stateToken: stateToken)
        do {
            let data = try credentialBackend.retrieve(key: key, namespace: namespace, accessGroup: accessGroup)
            return try decoder.decode(OAuthState.self, from: data)
        } catch {
            if KeychainManager.isItemNotFound(error) { return nil }
            LogManager.logError("KeychainStorage - Failed to read OAuth state: \(error)")
            throw error
        }
    }

    /// Deletes an OAuth state from the keychain.
    /// - Parameter stateToken: The state token associated with the OAuth state to delete
    public func deleteOAuthState(for stateToken: String) async throws {
        let key = makeKey("oauthState", stateToken: stateToken)
        try credentialBackend.delete(key: key, namespace: namespace, accessGroup: accessGroup)
    }

    /// Atomically consumes an OAuth state token: validates age, deletes state, and returns it.
    /// Replayed or expired state throws without restoring it.
    public func consumeOAuthState(
        _ token: String,
        now: Date = Date(),
        maximumAge: TimeInterval = 600
    ) async throws -> OAuthState {
        let key = makeKey("oauthState", stateToken: token)
        let data: Data
        do {
            data = try credentialBackend.retrieve(key: key, namespace: namespace, accessGroup: accessGroup)
        } catch {
            if KeychainManager.isItemNotFound(error) {
                throw KeychainError.itemRetrievalError(status: KeychainManager.itemNotFoundStatus)
            }
            throw error
        }

        // Synchronously delete state before decoding to eliminate actor-reentrancy windows
        try credentialBackend.delete(key: key, namespace: namespace, accessGroup: accessGroup)

        let state = try decoder.decode(OAuthState.self, from: data)

        // Validate age
        let age = now.timeIntervalSince(state.createdAt)
        if age < 0 || age > maximumAge {
            throw KeychainError.expiredState
        }

        return state
    }

    // MARK: - Pending Gateway Login State Management

    /// Saves a pending gateway login state to the keychain.
    public func savePendingGatewayLogin(_ state: PendingGatewayLoginState, for stateKey: String? = nil) async throws {
        let key = makeKey("pendingGatewayLogin", stateToken: stateKey ?? state.stateToken)
        let data = try encoder.encode(state)
        try credentialBackend.store(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
    }

    /// Retrieves a pending gateway login state from the keychain.
    public func getPendingGatewayLogin(for stateToken: String) async throws -> PendingGatewayLoginState? {
        let key = makeKey("pendingGatewayLogin", stateToken: stateToken)
        do {
            let data = try credentialBackend.retrieve(key: key, namespace: namespace, accessGroup: accessGroup)
            return try decoder.decode(PendingGatewayLoginState.self, from: data)
        } catch {
            if KeychainManager.isItemNotFound(error) { return nil }
            LogManager.logError("KeychainStorage - Failed to read pending gateway login state: \(error)")
            throw error
        }
    }

    /// Deletes a pending gateway login state from the keychain.
    public func deletePendingGatewayLogin(for stateToken: String) async throws {
        let key = makeKey("pendingGatewayLogin", stateToken: stateToken)
        try credentialBackend.delete(key: key, namespace: namespace, accessGroup: accessGroup)
    }

    /// Atomically consumes a pending gateway login state: validates age, deletes state, and returns it.
    /// Replayed or expired state throws without restoring it.
    public func consumePendingGatewayLogin(
        _ token: String,
        now: Date = Date(),
        maximumAge: TimeInterval = 600
    ) async throws -> PendingGatewayLoginState {
        let key = makeKey("pendingGatewayLogin", stateToken: token)
        let data: Data
        do {
            data = try credentialBackend.retrieve(key: key, namespace: namespace, accessGroup: accessGroup)
        } catch {
            if KeychainManager.isItemNotFound(error) {
                throw KeychainError.itemRetrievalError(status: KeychainManager.itemNotFoundStatus)
            }
            throw error
        }

        // Synchronously delete state before decoding to eliminate actor-reentrancy windows
        try credentialBackend.delete(key: key, namespace: namespace, accessGroup: accessGroup)

        let state = try decoder.decode(PendingGatewayLoginState.self, from: data)

        // Validate age
        let age = now.timeIntervalSince(state.createdAt)
        if age < 0 || age > maximumAge {
            throw KeychainError.expiredState
        }

        return state
    }
    // MARK: - Session Integrity Validation

    private static func sessionChecks(for authMode: AuthMode?) -> (standard: Bool, gateway: Bool)? {
        guard let authMode else {
            return (standard: true, gateway: true)
        }
        switch authMode {
        case .gateway:
            return (standard: false, gateway: true)
        case .legacy, .publicOAuth, .cab:
            return (standard: true, gateway: false)
        case .none:
            return nil
        }
    }

    /// Re-checks storage immediately before deleting an orphaned session.
    /// Returns `true` if the account is still absent, `false` if a concurrent sign-in
    /// persisted it, or `nil` if storage could not be read (fail-closed).
    private func confirmAccountAbsentBeforeOrphanCleanup(for did: String) async -> Bool? {
        do {
            return try await getAccount(for: did) == nil
        } catch {
            LogManager.logError(
                "Skipping orphaned session cleanup for DID \(LogManager.logDID(did)): could not re-verify account absence (\(error))"
            )
            return nil
        }
    }

    private func readSessionPresence(
        for did: String,
        checks: (standard: Bool, gateway: Bool)
    ) async throws -> (session: Bool, gateway: Bool) {
        let sessionExists = checks.standard ? (try await getSession(for: did) != nil) : false
        let gatewaySessionExists = checks.gateway ? (try await getGatewaySession(for: did) != nil) : false
        return (session: sessionExists, gateway: gatewaySessionExists)
    }

    private func cleanOrphanedSessionIfAccountStillAbsent(
        for did: String,
        sessionExists: Bool,
        result: inout AuthStateValidationResult
    ) async throws {
        // Re-read the account immediately before deleting in case a concurrent
        // sign-in finished persisting it between our initial checks and now.
        guard let isStillAbsent = await confirmAccountAbsentBeforeOrphanCleanup(for: did) else {
            result.unreadableStates.append(did)
            return
        }
        guard isStillAbsent else {
            LogManager.logInfo(
                "Skipping orphaned session cleanup for DID \(LogManager.logDID(did)): account now exists"
            )
            return
        }
        if sessionExists {
            LogManager.logWarning(
                "Orphaned session detected for DID \(LogManager.logDID(did)): session exists but account missing"
            )
            try await deleteSession(for: did)
            result.cleanedOrphanedSessions.append(did)
            LogManager.logInfo("Removed orphaned session for DID \(LogManager.logDID(did))")
        } else {
            LogManager.logWarning(
                "Orphaned gateway session detected for DID \(LogManager.logDID(did)): session exists but account missing"
            )
            try? await deleteGatewaySession(for: did)
            result.cleanedOrphanedSessions.append(did)
            LogManager.logInfo("Removed orphaned gateway session for DID \(LogManager.logDID(did))")
        }
    }

    /// Validates the integrity of authentication state and fixes inconsistencies.
    /// This method should be called at app startup or in deferred maintenance to detect and repair race condition damage.
    /// - Parameter authMode: Optional authentication mode used to limit session checks to credentials relevant to the mode.
    /// - Returns: A summary of any issues found and fixed
    func validateAndRepairAuthenticationState(authMode: AuthMode? = nil) async -> AuthStateValidationResult {
        var result = AuthStateValidationResult()
        guard let checks = Self.sessionChecks(for: authMode) else {
            return result
        }

        do {
            let accountDIDs = try await listAccountDIDs()
            LogManager.logDebug("Validating authentication state for \(accountDIDs.count) accounts")

            for did in accountDIDs {
                // Every branch below is destructive or advises re-authentication, and
                // each decision turns on something being *absent*. A read that failed
                // is not an absence, so a DID whose state cannot be read is skipped
                // rather than repaired — the previous code deleted live sessions when
                // the account read failed.
                let accountExists: Bool
                let sessionPresence: (session: Bool, gateway: Bool)
                do {
                    accountExists = try await getAccount(for: did) != nil
                    sessionPresence = try await readSessionPresence(for: did, checks: checks)
                } catch {
                    LogManager.logError(
                        "Skipping auth-state repair for DID \(LogManager.logDID(did)): stored state could not be read (\(error)). Repair requires proven absence."
                    )
                    result.unreadableStates.append(did)
                    continue
                }
                let hasAuthSession = sessionPresence.session || sessionPresence.gateway

                if accountExists && !hasAuthSession {
                    await handleMissingSessionForAccount(
                        for: did,
                        canRecoverStandardSession: checks.standard,
                        result: &result
                    )
                } else if !accountExists && hasAuthSession {
                    try await cleanOrphanedSessionIfAccountStillAbsent(
                        for: did,
                        sessionExists: sessionPresence.session,
                        result: &result
                    )
                }
            }

            // Clean up any temporary files that might have been left behind
            try await cleanupTemporaryFiles(for: accountDIDs, includingSessions: checks.standard)

            LogManager.logInfo("Authentication state validation complete: \(result.summary)")

        } catch {
            LogManager.logError("Failed to validate authentication state: \(error)")
            result.validationError = error
        }

        return result
    }

    private enum SessionRecoveryOutcome {
        case recovered
        case primaryAlreadyPresent
        case primaryUnreadable
        case notFound
    }

    private func handleMissingSessionForAccount(
        for did: String,
        canRecoverStandardSession: Bool,
        result: inout AuthStateValidationResult
    ) async {
        LogManager.logWarning(
            "Inconsistent auth state detected for DID \(LogManager.logDID(did)): account exists but session missing"
        )
        result.inconsistentStates.append(did)

        let recoveryOutcome: SessionRecoveryOutcome = canRecoverStandardSession
            ? await recoverMissingSessionFromBackup(for: did)
            : .notFound

        switch recoveryOutcome {
        case .recovered:
            result.recoveredSessions.append(did)
            LogManager.logInfo(
                "Successfully recovered session from backup for DID \(LogManager.logDID(did))"
            )
        case .primaryAlreadyPresent:
            LogManager.logInfo(
                "Skipping backup recovery for DID \(LogManager.logDID(did)): primary session now exists"
            )
        case .primaryUnreadable:
            result.unreadableStates.append(did)
        case .notFound:
            // Don't delete the account - just log the issue and let the normal auth flow
            // handle re-authentication. Deleting accounts aggressively causes problems
            // for gateway auth users where sessions might be temporarily inaccessible.
            LogManager.logWarning(
                "Account exists but session not found for DID \(LogManager.logDID(did)) - user may need to re-authenticate"
            )
            result.requiresReauth.append(did)
        }
    }

    /// Recovers a missing session through the guarded read path, because a sign-in can
    /// complete while validation is suspended.
    /// - Parameter did: The DID for which to recover the session
    /// - Returns: The recovery outcome, preserving any concurrent sign-in or unreadable primary
    private func recoverMissingSessionFromBackup(for did: String) async -> SessionRecoveryOutcome {
        let loaded: (session: Session?, outcome: SessionLoadOutcome)
        do {
            loaded = try await loadSession(for: did, bypassCache: true)
        } catch {
            return .primaryUnreadable
        }
        guard loaded.session != nil else { return .notFound }
        // A failed promotion still returns the fallback, so check what was persisted.
        let primary = await readSessionCopy(makeKey("session", did: did), for: did, bypassCache: true)
        if primary.error != nil { return .primaryUnreadable }
        guard decodeSession(primary.data)?.accessToken.isEmpty == false else { return .notFound }
        switch loaded.outcome {
        case .promotedFallback:
            return .recovered
        case .primary, .superseded:
            return .primaryAlreadyPresent
        case .notFound:
            return .notFound
        }
    }

    /// Cleans up temporary and backup files that might have been left behind from interrupted operations
    /// - Parameter includingSessions: False leaves session copies untouched, for modes that
    ///   do not read the standard session.
    private func cleanupTemporaryFiles(
        for accountDIDs: [String]? = nil, includingSessions: Bool = true
    ) async throws {
        let dids: [String]
        if let accountDIDs {
            dids = accountDIDs
        } else {
            dids = try await listAccountDIDs()
        }

        let tempKeyPrefixes = ["session.temp", "account.temp", "session.backup", "account.backup"]
        for did in dids {
            var primaryConfirmed: Bool?
            for prefix in tempKeyPrefixes {
                let key = makeKey(prefix, did: did)
                if credentialBackend.isNegativelyCached(
                    key: key,
                    namespace: namespace,
                    accessGroup: accessGroup
                ) {
                    continue
                }
                if prefix.hasPrefix("session.") {
                    guard includingSessions else { continue }
                    let confirmed: Bool = if let primaryConfirmed {
                        primaryConfirmed
                    } else {
                        await hasUsablePrimarySession(for: did)
                    }
                    primaryConfirmed = confirmed
                    // Without a usable primary this may be the only copy of the session.
                    guard confirmed else { continue }
                }
                try? await credentialBackend.deleteAsync(
                    key: key,
                    namespace: namespace,
                    accessGroup: accessGroup
                )
            }
        }

        LogManager.logDebug("Cleaned up temporary keychain files")
    }

    /// True only when the primary session reads back from storage and decodes for `did`.
    /// A failed read counts as false, so the fallback copies survive for a later startup.
    private func hasUsablePrimarySession(for did: String) async -> Bool {
        let primary = await readSessionCopy(makeKey("session", did: did), for: did, bypassCache: true)
        guard primary.error == nil, let session = decodeSession(primary.data) else { return false }
        return session.did == did && !session.accessToken.isEmpty
    }

    /// Result of authentication state validation
    struct AuthStateValidationResult {
        var inconsistentStates: [String] = []
        var recoveredSessions: [String] = []
        var cleanedOrphanedAccounts: [String] = []
        var cleanedOrphanedSessions: [String] = []
        var requiresReauth: [String] = []
        /// DIDs whose stored state could not be read, so no repair was attempted.
        var unreadableStates: [String] = []
        var validationError: Error?

        var hasIssues: Bool {
            return !inconsistentStates.isEmpty || !cleanedOrphanedAccounts.isEmpty
                || !cleanedOrphanedSessions.isEmpty || !requiresReauth.isEmpty
                || !unreadableStates.isEmpty || validationError != nil
        }

        var summary: String {
            var parts: [String] = []
            if !inconsistentStates.isEmpty {
                parts.append("\(inconsistentStates.count) inconsistent states")
            }
            if !recoveredSessions.isEmpty {
                parts.append("\(recoveredSessions.count) sessions recovered")
            }
            if !cleanedOrphanedAccounts.isEmpty {
                parts.append("\(cleanedOrphanedAccounts.count) orphaned accounts cleaned")
            }
            if !cleanedOrphanedSessions.isEmpty {
                parts.append("\(cleanedOrphanedSessions.count) orphaned sessions cleaned")
            }
            if !requiresReauth.isEmpty {
                parts.append("\(requiresReauth.count) accounts need re-authentication")
            }
            if !unreadableStates.isEmpty {
                parts.append("\(unreadableStates.count) accounts skipped (state unreadable)")
            }
            if let error = validationError {
                parts.append("validation error: \(error)")
            }
            return parts.isEmpty ? "no issues found" : parts.joined(separator: ", ")
        }
    }

    // MARK: - Helper Methods

    /// Creates a keychain key with the given base and optional DID.
    /// - Parameters:
    ///   - base: The base key name
    ///   - did: Optional DID to associate with the key
    ///   - stateToken: Optional state token to associate with the key
    /// - Returns: A formatted key string
    private func makeKey(_ base: String, did: String? = nil, stateToken: String? = nil) -> String {
        if let did = did {
            return "\(base).\(did)"
        } else if let stateToken = stateToken {
            return "\(base).\(stateToken)"
        } else {
            return base
        }
    }

    /// Adds a DID to the accounts list.
    /// - Parameter did: The DID to add
    private func addToAccountsList(_ did: String) async throws {
        let key = makeKey("accountDIDs")
        var dids = try await accountDIDsForRewrite()

        if !dids.contains(did) {
            dids.append(did)
            let data = try encoder.encode(dids)
            try credentialBackend.store(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
        }
    }

    /// The account DID list as a basis for rewriting it. A list that cannot be
    /// decoded is unusable to every reader, so it is rebuilt; a list that could not
    /// be *read* is rethrown, because overwriting it would drop the other accounts.
    private func accountDIDsForRewrite() async throws -> [String] {
        do {
            return try await listAccountDIDs()
        } catch KeychainError.dataFormatError {
            LogManager.logError(
                "KeychainStorage - Rebuilding the account DID list from scratch because the stored list could not be decoded"
            )
            return []
        }
    }

    /// Removes a DID from the accounts list.
    /// - Parameter did: The DID to remove
    private func removeFromAccountsList(_ did: String) async throws {
        let key = makeKey("accountDIDs")
        var dids = try await accountDIDsForRewrite()

        dids.removeAll { $0 == did }
        let data = try encoder.encode(dids)
        try credentialBackend.store(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
    }
}
