import Foundation

extension KeychainStorage {
    enum PendingReconcileResult {
        case resolved(session: Session?, outcome: SessionLoadOutcome)
        case continueToFallback(primary: Session?, error: Error?)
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

    func reconcilePendingSessionUnderGate(
        for did: String,
        bypassCache: Bool,
        knownGen: UInt64?,
        context: SessionPromotionContext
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
            if let observed = pendingRead.data, await discardSessionCopy(pendingKey, holding: observed) {
                clearPendingGenerationIfUnchanged(pKey: pKey, knownGen: knownGen)
                checkedPendingDIDs.insert(did)
            } else {
                checkedPendingDIDs.remove(did)
                sessionCache.removeValue(forKey: did)
            }
            return .resolved(session: primary, outcome: .primary)
        }

        return try await promotePendingSession(
            pending,
            observed: pendingRead.data,
            over: primaryRead.data,
            knownGen: knownGen,
            context: context
        )
    }

    private func promotePendingSession(
        _ pending: Session,
        observed: Data?,
        over originalPrimary: Data?,
        knownGen: UInt64?,
        context: SessionPromotionContext
    ) async throws -> PendingReconcileResult {
        let did = context.did
        let pendingKey = makeKey("session.pending", did: did)
        LogManager.logInfo("Promoting pending session to primary for DID: \(LogManager.logDID(did))")
        guard let data = try? encoder.encode(pending), let observed else {
            sessionCache.removeValue(forKey: did)
            return .resolved(session: pending, outcome: .notFound)
        }
        switch try await publishFallbackSession(
            data, from: pendingKey, holding: observed, over: originalPrimary, for: did
        ) {
        case let .superseded(current):
            sessionCache.removeValue(forKey: did)
            return .resolved(session: decodeSession(current), outcome: .superseded)
        case let .stored(storedVersion):
            let discarded = await discardSessionCopy(pendingKey, holding: observed)
            if discarded {
                clearPendingGenerationIfUnchanged(pKey: context.pKey, knownGen: knownGen)
                checkedPendingDIDs.insert(did)
            } else {
                checkedPendingDIDs.remove(did)
            }
            commitPromotedSessionCache(pending, context: context, expectedVersion: storedVersion, canCache: discarded)
            return .resolved(session: pending, outcome: .promotedFallback)
        case .writeFailed:
            sessionCache.removeValue(forKey: did)
            let token = AccountMutationHub.shared.nextEpoch()
            Self.pendingSessionState.withLock { state in
                if state.knownGenerations[context.pKey] == nil {
                    state.knownGenerations[context.pKey] = token
                }
            }
            return .resolved(session: pending, outcome: .notFound)
        }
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
    ) async throws -> (session: Session?, outcome: SessionLoadOutcome) {
        let gateLease = await Self.sessionCommitCoordinator.gate(for: scopeKey(for: did)).acquireLease()
        defer { gateLease.keepAlive() }

        let context = makeSessionPromotionContext(for: did)
        let key = context.key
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
            return (primary, .primary)
        }

        let tempRead = await readSessionCopy(tempKey, for: did)
        if let error = tempRead.error { readErrors.append(error) }
        let backupRead = await readSessionCopy(backupKey, for: did)
        if let error = backupRead.error { readErrors.append(error) }

        let candidates = [
            decodeSession(tempRead.data).flatMap { session in
                tempRead.data.map { FallbackCopy(session: session, bytes: $0, key: tempKey, label: "temporary") }
            },
            decodeSession(backupRead.data).flatMap { session in
                backupRead.data.map { FallbackCopy(session: session, bytes: $0, key: backupKey, label: "backup") }
            },
        ]
        .compactMap { $0 }
        .sorted { $0.session.createdAt > $1.session.createdAt }

        guard let candidate = candidates.first else {
            if let firstError = readErrors.first {
                LogManager.logError(
                    "KeychainStorage - No session copy could be read for DID: \(LogManager.logDID(did)) (\(readErrors.count) read failure(s)); reporting the read error instead of absence"
                )
                throw firstError
            }
            return (nil, .notFound)
        }

        return try await promoteRecoveredFallback(
            candidate, over: primaryRead.data, canCache: readErrors.isEmpty, context: context
        )
    }

    private func promoteRecoveredFallback(
        _ candidate: FallbackCopy,
        over originalPrimary: Data?,
        canCache: Bool,
        context: SessionPromotionContext
    ) async throws -> (session: Session?, outcome: SessionLoadOutcome) {
        let recovered = candidate.session
        let did = context.did
        LogManager.logInfo(
            "Session recovered from \(candidate.label) location for DID: \(LogManager.logDID(did))"
        )
        guard let data = try? encoder.encode(recovered) else {
            sessionCache.removeValue(forKey: did)
            return (recovered, .notFound)
        }
        switch try await publishFallbackSession(
            data, from: candidate.key, holding: candidate.bytes, over: originalPrimary, for: did
        ) {
        case let .superseded(current):
            sessionCache.removeValue(forKey: did)
            return (decodeSession(current), .superseded)
        case let .stored(storedVersion):
            _ = await discardSessionCopy(candidate.key, holding: candidate.bytes)
            commitPromotedSessionCache(recovered, context: context, expectedVersion: storedVersion, canCache: canCache)
            return (recovered, .promotedFallback)
        case .writeFailed:
            sessionCache.removeValue(forKey: did)
            return (recovered, .notFound)
        }
    }

    /// Writes a fallback copy (pending, temporary or backup) to the primary session
    /// off the Swift cooperative thread pool while the caller holds the per-account gate.
    ///
    /// The reads that chose the copy suspend, so a sign-in or sign-out can finish in
    /// between. The write happens only if the primary still holds what the caller read
    /// and the fallback copy still exists unchanged.
    private func publishFallbackSession(
        _ data: Data,
        from sourceKey: String,
        holding observed: Data,
        over original: Data?,
        for did: String
    ) async throws -> FallbackPublication {
        let key = makeKey("session", did: did)
        let backend = credentialBackend
        let ns = namespace
        let group = accessGroup
        return try await backend.offload {
            let current = try Self.authoritativeSessionData(
                key,
                backend: backend,
                namespace: ns,
                accessGroup: group
            )
            guard current == original else { return .superseded(current) }
            // Replaced means a writer saved again. Gone leaves whatever the primary holds,
            // which after a sign-out is nothing.
            let source = try Self.authoritativeSessionData(
                sourceKey,
                backend: backend,
                namespace: ns,
                accessGroup: group
            )
            guard source == observed else { return .superseded(source ?? current) }
            do {
                let storedVersion = try backend.storeWithCacheVersion(
                    key: key, value: data, namespace: ns, accessGroup: group
                )
                return .stored(storedVersion)
            } catch {
                return .writeFailed
            }
        }
    }

    /// Deletes a fallback copy only while it still holds `observed`. A post-refresh
    /// save can replace the pending copy while a read is suspended, and that copy may
    /// hold the only usable refresh token.
    /// - Returns: False when the copy was replaced or could not be re-read.
    private func discardSessionCopy(_ copyKey: String, holding observed: Data) async -> Bool {
        let backend = credentialBackend
        let ns = namespace
        let group = accessGroup
        do {
            return try await backend.offload {
                do {
                    let stored = try Self.authoritativeSessionData(
                        copyKey,
                        backend: backend,
                        namespace: ns,
                        accessGroup: group
                    )
                    if let stored, stored != observed {
                        return false
                    }
                } catch {
                    return false
                }
                try? backend.delete(key: copyKey, namespace: ns, accessGroup: group)
                return true
            }
        } catch {
            return false
        }
    }

    /// Reads a session copy from storage rather than the cache; nil means proven absent.
    private static func authoritativeSessionData(
        _ copyKey: String,
        backend: CredentialStorageBackend,
        namespace: String,
        accessGroup: String?
    ) throws -> Data? {
        do {
            return try backend.retrieve(
                key: copyKey,
                namespace: namespace,
                accessGroup: accessGroup,
                bypassCache: true
            )
        } catch {
            if KeychainManager.isItemNotFound(error) { return nil }
            throw error
        }
    }

    func deleteSessionLocked(for did: String) async throws {
        let scopeDID = accountScopeDID(for: did)
        sessionCache.removeValue(forKey: did)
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

    func cleanupTemporaryFiles(forDID did: String, includingSessions: Bool = true) async {
        let tempKeyPrefixes = includingSessions
            ? ["session.temp", "account.temp", "session.backup", "account.backup"]
            : ["account.temp", "account.backup"]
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

    /// True only when the primary session reads back from storage and decodes for `did`.
    /// A failed read counts as false, so the fallback copies survive for a later startup.
    private func hasUsablePrimarySession(for did: String) async -> Bool {
        let primary = await readSessionCopy(makeKey("session", did: did), for: did, bypassCache: true)
        guard primary.error == nil, let session = decodeSession(primary.data) else { return false }
        return session.did == did && !session.accessToken.isEmpty
    }
}
