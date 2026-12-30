import Foundation

extension KeychainStorage {
    struct AccountAndSessionCommitRequest {
        let accountData: Data
        let sessionData: Data
        let accountKey: String
        let sessionKey: String
        let tempAccountKey: String
        let tempSessionKey: String
        let backupAccountKey: String
        let backupSessionKey: String
        let did: String
        let namespace: String
        let accessGroup: String?
        let backend: CredentialStorageBackend
    }

    struct SessionCommitRequest {
        let session: Session
        let data: Data
        let key: String
        let tempKey: String
        let backupKey: String
        let did: String
        let namespace: String
        let accessGroup: String?
        let backend: CredentialStorageBackend
    }

    struct StaleCheckContext {
        let key: String
        let did: String
        let namespace: String
        let accessGroup: String?
        let backend: CredentialStorageBackend
    }

    enum AccountAndSessionCommitOutcome {
        case skippedStale
        case committed(KeychainManager.CacheVersion?)
        case failed(error: any Error, accountRestored: Bool)
    }

    enum SessionCommitOutcome {
        case skippedStale
        case committed(KeychainManager.CacheVersion?)
    }

    static func executeAccountAndSessionCommit(
        _ request: AccountAndSessionCommitRequest
    ) -> AccountAndSessionCommitOutcome {
        do {
            let storedVersion = try writeAccountAndSessionCommitSteps(request)
            return .committed(storedVersion)
        } catch {
            LogManager.logError(
                "Atomic account+session save failed for DID: \(LogManager.logDID(request.did)), error: \(error)"
            )
            let accountRestored = recoverAccountAndSessionFailure(request)
            return .failed(error: error, accountRestored: accountRestored)
        }
    }

    private static func writeAccountAndSessionCommitSteps(
        _ request: AccountAndSessionCommitRequest
    ) throws -> KeychainManager.CacheVersion? {
        let localDecoder = JSONDecoder()
        let backend = request.backend
        let ns = request.namespace
        let group = request.accessGroup

        // Step 1: Create backups of existing data if they exist
        if let existingAccountData = try? backend.retrieve(key: request.accountKey, namespace: ns, accessGroup: group) {
            try backend.store(key: request.backupAccountKey, value: existingAccountData, namespace: ns, accessGroup: group)
            LogManager.logDebug("Account backup created for DID: \(LogManager.logDID(request.did))")
        }
        if let existingSessionData = try? backend.retrieve(key: request.sessionKey, namespace: ns, accessGroup: group) {
            try backend.store(key: request.backupSessionKey, value: existingSessionData, namespace: ns, accessGroup: group)
            LogManager.logDebug("Session backup created for DID: \(LogManager.logDID(request.did))")
        }

        // Step 2: Save both to temporary locations first
        try backend.store(key: request.tempAccountKey, value: request.accountData, namespace: ns, accessGroup: group)
        LogManager.logDebug("Account saved to temporary location for DID: \(LogManager.logDID(request.did))")
        try backend.store(key: request.tempSessionKey, value: request.sessionData, namespace: ns, accessGroup: group)
        LogManager.logDebug("Session saved to temporary location for DID: \(LogManager.logDID(request.did))")

        // Step 3: Atomic move both to final locations
        try backend.store(key: request.accountKey, value: request.accountData, namespace: ns, accessGroup: group)
        LogManager.logDebug("Account moved to final location for DID: \(LogManager.logDID(request.did))")
        let storedVersion = try backend.storeWithCacheVersion(
            key: request.sessionKey, value: request.sessionData, namespace: ns, accessGroup: group
        )
        LogManager.logDebug("Session moved to final location for DID: \(LogManager.logDID(request.did))")

        // Step 4: Verify both saves were successful by reading them back
        let verificationAccountData = try backend.retrieve(key: request.accountKey, namespace: ns, accessGroup: group)
        let verificationSessionData = try backend.retrieve(key: request.sessionKey, namespace: ns, accessGroup: group)
        let verifiedAccount = try localDecoder.decode(Account.self, from: verificationAccountData)
        let verifiedSession = try localDecoder.decode(Session.self, from: verificationSessionData)
        guard !verifiedAccount.did.isEmpty, !verifiedSession.accessToken.isEmpty else {
            throw KeychainError.dataFormatError
        }
        LogManager.logDebug("Account+session save verification successful for DID: \(LogManager.logDID(request.did))")

        // Step 5: Cleanup temporary and backup files
        try? backend.delete(key: request.tempAccountKey, namespace: ns, accessGroup: group)
        try? backend.delete(key: request.tempSessionKey, namespace: ns, accessGroup: group)
        try? backend.delete(key: request.backupAccountKey, namespace: ns, accessGroup: group)
        try? backend.delete(key: request.backupSessionKey, namespace: ns, accessGroup: group)
        LogManager.logDebug("Account+session saved atomically and verified for DID: \(LogManager.logDID(request.did))")
        return storedVersion
    }

    private static func recoverAccountAndSessionFailure(_ request: AccountAndSessionCommitRequest) -> Bool {
        let backend = request.backend
        let ns = request.namespace
        let group = request.accessGroup

        let accountRestored = restoreFromBackup(
            backupKey: request.backupAccountKey,
            into: request.accountKey,
            label: "account",
            request: request
        )
        let sessionRestored = restoreFromBackup(
            backupKey: request.backupSessionKey,
            into: request.sessionKey,
            label: "session",
            request: request
        )

        try? backend.delete(key: request.tempAccountKey, namespace: ns, accessGroup: group)
        try? backend.delete(key: request.tempSessionKey, namespace: ns, accessGroup: group)
        if accountRestored {
            try? backend.delete(key: request.backupAccountKey, namespace: ns, accessGroup: group)
        }
        if sessionRestored {
            try? backend.delete(key: request.backupSessionKey, namespace: ns, accessGroup: group)
        }
        if !accountRestored || !sessionRestored {
            LogManager.logError(
                "Keeping backup copies for DID: \(LogManager.logDID(request.did)) because a restore did not complete (account restored: \(accountRestored), session restored: \(sessionRestored))"
            )
        }
        return accountRestored
    }

    private static func restoreFromBackup(
        backupKey: String,
        into primaryKey: String,
        label: String,
        request: AccountAndSessionCommitRequest
    ) -> Bool {
        let backupData: Data
        do {
            backupData = try request.backend.retrieve(
                key: backupKey, namespace: request.namespace, accessGroup: request.accessGroup
            )
        } catch {
            if KeychainManager.isItemNotFound(error) { return true }
            LogManager.logError(
                "Could not read \(label) backup for DID: \(LogManager.logDID(request.did)), error: \(error)"
            )
            return false
        }

        do {
            try request.backend.store(
                key: primaryKey, value: backupData, namespace: request.namespace, accessGroup: request.accessGroup
            )
            LogManager.logDebug("\(label.capitalized) restored from backup for DID: \(LogManager.logDID(request.did))")
            return true
        } catch {
            LogManager.logError(
                "Failed to restore \(label) backup for DID: \(LogManager.logDID(request.did)), error: \(error)"
            )
            return false
        }
    }

    static func executeSessionCommit(_ request: SessionCommitRequest) throws -> KeychainManager.CacheVersion? {
        LogManager.logDebug("Starting session save for DID: \(LogManager.logDID(request.did))")
        do {
            return try writeSessionCommitSteps(request)
        } catch let sessionSaveError as SessionSaveError {
            LogManager.logError(
                "Session save failed for DID: \(LogManager.logDID(request.did)): \(sessionSaveError)"
            )
            handleSessionSaveFailure(sessionSaveError, request: request)
            throw sessionSaveError
        } catch {
            LogManager.logError(
                "Unexpected session save error for DID: \(LogManager.logDID(request.did)): \(error)"
            )
            handleSessionSaveFailure(SessionSaveError.unexpectedError(error), request: request)
            throw SessionSaveError.unexpectedError(error)
        }
    }

    private static func writeSessionCommitSteps(
        _ request: SessionCommitRequest
    ) throws -> KeychainManager.CacheVersion? {
        let localDecoder = JSONDecoder()
        let backend = request.backend
        let ns = request.namespace
        let group = request.accessGroup

        if let existingData = try? backend.retrieve(key: request.key, namespace: ns, accessGroup: group) {
            do {
                try backend.store(key: request.backupKey, value: existingData, namespace: ns, accessGroup: group)
                LogManager.logDebug("Session backup created for DID: \(LogManager.logDID(request.did))")
            } catch {
                LogManager.logWarning(
                    "Failed to create session backup for DID: \(LogManager.logDID(request.did)), continuing without backup: \(error)"
                )
            }
        }

        do {
            try backend.store(key: request.tempKey, value: request.data, namespace: ns, accessGroup: group)
            LogManager.logDebug("Session saved to temporary location for DID: \(LogManager.logDID(request.did))")
        } catch {
            LogManager.logError(
                "Failed to save session to temporary location for DID: \(LogManager.logDID(request.did)): \(error)"
            )
            throw SessionSaveError.temporarySaveFailed(underlying: error)
        }

        let storedVersion: KeychainManager.CacheVersion?
        do {
            storedVersion = try backend.storeWithCacheVersion(
                key: request.key, value: request.data, namespace: ns, accessGroup: group
            )
            LogManager.logDebug("Session moved to final location for DID: \(LogManager.logDID(request.did))")
        } catch {
            LogManager.logError(
                "Failed to save session to final location for DID: \(LogManager.logDID(request.did)): \(error)"
            )
            throw SessionSaveError.finalSaveFailed(underlying: error)
        }

        try verifySessionCommit(request, decoder: localDecoder)

        try? backend.delete(key: request.tempKey, namespace: ns, accessGroup: group)
        try? backend.delete(key: request.backupKey, namespace: ns, accessGroup: group)
        LogManager.logDebug("Session saved atomically and verified for DID: \(LogManager.logDID(request.did))")
        return storedVersion
    }

    private static func verifySessionCommit(_ request: SessionCommitRequest, decoder: JSONDecoder) throws {
        do {
            let verificationData = try request.backend.retrieve(
                key: request.key, namespace: request.namespace, accessGroup: request.accessGroup
            )
            let verifiedSession = try decoder.decode(Session.self, from: verificationData)

            guard !verifiedSession.accessToken.isEmpty,
                  verifiedSession.did == request.session.did,
                  abs(verifiedSession.createdAt.timeIntervalSince(request.session.createdAt)) < 1.0
            else {
                throw SessionSaveError.verificationFailed(
                    "Session verification failed: stored session doesn't match expected values"
                )
            }

            LogManager.logDebug("Session save verification successful for DID: \(LogManager.logDID(request.did))")
        } catch let SessionSaveError.verificationFailed(message) {
            LogManager.logError("Session verification failed for DID: \(LogManager.logDID(request.did)): \(message)")
            throw SessionSaveError.verificationFailed(message)
        } catch {
            LogManager.logError("Session verification error for DID: \(LogManager.logDID(request.did)): \(error)")
            throw SessionSaveError.verificationFailed("Could not verify saved session: \(error)")
        }
    }

    private static func handleSessionSaveFailure(
        _ error: SessionSaveError,
        request: SessionCommitRequest
    ) {
        let backend = request.backend
        let ns = request.namespace
        let group = request.accessGroup

        switch error {
        case .temporarySaveFailed:
            try? backend.delete(key: request.tempKey, namespace: ns, accessGroup: group)
            try? backend.delete(key: request.backupKey, namespace: ns, accessGroup: group)

        case .finalSaveFailed, .verificationFailed, .unexpectedError:
            var restored = false
            var backupData: Data?
            do {
                backupData = try backend.retrieve(key: request.backupKey, namespace: ns, accessGroup: group)
            } catch {
                if KeychainManager.isItemNotFound(error) {
                    restored = true
                } else {
                    LogManager.logError(
                        "Could not read session backup for DID: \(LogManager.logDID(request.did)): \(error)"
                    )
                }
            }

            if let backupData {
                do {
                    try backend.store(key: request.key, value: backupData, namespace: ns, accessGroup: group)
                    restored = true
                    LogManager.logInfo(
                        "Session restored from backup after save failure for DID: \(LogManager.logDID(request.did))"
                    )
                } catch {
                    LogManager.logError(
                        "Failed to restore session backup for DID: \(LogManager.logDID(request.did)): \(error)"
                    )
                }
            }

            try? backend.delete(key: request.tempKey, namespace: ns, accessGroup: group)
            if restored {
                try? backend.delete(key: request.backupKey, namespace: ns, accessGroup: group)
            } else {
                LogManager.logError(
                    "Keeping the session backup for DID: \(LogManager.logDID(request.did)) because the restore did not complete; getSession can still recover from it"
                )
            }
        }
    }

    static func isStaleSessionWrite(
        _ session: Session,
        context: StaleCheckContext
    ) throws -> Bool {
        let data: Data
        do {
            data = try context.backend.retrieve(
                key: context.key, namespace: context.namespace, accessGroup: context.accessGroup
            )
        } catch {
            if KeychainManager.isItemNotFound(error) { return false }
            LogManager.logError(
                "KeychainStorage - Cannot compare against the stored session for DID: \(LogManager.logDID(context.did)): \(error). Refusing the write rather than risk overwriting a newer session."
            )
            throw error
        }
        let localDecoder = JSONDecoder()
        guard let existing = try? localDecoder.decode(Session.self, from: data) else {
            LogManager.logError(
                "KeychainStorage - Stored session for DID: \(LogManager.logDID(context.did)) could not be decoded; allowing the write to replace it."
            )
            return false
        }
        return session.createdAt < existing.createdAt
    }
}
