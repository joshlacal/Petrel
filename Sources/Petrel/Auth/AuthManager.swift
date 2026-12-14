//
//  AuthManager.swift
//  Petrel
//
//  Coordinator class that manages authentication strategies and provides
//  factory methods to create the appropriate strategy based on configuration.
//

import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Coordinator class that manages authentication strategies.
/// Holds a reference to the active strategy and forwards all AuthStrategy methods to it.
actor AuthManager: AuthStrategy, AuthContinuityProviding {
    // MARK: - Types

    /// Authentication mode determining which strategy to use.
    enum Mode: Equatable {
        /// Legacy password-based authentication (App Passwords).
        case legacy
        /// Public OAuth for mobile/native apps (PAR + PKCE + DPoP).
        case publicOAuth
        /// Confidential gateway authentication through the app's own gateway.
        case gateway(GatewayConfiguration)
        /// Client Assertion Backend — DPoP-bound client assertions for confidential browser-based apps.
        case cab(backendURL: URL)
    }

    /// Error types specific to AuthManager.
    enum ManagerError: Error, LocalizedError {
        case strategyCreationFailed

        var errorDescription: String? {
            switch self {
            case .strategyCreationFailed:
                return "Failed to create authentication strategy"
            }
        }
    }

    // MARK: - Properties

    private var activeStrategy: AuthStrategy
    private let storage: KeychainStorage
    private let accountManager: AccountManaging
    private let networkService: NetworkService
    private let oauthConfig: OAuthConfig
    private let didResolver: DIDResolving
    private let accountSelectionMode: AccountSelectionMode
    private var authContinuity: AuthContinuityState
    private var authContinuityObserver: (@Sendable () async -> Void)?
    private var pendingAuthContinuityMutations = 0
    private var pendingStorageMutationTickets: Set<UUID> = []

    /// The current authentication mode.
    private(set) var currentMode: Mode

    // MARK: - Initialization

    /// Creates an AuthManager with the specified mode and dependencies.
    /// - Parameters:
    ///   - mode: The authentication mode to use.
    ///   - storage: Keychain storage for persisting credentials.
    ///   - accountManager: Manager for account state.
    ///   - networkService: Network service for API calls.
    ///   - oauthConfig: OAuth configuration for public OAuth flow.
    ///   - didResolver: Resolver for DID and handle lookups.
    /// - Throws: An error if the strategy for `mode` cannot be created.
    init(
        mode: Mode,
        storage: KeychainStorage,
        accountManager: AccountManaging,
        networkService: NetworkService,
        oauthConfig: OAuthConfig,
        didResolver: DIDResolving,
        accountSelectionMode: AccountSelectionMode = .persisted
    ) throws {
        self.storage = storage
        self.accountManager = accountManager
        self.networkService = networkService
        self.oauthConfig = oauthConfig
        self.didResolver = didResolver
        self.accountSelectionMode = accountSelectionMode
        currentMode = mode
        authContinuity = AuthContinuityState(mode: mode.authMode)

        activeStrategy = try Self.createStrategy(
            mode: mode,
            storage: storage,
            accountManager: accountManager,
            networkService: networkService,
            oauthConfig: oauthConfig,
            didResolver: didResolver
        )
        networkService.setAddressPolicyExemptHosts(mode.addressPolicyExemptHosts)

        // Removing an account must end its session at the authorization server,
        // not only forget it locally.
        accountManager.setAccountRemovalHandler { [weak self] did in
            await self?.revokeSession(for: did)
        }
    }

    // MARK: - Mode Switching

    /// Switches to a different authentication mode.
    /// - Parameter mode: The new authentication mode.
    /// - Throws: An error if the strategy for `mode` cannot be created.
    func switchMode(_ mode: Mode) async throws {
        guard mode != currentMode else { return }

        // Invalidate before cancelling the old strategy because cancellation is
        // an actor suspension point and must not leave stale work authorized.
        await beginAuthContinuityMutation()
        defer { endAuthContinuityMutation() }

        // Cancel any ongoing OAuth flow before switching
        await activeStrategy.cancelOAuthFlow()

        let newStrategy = try Self.createStrategy(
            mode: mode,
            storage: storage,
            accountManager: accountManager,
            networkService: networkService,
            oauthConfig: oauthConfig,
            didResolver: didResolver
        )

        // No suspension is permitted between publishing the continuity mode and
        // the strategy that prepares requests for it. The pre-signal above has
        // already invalidated every exact transaction based on the old mode.
        authContinuity.commitMode(mode.authMode)
        activeStrategy = newStrategy
        currentMode = mode
        networkService.setAddressPolicyExemptHosts(mode.addressPolicyExemptHosts)
    }

    // MARK: - Strategy Factory

    private static func createStrategy(
        mode: Mode,
        storage: KeychainStorage,
        accountManager: AccountManaging,
        networkService: NetworkService,
        oauthConfig: OAuthConfig,
        didResolver: DIDResolving
    ) throws -> AuthStrategy {
        switch mode {
        case .legacy:
            return LegacyPasswordStrategy(
                storage: storage,
                accountManager: accountManager,
                networkService: networkService,
                didResolver: didResolver
            )

        case .publicOAuth:
            return PublicOAuthStrategy(
                storage: storage,
                accountManager: accountManager,
                networkService: networkService,
                oauthConfig: oauthConfig,
                didResolver: didResolver
            )

        case let .gateway(configuration):
            return ConfidentialGatewayStrategy(
                configuration: configuration,
                storage: storage,
                accountManager: accountManager
            )

        case let .cab(backendURL):
            return CABOAuthStrategy(
                backendURL: backendURL,
                storage: storage,
                accountManager: accountManager,
                networkService: networkService,
                oauthConfig: oauthConfig,
                didResolver: didResolver
            )
        }
    }

    // MARK: - AuthStrategy Forwarding

    func startOAuthFlow(
        identifier: String?,
        bskyAppViewDID: String?,
        bskyChatDID: String?
    ) async throws -> URL {
        try await activeStrategy.startOAuthFlow(
            identifier: identifier,
            bskyAppViewDID: bskyAppViewDID,
            bskyChatDID: bskyChatDID
        )
    }

    func startOAuthFlowWithState(
        identifier: String? = nil,
        bskyAppViewDID: String? = nil,
        bskyChatDID: String? = nil
    ) async throws -> (url: URL, state: String) {
        try await activeStrategy.startOAuthFlowWithState(
            identifier: identifier,
            bskyAppViewDID: bskyAppViewDID,
            bskyChatDID: bskyChatDID
        )
    }

    /// Starts an OAuth flow from an account identifier or a server, optionally
    /// requesting a scope other than the configured one. Only OAuth strategies
    /// that talk to the authorization server directly support this.
    func startOAuthFlow(
        target: OAuthFlowTarget,
        scope: String?,
        bskyAppViewDID: String? = nil,
        bskyChatDID: String? = nil
    ) async throws -> (url: URL, state: String) {
        guard let strategy = activeStrategy as? any OAuthCoreBackedStrategy else {
            throw OAuthConfigurationError.unsupportedByAuthMode
        }
        return try await strategy.startOAuthFlow(
            target: target,
            scope: scope,
            bskyAppViewDID: bskyAppViewDID,
            bskyChatDID: bskyChatDID
        )
    }

    /// Revokes `did`'s session at its authorization server or gateway, leaving local
    /// state untouched.
    /// - Returns: `true` only when the server confirmed the revocation; `false`
    ///   when no revocable session exists or the server did not confirm.
    @discardableResult
    func revokeSession(for did: String) async -> Bool {
        if let strategy = activeStrategy as? any OAuthCoreBackedStrategy {
            return await strategy.revokeSession(for: did)
        }
        if let strategy = activeStrategy as? LegacyPasswordStrategy {
            return await strategy.revokeSession(for: did)
        }
        if let strategy = activeStrategy as? ConfidentialGatewayStrategy {
            return await strategy.revokeSession(for: did)
        }
        return false
    }

    /// Signs in with an app password and an optional emailed auth-factor token.
    /// Only the app-password strategy supports this.
    func loginWithPassword(
        identifier: String,
        password: String,
        authFactorToken: String?,
        bskyAppViewDID: String?,
        bskyChatDID: String?
    ) async throws -> (did: String, handle: String?, pdsURL: URL) {
        guard let strategy = activeStrategy as? LegacyPasswordStrategy else {
            throw OAuthConfigurationError.unsupportedByAuthMode
        }
        return try await strategy.loginWithPassword(
            identifier: identifier,
            password: password,
            authFactorToken: authFactorToken,
            bskyAppViewDID: bskyAppViewDID,
            bskyChatDID: bskyChatDID
        )
    }

    /// The hosting status the account's server reported when its app-password
    /// session was created or last refreshed, if this strategy tracks one.
    func lastKnownAccountStatus(for did: String) async -> AccountStatus? {
        guard let strategy = activeStrategy as? LegacyPasswordStrategy else { return nil }
        return await strategy.lastKnownAccountStatus(for: did)
    }

    /// Whether the active strategy runs the OAuth flow against the authorization
    /// server itself (public, confidential or CAB), as opposed to app-password
    /// or gateway sessions.
    var supportsDirectOAuth: Bool {
        activeStrategy is any OAuthCoreBackedStrategy
    }

    /// Whether the Authorization Server for `did` (or the current account) advertises
    /// optional ATProto OAuth device-delegation support.
    func supportsDeviceDelegation(for did: String? = nil) async -> Bool {
        guard let strategy = activeStrategy as? any OAuthCoreBackedStrategy else {
            return false
        }
        return await strategy.supportsDeviceDelegation(for: did)
    }

    /// Requests a single-use delegated authorization code bound to `jkt` from the
    /// Authorization Server using the active DPoP-bound OAuth session.
    func requestDeviceDelegation(
        jkt: String,
        scope: String? = nil,
        clientId: String? = nil,
        deviceLabel: String? = nil,
        for did: String? = nil
    ) async throws -> DeviceDelegationResponse {
        guard let strategy = activeStrategy as? any OAuthCoreBackedStrategy else {
            throw OAuthConfigurationError.unsupportedByAuthMode
        }
        return try await strategy.requestDeviceDelegation(
            jkt: jkt,
            scope: scope,
            clientId: clientId,
            deviceLabel: deviceLabel,
            for: did
        )
    }

    /// Redeems a single-use delegated authorization code at the Authorization Server
    /// using the pre-generated `dpopKey` and persists the resulting independent session.
    func redeemDeviceDelegation(
        code: String,
        issuer: String,
        tokenEndpoint: String? = nil,
        dpopKey: DeviceDelegationDPoPKey,
        clientId: String? = nil,
        expectedDID: String? = nil,
        bskyAppViewDID: String? = nil,
        bskyChatDID: String? = nil
    ) async throws -> (did: String, handle: String?, pdsURL: URL) {
        guard let strategy = activeStrategy as? any OAuthCoreBackedStrategy else {
            throw OAuthConfigurationError.unsupportedByAuthMode
        }
        return try await strategy.redeemDeviceDelegation(
            code: code,
            issuer: issuer,
            tokenEndpoint: tokenEndpoint,
            dpopKey: dpopKey,
            clientId: clientId,
            expectedDID: expectedDID,
            bskyAppViewDID: bskyAppViewDID,
            bskyChatDID: bskyChatDID
        )
    }

    /// Switches the OAuth client to confidential-client authentication with
    /// assertions signed in process (`private_key_jwt`).
    func useClientAssertionSigner(_ signer: any OAuthClientAssertionSigner) async throws {
        guard currentMode == .publicOAuth else {
            throw OAuthConfigurationError.unsupportedByAuthMode
        }
        await activeStrategy.cancelOAuthFlow()
        activeStrategy = PublicOAuthStrategy(
            storage: storage,
            accountManager: accountManager,
            networkService: networkService,
            oauthConfig: oauthConfig,
            didResolver: didResolver,
            clientAssertionSigner: signer
        )
    }

    func startOAuthFlowForSignUp(
        pdsURL: URL?,
        bskyAppViewDID: String?,
        bskyChatDID: String?
    ) async throws -> URL {
        try await activeStrategy.startOAuthFlowForSignUp(
            pdsURL: pdsURL,
            bskyAppViewDID: bskyAppViewDID,
            bskyChatDID: bskyChatDID
        )
    }

    func handleOAuthCallback(url: URL) async throws -> (did: String, handle: String?, pdsURL: URL) {
        let tracksGatewayContinuity = currentMode.isGateway
        if tracksGatewayContinuity {
            // The callback may install or replace an opaque gateway session.
            // Invalidate before the strategy performs its first await.
            await beginAuthContinuityMutation()
        }
        defer {
            if tracksGatewayContinuity {
                endAuthContinuityMutation()
            }
        }
        return try await activeStrategy.handleOAuthCallback(url: url)
    }

    #if DEBUG && canImport(Network) && canImport(Security)
        func adoptFixtureGatewaySession(_ session: String) async throws -> (did: String, handle: String?, pdsURL: URL) {
            guard currentMode.isGateway, let gateway = activeStrategy as? ConfidentialGatewayStrategy else {
                throw AuthError.invalidOAuthConfiguration
            }
            await beginAuthContinuityMutation()
            defer { endAuthContinuityMutation() }
            return try await gateway.adoptFixtureGatewaySession(session)
        }
    #endif

    func loginWithPassword(
        identifier: String,
        password: String,
        bskyAppViewDID: String?,
        bskyChatDID: String?
    ) async throws -> (did: String, handle: String?, pdsURL: URL) {
        try await activeStrategy.loginWithPassword(
            identifier: identifier,
            password: password,
            bskyAppViewDID: bskyAppViewDID,
            bskyChatDID: bskyChatDID
        )
    }

    func logout() async throws {
        await beginAuthContinuityMutation()
        defer { endAuthContinuityMutation() }
        try await activeStrategy.logout()
    }

    func logout(did: String) async throws {
        await beginAuthContinuityMutation()
        defer { endAuthContinuityMutation() }
        if let gatewayStrategy = activeStrategy as? ConfidentialGatewayStrategy {
            try await gatewayStrategy.logout(did: did)
            return
        }
        guard await accountManager.getCurrentAccount()?.did == did else {
            throw OAuthConfigurationError.unsupportedByAuthMode
        }
        if let oauthStrategy = activeStrategy as? any OAuthCoreBackedStrategy {
            try await oauthStrategy.logout(did: did)
            return
        }
        if let legacyStrategy = activeStrategy as? LegacyPasswordStrategy {
            try await legacyStrategy.logout(did: did)
            return
        }
        throw OAuthConfigurationError.unsupportedByAuthMode
    }

    func cancelOAuthFlow() async {
        await activeStrategy.cancelOAuthFlow()
    }

    func tokensExist() async -> Bool {
        await activeStrategy.tokensExist()
    }

    func setProgressDelegate(_ delegate: AuthProgressDelegate?) async {
        await activeStrategy.setProgressDelegate(delegate)
    }

    func setFailureDelegate(_ delegate: AuthFailureDelegate?) async {
        await activeStrategy.setFailureDelegate(delegate)
    }

    func attemptRecoveryFromServerFailures(for did: String?) async throws {
        try await activeStrategy.attemptRecoveryFromServerFailures(for: did)
    }

    func startGatewayScopeUpgrade(
        requesting: Set<String>,
        for expectedDID: String,
        callbackURL: URL? = nil
    ) async throws -> URL {
        try await activeStrategy.startGatewayScopeUpgrade(
            requesting: requesting,
            for: expectedDID,
            callbackURL: callbackURL
        )
    }

    func completeGatewayScopeUpgrade(
        callbackURL: URL,
        for expectedDID: String
    ) async throws -> Set<String> {
        return try await activeStrategy.completeGatewayScopeUpgrade(
            callbackURL: callbackURL,
            for: expectedDID
        )
    }

    func fetchGrantedScopes(for did: String?) async throws -> Set<String> {
        try await activeStrategy.fetchGrantedScopes(for: did)
    }

    /// Returns the exact OAuth scopes granted to an account, read from its
    /// persisted session. Empty for unknown DIDs, legacy password sessions,
    /// and gateway-mode accounts (the gateway holds the tokens server-side).
    /// - Parameter did: The account DID, or `nil` for the active account.
    func grantedScopes(for did: String?) async -> Set<String> {
        let targetDID: String?
        if let did {
            targetDID = did
        } else {
            targetDID = await accountManager.getCurrentAccount()?.did
        }

        guard let targetDID,
              let session = try? await storage.getSession(for: targetDID)
        else {
            return []
        }
        return session.grantedScopes
    }

    // MARK: - AuthenticationProvider Forwarding

    func currentAuthenticatedAccountDID() async -> String? {
        await accountManager.getCurrentAccount()?.did
    }

    func prepareAuthenticatedRequest(_ request: URLRequest) async throws -> URLRequest {
        try await activeStrategy.prepareAuthenticatedRequest(request)
    }

    func prepareAuthenticatedRequestWithContext(_ request: URLRequest) async throws -> (URLRequest, AuthContext) {
        try await activeStrategy.prepareAuthenticatedRequestWithContext(request)
    }

    func refreshTokenIfNeeded() async throws -> TokenRefreshResult {
        try await activeStrategy.refreshTokenIfNeeded()
    }

    func handleUnauthorizedResponse(
        _ response: HTTPURLResponse,
        data: Data,
        for request: URLRequest
    ) async throws -> (Data, HTTPURLResponse) {
        // Actual credential mutations notify continuity through KeychainStorage.
        // A stale response must not invalidate the currently selected identity.
        return try await activeStrategy.handleUnauthorizedResponse(response, data: data, for: request)
    }

    func handleUnauthorizedResponse(
        _ response: HTTPURLResponse, data: Data, for request: URLRequest, context: AuthContext?
    ) async throws -> (Data, HTTPURLResponse) {
        try await activeStrategy.handleUnauthorizedResponse(response, data: data, for: request, context: context)
    }

    func isCurrentGatewaySessionFailure(_ context: GatewaySessionFailureContext) async -> Bool {
        guard currentMode.isGateway else { return false }
        return await storage.isCurrentGatewaySessionFailure(context)
    }

    func withCurrentGatewaySessionFailure(
        _ context: GatewaySessionFailureContext,
        perform: @MainActor @Sendable () -> Void
    ) async -> Bool {
        guard currentMode.isGateway else { return false }
        return await storage.withCurrentGatewaySessionFailure(context, perform: perform)
    }

    func updateDPoPNonce(for url: URL, from headers: [String: String], did: String?, jkt: String?) async {
        await activeStrategy.updateDPoPNonce(for: url, from: headers, did: did, jkt: jkt)
    }

    // MARK: - Authentication Continuity

    func installAuthContinuityObserver(_ observer: @escaping @Sendable () async -> Void) async {
        authContinuityObserver = observer
        await storage.setAuthContinuityObserver { [weak self] event in
            await self?.handleAuthContinuityStorageMutation(event)
        }
    }

    private func beginAuthContinuityMutation() async {
        pendingAuthContinuityMutations += 1
        await notifyAuthContinuityMutation()
        authContinuity.invalidate()
    }

    private func endAuthContinuityMutation() {
        precondition(pendingAuthContinuityMutations > 0)
        pendingAuthContinuityMutations -= 1
    }

    private func notifyAuthContinuityMutation() async {
        await authContinuityObserver?()
    }

    func handleAuthContinuityStorageMutation(_ event: AuthContinuityStorageMutationEvent) async {
        switch event {
        case let .willMutate(ticket):
            guard pendingStorageMutationTickets.insert(ticket).inserted else { return }
            await beginAuthContinuityMutation()
        case let .didMutate(ticket):
            guard pendingStorageMutationTickets.remove(ticket) != nil else {
                // This observer may have joined the mutation hub after the
                // matching willMutate event. Conservatively invalidate without
                // clearing any other in-flight ticket.
                await beginAuthContinuityMutation()
                endAuthContinuityMutation()
                return
            }
            await notifyAuthContinuityMutation()
            authContinuity.invalidate()
            endAuthContinuityMutation()
        }
    }

    func authContinuitySnapshot() async -> AuthContinuitySnapshot {
        switch await authContinuityProviderSnapshot() {
        case let .stable(snapshot): snapshot
        case let .mutationPending(mode): AuthContinuitySnapshot(did: nil, mode: mode, generation: .max)
        }
    }

    func authContinuityProviderSnapshot() async -> AuthContinuityProviderSnapshot {
        while true {
            guard pendingAuthContinuityMutations == 0 else {
                return .mutationPending(mode: authContinuity.mode)
            }
            let generation = authContinuity.generation
            let mode = authContinuity.mode
            let exhausted = authContinuity.isExhausted

            guard mode.isGateway, !exhausted else {
                return .stable(authContinuity.snapshot)
            }

            // Use the pinned DID directly in pinned mode; otherwise use the
            // versioned persistent selector rather than AccountManager's
            // separately cached DID. KeychainStorage encloses selector and
            // gateway-session mutations in NetworkService revision signals.
            let did: String?
            let session: String?
            do {
                switch accountSelectionMode {
                case let .pinned(pinnedDID):
                    did = pinnedDID
                case .persisted:
                    did = try await storage.getCurrentDID()
                }
                if let did, !did.isEmpty {
                    session = try await storage.getGatewaySession(for: did)
                } else {
                    session = nil
                }
            } catch {
                // A keychain read failure is not evidence of a signed-out user.
                // Observing it as "no identity" invalidates continuity durably (and
                // can exhaust it), so leave the state untouched and report what is
                // already known.
                LogManager.logError(
                    "AuthManager - Could not read the gateway identity (\(error)); leaving auth-continuity state untouched"
                )
                return .stable(authContinuity.snapshot)
            }

            // Calls above can re-enter this actor. Retry rather than combining
            // observations from two authentication generations or modes.
            guard authContinuity.generation == generation,
                  authContinuity.mode == mode,
                  authContinuity.isExhausted == exhausted,
                  pendingAuthContinuityMutations == 0
            else {
                continue
            }

            let identity: GatewayAuthIdentity? = if let did, !did.isEmpty, let session {
                GatewayAuthIdentity(did: did, session: session)
            } else {
                nil
            }
            if authContinuity.wouldChangeWhenObservingGatewayIdentity(identity) {
                pendingAuthContinuityMutations += 1
                await notifyAuthContinuityMutation()
                guard authContinuity.generation == generation,
                      authContinuity.mode == mode,
                      authContinuity.isExhausted == exhausted
                else {
                    endAuthContinuityMutation()
                    continue
                }
                authContinuity.observeGatewayIdentity(identity)
                endAuthContinuityMutation()
                return .stable(authContinuity.snapshot)
            }
            authContinuity.observeGatewayIdentity(identity)
            return .stable(authContinuity.snapshot)
        }
    }
}

private extension AuthManager.Mode {
    var authMode: AuthMode {
        switch self {
        case .legacy:
            .legacy
        case .publicOAuth:
            .publicOAuth
        case let .gateway(configuration):
            .gateway(configuration)
        case let .cab(backendURL):
            .cab(backendURL: backendURL)
        }
    }
}

extension AuthManager.Mode {
    /// The hosts the network service exempts from the private/reserved address policy in this
    /// mode: the configured gateway's host in gateway mode, none in any other mode, where
    /// requests go to hosts that come from identity resolution.
    var addressPolicyExemptHosts: Set<String> {
        if case let .gateway(configuration) = self {
            return configuration.addressPolicyExemptHosts
        }
        return []
    }

    /// Whether this is gateway mode, whatever its configuration.
    var isGateway: Bool {
        if case .gateway = self {
            return true
        }
        return false
    }
}
