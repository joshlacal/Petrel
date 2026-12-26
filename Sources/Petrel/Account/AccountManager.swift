//
//  AccountManager.swift
//  Petrel
//
//  Created by Josh LaCalamito on 4/22/2025.
//

import Foundation

/// Determines how a client selects and persists its active account DID.
public enum AccountSelectionMode: Sendable, Equatable, Hashable {
    /// Persists the active account DID in shared storage (`currentDID`).
    case persisted
    /// Binds the client immutably to a single account DID without reading or writing shared `currentDID`.
    case pinned(did: String)

    /// The pinned DID if this mode is `.pinned`, or `nil` for `.persisted`.
    public var pinnedDID: String? {
        if case let .pinned(did) = self {
            return did
        }
        return nil
    }

    /// Whether this mode is pinned to a single immutable DID.
    public var isPinned: Bool {
        pinnedDID != nil
    }
}

/// Protocol defining the interface for account management.
protocol AccountManaging: Actor {
    /// Adds a new account.
    /// - Parameter account: The account to add.
    func addAccount(_ account: Account) async throws

    /// Gets an account by DID.
    /// - Parameter did: The DID of the account to retrieve.
    /// - Returns: The account if found, or nil if not found.
    func getAccount(did: String) async -> Account?

    /// Updates the AccountManager's state to reflect an account that was saved directly to storage.
    /// This is used when an account is saved atomically with its session to maintain consistency.
    /// - Parameter did: The DID of the account to update from storage.
    func updateAccountFromStorage(did: String) async throws

    /// Removes an account by DID.
    /// - Parameter did: The DID of the account to remove.
    func removeAccount(did: String) async throws

    /// Sets the current active account.
    /// - Parameter did: The DID of the account to set as current.
    func setCurrentAccount(did: String) async throws

    /// Gets the current active account.
    /// - Returns: The current account if available, or nil if not.
    func getCurrentAccount() async -> Account?

    /// Lists all available accounts.
    /// - Returns: An array of accounts.
    func listAccounts() async -> [Account]

    /// Clears the current active account without removing any stored accounts.
    func clearCurrentAccount() async

    /// Atomically clears the current active account only if it still matches `did`.
    func clearCurrentAccount(ifMatches did: String) async

    /// Updates the service DIDs for the current account.
    /// - Parameters:
    ///   - bskyAppViewDID: The new AppView DID
    ///   - bskyChatDID: The new Chat DID
    func updateServiceDIDs(bskyAppViewDID: String, bskyChatDID: String) async throws

    /// Installs the handler run at the start of `removeAccount(did:)`, while the
    /// account's session is still stored. The authentication layer uses it to
    /// revoke the session at the authorization server before the tokens are deleted.
    nonisolated func setAccountRemovalHandler(_ handler: (@Sendable (String) async -> Void)?)
}

extension AccountManaging {
    nonisolated func setAccountRemovalHandler(_: (@Sendable (String) async -> Void)?) {}

    func clearCurrentAccount(ifMatches did: String) async {
        if await getCurrentAccount()?.did == did {
            await clearCurrentAccount()
        }
    }
}

/// Lock-protected slot for the account-removal handler, so it can be installed
/// synchronously from the authentication layer's initializer.
// @unchecked Sendable: all mutable state is read and written only under `lock`.
final class AccountRemovalHandlerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (String) async -> Void)?

    func set(_ newHandler: (@Sendable (String) async -> Void)?) {
        lock.lock()
        defer { lock.unlock() }
        handler = newHandler
    }

    func get() -> (@Sendable (String) async -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return handler
    }
}

/// Actor responsible for managing user accounts.
actor AccountManager: AccountManaging {
    /// The storage layer for account data
    private let storage: KeychainStorage

    /// How this account manager selects and persists its active DID
    private let selectionMode: AccountSelectionMode

    /// Active authentication mode used to scope startup credential recovery
    private let authMode: AuthMode?

    /// The current active DID
    private var currentDID: String?

    /// In-memory cache of accounts keyed by DID with their observed storage generation
    private var accountsCache: [String: (account: Account, generation: UInt64)] = [:]
    private var accountMutationObserverToken: UUID?
    /// Defaults to true to preserve existing behavior. Can be toggled by higher-level services
    /// (e.g., AuthenticationService) to prevent unexpected account switching after logout.
    var autoSwitchOnRemoval: Bool = true

    private nonisolated let removalHandler = AccountRemovalHandlerBox()

    nonisolated func setAccountRemovalHandler(_ handler: (@Sendable (String) async -> Void)?) {
        removalHandler.set(handler)
    }

    /// Initializes a new AccountManager with the specified storage.
    /// - Parameters:
    ///   - storage: The KeychainStorage instance to use for account data.
    ///   - selectionMode: Whether active account selection persists to shared storage or is pinned to one DID.
    ///   - authMode: Optional authentication mode used to scope startup recovery checks.
    init(
        storage: KeychainStorage,
        selectionMode: AccountSelectionMode = .persisted,
        authMode: AuthMode? = nil
    ) async {
        self.storage = storage
        self.selectionMode = selectionMode
        self.authMode = authMode
        // Register for cross-instance account mutation events
        accountMutationObserverToken = AccountMutationHub.shared.addObserver { [weak self] scopeDID in
            guard let self else { return }
            await self.handleAccountMutation(scopeDID)
        }

        switch selectionMode {
        case let .pinned(did):
            currentDID = did
            LogManager.logInfo("AccountManager initialized in pinned mode for DID: \(LogManager.logDID(did))")
        case .persisted:
            // Attempt to load the last active DID
            do {
                currentDID = try await storage.getCurrentDID()
                LogManager.logInfo("AccountManager initialized with current DID: \(currentDID ?? "none")")

                // Perform startup recovery to detect and clean up inconsistent states
                await performStartupRecovery()
            } catch {
                LogManager.logError("AccountManager - Error in init: \(error)")
                LogManager.logError("AccountManager initialization - Failed to load current DID: \(error)")
            }
        }
    }

    deinit {
        if let token = accountMutationObserverToken {
            AccountMutationHub.shared.removeObserver(token)
        }
    }

    private func handleAccountMutation(_ scopeDID: AccountMutationHub.ScopeDID?) async {
        if let scopeDID {
            let myScopeDID = await storage.accountScopeDID(for: scopeDID.did)
            if scopeDID == myScopeDID {
                accountsCache.removeValue(forKey: scopeDID.did)
            }
        } else {
            accountsCache.removeAll()
        }
    }

    func invalidateAccountCache(for did: String? = nil) {
        if let did {
            accountsCache.removeValue(forKey: did)
        } else {
            accountsCache.removeAll()
        }
    }
    private struct StartupRecoveryChecks {
        let session: Bool
        let gateway: Bool
        let dpop: Bool

        func hasExpectedSession(hasSession: Bool, hasGatewaySession: Bool) -> Bool {
            if session, gateway {
                return hasSession || hasGatewaySession
            }
            return gateway ? hasGatewaySession : hasSession
        }
    }

    private static func startupRecoveryChecks(for authMode: AuthMode?) -> StartupRecoveryChecks? {
        guard let authMode else {
            return StartupRecoveryChecks(session: true, gateway: true, dpop: true)
        }
        switch authMode {
        case .gateway:
            return StartupRecoveryChecks(session: false, gateway: true, dpop: false)
        case .legacy:
            return StartupRecoveryChecks(session: true, gateway: false, dpop: false)
        case .publicOAuth, .cab:
            return StartupRecoveryChecks(session: true, gateway: false, dpop: true)
        case .none:
            return nil
        }
    }

    private func probeStartupCredential(
        enabled: Bool,
        label: String,
        operation: () async throws -> Bool
    ) async -> Bool {
        guard enabled else { return false }
        do {
            return try await operation()
        } catch {
            LogManager.logDebug(
                "AccountManager - Error checking \(label) during startup recovery: \(error)"
            )
            return false
        }
    }

    /// Performs startup recovery to detect and clean up inconsistent authentication states
    /// This method is called during initialization to ensure the authentication state is consistent
    private func performStartupRecovery() async {
        guard let did = currentDID, !did.isEmpty else {
            LogManager.logDebug("AccountManager - No current DID set, skipping startup recovery")
            return
        }

        LogManager.logDebug(
            "AccountManager - Performing startup recovery for DID: \(LogManager.logDID(did))"
        )

        guard let checks = Self.startupRecoveryChecks(for: authMode) else {
            LogManager.logDebug("AccountManager - Unauthenticated mode, skipping startup recovery")
            return
        }

        // Check if the current DID has a corresponding account
        let account = await getAccount(did: did)
        let hasSession = await probeStartupCredential(enabled: checks.session, label: "session") {
            try await storage.getSession(for: did) != nil
        }
        let hasGatewaySession = await probeStartupCredential(
            enabled: checks.gateway,
            label: "gateway session"
        ) {
            try await storage.getGatewaySession(for: did) != nil
        }
        let hasDPoPKey = await probeStartupCredential(enabled: checks.dpop, label: "DPoP key") {
            try await storage.containsDPoPKey(for: did)
        }

        // Analyze the state and take corrective action
        let hasExpectedSession = checks.hasExpectedSession(
            hasSession: hasSession,
            hasGatewaySession: hasGatewaySession
        )

        if account == nil {
            LogManager.logError(
                "AccountManager - Startup recovery detected inconsistent state: currentDID exists but no account found"
            )

            // Log comprehensive state information
            LogManager.logAuthIncident(
                "StartupRecovery_InconsistentState",
                details: [
                    "did": LogManager.logDID(did),
                    "hasAccount": false,
                    "hasSession": hasSession,
                    "hasGatewaySession": hasGatewaySession,
                    "hasDPoPKey": hasDPoPKey,
                    "action": "clearing_inconsistent_state",
                ]
            )

            // Clear the inconsistent state
            await clearInconsistentAuthenticationState(for: did)

        } else if !hasExpectedSession {
            LogManager.logWarning(
                "AccountManager - Startup recovery detected account without session",
                category: .authentication
            )

            LogManager.logAuthIncident(
                "StartupRecovery_MissingSession",
                details: [
                    "did": LogManager.logDID(did),
                    "hasAccount": true,
                    "hasSession": hasSession,
                    "hasGatewaySession": hasGatewaySession,
                    "hasDPoPKey": hasDPoPKey,
                    "action": "warning_logged",
                ]
            )

        } else if checkDPoPKey, !hasDPoPKey, hasSession {
            LogManager.logWarning(
                "AccountManager - Startup recovery detected account without DPoP key",
                category: .authentication
            )

            LogManager.logAuthIncident(
                "StartupRecovery_MissingDPoPKey",
                details: [
                    "did": LogManager.logDID(did),
                    "hasAccount": true,
                    "hasSession": hasSession,
                    "hasGatewaySession": hasGatewaySession,
                    "hasDPoPKey": false,
                    "action": "warning_logged",
                ]
            )

        } else {
            LogManager.logDebug(
                "AccountManager - Startup recovery completed: authentication state appears consistent"
            )

            LogManager.logAuthIncident(
                "StartupRecovery_StateHealthy",
                details: [
                    "did": LogManager.logDID(did),
                    "hasAccount": true,
                    "hasSession": hasSession,
                    "hasGatewaySession": hasGatewaySession,
                    "hasDPoPKey": hasDPoPKey,
                    "action": "no_action_needed",
                ]
            )
        }
    }

    // MARK: - AccountManaging Protocol Methods

    /// Adds a new account.
    /// - Parameter account: The account to add.
    func addAccount(_ account: Account) async throws {
        LogManager.logInfo("AccountManager - Adding account with DID: \(account.did)")
        let scopeDID = await storage.accountScopeDID(for: account.did)
        let beforeGen = AccountMutationHub.shared.generation(for: scopeDID)
        let mutationGen = try await storage.saveAccountReturningGeneration(account, for: account.did)
        if mutationGen == beforeGen + 2 && AccountMutationHub.shared.generation(for: scopeDID) == mutationGen {
            accountsCache[account.did] = (account: account, generation: mutationGen)
        }
        // If no current account is set, make this the current one
        if !selectionMode.isPinned, currentDID == nil {
            try await setCurrentAccount(did: account.did)
        }
    }

    /// Updates the AccountManager's state to reflect an account that was saved directly to storage.
    /// This is used when an account is saved atomically with its session to maintain consistency.
    /// - Parameter did: The DID of the account to update from storage.
    func updateAccountFromStorage(did: String) async throws {
        LogManager.logDebug("AccountManager - Updating internal state for DID from storage: \(did)")
        let scopeDID = await storage.accountScopeDID(for: did)
        let loadGen = AccountMutationHub.shared.generation(for: scopeDID)
        guard let account = try await storage.getAccount(for: did) else {
            if AccountMutationHub.shared.generation(for: scopeDID) == loadGen {
                accountsCache.removeValue(forKey: did)
            }
            LogManager.logError("AccountManager - Cannot update from storage, DID not found: \(did)")
            throw AccountError.accountNotFound
        }
        if AccountMutationHub.shared.generation(for: scopeDID) == loadGen {
            accountsCache[did] = (account: account, generation: loadGen)
        }
        LogManager.logDebug("AccountManager - Successfully updated state for DID: \(did)")
    }

    /// Gets an account by DID.
    /// - Parameter did: The DID of the account to retrieve.
    /// - Returns: The account if found, or nil if not found.
    func getAccount(did: String) async -> Account? {
        let scopeDID = await storage.accountScopeDID(for: did)
        let currentGen = AccountMutationHub.shared.generation(for: scopeDID)
        if let cached = accountsCache[did], cached.generation == currentGen {
            return cached.account
        }
        let loadGen = currentGen
        do {
            guard let account = try await storage.getAccount(for: did) else {
                if AccountMutationHub.shared.generation(for: scopeDID) == loadGen {
                    accountsCache.removeValue(forKey: did)
                }
                return nil
            }
            if AccountMutationHub.shared.generation(for: scopeDID) == loadGen {
                accountsCache[did] = (account: account, generation: loadGen)
            }
            return account
        } catch {
            LogManager.logError("AccountManager - Failed to get account for DID \(did): \(error)")
            return nil
        }
    }

    /// Removes an account by DID.
    /// - Parameter did: The DID of the account to remove.
    func removeAccount(did: String) async throws {
        LogManager.logInfo("AccountManager - Removing account with DID: \(did)")
        // Revoke the session server-side while its tokens and DPoP key still exist;
        // deleting them first would leave the refresh token valid with no way to revoke it.
        await removalHandler.get()?(did)
        accountsCache.removeValue(forKey: did)
        do {
            try await storage.deleteAccount(for: did)
            accountsCache.removeValue(forKey: did)
        } catch {
            accountsCache.removeValue(forKey: did)
            throw error
        }
        if currentDID == did {
            if case .pinned = selectionMode {
                LogManager.logInfo(
                    "AccountManager - Pinned account removed for DID: \(LogManager.logDID(did)); leaving shared currentDID untouched"
                )
            } else {
                currentDID = nil

                // Try to switch to another account if available, unless disabled
                let dids = try await storage.listAccountDIDs()
                if autoSwitchOnRemoval, let firstDID = dids.first {
                    let previous = did
                    try await setCurrentAccount(did: firstDID)
                    LogManager.logWarning(
                        "🚨 CAT_AUTH_SWITCH: Auto-switched active account from \(LogManager.logDID(previous)) to \(LogManager.logDID(firstDID)) after removal.",
                        category: .authentication
                    )
                    LogManager.logAuthIncident(
                        "AccountAutoSwitchAfterRemoval",
                        details: [
                            "previousDid": previous,
                            "newDid": firstDID,
                            "reason": "account_removed",
                            "autoSwitchOnRemoval": true,
                        ]
                    )
                    LogManager.logInfo("AccountManager - Switched to account with DID: \(firstDID)")
                } else {
                    try await storage.saveCurrentDID("")
                    LogManager.logInfo(
                        "AccountManager - Auto-switch disabled or no accounts left, cleared current DID"
                    )
                }
            }
        }

        // Delete related data
        try await storage.deleteSession(for: did)
        try await storage.deleteDPoPKey(for: did)

        // Both nonce stores, mirroring `clearInconsistentAuthenticationState`: leaving
        // them behind lets nonces bound to the DPoP key just deleted survive into a later
        // re-login with the same DID. Failure here must not fail the removal.
        do {
            try await storage.saveDPoPNonces([:], for: did)
            try await storage.saveDPoPNoncesByJKT([:], for: did)
            LogManager.logDebug(
                "AccountManager - Cleared DPoP nonces for removed DID: \(LogManager.logDID(did))"
            )
        } catch {
            LogManager.logWarning(
                "AccountManager - Failed to clear DPoP nonces for removed DID: \(LogManager.logDID(did)): \(error)"
            )
        }
    }

    /// Sets the current active account.
    /// - Parameter did: The DID of the account to set as current.
    func setCurrentAccount(did: String) async throws {
        if case let .pinned(pinnedDID) = selectionMode {
            guard did == pinnedDID else {
                LogManager.logError(
                    "AccountManager - Rejected account switch to \(LogManager.logDID(did)) on client pinned to \(LogManager.logDID(pinnedDID))"
                )
                throw AccountError.pinnedAccountSwitchNotAllowed(
                    pinnedDID: pinnedDID,
                    requestedDID: did
                )
            }
            guard let account = try await storage.getAccount(for: did) else {
                LogManager.logError("AccountManager - Cannot validate pinned account, DID not found: \(did)")
                throw AccountError.accountNotFound
            }
            guard !account.did.isEmpty else {
                LogManager.logError("AccountManager - Pinned account has invalid DID: \(did)")
                throw AccountError.invalidAccount
            }
            currentDID = pinnedDID
            return
        }

        LogManager.logInfo("AccountManager - Setting current account to DID: \(did)")

        // Enhanced verification: Check account exists and validate its completeness
        guard let account = try await storage.getAccount(for: did) else {
            LogManager.logError("AccountManager - Cannot set current account, DID not found: \(did)")

            // Log this as an authentication incident for monitoring
            LogManager.logAuthIncident(
                "SetCurrentAccount_AccountNotFound",
                details: [
                    "did": LogManager.logDID(did),
                    "action": "setCurrentAccount_failed",
                ]
            )
            throw AccountError.accountNotFound
        }

        // Additional validation: Ensure the account has required fields
        guard !account.did.isEmpty else {
            LogManager.logError(
                "AccountManager - Cannot set current account, account has invalid DID: \(did)"
            )
            throw AccountError.invalidAccount
        }

        // Check if there's a session for this account (warn but don't fail)
        // Check both regular OAuth sessions AND gateway sessions since different auth strategies use different storage
        do {
            let session = try await storage.getSession(for: did)
            let gatewaySession = try? await storage.getGatewaySession(for: did)
            let hasAnySession = session != nil || gatewaySession != nil

            if !hasAnySession {
                LogManager.logWarning(
                    "AccountManager - Setting account \(LogManager.logDID(did)) as current but no session exists. This may cause authentication issues.",
                    category: .authentication
                )

                // Log this as an authentication incident for monitoring
                LogManager.logAuthIncident(
                    "SetCurrentAccount_NoSession",
                    details: [
                        "did": LogManager.logDID(did),
                        "hasAccount": true,
                        "hasSession": false,
                        "hasGatewaySession": false,
                    ]
                )
            }
        } catch {
            LogManager.logWarning(
                "AccountManager - Failed to check session when setting current account for DID \(LogManager.logDID(did)): \(error)"
            )
        }

        // Update the current DID in memory and storage atomically
        let previousDID = currentDID
        do {
            try await storage.saveCurrentDID(did)
            currentDID = did
            LogManager.logInfo(
                "AccountManager - Successfully set current account to DID: \(LogManager.logDID(did))"
            )

            if let previous = previousDID, previous != did {
                LogManager.logAuthIncident(
                    "CurrentAccountChanged",
                    details: [
                        "previousDid": LogManager.logDID(previous),
                        "newDid": LogManager.logDID(did),
                        "trigger": "setCurrentAccount",
                    ]
                )
            }
        } catch {
            LogManager.logError("AccountManager - Failed to save current DID to storage: \(error)")

            // Log this as an authentication incident for monitoring
            LogManager.logAuthIncident(
                "SetCurrentAccount_StorageFailed",
                details: [
                    "did": LogManager.logDID(did),
                    "error": error.localizedDescription,
                ]
            )
            throw AccountError.storageError
        }
    }

    /// Gets the current active account.
    /// - Returns: The current account if available, or nil if not.
    func getCurrentAccount() async -> Account? {
        guard let did = currentDID else {
            return nil
        }

        guard let account = await getAccount(did: did) else {
            if case .pinned = selectionMode {
                LogManager.logWarning(
                    "AccountManager - Pinned DID \(LogManager.logDID(did)) has no account in storage; leaving shared state untouched"
                )
                return nil
            }
            LogManager.logError(
                "AccountManager - Current DID \(did) exists but account not found in storage"
            )

            // Enhanced cleanup: Clear the inconsistent state more aggressively
            await clearInconsistentAuthenticationState(for: did)
            return nil
        }

        return account
    }

    /// Returns true only when storage confirms the account for `did` is absent.
    /// Returns false if the account now exists (e.g. a concurrent sign-in just completed)
    /// or if reading storage failed (fail-closed).
    private func isAccountConfirmedAbsent(for did: String) async -> Bool {
        do {
            return try await storage.getAccount(for: did) == nil
        } catch {
            LogManager.logWarning(
                "AccountManager - Failed to verify account absence for DID \(LogManager.logDID(did)): \(error)"
            )
            return false
        }
    }

    /// Clears inconsistent authentication state for a specific DID
    /// This method aggressively cleans up all traces of a DID that has a currentDID reference but no actual account
    private func clearInconsistentAuthenticationState(for did: String) async {
        guard !selectionMode.isPinned else {
            LogManager.logDebug(
                "AccountManager - Skipping inconsistent state cleanup in pinned mode for DID: \(LogManager.logDID(did))"
            )
            return
        }
        guard await isAccountConfirmedAbsent(for: did) else {
            LogManager.logInfo(
                "AccountManager - Skipping inconsistent state cleanup for DID \(LogManager.logDID(did)): account now exists or could not be read"
            )
            return
        }
        LogManager.logError(
            "AccountManager - Clearing inconsistent authentication state for DID: \(LogManager.logDID(did))"
        )

        // Log this as an authentication incident for monitoring
        LogManager.logAuthIncident(
            "InconsistentAuthState_MissingAccount",
            details: [
                "did": LogManager.logDID(did),
                "hasAccount": false,
                "action": "clearing_state",
            ]
        )

        // Clear current DID and cached account
        accountsCache.removeValue(forKey: did)
        currentDID = nil
        do {
            try await storage.saveCurrentDID("")
            LogManager.logDebug("AccountManager - Cleared currentDID from storage")
        } catch {
            LogManager.logError("AccountManager - Failed to clear currentDID from storage: \(error)")
        }

        // Re-verify immediately before deleting credentials in case a concurrent sign-in
        // finished persisting the account while awaiting saveCurrentDID above.
        guard await isAccountConfirmedAbsent(for: did) else {
            LogManager.logInfo(
                "AccountManager - Aborting orphaned session cleanup for DID \(LogManager.logDID(did)): account now exists or could not be read"
            )
            return
        }

        // Clean up any orphaned session data
        do {
            try await storage.deleteSession(for: did)
            LogManager.logDebug(
                "AccountManager - Cleaned up orphaned session for DID: \(LogManager.logDID(did))"
            )
        } catch {
            LogManager.logDebug(
                "AccountManager - No session to clean up for DID: \(LogManager.logDID(did)) or cleanup failed: \(error)"
            )
        }

        // Clean up any orphaned DPoP keys
        do {
            try await storage.deleteDPoPKey(for: did)
            LogManager.logDebug(
                "AccountManager - Cleaned up orphaned DPoP key for DID: \(LogManager.logDID(did))"
            )
        } catch {
            LogManager.logDebug(
                "AccountManager - No DPoP key to clean up for DID: \(LogManager.logDID(did)) or cleanup failed: \(error)"
            )
        }

        // Clean up any DPoP nonces
        do {
            try await storage.saveDPoPNonces([:], for: did)
            try await storage.saveDPoPNoncesByJKT([:], for: did)
            LogManager.logDebug(
                "AccountManager - Cleaned up DPoP nonces for DID: \(LogManager.logDID(did))"
            )
        } catch {
            LogManager.logDebug(
                "AccountManager - Failed to clean up DPoP nonces for DID: \(LogManager.logDID(did)): \(error)"
            )
        }

        LogManager.logInfo(
            "AccountManager - Completed cleanup of inconsistent authentication state for DID: \(LogManager.logDID(did))"
        )
    }

    /// Lists all available accounts.
    /// - Returns: An array of accounts.
    func listAccounts() async -> [Account] {
        do {
            let dids = try await storage.listAccountDIDs()
            var accounts: [Account] = []

            for did in dids {
                if let account = await getAccount(did: did) {
                    accounts.append(account)
                }
            }

            return accounts
        } catch {
            LogManager.logError("AccountManager - Failed to list accounts: \(error)")
            return []
        }
    }

    /// Clears the current active account without removing any stored accounts.
    /// Useful when a logout should not implicitly switch to another account.
    /// Updates the service DIDs for the current account.
    /// - Parameters:
    ///   - bskyAppViewDID: The new AppView DID
    ///   - bskyChatDID: The new Chat DID
    func updateServiceDIDs(bskyAppViewDID: String, bskyChatDID: String) async throws {
        guard let did = currentDID else {
            LogManager.logError("AccountManager - Cannot update service DIDs: No active account")
            throw AccountError.noActiveAccount
        }

        let scopeDID = await storage.accountScopeDID(for: did)
        let beforeGen = AccountMutationHub.shared.generation(for: scopeDID)

        guard var account = try await storage.getAccount(for: did) else {
            LogManager.logError(
                "AccountManager - Cannot update service DIDs: Account not found for DID \(did)"
            )
            throw AccountError.accountNotFound
        }

        // Update the DIDs
        account.bskyAppViewDID = bskyAppViewDID
        account.bskyChatDID = bskyChatDID

        let mutationGen = try await storage.saveAccountReturningGeneration(account, for: did)
        if mutationGen == beforeGen + 2 && AccountMutationHub.shared.generation(for: scopeDID) == mutationGen {
            accountsCache[did] = (account: account, generation: mutationGen)
        }
        LogManager.logInfo(
            "AccountManager - Updated service DIDs for account \(LogManager.logDID(did)): bskyAppViewDID=\(bskyAppViewDID), bskyChatDID=\(bskyChatDID)"
        )
    }

    func clearCurrentAccount() async {
        guard !selectionMode.isPinned else {
            LogManager.logDebug("AccountManager - Ignoring clearCurrentAccount in pinned mode")
            return
        }
        let previous = currentDID
        currentDID = nil
        do {
            try await storage.saveCurrentDID("")
            LogManager.logWarning(
                "🚪 CAT_AUTH_LOGOUT: Cleared current active account (was=\(LogManager.logDID(previous))) without switching",
                category: .authentication
            )
            LogManager.logAuthIncident(
                "LogoutClearedCurrentAccount",
                details: [
                    "previousDid": previous ?? "",
                ]
            )
        } catch {
            LogManager.logError("AccountManager - Failed to clear current DID: \(error)")
        }
    }

    func clearCurrentAccount(ifMatches did: String) async {
        guard !selectionMode.isPinned else {
            LogManager.logDebug(
                "AccountManager - Ignoring clearCurrentAccount(ifMatches:) in pinned mode for DID: \(LogManager.logDID(did))"
            )
            return
        }
        guard currentDID == did else { return }
        do {
            let cleared = try await storage.clearCurrentDID(ifMatches: did)
            if cleared, currentDID == did {
                currentDID = nil
                LogManager.logWarning(
                    "🚪 CAT_AUTH_LOGOUT: Cleared current active account (was=\(LogManager.logDID(did))) without switching",
                    category: .authentication
                )
                LogManager.logAuthIncident(
                    "LogoutClearedCurrentAccount",
                    details: [
                        "previousDid": did,
                    ]
                )
            }
        } catch {
            LogManager.logError("AccountManager - Failed to clear current DID: \(error)")
        }
    }
}

/// Errors that can occur during account operations.
public enum AccountError: Error, LocalizedError, Equatable, Sendable {
    case accountNotFound
    case accountExists
    case invalidAccount
    case storageError
    case noActiveAccount
    case pinnedAccountSwitchNotAllowed(pinnedDID: String, requestedDID: String)

    public var errorDescription: String? {
        switch self {
        case .accountNotFound:
            return "Account not found."
        case .accountExists:
            return "Account already exists."
        case .invalidAccount:
            return "Invalid account data."
        case .storageError:
            return "Failed to store account information."
        case .noActiveAccount:
            return "No active account."
        case let .pinnedAccountSwitchNotAllowed(pinnedDID, requestedDID):
            return "Cannot switch pinned client from \(pinnedDID) to \(requestedDID)."
        }
    }

    public var failureReason: String? {
        switch self {
        case .accountNotFound:
            return "The requested account does not exist in the local storage."
        case .accountExists:
            return "An account with the same identifier is already stored."
        case .invalidAccount:
            return "The account data is missing required fields or contains invalid values."
        case .storageError:
            return "Unable to save account data to secure storage."
        case .noActiveAccount:
            return "No active account is currently selected."
        case .pinnedAccountSwitchNotAllowed:
            return "This client is pinned to a single account DID and cannot switch to a different account."
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .accountNotFound:
            return "Please ensure the account handle is correct and try logging in again."
        case .accountExists:
            return "You may need to log out of the existing account first, or use a different handle."
        case .invalidAccount:
            return "Please check your login credentials and try again."
        case .storageError:
            return
                "Check that you have sufficient storage space and try again. If the problem persists, restart the app."
        case .noActiveAccount:
            return "Please log in to an account first."
        case .pinnedAccountSwitchNotAllowed:
            return "Create a new client pinned to the desired DID or use a persisted client."
        }
    }
}
