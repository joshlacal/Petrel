package blue.catbird.petrel.auth.oauth

import blue.catbird.petrel.auth.OAuthConfig
import blue.catbird.petrel.auth.dpop.DpopKeyStore
import blue.catbird.petrel.auth.dpop.InMemoryDpopKeyStore
import blue.catbird.petrel.auth.token.TokenRefreshResult
import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.client.AuthMode
import blue.catbird.petrel.network.DirectOAuthSession
import blue.catbird.petrel.network.NetworkOrigin
import blue.catbird.petrel.network.NetworkService
import io.ktor.client.HttpClient
import java.time.Instant

enum class SessionState {
    Active,
    Expired,
    Invalid,
    None,
}

/**
 * High-level AT Protocol OAuth 2.1 service managing session state, PKCE + PAR + DPoP + CAB sign-in,
 * callback verification, single-flight token refresh, and revocation.
 *
 * Backs the generated [ATProtoClient] authentication methods with [OAuthClient].
 */
class AuthenticationService(
    private val baseUrl: String,
    config: OAuthConfig? = null,
    private var storage: OAuthSessionStorage = InMemoryOAuthSessionStorage(),
    private var keyStore: DpopKeyStore = InMemoryDpopKeyStore(),
    private var identityResolver: OAuthIdentityResolver? = null,
    private var networkService: NetworkService? = null,
    private var httpClient: HttpClient? = null,
    private var clockEpochSeconds: () -> Long = { Instant.now().epochSecond },
) {
    constructor(baseUrl: String) : this(
        baseUrl = baseUrl,
        config = null,
    )

    @Volatile private var sessionState: SessionState = SessionState.None
    @Volatile private var activeDid: String? = null
    @Volatile private var configuredClient: OAuthClient? = config?.let { buildClient(it) }

    val oauthClient: OAuthClient
        get() = configuredClient ?: run {
            val fallback = OAuthConfig.loopback(port = 53124, path = "/callback")
            buildClient(fallback).also { configuredClient = it }
        }

    fun configure(
        config: OAuthConfig,
        storage: OAuthSessionStorage = this.storage,
        keyStore: DpopKeyStore = this.keyStore,
        identityResolver: OAuthIdentityResolver? = this.identityResolver,
        networkService: NetworkService? = this.networkService,
        httpClient: HttpClient? = this.httpClient,
        clockEpochSeconds: () -> Long = this.clockEpochSeconds,
    ): OAuthClient {
        close()
        this.storage = storage
        this.keyStore = keyStore
        this.identityResolver = identityResolver
        this.networkService = networkService
        this.httpClient = httpClient
        this.clockEpochSeconds = clockEpochSeconds
        return buildClient(config).also { configuredClient = it }
    }

    private fun buildClient(cfg: OAuthConfig): OAuthClient {
        return OAuthClient(
            config = cfg,
            storage = storage,
            keyStore = keyStore,
            identityResolver = identityResolver,
            httpClient = httpClient,
            clockEpochSeconds = clockEpochSeconds,
        )
    }

    fun getSessionState(): SessionState = sessionState

    fun getActiveDid(): String? = activeDid

    /**
     * Restores the current account from storage and synchronizes [NetworkService].
     */
    suspend fun restoreSession(): Boolean = restoreSession(null)

    /** Restores [did], or the current account when [did] is null. */
    suspend fun restoreSession(did: String?): Boolean {
        val targetDid = did ?: storage.getCurrentDid() ?: return false
        val record = oauthClient.getSessionRecord(targetDid)
        if (record == null) {
            sessionState = SessionState.None
            return false
        }
        val now = clockEpochSeconds()
        if (now >= record.session.expiresAtEpochSeconds && record.session.refreshToken == null) {
            sessionState = SessionState.Expired
            return false
        }
        activeDid = record.session.did
        sessionState = SessionState.Active
        storage.saveCurrentDid(record.session.did)
        syncNetworkService(record)
        return true
    }

    /**
     * Starts an AT Protocol OAuth 2.1 authorization flow (PAR + PKCE S256 + DPoP) and returns the
     * authorization URL to open in the user's browser.
     *
     * When [pdsUrl] is supplied (or [identifier] is blank / an HTTP(S) origin), starts a server-first
     * authorization flow against that PDS or entryway (passing [identifier] as `login_hint` if non-blank).
     * Otherwise resolves [identifier] (handle or DID) to its PDS and discovers its Authorization Server.
     */
    suspend fun startOAuthFlow(identifier: String, pdsUrl: String? = null): String {
        val pending = when {
            !pdsUrl.isNullOrBlank() -> oauthClient.startAuthorizationForServer(
                serverUrl = pdsUrl,
                loginHint = identifier.takeIf { it.isNotBlank() },
            )
            identifier.startsWith("https://") || identifier.startsWith("http://") ->
                oauthClient.startAuthorizationForServer(serverUrl = identifier)
            identifier.isBlank() ->
                oauthClient.startAuthorizationForServer(serverUrl = baseUrl)
            else ->
                oauthClient.startAuthorizationForIdentifier(identifier)
        }
        return pending.authorizeUrl
    }

    /**
     * Completes an OAuth 2.1 callback URL, verifying `state`, `iss`, PKCE code exchange, and live
     * `sub -> PDS -> AS` binding. Returns `Triple(did, handle ?: "", pdsUrl)`.
     */
    suspend fun handleCallback(callbackUrl: String): Triple<String, String, String> {
        val outcome = try {
            oauthClient.completeAuthorization(callbackUrl)
        } catch (e: OAuthException) {
            if (activeDid == null) sessionState = SessionState.Invalid
            throw e
        }
        activeDid = outcome.session.did
        sessionState = SessionState.Active
        oauthClient.getSessionRecord(outcome.session.did)?.let(::syncNetworkService)
        return Triple(outcome.account.did, outcome.account.handle ?: "", outcome.account.pds)
    }

    /**
     * Adopts an externally obtained, DPoP-bound OAuth session (such as from
     * `org.atgrp.internal.provisionGroup`) and, when [setAsCurrent] is `true`, activates it on the
     * attached [NetworkService].
     */
    suspend fun adoptOAuthSession(
        did: String,
        pdsUrl: String,
        expectedIssuer: String,
        key: EphemeralDpopKey,
        tokenResponseBytes: ByteArray,
        handle: String? = null,
        authorizationServer: AuthorizationServerMetadata? = null,
        setAsCurrent: Boolean = true,
    ): AdoptedOAuthSession {
        val adopted = oauthClient.adoptOAuthSession(
            did = did,
            pdsUrl = pdsUrl,
            expectedIssuer = expectedIssuer,
            key = key,
            tokenResponseBytes = tokenResponseBytes,
            handle = handle,
            authorizationServer = authorizationServer,
            setAsCurrent = setAsCurrent,
        )
        if (setAsCurrent) {
            activeDid = adopted.session.did
            sessionState = SessionState.Active
            syncNetworkService(adopted.record)
        }
        return adopted
    }

    /**
     * Performs a single-flight token refresh for the active DID if needed (or unconditionally when [forceRefresh] is `true`).
     */
    suspend fun refreshToken(forceRefresh: Boolean = false): TokenRefreshResult? {
        val did = activeDid ?: storage.getCurrentDid() ?: return null
        return try {
            val result = oauthClient.refreshWithResult(did, force = forceRefresh)
            sessionState = SessionState.Active
            activeDid = did
            oauthClient.getSessionRecord(did)?.let(::syncNetworkService)
            result
        } catch (e: OAuthException.ExpiredSession) {
            sessionState = SessionState.Expired
            throw e
        } catch (e: OAuthException.InvalidGrant) {
            sessionState = SessionState.Invalid
            throw e
        }
    }

    /**
     * Revokes the active OAuth session upstream (best-effort) and clears local session, DPoP keys, and nonces.
     */
    suspend fun logout() {
        val did = activeDid ?: storage.getCurrentDid()
        try {
            if (did != null) {
                oauthClient.logout(did)
            }
        } finally {
            activeDid = null
            sessionState = SessionState.None
            detachNetworkSession()
        }
    }

    /**
     * Revokes the OAuth session of the account [did] upstream (best-effort) and clears its local
     * session, DPoP key and nonces, whichever account is active.
     *
     * [logout] without an argument signs out the active account, or failing that the stored
     * current one, and always detaches the active session. A host that keeps several accounts
     * and is signing out one particular account should name it: when [did] is not the active
     * account, the active session stays attached and usable. When it is, this does what
     * [logout] does. An account with no stored session causes no request.
     */
    suspend fun logout(did: String) {
        try {
            oauthClient.logout(did)
        } finally {
            if (activeDid == did) {
                activeDid = null
                sessionState = SessionState.None
                detachNetworkSession()
            }
        }
    }

    /**
     * Prepares sender-constrained `Authorization: DPoP <token>` + `DPoP: <proof>` headers for [targetUrl].
     */
    suspend fun prepareAuthenticatedHeaders(method: String, targetUrl: String): Map<String, String> {
        val did = activeDid ?: storage.getCurrentDid() ?: throw OAuthException.MissingSession()
        return oauthClient.prepareResourceHeaders(did, method, targetUrl)
    }

    private fun syncNetworkService(record: OAuthSessionRecord) {
        val ns = networkService ?: return
        ns.authenticatedDID = record.session.did
        ns.authorizedOrigin = NetworkOrigin.parse(record.account.pds)
        ns.authorizationHeader = null
        ns.directOAuthSession = DirectOAuthSession(oauthClient, record.session.did, record.account.pds)
    }

    internal fun detachNetworkSession() {
        val ns = networkService ?: return
        if (ns.directOAuthSession?.client !== configuredClient || ns.directOAuthSession == null) return
        ns.directOAuthSession = null
        ns.authenticatedDID = null
        ns.authorizationHeader = null
        ns.authorizedOrigin = NetworkOrigin.parse(ns.getBaseUrl())
    }

    fun close() {
        detachNetworkSession()
        configuredClient?.close()
        configuredClient = null
    }
}

/**
 * Configures direct AT Protocol OAuth 2.1 (`PKCE` + `PAR` + `DPoP` + `CAB`) on an [ATProtoClient]
 * and returns the wired [AuthenticationService].
 */
fun ATProtoClient.configureDirectOAuth(
    config: OAuthConfig,
    storage: OAuthSessionStorage = InMemoryOAuthSessionStorage(),
    keyStore: DpopKeyStore = InMemoryDpopKeyStore(),
    identityResolver: OAuthIdentityResolver? = null,
    httpClient: HttpClient? = null,
): AuthenticationService {
    configureOAuth(config)
    val service = authService
        ?: error("ATProtoClient.configureOAuth did not initialize authService")
    service.configure(
        config = config,
        storage = storage,
        keyStore = keyStore,
        identityResolver = identityResolver,
        networkService = networkService,
        httpClient = httpClient,
    )
    setAuthMode(AuthMode.OAuth)
    return service
}
