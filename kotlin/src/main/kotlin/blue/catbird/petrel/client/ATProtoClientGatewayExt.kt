package blue.catbird.petrel.client

import blue.catbird.petrel.auth.gateway.ConfidentialGatewayStrategy
import blue.catbird.petrel.auth.gateway.CurrentAccount
import blue.catbird.petrel.auth.gateway.GatewayCallbackResult
import blue.catbird.petrel.auth.gateway.GatewayException
import blue.catbird.petrel.auth.gateway.GatewaySessionResponse
import blue.catbird.petrel.auth.gateway.GatewaySessionStorage
import blue.catbird.petrel.network.RequestAuthorization
import io.ktor.client.HttpClient
import java.util.Collections
import java.util.WeakHashMap
import kotlinx.coroutines.withContext

/**
 * Extension wiring that attaches a [ConfidentialGatewayStrategy] to an
 * [ATProtoClient] without requiring changes to the generator template.
 *
 * Kotlin extension functions can't add fields to a class, so the
 * strategy-per-client mapping lives in a synchronized [WeakHashMap]. Entries
 * are removed automatically when their owning [ATProtoClient] is garbage
 * collected.
 * Android callers should use the strategy-based API exposed here.
 */
private val strategies: MutableMap<ATProtoClient, ConfidentialGatewayStrategy> =
    Collections.synchronizedMap(WeakHashMap())

/**
 * Install a [ConfidentialGatewayStrategy] on this client.
 *
 * @param gatewayBaseUrl Root URL of the confidential gateway (nest), e.g.
 *                       `https://api.catbird.blue`. Must NOT end in `/xrpc`.
 * @param callbackUrl    Exact callback URL registered for this consumer.
 * @param storage        Persistent store for gateway session UUIDs (per-DID).
 *                       Android apps should back this with encrypted storage.
 * @param currentAccount Tracks which DID is the "current" account.
 * @param httpClient Optional caller-configured transport; the strategy owns and closes it.
 * @param permissionCallbackUrl Optional exact progressive-upgrade callback URL; defaults
 *                              to `<callbackOrigin>/oauth/permission-callback`.
 *
 * Replaces an existing strategy on this client, if any.
 */
fun ATProtoClient.configureGateway(
    gatewayBaseUrl: String,
    callbackUrl: String,
    storage: GatewaySessionStorage,
    currentAccount: CurrentAccount,
    httpClient: HttpClient? = null,
    permissionCallbackUrl: String? = null,
    allowDevelopmentLoopback: Boolean = false,
): ConfidentialGatewayStrategy {
    // Close any previously-installed strategy so its ktor engine is released.
    strategies.remove(this)?.close()

    val strategy = ConfidentialGatewayStrategy(
        gatewayBaseUrl = gatewayBaseUrl,
        callbackUrl = callbackUrl,
        storage = storage,
        currentAccount = currentAccount,
        networkService = networkService,
        httpClient = httpClient,
        permissionCallbackUrl = permissionCallbackUrl,
        allowDevelopmentLoopback = allowDevelopmentLoopback,
    )
    strategies[this] = strategy
    setAuthMode(AuthMode.Gateway)

    // Route XRPC 401s through the strategy's classifier so terminal failures
    // (InvalidToken, session_expired, …) drop the stale session from the
    // encrypted store. Without this hook, a UUID that Redis has evicted
    // produces an infinite stream of 401s because the client keeps re-sending
    // the same dead bearer on every XRPC call.
    networkService.unauthorizedHandler = { host, authorization, body ->
        strategy.handleUnauthorizedResponse(host, authorization, body)
    }
    return strategy
}

/** The gateway strategy previously installed via [configureGateway], or `null`. */
val ATProtoClient.gatewayStrategy: ConfidentialGatewayStrategy?
    get() = strategies[this]

private fun ATProtoClient.requireGateway(): ConfidentialGatewayStrategy =
    gatewayStrategy
        ?: throw IllegalStateException(
            "Gateway not configured; call ATProtoClient.configureGateway(...) first",
        )

// --------------------------------------------------------------------
// High-level, strongly-typed facade.
// --------------------------------------------------------------------

/** See [ConfidentialGatewayStrategy.startOAuthFlow]. */
suspend fun ATProtoClient.gatewayStartOAuthFlow(identifier: String? = null): String =
    requireGateway().startOAuthFlow(identifier)

/** See [ConfidentialGatewayStrategy.startOAuthFlowForSignUp]. */
suspend fun ATProtoClient.gatewayStartOAuthFlowForSignUp(pdsUrl: String? = null): String =
    requireGateway().startOAuthFlowForSignUp(pdsUrl)

/** See [ConfidentialGatewayStrategy.handleOAuthCallback]. */
suspend fun ATProtoClient.gatewayHandleCallback(callbackUrl: String): GatewayCallbackResult =
    requireGateway().handleOAuthCallback(callbackUrl)

/** See [ConfidentialGatewayStrategy.isPermissionCallbackUrl]. */
fun ATProtoClient.gatewayIsPermissionCallbackUrl(rawUrl: String): Boolean =
    gatewayStrategy?.isPermissionCallbackUrl(rawUrl) == true

/** See [ConfidentialGatewayStrategy.startScopeUpgrade]. */
suspend fun ATProtoClient.gatewayStartScopeUpgrade(
    requesting: Set<String>,
    expectedDid: String,
    callbackUrlOverride: String? = null,
): String = requireGateway().startScopeUpgrade(requesting, expectedDid, callbackUrlOverride)

/** See [ConfidentialGatewayStrategy.completeScopeUpgrade]. */
suspend fun ATProtoClient.gatewayCompleteScopeUpgrade(
    callbackUrl: String,
    expectedDid: String,
): Set<String> = requireGateway().completeScopeUpgrade(callbackUrl, expectedDid)

/** See [ConfidentialGatewayStrategy.fetchGrantedScopes]. */
suspend fun ATProtoClient.gatewayFetchGrantedScopes(did: String? = null): Set<String> =
    requireGateway().fetchGrantedScopes(did)

/** See [ConfidentialGatewayStrategy.cancelScopeUpgrade]. */
suspend fun ATProtoClient.gatewayCancelScopeUpgrade(did: String? = null) {
    requireGateway().cancelScopeUpgrade(did)
}

/** See [ConfidentialGatewayStrategy.attemptRecoveryFromServerFailures]. */
suspend fun ATProtoClient.gatewayAttemptUpgradeRecovery(did: String? = null) {
    requireGateway().attemptRecoveryFromServerFailures(did)
}

/** See [ConfidentialGatewayStrategy.restoreSession]. */
suspend fun ATProtoClient.gatewayRestoreSession(did: String): String? =
    requireGateway().restoreSession(did)

/** See [ConfidentialGatewayStrategy.logout]. */
suspend fun ATProtoClient.gatewayLogoutViaStrategy() {
    requireGateway().logout()
}

/**
 * Sign out the named account at the gateway, whichever account is current.
 * See [ConfidentialGatewayStrategy.logout] (the overload that takes a DID).
 */
suspend fun ATProtoClient.gatewayLogoutViaStrategy(did: String) {
    requireGateway().logout(did)
}

/**
 * Runs [block] with every request it makes sent as the gateway account
 * [did], whichever account this client is authorised as.
 */
suspend fun <R> ATProtoClient.gatewayAs(did: String, block: suspend () -> R): R {
    val strategy = requireGateway()
    val header = strategy.authorizationHeader(did)
        ?: throw GatewayException.MissingSession()
    return withContext(RequestAuthorization(header, networkService, strategy.gatewayOrigin)) {
        block()
    }
}

/** See [ConfidentialGatewayStrategy.tokensExist]. */
suspend fun ATProtoClient.gatewayTokensExist(): Boolean =
    requireGateway().tokensExist()

/** Set or get the callback invoked when the gateway invalidates the session (e.g. terminal 401). */
var ATProtoClient.onSessionInvalidated: ((did: String) -> Unit)?
    get() = gatewayStrategy?.onSessionInvalidated
    set(value) {
        gatewayStrategy?.onSessionInvalidated = value
    }

/** See [ConfidentialGatewayStrategy.checkSession]. */
suspend fun ATProtoClient.gatewayCheckSession(): GatewaySessionResponse =
    requireGateway().checkSession()
