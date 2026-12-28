import Foundation

extension KeychainStorage {
    enum PendingReconcileResult {
        case resolved(Session)
        case continueToFallback(primary: Session?, error: Error?)
    }

    func reconcilePendingSessionUnderGate(
        for did: String,
        bypassCache: Bool,
        knownGen: UInt64?
    ) async throws -> PendingReconcileResult {
        let gateLease = await Self.sessionCommitCoordinator.gate(for: scopeKey(for: did)).acquireLease()
        defer { gateLease.keepAlive() }

        let key = makeKey("session", did: did)
        let pendingKey = makeKey("session.pending", did: did)
        let pKey = scopeKey(for: did)

        let primaryRead = await readSessionCopy(key, for: did, bypassCache: bypassCache)
        if let primaryError = primaryRead.error {
            LogManager.logError(
                "KeychainStorage - Primary session unreadable for DID: \(LogManager.logDID(did)); refusing to promote a fallback copy over it: \(primaryError)"
            )
            throw primaryError
        }
        let primary = decodeSession(primaryRead.data)

        let pendingRead = await readSessionCopy(pendingKey, for: did, bypassCache: bypassCache)
        guard let pending = decodeSession(pendingRead.data) else {
            if pendingRead.data == nil, pendingRead.error == nil {
                clearPendingGenerationIfUnchanged(pKey: pKey, knownGen: knownGen)
                checkedPendingDIDs.insert(did)
            }
            return .continueToFallback(primary: primary, error: pendingRead.error)
        }

        if let primary, pending.createdAt <= primary.createdAt {
            try? await credentialBackend.deleteAsync(key: pendingKey, namespace: namespace, accessGroup: accessGroup)
            clearPendingGenerationIfUnchanged(pKey: pKey, knownGen: knownGen)
            checkedPendingDIDs.insert(did)
            return .resolved(primary)
        }

        LogManager.logInfo(
            "Promoting pending session to primary for DID: \(LogManager.logDID(did))"
        )
        if let data = try? encoder.encode(pending) {
            do {
                try await credentialBackend.storeAsync(key: key, value: data, namespace: namespace, accessGroup: accessGroup)
                try? await credentialBackend.deleteAsync(key: pendingKey, namespace: namespace, accessGroup: accessGroup)
                clearPendingGenerationIfUnchanged(pKey: pKey, knownGen: knownGen)
                checkedPendingDIDs.insert(did)
            } catch {
                let token = AccountMutationHub.shared.nextEpoch()
                Self.pendingSessionState.withLock { state in
                    if state.knownGenerations[pKey] == nil {
                        state.knownGenerations[pKey] = token
                    }
                }
            }
        }
        return .resolved(pending)
    }

    func clearPendingGenerationIfUnchanged(pKey: String, knownGen: UInt64?) {
        Self.pendingSessionState.withLock { state in
            if let gen = knownGen, state.knownGenerations[pKey] == gen {
                state.knownGenerations.removeValue(forKey: pKey)
            }
        }
    }

    func recoverPrimarySessionUnderGate(
        for did: String,
        bypassCache: Bool,
        priorReadErrors: [Error]
    ) async throws -> Session? {
        let gateLease = await Self.sessionCommitCoordinator.gate(for: scopeKey(for: did)).acquireLease()
        defer { gateLease.keepAlive() }

        let key = makeKey("session", did: did)
        let tempKey = makeKey("session.temp", did: did)
        let backupKey = makeKey("session.backup", did: did)
        var readErrors = priorReadErrors

        let primaryRead = await readSessionCopy(key, for: did, bypassCache: bypassCache)
        if let primaryError = primaryRead.error {
            LogManager.logError(
                "KeychainStorage - Primary session unreadable for DID: \(LogManager.logDID(did)); refusing to promote a fallback copy over it: \(primaryError)"
            )
            throw primaryError
        }
        if let primary = decodeSession(primaryRead.data) {
            return primary
        }

        let tempRead = await readSessionCopy(tempKey, for: did)
        if let error = tempRead.error { readErrors.append(error) }
        let backupRead = await readSessionCopy(backupKey, for: did)
        if let error = backupRead.error { readErrors.append(error) }

        let candidates = [
            (decodeSession(tempRead.data), tempKey, "temporary"),
            (decodeSession(backupRead.data), backupKey, "backup"),
        ]
        .compactMap { session, sourceKey, label in session.map { ($0, sourceKey, label) } }
        .sorted { $0.0.createdAt > $1.0.createdAt }

        guard let (recovered, sourceKey, label) = candidates.first else {
            if let firstError = readErrors.first {
                LogManager.logError(
                    "KeychainStorage - No session copy could be read for DID: \(LogManager.logDID(did)) (\(readErrors.count) read failure(s)); reporting the read error instead of absence"
                )
                throw firstError
            }
            return nil
        }

        LogManager.logInfo(
            "Session recovered from \(label) location for DID: \(LogManager.logDID(did))"
        )
        await promoteRecoveredSession(recovered, to: key, deleting: sourceKey)
        return recovered
    }

    private func promoteRecoveredSession(
        _ recovered: Session,
        to destinationKey: String,
        deleting sourceKey: String
    ) async {
        guard let data = try? encoder.encode(recovered) else { return }
        do {
            try await credentialBackend.storeAsync(
                key: destinationKey,
                value: data,
                namespace: namespace,
                accessGroup: accessGroup
            )
        } catch {
            return
        }
        try? await credentialBackend.deleteAsync(
            key: sourceKey,
            namespace: namespace,
            accessGroup: accessGroup
        )
    }

    func deleteSessionLocked(for did: String) async throws {
        var failures: [Error] = []
        for suffix in ["session", "session.pending", "session.temp", "session.backup"] {
            do {
                try await credentialBackend.deleteAsync(
                    key: makeKey(suffix, did: did),
                    namespace: namespace,
                    accessGroup: accessGroup
                )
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

    private struct RecoveryCandidate {
        let session: Session
        let data: Data
        let key: String
        let label: String
    }

    func recoverSessionFromBackupUnderGate(for did: String) async throws -> Bool {
        let gateLease = await Self.sessionCommitCoordinator.gate(for: scopeKey(for: did)).acquireLease()
        defer { gateLease.keepAlive() }

        let sessionKey = makeKey("session", did: did)
        let primaryRead = await readSessionCopy(sessionKey, for: did)
        if primaryRead.error != nil || decodeSession(primaryRead.data) != nil {
            return false
        }

        let tempSessionKey = makeKey("session.temp", did: did)
        let backupSessionKey = makeKey("session.backup", did: did)
        let sources: [(key: String, label: String)] = [
            (tempSessionKey, "temporary"),
            (backupSessionKey, "backup"),
        ]

        var bestCandidate: RecoveryCandidate?
        for source in sources {
            let data = try? await credentialBackend.retrieveAsync(
                key: source.key,
                namespace: namespace,
                accessGroup: accessGroup
            )
            guard let data,
                  let session = try? decoder.decode(Session.self, from: data),
                  !session.accessToken.isEmpty
            else {
                continue
            }
            if bestCandidate == nil || session.createdAt > bestCandidate!.session.createdAt {
                bestCandidate = RecoveryCandidate(
                    session: session,
                    data: data,
                    key: source.key,
                    label: source.label
                )
            }
        }

        guard let candidate = bestCandidate else { return false }
        try await credentialBackend.storeAsync(
            key: sessionKey, value: candidate.data, namespace: namespace, accessGroup: accessGroup
        )
        try? await credentialBackend.deleteAsync(
            key: candidate.key, namespace: namespace, accessGroup: accessGroup
        )
        LogManager.logDebug(
            "Session recovered from \(candidate.label) location for DID: \(LogManager.logDID(did))"
        )
        return true
    }

    func cleanupTemporaryFiles(forDID did: String) async {
        let tempKeyPrefixes = ["session.temp", "account.temp", "session.backup", "account.backup"]
        let hasUncachedKey = tempKeyPrefixes.contains { prefix in
            !credentialBackend.isNegativelyCached(
                key: makeKey(prefix, did: did),
                namespace: namespace,
                accessGroup: accessGroup
            )
        }
        guard hasUncachedKey else { return }

        let gateLease = await Self.sessionCommitCoordinator.gate(for: scopeKey(for: did)).acquireLease()
        defer { gateLease.keepAlive() }

        for prefix in tempKeyPrefixes {
            let key = makeKey(prefix, did: did)
            if credentialBackend.isNegativelyCached(
                key: key,
                namespace: namespace,
                accessGroup: accessGroup
            ) {
                continue
            }
            try? await credentialBackend.deleteAsync(
                key: key,
                namespace: namespace,
                accessGroup: accessGroup
            )
        }
    }

    func makeAccountAndSessionCommitContext(
        account: Account,
        session: Session,
        did: String
    ) throws -> (request: AccountAndSessionCommitRequest, staleCheck: StaleCheckContext) {
        let sessionKey = makeKey("session", did: did)
        let accountData = try encoder.encode(account)
        let sessionData = try encoder.encode(session)
        let request = AccountAndSessionCommitRequest(
            accountData: accountData,
            sessionData: sessionData,
            accountKey: makeKey("account", did: did),
            sessionKey: sessionKey,
            tempAccountKey: makeKey("account.temp", did: did),
            tempSessionKey: makeKey("session.temp", did: did),
            backupAccountKey: makeKey("account.backup", did: did),
            backupSessionKey: makeKey("session.backup", did: did),
            did: did,
            namespace: namespace,
            accessGroup: accessGroup,
            backend: credentialBackend
        )
        let staleCheck = StaleCheckContext(
            key: sessionKey,
            did: did,
            namespace: namespace,
            accessGroup: accessGroup,
            backend: credentialBackend
        )
        return (request, staleCheck)
    }

    func makeSessionCommitContext(
        session: Session,
        data: Data,
        did: String
    ) -> (request: SessionCommitRequest, staleCheck: StaleCheckContext) {
        let key = makeKey("session", did: did)
        let request = SessionCommitRequest(
            session: session,
            data: data,
            key: key,
            tempKey: makeKey("session.temp", did: did),
            backupKey: makeKey("session.backup", did: did),
            did: did,
            namespace: namespace,
            accessGroup: accessGroup,
            backend: credentialBackend
        )
        let staleCheck = StaleCheckContext(
            key: key,
            did: did,
            namespace: namespace,
            accessGroup: accessGroup,
            backend: credentialBackend
        )
        return (request, staleCheck)
    }
}
