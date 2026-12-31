package blue.catbird.petrel.auth.gateway

import blue.catbird.petrel.network.InternalPetrelApi
import blue.catbird.petrel.network.NetworkOrigin
import blue.catbird.petrel.network.NetworkService
import blue.catbird.petrel.network.PublicNetworkHttpClient
import blue.catbird.petrel.network.RedirectNotPermittedException
import blue.catbird.petrel.network.SsrfHostPolicy
import io.ktor.client.HttpClient
import io.ktor.client.request.get
import io.ktor.client.request.header
import io.ktor.client.request.post
import io.ktor.client.request.setBody
import io.ktor.client.statement.HttpResponse
import io.ktor.client.statement.bodyAsChannel
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.URLBuilder
import io.ktor.http.Url
import io.ktor.utils.io.readBuffer
import java.net.SocketTimeoutException
import java.net.URI
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.security.SecureRandom
import java.util.Base64
import java.util.UUID
import java.util.logging.Logger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.io.readByteArray
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * Session information returned by the gateway's `GET /auth/session` endpoint.
 * Kept intentionally lenient (`handle`/`active`/`granted_scopes` optional) to survive minor
 * server-side shape changes.
 */
@Serializable
data class GatewaySessionResponse(
    val did: String,
    val handle: String? = null,
    val active: Boolean? = null,
    val granted_scopes: List<String>? = null,
)

@Serializable
private data class GatewayExchangeRequest(
    val code: String,
    val browser_nonce: String,
)

@Serializable
private data class GatewayExchangeResponse(
    val session_id: String,
)

@Serializable
private data class UpgradeStartRequest(
    val additional_scopes: List<String>,
    val browser_nonce: String,
)

@Serializable
private data class UpgradeStartResponse(
    val authorization_url: String,
)

@Serializable
private data class UpgradeExchangeRequest(
    val code: String,
    val browser_nonce: String,
)

@Serializable
private data class UpgradeExchangeResponse(
    val candidate_session_id: String,
    val did: String,
    val granted_scopes: List<String>,
)

@Serializable
private data class UpgradeCommitResponse(
    val status: String,
    val session_id: String,
    val did: String,
    val granted_scopes: List<String>,
)

@Serializable
internal data class PendingGatewayUpgradeState(
    val oldSession: String,
    val expectedDID: String,
    val requestedScopes: List<String>,
    val priorScopes: List<String>,
    val browserNonce: String,
    val callbackURL: String,
    val candidateSession: String? = null,
    val candidateGrantedScopes: List<String>? = null,
    val createdAtEpochMillis: Long? = null,
) {
    val hasCandidate: Boolean
        get() = !candidateSession.isNullOrEmpty() || !candidateGrantedScopes.isNullOrEmpty()

    val isPreCandidateExpired: Boolean
        get() {
            if (hasCandidate) return false
            val created = createdAtEpochMillis ?: return false
            return (System.currentTimeMillis() - created) > PRE_CANDIDATE_TTL_MILLIS
        }

    companion object {
        private const val PRE_CANDIDATE_TTL_MILLIS = 600_000L
    }
}

/** Failure modes for the gateway auth strategy. Mirrors Swift's `GatewayError`. */
sealed class GatewayException(message: String, cause: Throwable? = null) :
    Exception(message, cause) {
    class MissingSession : GatewayException("No gateway session found. Please log in again.")
    class InvalidCallbackUrl : GatewayException("Invalid OAuth callback URL from gateway.")
    class InvalidGatewayUrl : GatewayException("Invalid gateway URL configuration.")
    class InvalidSession : GatewayException("Gateway session is invalid.")
    class SessionExpired : GatewayException("Gateway session has expired. Please log in again.")

    /**
     * 401 surfaced from a non-gateway upstream while in gateway mode. Callers
     * should NOT treat this as a gateway session expiration.
     */
    class AuthenticationRequired : GatewayException("Authentication required.")
    class NetworkError(cause: Throwable) :
        GatewayException("Network error: ${cause.message}", cause)

    class UpgradeFailed(message: String) : GatewayException(message)
    class UpgradeTemporarilyUnavailable :
        GatewayException("Gateway scope upgrade is temporarily unavailable. Please retry.")
    class UpgradeCancelled : GatewayException("Gateway scope upgrade was cancelled.")
    class InvalidUpgradeConfiguration(
        message: String = "Invalid gateway scope upgrade configuration.",
    ) : GatewayException(message)
}

/**
 * Outcome of refresh-token check. Gateway manages refresh server-side, so the
 * only states the client can observe are "session present" (still valid) and
 * "session missing" (throws).
 */
enum class GatewayRefreshOutcome { StillValid }

/** Result of OAuth callback handling — mirrors iOS's `(did, handle, pdsURL)` tuple. */
data class GatewayCallbackResult(
    val did: String,
    val handle: String?,
    val pdsUrl: String,
)

/**
 * Authentication strategy that delegates auth to a confidential gateway (nest).
 * The gateway handles ATProto OAuth (PAR, PKCE, DPoP) and token management.
 * The client only stores a gateway session UUID and attaches it as a Bearer token.
 *
 * Faithful Kotlin port of Swift's `ConfidentialGatewayStrategy` actor, including
 * progressive `/auth/upgrade` scope elevation and interrupted-candidate recovery.
 * Thread-safe via [Mutex] — all public methods are `suspend`.
 */
@OptIn(InternalPetrelApi::class)
class ConfidentialGatewayStrategy(
    gatewayBaseUrl: String,
    callbackUrl: String,
    private val storage: GatewaySessionStorage,
    private val currentAccount: CurrentAccount,
    private val networkService: NetworkService,
    httpClient: HttpClient? = null,
    private val requestTimeoutMillis: Long = DEFAULT_GATEWAY_REQUEST_TIMEOUT_MILLIS,
    permissionCallbackUrl: String? = null,
    private val allowDevelopmentLoopback: Boolean = false,
) {
    private val logger: Logger = Logger.getLogger("ConfidentialGatewayStrategy")

    /**
     * Base URL of the gateway, e.g. `https://api.catbird.blue`. Stored as a
     * parsed ktor [Url] so we can reliably compose paths and compare hosts
     * (see [handleUnauthorizedResponse]).
     */
    private val gatewayUrl: Url = runCatching {
        validateGatewayUrl(gatewayBaseUrl, allowDevelopmentLoopback)
    }.getOrElse { throw GatewayException.InvalidGatewayUrl() }

    private val gatewayHost: String = gatewayUrl.host

    private val callback: CallbackConfiguration = validateCallbackUrl(callbackUrl)

    private val permissionCallback: CallbackConfiguration =
        validateCallbackUrl(
            permissionCallbackUrl ?: deriveDefaultPermissionCallbackUrl(callback),
        )

    /**
     * Dedicated HTTP client for gateway endpoints (`/auth/login`, `/auth/session`,
     * `/auth/logout`, `/auth/upgrade*`). Must NOT share NetworkService's XRPC client because
     * NetworkService.buildUrl hard-codes an `/xrpc/` prefix that breaks these paths.
     */
    private val http: HttpClient = httpClient?.let(PublicNetworkHttpClient::withoutRedirects)
        ?: PublicNetworkHttpClient.create(
            allowDevelopmentLoopback = allowDevelopmentLoopback,
            followRedirects = false,
            callTimeoutMillis = requestTimeoutMillis,
            json = Json {
                isLenient = true
                ignoreUnknownKeys = true
            },
        )

    /** Serializes all mutations of storage / currentAccount / networkService fields. */
    private val mutex = Mutex()

    /** Strategy lifecycle generation; invalidates stale callbacks, logouts, and account switches. */
    private var lifecycleGeneration: Long = 0L

    /** A login nonce deliberately has no persistence beyond this process. */
    private var pendingBrowserNonce: String? = null

    /** Shared lenient JSON parser — created once per strategy instance. */
    private val json: Json = Json {
        ignoreUnknownKeys = true
        isLenient = true
    }

    /** Strict JSON parser for upgrade receipts — rejects unknown keys like Swift's `StrictAnyCodingKey`. */
    private val strictJson: Json = Json {
        ignoreUnknownKeys = false
        isLenient = false
        encodeDefaults = true
    }

    /** Optional listener invoked when the gateway invalidates the session (e.g. terminal 401). */
    var onSessionInvalidated: ((did: String) -> Unit)? = null

    /**
     * Returns true when [rawUrl] targets the configured progressive scope-upgrade
     * permission callback (`scheme`, `host`, `port`, and `path`), ignoring query parameters.
     */
    fun isPermissionCallbackUrl(rawUrl: String): Boolean {
        val uri = runCatching { URI(rawUrl) }.getOrNull() ?: return false
        return matchesCallbackEndpoint(uri, permissionCallback)
    }

    // --------------------------------------------------------------------
    // AuthStrategy surface
    // --------------------------------------------------------------------

    /**
     * Build the gateway login URL with the exact configured callback and a
     * per-login nonce retained only in this strategy instance.
     */
    suspend fun startOAuthFlow(identifier: String? = null): String {
        return buildLoginUrl("identifier", identifier)
    }

    /**
     * Variant that lets the caller propose a specific PDS host for sign-up.
     */
    suspend fun startOAuthFlowForSignUp(pdsUrl: String? = null): String {
        return buildLoginUrl("pds", pdsUrl)
    }

    private suspend fun buildLoginUrl(optionalKey: String, optionalValue: String?): String {
        val nonceBytes = newSecureNonce()
        val nonce = Base64.getUrlEncoder().withoutPadding().encodeToString(nonceBytes)
        mutex.withLock {
            pendingBrowserNonce = nonce
            lifecycleGeneration++
        }
        val builder = URLBuilder(gatewayUrl).apply {
            encodedPathSegments = listOf("auth", "login")
            parameters.clear()
            parameters.append("browser_nonce", nonce)
            parameters.append("redirect_to", callback.target)
            if (optionalValue != null) {
                parameters.append(optionalKey, optionalValue)
            }
        }
        return builder.buildString()
    }

    /**
     * Redeem the single-use callback code, then hydrate the session using the
     * existing authenticated `/auth/session` endpoint.
     */
    suspend fun handleOAuthCallback(callbackUrl: String): GatewayCallbackResult {
        val code = parseCallbackCode(callbackUrl)
        // Consume before the first suspension/network boundary. A failed or
        // cancelled exchange can never retry with the same browser binding.
        val (browserNonce, capturedGeneration) = mutex.withLock {
            val nonce = pendingBrowserNonce.also { pendingBrowserNonce = null }
                ?: throw GatewayException.InvalidCallbackUrl()
            nonce to lifecycleGeneration
        }
        val sessionId = exchangeCode(code, browserNonce)

        // Fetch session details FIRST so we key the local save by the server-
        // authoritative DID.
        val info = fetchSessionFromGateway(sessionId)

        var candidateToRetire: String? = null
        mutex.withLock {
            if (capturedGeneration != lifecycleGeneration) {
                logger.warning("Gateway callback aborted: lifecycle generation changed from $capturedGeneration to $lifecycleGeneration")
                throw GatewayException.InvalidSession()
            }
            // Petrel #167: A completed interactive sign-in supersedes any scope upgrade left
            // pending for this account. Delete the pending record and retire any unpromoted
            // candidate before saving the new session so a stuck upgrade never locks out sign-in.
            candidateToRetire = consumePendingUpgradeCandidateForAbandonLocked(
                did = info.did,
                reason = "sign-in completed",
            )
            storage.saveSession(info.did, sessionId)
            currentAccount.setCurrentDid(info.did)
            // Keep NetworkService in lockstep so every subsequent XRPC call
            // attaches the right bearer.
            networkService.authorizedOrigin = NetworkOrigin.fromUrl(gatewayUrl)
            networkService.authenticatedDID = info.did
            networkService.authorizationHeader = "Bearer $sessionId"
            lifecycleGeneration++
        }
        if (candidateToRetire != null && candidateToRetire != sessionId) {
            revokeAtGateway(candidateToRetire!!)
        }
        logger.info("Gateway session established for DID ${info.did.take(20)}…")
        return GatewayCallbackResult(
            did = info.did,
            handle = info.handle,
            pdsUrl = gatewayUrl.toString(),
        )
    }

    /**
     * Best-effort server-side logout, then always clear local state for the
     * current account.
     */
    suspend fun logout() {
        logger.info("Gateway logout initiated")
        val (did, tokensToRevoke, primarySession, logoutGeneration) = mutex.withLock {
            val d = runCatching { currentAccount.getCurrentDid() }
                .onFailure { logCleanupFailure("read current account", it) }
                .getOrNull()
            val candidate = if (d != null) {
                consumePendingUpgradeCandidateBestEffortLocked(d)
            } else {
                null
            }
            val s = if (d != null) {
                runCatching { storage.getSession(d) }
                    .onFailure { logCleanupFailure("read gateway session", it) }
                    .getOrNull()
            } else {
                logger.warning("No current account set; clearing any stale local credentials")
                extractToken(networkService.authorizationHeader)
            }
            val tokens = buildList {
                if (!candidate.isNullOrEmpty()) add(candidate)
                if (!s.isNullOrEmpty() && s !in this) add(s)
            }
            lifecycleGeneration++
            LogoutSnapshot(d, tokens, s, logoutGeneration = lifecycleGeneration)
        }
        try {
            if (tokensToRevoke.isNotEmpty()) {
                for (token in tokensToRevoke) {
                    revokeAtGateway(token)
                }
            } else if (did != null) {
                logger.info("No gateway session for selected DID; clearing local state")
            }
        } finally {
            // The caller may have been cancelled (a host timeout around the
            // logout). The local cleanup must still run, and it has to wait
            // for the strategy lock, which a cancelled coroutine cannot do.
            withContext(NonCancellable) {
                clearLogoutState(did, primarySession, logoutGeneration)
            }
        }
        logger.info("Gateway logout complete")
    }

    /**
     * Best-effort server-side logout of the account [did], then always clear
     * the local state that belongs to it. Which account is current plays no
     * part in choosing the session to revoke: it is read from storage by DID.
     */
    suspend fun logout(did: String) {
        logger.info("Gateway logout initiated for a named account")
        val (tokensToRevoke, session) = mutex.withLock {
            val current = runCatching { currentAccount.getCurrentDid() }
                .onFailure { logCleanupFailure("read current account", it) }
                .getOrNull()
            val candidate = consumePendingUpgradeCandidateBestEffortLocked(did)
            val s = runCatching { storage.getSession(did) }
                .onFailure { logCleanupFailure("read gateway session", it) }
                .getOrNull()
            // Only a logout of the current or authenticated account ends the
            // lifecycle generation. Bumping it for another account would abort
            // the active account's unrelated in-flight sign-in or sign-out.
            if (current == did || networkService.authenticatedDID == did) {
                lifecycleGeneration++
            }
            val tokens = buildList {
                if (!candidate.isNullOrEmpty()) add(candidate)
                if (!s.isNullOrEmpty() && s !in this) add(s)
            }
            tokens to s
        }
        try {
            if (tokensToRevoke.isNotEmpty()) {
                for (token in tokensToRevoke) {
                    revokeAtGateway(token)
                }
            } else {
                logger.info("No gateway session for the named DID; clearing its local state")
            }
        } finally {
            withContext(NonCancellable) {
                clearNamedLogoutState(did, session)
            }
        }
        logger.info("Gateway logout complete")
    }

    // --------------------------------------------------------------------
    // Progressive Gateway Scope Upgrade (`/auth/upgrade`)
    // --------------------------------------------------------------------

    /**
     * Starts a progressive gateway OAuth scope upgrade for [expectedDid], returning the
     * authorization URL to open in a browser / Custom Tab.
     *
     * Mirrors Swift's `startGatewayScopeUpgrade(requesting:for:callbackURL:)` including
     * `Petrel#167` (`3b571145`) candidate recovery and pre-candidate supersession.
     */
    suspend fun startScopeUpgrade(
        requesting: Set<String>,
        expectedDid: String,
        callbackUrlOverride: String? = null,
    ): String {
        if (requesting.isEmpty() || requesting.size > MAX_UPGRADE_SCOPES) {
            throw GatewayException.InvalidUpgradeConfiguration()
        }
        for (scope in requesting) {
            if (scope.isEmpty() ||
                scope.length > MAX_UPGRADE_SCOPE_LENGTH ||
                scope.any { it.isWhitespace() }
            ) {
                throw GatewayException.InvalidUpgradeConfiguration()
            }
        }
        val targetCallback = if (callbackUrlOverride != null) {
            val parsedOverride = validateCallbackUrl(callbackUrlOverride)
            if (parsedOverride != permissionCallback) {
                throw GatewayException.InvalidCallbackUrl()
            }
            parsedOverride
        } else {
            permissionCallback
        }

        return mutex.withLock {
            startScopeUpgradeLocked(
                requesting = requesting,
                expectedDid = expectedDid,
                targetCallback = targetCallback,
            )
        }
    }

    private suspend fun startScopeUpgradeLocked(
        requesting: Set<String>,
        expectedDid: String,
        targetCallback: CallbackConfiguration,
    ): String {
        val currentDid = currentAccount.getCurrentDid()
        if (expectedDid.isEmpty() || currentDid != expectedDid) {
            throw GatewayException.InvalidSession()
        }

        val pendingRaw = storage.getPendingUpgradeData(expectedDid)
        if (pendingRaw != null) {
            val pendingState = decodePendingUpgradeStateOrThrow(pendingRaw)
            if (pendingState.expectedDID != expectedDid) {
                throw GatewayException.InvalidSession()
            }
            val candidateSession = pendingState.candidateSession
            val candidateGrants = pendingState.candidateGrantedScopes
            if (!candidateSession.isNullOrEmpty() && !candidateGrants.isNullOrEmpty()) {
                attemptRecoveryFromServerFailuresLocked(expectedDid)
                if (sessionAfterCandidateRecoveryLocked(
                        did = expectedDid,
                        oldSession = pendingState.oldSession,
                        candidateSession = candidateSession,
                    ) == null
                ) {
                    throw GatewayException.InvalidSession()
                }
            } else {
                // Petrel #167: Supersede unfinished pre-candidate upgrade (dismissed consent
                // sheet, killed app, or expired flow) so the user can always retry.
                storage.deletePendingUpgradeData(expectedDid)
                logger.info(
                    "startScopeUpgrade: superseded unfinished pre-candidate upgrade (expired=${pendingState.isPreCandidateExpired})",
                )
            }
        }

        val oldSession = storage.getSession(expectedDid)?.takeIf { it.isNotEmpty() }
            ?: throw GatewayException.MissingSession()
        if (parseCanonicalUuidLower(oldSession) == null) {
            throw GatewayException.InvalidSession()
        }

        val currentSessionInfo = fetchSessionFromGateway(oldSession)
        val granted = currentSessionInfo.granted_scopes
        if (currentSessionInfo.active == false ||
            currentSessionInfo.did != expectedDid ||
            granted.isNullOrEmpty() ||
            "atproto" !in granted.toSet()
        ) {
            throw GatewayException.InvalidSession()
        }
        val priorScopes = granted.sorted()
        val browserNonce = Base64.getUrlEncoder().withoutPadding().encodeToString(newSecureNonce())
        val sortedScopes = requesting.sorted()

        val response = executeGatewayPost(
            url = composeGatewayUrl("/auth/upgrade"),
            bearer = oldSession,
            origin = null,
            jsonBody = strictJson.encodeToString(
                UpgradeStartRequest.serializer(),
                UpgradeStartRequest(
                    additional_scopes = sortedScopes,
                    browser_nonce = browserNonce,
                ),
            ),
        )
        if (response.status != HttpStatusCode.OK) {
            throw mapUpgradeHttpError(response, "Upgrade request")
        }

        val bodyText = readBoundedBodyOrInvalidSession(response, MAX_UPGRADE_RESPONSE_BYTES)
        val startResponse = try {
            strictJson.decodeFromString(UpgradeStartResponse.serializer(), bodyText)
        } catch (_: Throwable) {
            throw GatewayException.InvalidSession()
        }
        validateAuthorizationRedirectUrl(startResponse.authorization_url)

        val pendingState = PendingGatewayUpgradeState(
            oldSession = oldSession,
            expectedDID = expectedDid,
            requestedScopes = sortedScopes,
            priorScopes = priorScopes,
            browserNonce = browserNonce,
            callbackURL = targetCallback.target,
            candidateSession = null,
            candidateGrantedScopes = null,
            createdAtEpochMillis = System.currentTimeMillis(),
        )
        storage.savePendingUpgradeData(
            expectedDid,
            strictJson.encodeToString(PendingGatewayUpgradeState.serializer(), pendingState),
        )
        return startResponse.authorization_url
    }

    /**
     * Completes a progressive scope upgrade after the gateway redirects back to
     * [permissionCallback] (`https://catbird.blue/oauth/permission-callback?code=...`),
     * staging the candidate session, committing it at `/auth/upgrade/commit`, and
     * atomically promoting the bearer via compare-and-swap.
     *
     * Returns the full upgraded `granted_scopes` set on success.
     */
    suspend fun completeScopeUpgrade(
        callbackUrl: String,
        expectedDid: String,
    ): Set<String> = mutex.withLock {
        completeScopeUpgradeLocked(callbackUrl = callbackUrl, expectedDid = expectedDid)
    }

    private suspend fun completeScopeUpgradeLocked(
        callbackUrl: String,
        expectedDid: String,
    ): Set<String> {
        val currentDid = currentAccount.getCurrentDid()
        if (expectedDid.isEmpty() || currentDid != expectedDid) {
            throw GatewayException.InvalidSession()
        }
        val pendingRaw = storage.getPendingUpgradeData(expectedDid)
            ?: throw GatewayException.InvalidSession()
        val pendingState = decodePendingUpgradeStateOrThrow(pendingRaw)
        if (pendingState.expectedDID != expectedDid) {
            throw GatewayException.InvalidSession()
        }
        val pendingCallback = runCatching { validateCallbackUrl(pendingState.callbackURL) }
            .getOrElse { throw GatewayException.InvalidCallbackUrl() }
        if (pendingCallback != permissionCallback) {
            throw GatewayException.InvalidCallbackUrl()
        }

        val currentSession = storage.getSession(expectedDid)?.takeIf { it.isNotEmpty() }
            ?: throw GatewayException.MissingSession()

        if (!pendingState.candidateSession.isNullOrEmpty() &&
            currentSession == pendingState.candidateSession
        ) {
            storage.deletePendingUpgradeData(expectedDid)
            return pendingState.candidateGrantedScopes.orEmpty().toSet()
        }

        if (currentSession != pendingState.oldSession) {
            throw GatewayException.InvalidSession()
        }

        if (!pendingState.candidateSession.isNullOrEmpty() &&
            pendingState.candidateGrantedScopes != null
        ) {
            return commitAndPromoteCandidateLocked(
                pendingState = pendingState,
                candidateSession = pendingState.candidateSession,
                expectedDid = expectedDid,
            )
        }

        val code = parsePermissionCallbackCodeOrCancel(
            rawUrl = callbackUrl,
            expectedDid = expectedDid,
            pendingState = pendingState,
        )
        val requiredScopes = (pendingState.priorScopes + pendingState.requestedScopes).toSet()

        val exchangeResponse = executeGatewayPost(
            url = composeGatewayUrl("/auth/upgrade/exchange"),
            bearer = pendingState.oldSession,
            origin = permissionCallback.origin,
            jsonBody = strictJson.encodeToString(
                UpgradeExchangeRequest.serializer(),
                UpgradeExchangeRequest(
                    code = code,
                    browser_nonce = pendingState.browserNonce,
                ),
            ),
        )
        if (exchangeResponse.status != HttpStatusCode.OK) {
            throw mapUpgradeHttpError(exchangeResponse, "Upgrade exchange")
        }

        val exchangeText = readBoundedBodyOrInvalidSession(exchangeResponse, MAX_UPGRADE_RESPONSE_BYTES)
        val decodedExchange = try {
            strictJson.decodeFromString(UpgradeExchangeResponse.serializer(), exchangeText)
        } catch (_: Throwable) {
            throw GatewayException.InvalidSession()
        }
        val candidateSession = parseCanonicalUuidLower(decodedExchange.candidate_session_id)
            ?: throw GatewayException.InvalidSession()
        if (decodedExchange.did != expectedDid ||
            candidateSession.isEmpty() ||
            candidateSession == pendingState.oldSession
        ) {
            throw GatewayException.InvalidSession()
        }
        val grantSet = decodedExchange.granted_scopes.toSet()
        if ("atproto" !in grantSet ||
            !GatewayScopeGrantMatching.grants(
                granted = grantSet,
                coverAll = requiredScopes,
                accountDid = expectedDid,
            )
        ) {
            throw GatewayException.InvalidSession()
        }

        val stagedPending = pendingState.copy(
            candidateSession = candidateSession,
            candidateGrantedScopes = decodedExchange.granted_scopes,
        )
        storage.savePendingUpgradeData(
            expectedDid,
            strictJson.encodeToString(PendingGatewayUpgradeState.serializer(), stagedPending),
        )

        return commitAndPromoteCandidateLocked(
            pendingState = stagedPending,
            candidateSession = candidateSession,
            expectedDid = expectedDid,
        )
    }

    /**
     * Queries authoritative `granted_scopes` for [did] (or the current account when null),
     * running mandatory staged-candidate recovery first if an interrupted upgrade exists.
     */
    suspend fun fetchGrantedScopes(did: String? = null): Set<String> {
        var expiredSessionToClear: Pair<String, String>? = null
        val scopes = mutex.withLock {
            val targetDid = did?.takeIf { it.isNotEmpty() }
                ?: currentAccount.getCurrentDid()
                ?: throw GatewayException.MissingSession()

            val recovery = recoverablePendingCandidateLocked(targetDid)
            if (recovery != null) {
                attemptRecoveryFromServerFailuresLocked(targetDid)
                if (sessionAfterCandidateRecoveryLocked(
                        did = targetDid,
                        oldSession = recovery.first.oldSession,
                        candidateSession = recovery.second,
                    ) == null
                ) {
                    throw GatewayException.InvalidSession()
                }
            }

            val session = storage.getSession(targetDid)?.takeIf { it.isNotEmpty() }
                ?: throw GatewayException.MissingSession()
            val sessionInfo = try {
                fetchSessionFromGateway(session)
            } catch (e: GatewayException.SessionExpired) {
                expiredSessionToClear = targetDid to session
                throw e
            }
            val granted = sessionInfo.granted_scopes
            if (sessionInfo.did != targetDid ||
                sessionInfo.active == false ||
                granted.isNullOrEmpty()
            ) {
                throw GatewayException.InvalidSession()
            }
            val scopeSet = granted.toSet()
            if ("atproto" !in scopeSet) {
                throw GatewayException.InvalidSession()
            }
            scopeSet
        }
        expiredSessionToClear?.let { (boundDid, boundToken) ->
            clearGatewaySessionIfMatching(boundDid, boundToken)
        }
        return scopes
    }

    /**
     * Cancels an unfinished pre-candidate scope upgrade (e.g. when the user dismisses the
     * Custom Tab). Retains any staged candidate record so mandatory recovery settles it.
     */
    suspend fun cancelScopeUpgrade(did: String? = null) = mutex.withLock {
        val targetDid = did?.takeIf { it.isNotEmpty() }
            ?: currentAccount.getCurrentDid()
            ?: return@withLock
        val pendingRaw = runCatching { storage.getPendingUpgradeData(targetDid) }.getOrNull()
            ?: return@withLock
        val pendingState = runCatching {
            strictJson.decodeFromString(PendingGatewayUpgradeState.serializer(), pendingRaw)
        }.getOrNull() ?: return@withLock
        if (pendingState.expectedDID != targetDid || pendingState.hasCandidate) {
            return@withLock
        }
        runCatching { storage.deletePendingUpgradeData(targetDid) }
        logger.info("cancelScopeUpgrade: cleared pre-candidate pending upgrade state")
    }

    /**
     * Retries committing a staged upgrade candidate, or abandons it when the gateway refuses
     * the candidate (`401`/`4xx`) while proving the old session is still active (`Petrel#167`).
     */
    suspend fun attemptRecoveryFromServerFailures(did: String? = null) = mutex.withLock {
        attemptRecoveryFromServerFailuresLocked(did)
    }

    private suspend fun attemptRecoveryFromServerFailuresLocked(did: String?) {
        val targetDid = did?.takeIf { it.isNotEmpty() }
            ?: currentAccount.getCurrentDid()
            ?: return
        val recovery = recoverablePendingCandidateLocked(targetDid) ?: return
        if (currentAccount.getCurrentDid() != targetDid) {
            throw GatewayException.InvalidSession()
        }
        val (pendingState, candidateSession) = recovery
        val currentSession = storage.getSession(targetDid)?.takeIf { it.isNotEmpty() }
            ?: throw GatewayException.MissingSession()

        if (currentSession == candidateSession) {
            storage.deletePendingUpgradeData(targetDid)
            syncNetworkServiceBearerLocked(targetDid, candidateSession)
            return
        }
        if (currentSession != pendingState.oldSession) {
            throw GatewayException.InvalidSession()
        }

        try {
            commitAndPromoteCandidateLocked(
                pendingState = pendingState,
                candidateSession = candidateSession,
                expectedDid = targetDid,
            )
        } catch (_: GatewayException.SessionExpired) {
            abandonRejectedCandidateIfOldSessionLiveLocked(
                pendingState = pendingState,
                did = targetDid,
            )
        } catch (e: GatewayException.UpgradeFailed) {
            try {
                abandonRejectedCandidateIfOldSessionLiveLocked(
                    pendingState = pendingState,
                    did = targetDid,
                )
            } catch (_: Throwable) {
                throw e
            }
        }
    }

    private suspend fun abandonRejectedCandidateIfOldSessionLiveLocked(
        pendingState: PendingGatewayUpgradeState,
        did: String,
    ) {
        val oldSessionInfo = try {
            fetchSessionFromGateway(pendingState.oldSession)
        } catch (_: Throwable) {
            logger.warning("Candidate commit refused and the old session could not be confirmed; keeping pending upgrade")
            throw GatewayException.SessionExpired()
        }
        if (oldSessionInfo.active == false || oldSessionInfo.did != did) {
            logger.warning("Candidate commit refused and the old session is no longer active; keeping pending upgrade")
            throw GatewayException.SessionExpired()
        }
        logger.info("Candidate commit refused while the old session is still active; abandoning stale upgrade")
        val candidateToRetire = consumePendingUpgradeCandidateForAbandonLocked(
            did = did,
            reason = "candidate refused by gateway",
        )
        if (candidateToRetire != null && candidateToRetire != storage.getSession(did)) {
            revokeAtGateway(candidateToRetire)
        }
    }

    private suspend fun commitAndPromoteCandidateLocked(
        pendingState: PendingGatewayUpgradeState,
        candidateSession: String,
        expectedDid: String,
    ): Set<String> {
        val requiredScopes = (pendingState.priorScopes + pendingState.requestedScopes).toSet()
        val commitResponse = executeGatewayPost(
            url = composeGatewayUrl("/auth/upgrade/commit"),
            bearer = candidateSession,
            origin = null,
            jsonBody = null,
        )
        if (commitResponse.status != HttpStatusCode.OK) {
            throw mapUpgradeHttpError(commitResponse, "Upgrade commit")
        }
        val commitText = readBoundedBodyOrInvalidSession(commitResponse, MAX_UPGRADE_RESPONSE_BYTES)
        val decodedCommit = try {
            strictJson.decodeFromString(UpgradeCommitResponse.serializer(), commitText)
        } catch (_: Throwable) {
            throw GatewayException.InvalidSession()
        }
        val committedSessionId = parseCanonicalUuidLower(decodedCommit.session_id)
            ?: throw GatewayException.InvalidSession()
        if (decodedCommit.status != "committed" ||
            committedSessionId != candidateSession ||
            decodedCommit.did != expectedDid
        ) {
            throw GatewayException.InvalidSession()
        }
        val finalGrants = decodedCommit.granted_scopes.toSet()
        if ("atproto" !in finalGrants ||
            !GatewayScopeGrantMatching.grants(
                granted = finalGrants,
                coverAll = requiredScopes,
                accountDid = expectedDid,
            )
        ) {
            throw GatewayException.InvalidSession()
        }

        // Shield CAS promotion + cleanup from parent cancellation once the server committed.
        withContext(NonCancellable) {
            val casOk = storage.compareAndSwapSession(
                did = expectedDid,
                expectedOldSession = pendingState.oldSession,
                newSession = candidateSession,
            )
            if (!casOk) {
                throw GatewayException.InvalidSession()
            }
            storage.deletePendingUpgradeData(expectedDid)
            syncNetworkServiceBearerLocked(expectedDid, candidateSession)
            lifecycleGeneration++
        }
        return finalGrants
    }

    private suspend fun syncNetworkServiceBearerLocked(did: String, sessionId: String) {
        if (currentAccount.getCurrentDid() == did) {
            networkService.authorizedOrigin = NetworkOrigin.fromUrl(gatewayUrl)
            networkService.authenticatedDID = did
            networkService.authorizationHeader = "Bearer $sessionId"
        }
    }

    private suspend fun recoverablePendingCandidateLocked(
        did: String,
    ): Pair<PendingGatewayUpgradeState, String>? {
        val pendingRaw = storage.getPendingUpgradeData(did) ?: return null
        val pendingState = decodePendingUpgradeStateOrThrow(pendingRaw)
        val candidateSession = pendingState.candidateSession
        val candidateGrants = pendingState.candidateGrantedScopes
        if (pendingState.expectedDID != did ||
            candidateSession.isNullOrEmpty() ||
            candidateGrants.isNullOrEmpty()
        ) {
            return null
        }
        return pendingState to candidateSession
    }

    private suspend fun sessionAfterCandidateRecoveryLocked(
        did: String,
        oldSession: String,
        candidateSession: String,
    ): String? {
        val session = storage.getSession(did)?.takeIf { it.isNotEmpty() } ?: return null
        if (session == candidateSession) {
            return session
        }
        if (session == oldSession && storage.getPendingUpgradeData(did) == null) {
            return session
        }
        return null
    }

    private suspend fun consumePendingUpgradeCandidateForAbandonLocked(
        did: String,
        reason: String,
    ): String? {
        val pendingRaw = storage.getPendingUpgradeData(did) ?: return null
        val candidateToRetire = runCatching {
            strictJson.decodeFromString(PendingGatewayUpgradeState.serializer(), pendingRaw)
        }.getOrNull()
            ?.takeIf { it.expectedDID == did }
            ?.candidateSession
            ?.let(::parseCanonicalUuidLower)
        storage.deletePendingUpgradeData(did)
        logger.info("Abandoned pending gateway scope upgrade ($reason)")
        return candidateToRetire
    }

    private suspend fun consumePendingUpgradeCandidateBestEffortLocked(did: String): String? {
        val pendingRaw = runCatching { storage.getPendingUpgradeData(did) }
            .onFailure { logCleanupFailure("read pending gateway upgrade", it) }
            .getOrNull() ?: return null
        val candidate = runCatching {
            strictJson.decodeFromString(PendingGatewayUpgradeState.serializer(), pendingRaw)
        }.getOrNull()
            ?.takeIf { it.expectedDID == did }
            ?.candidateSession
            ?.let(::parseCanonicalUuidLower)
        runCatching { storage.deletePendingUpgradeData(did) }
            .onFailure { logCleanupFailure("delete pending gateway upgrade", it) }
        return candidate
    }

    private fun decodePendingUpgradeStateOrThrow(raw: String): PendingGatewayUpgradeState =
        try {
            strictJson.decodeFromString(PendingGatewayUpgradeState.serializer(), raw)
        } catch (_: Throwable) {
            throw GatewayException.InvalidSession()
        }

    /** Posts `/auth/logout` for [session]. Throws only on cancellation. */
    private suspend fun revokeAtGateway(session: String) {
        val logoutUrl = composeGatewayUrl("/auth/logout")
        try {
            val response: HttpResponse = http.post(logoutUrl) {
                header("Authorization", "Bearer $session")
                header("Content-Type", "application/json")
            }
            if (response.status != HttpStatusCode.OK) {
                logger.warning("Gateway logout returned HTTP ${response.status.value}")
            }
        } catch (t: Throwable) {
            if (t is CancellationException) throw t
            // Don't fail logout if gateway is unreachable.
            logger.warning("Gateway logout request failed; clearing local state")
        }
    }

    /**
     * Returns `true` iff a gateway session exists for the current account.
     * Analogue of Swift's `tokensExist()`.
     */
    suspend fun tokensExist(): Boolean {
        val did = currentAccount.getCurrentDid() ?: return false
        return storage.getSession(did) != null
    }

    /**
     * Restores the saved gateway session for [did] and configures authenticated requests.
     * Returns the saved session ID, or null if there is no session for this account.
     */
    suspend fun restoreSession(did: String): String? = mutex.withLock {
        val sessionId = storage.getSession(did) ?: return@withLock null
        lifecycleGeneration++
        currentAccount.setCurrentDid(did)
        networkService.authorizedOrigin = NetworkOrigin.fromUrl(gatewayUrl)
        networkService.authenticatedDID = did
        networkService.authorizationHeader = "Bearer $sessionId"
        sessionId
    }

    internal val gatewayOrigin: NetworkOrigin
        get() = NetworkOrigin.fromUrl(gatewayUrl)

    /**
     * The `Authorization` header value for requests sent as [did], or null
     * when [did] has no stored session. Selects nothing: the current-account
     * pointer and the client's own authorisation stay as they are.
     */
    suspend fun authorizationHeader(did: String): String? = mutex.withLock {
        val sessionId = storage.getSession(did) ?: return@withLock null
        networkService.authorizedOrigin = gatewayOrigin
        "Bearer $sessionId"
    }

    /**
     * Query `/auth/session` on the gateway using the currently stored session id.
     * If a staged upgrade candidate exists for the current account, settles recovery first.
     * Throws [GatewayException.SessionExpired] if the session is dead on the server (401),
     * or [GatewayException.MissingSession] if no session is stored locally.
     */
    suspend fun checkSession(): GatewaySessionResponse {
        val (boundDid, boundToken) = mutex.withLock {
            val did = currentAccount.getCurrentDid()
                ?: throw GatewayException.MissingSession()
            val recovery = recoverablePendingCandidateLocked(did)
            if (recovery != null) {
                attemptRecoveryFromServerFailuresLocked(did)
                if (sessionAfterCandidateRecoveryLocked(
                        did = did,
                        oldSession = recovery.first.oldSession,
                        candidateSession = recovery.second,
                    ) == null
                ) {
                    throw GatewayException.InvalidSession()
                }
            }
            val token = storage.getSession(did)
                ?: throw GatewayException.MissingSession()
            did to token
        }
        return try {
            fetchSessionFromGateway(boundToken)
        } catch (e: GatewayException.SessionExpired) {
            clearGatewaySessionIfMatching(boundDid, boundToken)
            throw e
        }
    }

    // --------------------------------------------------------------------
    // AuthenticationProvider surface
    // --------------------------------------------------------------------

    suspend fun currentSessionId(): String {
        val did = currentAccount.getCurrentDid()
            ?: throw GatewayException.MissingSession()
        return storage.getSession(did) ?: throw GatewayException.MissingSession()
    }

    suspend fun prepareAuthenticatedHeaders(
        headers: Map<String, String> = emptyMap(),
    ): Map<String, String> {
        val sessionId = currentSessionId()
        return headers + ("Authorization" to "Bearer $sessionId")
    }

    suspend fun refreshTokenIfNeeded(): GatewayRefreshOutcome {
        val did = currentAccount.getCurrentDid()
            ?: throw GatewayException.MissingSession()
        if (storage.getSession(did) == null) {
            throw GatewayException.MissingSession()
        }
        return GatewayRefreshOutcome.StillValid
    }

    suspend fun handleUnauthorizedResponse(
        requestHost: String?,
        authorization: String?,
        responseBody: ByteArray,
    ): Nothing {
        if (requestHost != null && requestHost == gatewayHost) {
            when (val disposition = classifyUnauthorizedGatewayResponse(responseBody)) {
                is UnauthorizedDisposition.Terminal -> {
                    logger.warning(
                        "Gateway returned terminal auth error (${disposition.reason}) — evaluating local session",
                    )
                    val requestToken = extractToken(authorization)
                    if (requestToken == null) {
                        logger.warning("Terminal 401 received without request authorization — skipping session eviction")
                    } else {
                        clearMatchingGatewaySessions(requestToken)
                    }
                    throw GatewayException.SessionExpired()
                }

                is UnauthorizedDisposition.Transient -> {
                    logger.warning(
                        "Gateway returned transient 401 (${disposition.reason}) — preserving session",
                    )
                    throw GatewayException.AuthenticationRequired()
                }
            }
        }

        logger.info("Received 401 from non-gateway host: $requestHost")
        throw GatewayException.AuthenticationRequired()
    }

    // --------------------------------------------------------------------
    // Private helpers
    // --------------------------------------------------------------------

    private data class LogoutSnapshot(
        val did: String?,
        val tokensToRevoke: List<String>,
        val primarySession: String?,
        val logoutGeneration: Long,
    )

    private sealed class UnauthorizedDisposition {
        data class Terminal(val reason: String) : UnauthorizedDisposition()
        data class Transient(val reason: String) : UnauthorizedDisposition()
    }

    @Serializable
    private data class GatewayErrorResponse(
        val error: String? = null,
        val message: String? = null,
    )

    /**
     * Classify a 401 body from the gateway into terminal vs transient.
     * Strings ported verbatim from Swift to guarantee behavior parity.
     */
    private fun classifyUnauthorizedGatewayResponse(data: ByteArray): UnauthorizedDisposition {
        if (data.isEmpty()) {
            return UnauthorizedDisposition.Transient("empty_body")
        }

        val responseBody = runCatching { String(data, Charsets.UTF_8) }.getOrDefault("")
        val bodyLower = responseBody.lowercase()

        if (bodyLower.contains("invalid token audience")) {
            return UnauthorizedDisposition.Transient("invalid_audience")
        }

        val payload = runCatching {
            json.decodeFromString(GatewayErrorResponse.serializer(), responseBody)
        }.getOrNull()
        val errorCode = (payload?.error ?: "").lowercase()
        val message = (payload?.message ?: responseBody).lowercase()

        val terminalCodes = setOf(
            "expiredtoken",
            "invalidtoken",
            "session_expired",
            "invalid_session",
            "token_refresh_failed",
        )
        if (errorCode in terminalCodes) {
            return UnauthorizedDisposition.Terminal(errorCode)
        }

        if (errorCode == "authenticationrequired" &&
            message.contains("missing authentication session")
        ) {
            return UnauthorizedDisposition.Terminal("authentication_required_missing_session")
        }

        if (message.contains("session expired") ||
            message.contains("invalid session") ||
            message.contains("please log in again") ||
            message.contains("token refresh rejected")
        ) {
            return UnauthorizedDisposition.Terminal("message_indicates_expiry")
        }

        val transientCodes = setOf(
            "temporarilyunavailable",
            "use_dpop_nonce",
            "upstream_error",
        )
        if (errorCode in transientCodes ||
            message.contains("temporarily unavailable") ||
            message.contains("please retry") ||
            message.contains("timeout")
        ) {
            return UnauthorizedDisposition.Transient(
                if (errorCode.isEmpty()) "transient_message" else errorCode,
            )
        }

        return UnauthorizedDisposition.Transient("unknown_401")
    }

    private suspend fun clearLogoutState(
        did: String?,
        session: String?,
        logoutGeneration: Long,
    ) = mutex.withLock {
        try {
            if (did != null) {
                val stored = runCatching { storage.getSession(did) }
                    .onFailure { logCleanupFailure("read gateway session during logout", it) }
                    .getOrNull()
                if (stored != null && (session == null || stored == session)) {
                    runCatching { storage.deleteSession(did) }
                        .onFailure { logCleanupFailure("delete gateway session", it) }
                }
            }
            if (logoutGeneration == lifecycleGeneration) {
                runCatching { currentAccount.setCurrentDid(null) }
                    .onFailure { logCleanupFailure("clear current account", it) }
            }
        } finally {
            if (logoutGeneration == lifecycleGeneration) {
                networkService.authenticatedDID = null
                networkService.authorizationHeader = null
            } else {
                val currentHeaderToken = extractToken(networkService.authorizationHeader)
                val headerMatches = session != null && currentHeaderToken == session
                val didMatches = did != null && networkService.authenticatedDID == did
                if (headerMatches && didMatches) {
                    networkService.authenticatedDID = null
                    networkService.authorizationHeader = null
                }
            }
        }
    }

    private suspend fun clearNamedLogoutState(did: String, session: String?) = mutex.withLock {
        val readResult: Result<String?> = runCatching { storage.getSession(did) }
            .onFailure { logCleanupFailure("read gateway session during logout", it) }
        val storedBeforeDelete = readResult.getOrNull()
        val ownsStoredSession = readResult.isSuccess &&
            (storedBeforeDelete == null || (session != null && storedBeforeDelete == session))
        try {
            if (session != null && storedBeforeDelete == session) {
                runCatching { storage.deleteSession(did) }
                    .onFailure { logCleanupFailure("delete gateway session", it) }
            }
            if (ownsStoredSession) {
                val current = runCatching { currentAccount.getCurrentDid() }
                    .onFailure { logCleanupFailure("read current account during logout", it) }
                    .getOrNull()
                if (current == did) {
                    runCatching { currentAccount.setCurrentDid(null) }
                        .onFailure { logCleanupFailure("clear current account", it) }
                }
            }
        } finally {
            val headerIsRevoked = session != null &&
                extractToken(networkService.authorizationHeader) == session
            if (networkService.authenticatedDID == did && (headerIsRevoked || ownsStoredSession)) {
                networkService.authenticatedDID = null
                networkService.authorizationHeader = null
            } else if (networkService.authenticatedDID == null && headerIsRevoked) {
                networkService.authorizationHeader = null
            }
        }
    }

    private suspend fun clearGatewaySessionIfMatching(boundDid: String, boundToken: String) = mutex.withLock {
        val storedSession = runCatching { storage.getSession(boundDid) }
            .onFailure { logCleanupFailure("read gateway session during 401 handling", it) }
            .getOrNull()
        if (storedSession == null || storedSession != boundToken) {
            logger.warning("Stored session for $boundDid no longer matches bound session — preserving session")
            return@withLock
        }

        lifecycleGeneration++
        try {
            runCatching { storage.deleteSession(boundDid) }
                .onFailure { logCleanupFailure("delete gateway session during 401 handling", it) }
        } finally {
            if (networkService.authenticatedDID == boundDid &&
                extractToken(networkService.authorizationHeader) == boundToken
            ) {
                networkService.authenticatedDID = null
                networkService.authorizationHeader = null
            }
            runCatching { onSessionInvalidated?.invoke(boundDid) }
        }
    }

    private suspend fun clearMatchingGatewaySessions(requestToken: String) = mutex.withLock {
        val candidateDids = runCatching {
            val all = storage.getAllDids()
            val current = currentAccount.getCurrentDid()
            if (current != null && current !in all) all + current else all
        }.getOrDefault(listOfNotNull(runCatching { currentAccount.getCurrentDid() }.getOrNull()))

        val matchingDids = candidateDids.filter { did ->
            runCatching { storage.getSession(did) }.getOrNull() == requestToken
        }

        if (matchingDids.isEmpty()) {
            logger.warning("No stored session matched request token — preserving session")
            return@withLock
        }

        lifecycleGeneration++
        for (did in matchingDids) {
            try {
                runCatching { storage.deleteSession(did) }
                    .onFailure { logCleanupFailure("delete gateway session during 401 handling", it) }
            } finally {
                if (networkService.authenticatedDID == did &&
                    extractToken(networkService.authorizationHeader) == requestToken
                ) {
                    networkService.authenticatedDID = null
                    networkService.authorizationHeader = null
                }
                runCatching { onSessionInvalidated?.invoke(did) }
            }
        }
    }

    private fun extractToken(authorization: String?): String? {
        if (authorization.isNullOrBlank()) return null
        val trimmed = authorization.trim()
        val spaceIndex = trimmed.indexOf(' ')
        return if (spaceIndex > 0) {
            val scheme = trimmed.substring(0, spaceIndex)
            if (scheme.equals("Bearer", ignoreCase = true) || scheme.equals("DPoP", ignoreCase = true)) {
                trimmed.substring(spaceIndex + 1).trim().ifEmpty { null }
            } else {
                trimmed
            }
        } else {
            trimmed
        }
    }

    private fun logCleanupFailure(operation: String, failure: Throwable) {
        logger.severe("Failed to $operation (${failure::class.simpleName ?: "Throwable"})")
    }

    private fun parseCallbackCode(rawUrl: String): String {
        val uri = runCatching { URI(rawUrl) }
            .getOrElse { throw GatewayException.InvalidCallbackUrl() }
        if (!matchesCallbackEndpoint(uri, callback)) {
            throw GatewayException.InvalidCallbackUrl()
        }
        val query = uri.rawQuery ?: throw GatewayException.InvalidCallbackUrl()
        val pairs = query.split('&')
        if (pairs.size != 1) throw GatewayException.InvalidCallbackUrl()
        val pair = pairs.single().split('=', limit = 2)
        if (pair.size != 2 || pair[0] != "code") throw GatewayException.InvalidCallbackUrl()
        val code = pair[1]
        if (code.length != EXCHANGE_CODE_LENGTH || !code.all(::isBase64UrlCharacter)) {
            throw GatewayException.InvalidCallbackUrl()
        }
        return code
    }

    private suspend fun parsePermissionCallbackCodeOrCancel(
        rawUrl: String,
        expectedDid: String,
        pendingState: PendingGatewayUpgradeState,
    ): String {
        val uri = runCatching { URI(rawUrl) }
            .getOrElse { throw GatewayException.InvalidCallbackUrl() }
        if (!matchesCallbackEndpoint(uri, permissionCallback)) {
            throw GatewayException.InvalidCallbackUrl()
        }
        val query = uri.rawQuery?.takeIf { it.isNotEmpty() }
            ?: throw GatewayException.InvalidCallbackUrl()
        val decodedItems = query.split('&').map { rawPair ->
            val fields = rawPair.split('=', limit = 2)
            if (fields.size != 2 || fields[0].isEmpty()) {
                throw GatewayException.InvalidCallbackUrl()
            }
            val key = decodeQueryComponentStrict(fields[0]) ?: throw GatewayException.InvalidCallbackUrl()
            val value = decodeQueryComponentStrict(fields[1]) ?: throw GatewayException.InvalidCallbackUrl()
            key to value
        }
        if (decodedItems.isEmpty()) {
            throw GatewayException.InvalidCallbackUrl()
        }
        if (decodedItems.any { it.first == "error" }) {
            if (decodedItems.any { it.first != "error" && it.first != "error_description" }) {
                throw GatewayException.InvalidCallbackUrl()
            }
            if (!pendingState.hasCandidate) {
                storage.deletePendingUpgradeData(expectedDid)
            }
            throw GatewayException.UpgradeCancelled()
        }
        if (decodedItems.size != 1 || decodedItems[0].first != "code") {
            throw GatewayException.InvalidCallbackUrl()
        }
        val code = decodedItems[0].second
        if (code.isEmpty() || code.length > MAX_UPGRADE_CODE_LENGTH) {
            throw GatewayException.InvalidCallbackUrl()
        }
        return code
    }

    private suspend fun executeGatewayPost(
        url: String,
        bearer: String,
        origin: String?,
        jsonBody: String?,
    ): HttpResponse {
        return try {
            withContext(Dispatchers.IO) {
                withTimeoutOrNull(requestTimeoutMillis) {
                    http.post(url) {
                        header("Authorization", "Bearer $bearer")
                        header("Accept", "application/json")
                        if (origin != null) {
                            header("Origin", origin)
                        }
                        if (jsonBody != null) {
                            header("Content-Type", "application/json")
                            setBody(jsonBody)
                        }
                    }
                }
            } ?: throw SocketTimeoutException("Gateway request timed out after ${requestTimeoutMillis}ms")
        } catch (t: Throwable) {
            if (t is CancellationException) throw t
            if (t is RedirectNotPermittedException) throw GatewayException.InvalidSession()
            throw GatewayException.NetworkError(t)
        }
    }

    private suspend fun mapUpgradeHttpError(
        response: HttpResponse,
        operationLabel: String,
    ): GatewayException {
        val statusCode = response.status.value
        if (statusCode in 300..399) {
            return GatewayException.InvalidSession()
        }
        if (statusCode == 401) {
            return GatewayException.SessionExpired()
        }
        if (statusCode == 429 || statusCode in 500..599) {
            return GatewayException.UpgradeTemporarilyUnavailable()
        }
        val bodyText = try {
            readBoundedBody(response, MAX_UPGRADE_RESPONSE_BYTES)
        } catch (t: Throwable) {
            if (t is CancellationException) throw t
            ""
        }
        val serverMessage = extractServerErrorMessage(bodyText)
        if (serverMessage != null) {
            return GatewayException.UpgradeFailed(serverMessage)
        }
        if (statusCode in 400..499) {
            return GatewayException.UpgradeFailed("$operationLabel failed (HTTP $statusCode).")
        }
        return GatewayException.InvalidSession()
    }

    private fun extractServerErrorMessage(rawBody: String): String? {
        if (rawBody.isBlank()) return null
        val payload = runCatching {
            json.decodeFromString(GatewayErrorResponse.serializer(), rawBody)
        }.getOrNull()
        val msg = payload?.message?.takeIf { it.isNotEmpty() }
            ?: payload?.error?.takeIf { it.isNotEmpty() }
        if (msg != null) return msg
        val trimmed = rawBody.trim()
        return trimmed.takeIf { it.isNotEmpty() && !it.startsWith("<") }
    }

    private suspend fun readBoundedBodyOrInvalidSession(
        response: HttpResponse,
        maxBytes: Long,
    ): String {
        return try {
            readBoundedBody(response, maxBytes)
        } catch (t: Throwable) {
            if (t is CancellationException) throw t
            if (t is SocketTimeoutException) throw GatewayException.NetworkError(t)
            throw GatewayException.InvalidSession()
        }
    }

    private fun validateAuthorizationRedirectUrl(rawUrl: String) {
        val uri = runCatching { URI(rawUrl) }.getOrNull()
            ?: throw GatewayException.UpgradeFailed("Invalid authorization URL received from gateway.")
        if (uri.rawUserInfo != null || uri.rawFragment != null || uri.host.isNullOrBlank()) {
            throw GatewayException.UpgradeFailed("Invalid authorization URL received from gateway.")
        }
        val scheme = uri.scheme?.lowercase()
        val host = uri.host.lowercase()
        val isSecure = scheme == "https"
        val isLoopback = allowDevelopmentLoopback && SsrfHostPolicy.isLoopbackHost(host)
        if ((scheme != "https" && scheme != "http") || (!isSecure && !isLoopback)) {
            throw GatewayException.UpgradeFailed("Invalid authorization URL received from gateway.")
        }
        if (SsrfHostPolicy.isBlockedTargetHost(host, allowLoopback = isLoopback)) {
            throw GatewayException.UpgradeFailed("Invalid authorization URL received from gateway.")
        }
    }

    private suspend fun exchangeCode(code: String, browserNonce: String): String {
        val response = try {
            withContext(Dispatchers.IO) {
                withTimeoutOrNull(requestTimeoutMillis) {
                    http.post(composeGatewayUrl("/auth/exchange")) {
                        header("Origin", callback.origin)
                        header("Content-Type", "application/json")
                        header("Accept", "application/json")
                        setBody(
                            json.encodeToString(
                                GatewayExchangeRequest.serializer(),
                                GatewayExchangeRequest(code, browserNonce),
                            ),
                        )
                    }
                }
            } ?: throw SocketTimeoutException("Gateway exchange timed out after ${requestTimeoutMillis}ms")
        } catch (t: Throwable) {
            if (t is CancellationException) throw t
            if (t is RedirectNotPermittedException) throw GatewayException.InvalidSession()
            throw GatewayException.NetworkError(t)
        }
        if (response.status != HttpStatusCode.OK) throw GatewayException.InvalidSession()
        val payload = try {
            json.decodeFromString(
                GatewayExchangeResponse.serializer(),
                readBoundedBody(response, MAX_EXCHANGE_RESPONSE_BYTES),
            )
        } catch (t: Throwable) {
            if (t is CancellationException) throw t
            if (t is SocketTimeoutException) throw GatewayException.NetworkError(t)
            throw GatewayException.InvalidSession()
        }
        return payload.session_id.takeIf(::isValidSessionId)
            ?: throw GatewayException.InvalidSession()
    }

    /** GET `{gateway}/auth/session` with the candidate bearer; parse out DID/handle/scopes. */
    private suspend fun fetchSessionFromGateway(sessionId: String): GatewaySessionResponse {
        val url = composeGatewayUrl("/auth/session")
        val response: HttpResponse = try {
            withContext(Dispatchers.IO) {
                withTimeoutOrNull(requestTimeoutMillis) {
                    http.get(url) {
                        header("Authorization", "Bearer $sessionId")
                        header("Accept", "application/json")
                    }
                }
            } ?: throw SocketTimeoutException("Gateway session fetch timed out after ${requestTimeoutMillis}ms")
        } catch (t: Throwable) {
            if (t is CancellationException) throw t
            if (t is RedirectNotPermittedException) throw GatewayException.InvalidSession()
            throw GatewayException.NetworkError(t)
        }

        return when (response.status) {
            HttpStatusCode.OK -> {
                val text = try {
                    readBoundedBody(response, MAX_SESSION_RESPONSE_BYTES)
                } catch (t: Throwable) {
                    if (t is CancellationException) throw t
                    if (t is SocketTimeoutException) throw GatewayException.NetworkError(t)
                    throw GatewayException.InvalidSession()
                }
                try {
                    json.decodeFromString(GatewaySessionResponse.serializer(), text)
                } catch (_: Throwable) {
                    throw GatewayException.InvalidSession()
                }
            }
            HttpStatusCode.Unauthorized -> {
                val bodyBytes = try {
                    readBoundedBody(response, MAX_SESSION_RESPONSE_BYTES).encodeToByteArray()
                } catch (t: Throwable) {
                    if (t is CancellationException) throw t
                    ByteArray(0)
                }
                when (val disposition = classifyUnauthorizedGatewayResponse(bodyBytes)) {
                    is UnauthorizedDisposition.Terminal -> {
                        logger.warning(
                            "Gateway /auth/session returned terminal auth error (${disposition.reason})",
                        )
                        throw GatewayException.SessionExpired()
                    }
                    is UnauthorizedDisposition.Transient -> {
                        logger.warning(
                            "Gateway /auth/session returned transient auth error (${disposition.reason})",
                        )
                        throw GatewayException.AuthenticationRequired()
                    }
                }
            }
            else -> throw GatewayException.InvalidSession()
        }
    }

    private suspend fun readBoundedBody(response: HttpResponse, maxBytes: Long): String {
        return withContext(Dispatchers.IO) {
            withTimeoutOrNull(requestTimeoutMillis) {
                val declaredLength = response.headers[HttpHeaders.ContentLength]?.toLongOrNull()
                if (declaredLength != null && declaredLength > maxBytes) {
                    throw IllegalArgumentException("Gateway response exceeded size limit")
                }
                val packet = response.bodyAsChannel().readBuffer(maxBytes + 1)
                val bytes = packet.readByteArray()
                if (bytes.size > maxBytes) {
                    throw IllegalArgumentException("Gateway response exceeded size limit")
                }
                bytes.decodeToString()
            } ?: throw SocketTimeoutException("Gateway response read timed out after ${requestTimeoutMillis}ms")
        }
    }

    private fun composeGatewayUrl(path: String): String {
        val segments = path.trim('/').split('/').filter { it.isNotEmpty() }
        return URLBuilder(gatewayUrl).apply {
            encodedPathSegments = segments
            parameters.clear()
        }.buildString()
    }

    /** Release network resources. Safe to call multiple times. */
    fun close() {
        http.close()
    }

    private data class CallbackConfiguration(
        val target: String,
        val scheme: String,
        val host: String,
        val port: Int,
        val path: String,
        val origin: String,
    )

    companion object {
        private const val NONCE_BYTE_COUNT = 32
        private const val EXCHANGE_CODE_LENGTH = 43
        private const val MAX_UPGRADE_SCOPES = 16
        private const val MAX_UPGRADE_SCOPE_LENGTH = 1024
        private const val MAX_UPGRADE_CODE_LENGTH = 512
        private const val MIN_SESSION_ID_LENGTH = 16
        private const val MAX_SESSION_ID_LENGTH = 256
        private const val MAX_EXCHANGE_RESPONSE_BYTES = 4_096L
        private const val MAX_UPGRADE_RESPONSE_BYTES = 16_384L
        private const val MAX_SESSION_RESPONSE_BYTES = 8_192L
        private const val DEFAULT_GATEWAY_REQUEST_TIMEOUT_MILLIS = 10_000L
        private val CANONICAL_UUID_REGEX =
            Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
        private val secureRandom = SecureRandom()

        private fun newSecureNonce(): ByteArray =
            ByteArray(NONCE_BYTE_COUNT).also(secureRandom::nextBytes)

        private fun isBase64UrlCharacter(character: Char): Boolean =
            character in 'A'..'Z' ||
                character in 'a'..'z' ||
                character in '0'..'9' ||
                character == '-' ||
                character == '_'

        private fun isValidSessionId(value: String): Boolean =
            value.length in MIN_SESSION_ID_LENGTH..MAX_SESSION_ID_LENGTH &&
                value.all {
                    isBase64UrlCharacter(it) || it == '.' || it == '~'
                }

        private fun parseCanonicalUuidLower(raw: String): String? {
            if (!CANONICAL_UUID_REGEX.matches(raw)) return null
            return runCatching { UUID.fromString(raw).toString().lowercase() }.getOrNull()
        }

        @OptIn(InternalPetrelApi::class)
        private fun validateGatewayUrl(
            gatewayBaseUrl: String,
            allowDevelopmentLoopback: Boolean,
        ): Url {
            val parsed = Url(gatewayBaseUrl)
            if (parsed.user != null || parsed.password != null || parsed.fragment.isNotEmpty() || parsed.host.isBlank()) {
                throw GatewayException.InvalidGatewayUrl()
            }
            val scheme = parsed.protocol.name.lowercase()
            val isSecure = scheme == "https"
            val isLoopback = allowDevelopmentLoopback && SsrfHostPolicy.isLoopbackHost(parsed.host)
            if ((scheme != "https" && scheme != "http") || (!isSecure && !isLoopback)) {
                throw GatewayException.InvalidGatewayUrl()
            }
            if (SsrfHostPolicy.isBlockedTargetHost(parsed.host, allowLoopback = isLoopback)) {
                throw GatewayException.InvalidGatewayUrl()
            }
            return parsed
        }

        private fun deriveDefaultPermissionCallbackUrl(signInCallback: CallbackConfiguration): String =
            "${signInCallback.origin}/oauth/permission-callback"

        private fun matchesCallbackEndpoint(
            uri: URI,
            expected: CallbackConfiguration,
        ): Boolean =
            uri.rawUserInfo == null &&
                uri.rawFragment == null &&
                uri.scheme?.lowercase() == expected.scheme &&
                uri.host?.lowercase() == expected.host &&
                normalizedPort(uri) == expected.port &&
                (uri.rawPath?.ifEmpty { "/" } ?: "/") == expected.path

        private fun decodeQueryComponentStrict(value: String): String? {
            var i = 0
            while (i < value.length) {
                if (value[i] == '%') {
                    if (i + 2 >= value.length ||
                        !isHexDigit(value[i + 1]) ||
                        !isHexDigit(value[i + 2])
                    ) {
                        return null
                    }
                    i += 3
                } else {
                    i += 1
                }
            }
            val protectedPlus = value.replace("+", "%2B")
            return runCatching { URLDecoder.decode(protectedPlus, StandardCharsets.UTF_8.name()) }.getOrNull()
        }

        private fun isHexDigit(c: Char): Boolean =
            c in '0'..'9' || c in 'a'..'f' || c in 'A'..'F'

        private fun validateCallbackUrl(rawUrl: String): CallbackConfiguration {
            val uri = runCatching { URI(rawUrl) }
                .getOrElse { throw GatewayException.InvalidCallbackUrl() }
            val scheme = uri.scheme?.lowercase() ?: throw GatewayException.InvalidCallbackUrl()
            val host = uri.host?.lowercase() ?: throw GatewayException.InvalidCallbackUrl()
            if (uri.rawUserInfo != null || uri.rawQuery != null || uri.rawFragment != null) {
                throw GatewayException.InvalidCallbackUrl()
            }
            val port = normalizedPort(uri)
            val allowed = when (scheme) {
                "https" -> port == 443
                "http" -> host in setOf("127.0.0.1", "::1") && uri.port in 1..65535
                else -> false
            }
            if (!allowed) throw GatewayException.InvalidCallbackUrl()
            val path = uri.rawPath.ifEmpty { "/" }
            val authorityHost = if (host.contains(':')) "[$host]" else host
            val origin = when {
                scheme == "https" -> "https://$authorityHost"
                else -> "http://$authorityHost:${uri.port}"
            }
            return CallbackConfiguration(rawUrl, scheme, host, port, path, origin)
        }

        private fun normalizedPort(uri: URI): Int = when {
            uri.port >= 0 -> uri.port
            uri.scheme.equals("https", ignoreCase = true) -> 443
            uri.scheme.equals("http", ignoreCase = true) -> 80
            else -> -1
        }
    }
}
