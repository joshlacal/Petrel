import Foundation

extension KeychainStorage {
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
