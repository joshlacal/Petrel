package blue.catbird.petrel.auth.oauth

import blue.catbird.petrel.auth.ClientAuth
import blue.catbird.petrel.auth.OAuthConfig
import blue.catbird.petrel.auth.dpop.DpopException
import blue.catbird.petrel.auth.dpop.DpopKeyStore
import blue.catbird.petrel.auth.dpop.DpopNonceStore
import blue.catbird.petrel.auth.dpop.DpopProof
import blue.catbird.petrel.auth.dpop.DpopSigner
import blue.catbird.petrel.auth.dpop.InMemoryDpopKeyStore
import blue.catbird.petrel.auth.service.JwtBase64Url
import blue.catbird.petrel.auth.service.StrictJson
import blue.catbird.petrel.auth.token.TokenRefreshResult
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.network.PublicNetworkHttpClient
import blue.catbird.petrel.oauth.scopes.ScopeSet
import io.ktor.client.HttpClient
import io.ktor.client.request.prepareGet
import io.ktor.client.request.header
import io.ktor.client.request.preparePost
import io.ktor.client.request.prepareRequest
import io.ktor.client.request.setBody
import io.ktor.client.statement.HttpResponse
import io.ktor.client.statement.bodyAsChannel
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.URLBuilder
import io.ktor.utils.io.readAvailable
import java.io.ByteArrayOutputStream
import java.net.URI
import java.net.URLDecoder
import java.net.URLEncoder
import java.security.MessageDigest
import java.security.SecureRandom
import java.time.Instant
import java.util.concurrent.ConcurrentHashMap
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonPrimitive

data class OAuthStartOptions(
    val scope: String? = null,
    val statePrefix: String? = null,
)

data class PendingOAuthFlow(
    val authorizeUrl: String,
    val state: String,
)

data class OAuthCallbackOutcome(
    val session: OAuthSession,
    val account: OAuthAccount,
    val state: String,
)

/**
 * Production AT Protocol OAuth 2.1 client supporting:
 * - Protected Resource & Authorization Server `.well-known` metadata discovery (refusing redirects & cleartext)
 * - PKCE (`S256`)
 * - Pushed Authorization Requests (PAR) with mandatory `DPoP-Nonce`
 * - Sender-constrained DPoP (`ES256`, `jkt` thumbprint, `(jkt, origin)` nonce store, single `use_dpop_nonce` retry)
 * - `Public` (`none`), `PrivateKeyJwt` (`ES256`), and `Cab` (Client Assertion Backend) client authentication
 * - Atomic state consumption before callback token exchange, plus `iss` & `sub` + live DID/PDS/AS verification
 * - Single-flight per-DID token refresh with refresh-token rotation & burn tracking
 * - Upstream token revocation & local key/nonce erasure on logout
 */
class OAuthClient(
    val config: OAuthConfig,
    private val storage: OAuthSessionStorage = InMemoryOAuthSessionStorage(),
    private val keyStore: DpopKeyStore = InMemoryDpopKeyStore(),
    identityResolver: OAuthIdentityResolver? = null,
    httpClient: HttpClient? = null,
    private val clockEpochSeconds: () -> Long = { Instant.now().epochSecond },
) {
    private val validatedScope: ScopeSet = config.validate()
    internal val http: HttpClient = httpClient?.config {
        followRedirects = false
    } ?: PublicNetworkHttpClient.create(config.allowLoopback)

    private val resolver: OAuthIdentityResolver = identityResolver
        ?: DefaultHttpOAuthIdentityResolver(http, allowLoopback = config.allowLoopback)

    internal val asNonces = DpopNonceStore()
    internal val resourceNonces = DpopNonceStore()

    private class PerDidRefreshState {
        val mutex = Mutex()
        val usedRefreshDigests = ArrayDeque<ByteArray>()
        var consecutiveFailures: Int = 0
        var retryAfterEpochSeconds: Long = 0L

        fun burn(refreshToken: String): ByteArray {
            val digest = MessageDigest.getInstance("SHA-256").digest(refreshToken.encodeToByteArray())
            if (usedRefreshDigests.any { it.contentEquals(digest) }) {
                throw OAuthException.UsedRefreshToken()
            }
            if (usedRefreshDigests.size >= 64) {
                usedRefreshDigests.removeFirst()
            }
            usedRefreshDigests.addLast(digest)
            return digest
        }

        fun unburn(digest: ByteArray) {
            val idx = usedRefreshDigests.indexOfFirst { it.contentEquals(digest) }
            if (idx >= 0) {
                usedRefreshDigests.removeAt(idx)
            }
        }

        fun recordFailure(now: Long, error: OAuthException) {
            val (base, cap) = when {
                error is OAuthException.MissingNonce || error is OAuthException.NonceRetryExhausted -> return
                error is OAuthException.Metadata -> 60L to 7_200L
                error is OAuthException.Transport || (error is OAuthException.ServerStatus && error.status in 500..599) ->
                    30L to 3_600L
                else -> 300L to 1_800L
            }
            consecutiveFailures = (consecutiveFailures + 1).coerceAtMost(20)
            if (consecutiveFailures >= 3) {
                val shift = (consecutiveFailures - 3).coerceAtMost(6)
                val backoff = (base shl shift).coerceAtMost(cap)
                retryAfterEpochSeconds = now + backoff
            }
        }

        fun recordSuccess() {
            consecutiveFailures = 0
            retryAfterEpochSeconds = 0L
        }
    }

    private val refreshStates = ConcurrentHashMap<String, PerDidRefreshState>()
    private val pendingMutex = Mutex()
    private val pendingFlows = ArrayList<PendingEntry>()
    private var pushesInProgress = 0

    private data class PendingEntry(
        val state: String,
        val expectedIssuer: String,
        val keyId: String,
        val jkt: String,
        val createdAt: Long,
        var denied: Boolean = false,
    )

    private enum class AsEndpoint { Par, Token, Revoke }

    @Serializable
    private data class ParResponse(
        val request_uri: String,
        val expires_in: Long? = null,
    )

    @Serializable
    private data class TokenResponse(
        val access_token: String,
        val refresh_token: String? = null,
        val token_type: String,
        val expires_in: Long? = null,
        val sub: String,
        val scope: String,
        val dpop_jkt: String? = null,
    )

    @Serializable
    private data class OAuthErrorBody(
        val error: String? = null,
    )

    @Serializable
    private data class ClientAssertionHeader(
        val alg: String,
        val typ: String? = null,
        val kid: String? = null,
    )

    @Serializable
    private data class ClientAssertionClaims(
        val iss: String,
        val sub: String,
        val aud: String,
        val jti: String? = null,
        val iat: Long? = null,
        val exp: Long,
        val cnf: ConfirmationClaim? = null,
    )

    @Serializable
    private data class ConfirmationClaim(
        val jkt: String? = null,
    )

    @Serializable
    private data class CabSuccessResponse(
        val client_id: String,
        val client_assertion: String,
    )

    @Serializable
    private data class WireDeviceDelegationBody(
        val jkt: String,
        val scope: String,
        val client_id: String? = null,
        val device_label: String? = null,
    )

    val clientAuth: ClientAuth get() = config.authentication

    fun close() {
        http.close()
    }

    // -----------------------------------------------------------------------
    // Metadata Discovery
    // -----------------------------------------------------------------------

    suspend fun discoverPds(pdsUrl: String, expectedIssuer: String? = null): ValidatedAuthorizationServer {
        val origin = DpopProof.canonicalOrigin(pdsUrl, allowFragment = false)
            ?.takeIf { permitsUrl(it) }
            ?: throw OAuthException.Metadata(OAuthMetadataException.InvalidOrigin())
        val prm = fetchMetadata(MetadataDocument.ProtectedResource, origin, ProtectedResourceMetadata.serializer())
        val issuer = try {
            prm.validate(origin)
        } catch (e: OAuthMetadataException) {
            throw OAuthException.Metadata(e)
        }
        if (expectedIssuer != null && issuer != expectedIssuer) {
            throw OAuthException.Metadata(OAuthMetadataException.IssuerMismatch())
        }
        if (OAuthOriginPolicy.isCanonicalLoopbackOriginOrUrl(issuer) &&
            !OAuthOriginPolicy.isCanonicalLoopbackOriginOrUrl(origin)
        ) {
            throw OAuthException.Metadata(OAuthMetadataException.InvalidOrigin())
        }
        val asMeta = discoverIssuer(issuer)
        try {
            asMeta.validatesResource(origin)
        } catch (e: OAuthMetadataException) {
            throw OAuthException.Metadata(e)
        }
        return asMeta
    }

    suspend fun discoverServer(serverUrl: String): ValidatedAuthorizationServer {
        val pdsAttempt = try {
            return discoverPds(serverUrl)
        } catch (e: OAuthException.Metadata) {
            if (e.error is OAuthMetadataException.Transport) throw e
            e.error
        }
        val issuer = DpopProof.canonicalOrigin(serverUrl, allowFragment = false)
            ?.takeIf { permitsUrl(it) }
            ?: throw OAuthException.Metadata(OAuthMetadataException.InvalidOrigin())
        return try {
            discoverIssuer(issuer)
        } catch (e: OAuthException.Metadata) {
            if (e.error is OAuthMetadataException.Transport ||
                (pdsAttempt is OAuthMetadataException.UnexpectedStatus &&
                    pdsAttempt.document == MetadataDocument.ProtectedResource &&
                    pdsAttempt.status == 404)
            ) {
                throw e
            }
            throw OAuthException.Metadata(pdsAttempt)
        }
    }

    private suspend fun discoverIssuer(issuer: String): ValidatedAuthorizationServer {
        val raw = fetchMetadata(MetadataDocument.AuthorizationServer, issuer, AuthorizationServerMetadata.serializer())
        return try {
            raw.validate(issuer, authMethod())
        } catch (e: OAuthMetadataException) {
            throw OAuthException.Metadata(e)
        }
    }

    private suspend fun <T> fetchMetadata(
        doc: MetadataDocument,
        origin: String,
        deserializer: kotlinx.serialization.DeserializationStrategy<T>,
    ): T {
        val canonOrigin = try {
            OAuthOriginPolicy.requireCanonicalOrigin(origin)
        } catch (e: OAuthMetadataException) {
            throw OAuthException.Metadata(e)
        }
        if (!permitsUrl(canonOrigin)) {
            throw OAuthException.Metadata(OAuthMetadataException.InvalidOrigin())
        }
        val url = "$canonOrigin/.well-known/${doc.wellKnownName}"
        val (response, bytes) = try {
            http.prepareGet(url) {
                header(HttpHeaders.Accept, "application/json")
            }.execute { it to readBoundedBytes(it, MAX_OAUTH_RESPONSE_BYTES) }
        } catch (e: CancellationException) {
            throw e
        } catch (t: Throwable) {
            throw OAuthException.Metadata(OAuthMetadataException.Transport(doc, t))
        }

        val status = response.status.value
        if (status in 300..399) {
            throw OAuthException.Redirect()
        }
        if (status != 200) {
            throw OAuthException.Metadata(OAuthMetadataException.UnexpectedStatus(doc, status))
        }
        if (!isJsonContentType(response)) {
            throw OAuthException.Metadata(OAuthMetadataException.InvalidContentType(doc))
        }
        return try {
            StrictJson.decode(bytes, deserializer).first
        } catch (_: Exception) {
            throw OAuthException.Metadata(OAuthMetadataException.MalformedDocument(doc))
        }
    }

    // -----------------------------------------------------------------------
    // Authorization Start (PAR + PKCE + DPoP)
    // -----------------------------------------------------------------------

    suspend fun startAuthorizationForIdentifier(
        identifier: String,
        options: OAuthStartOptions = OAuthStartOptions(),
    ): PendingOAuthFlow {
        val identity = try {
            resolver.resolveIdentity(identifier, forceRefresh = false)
        } catch (e: CancellationException) {
            throw e
        } catch (e: OAuthException) {
            throw e
        } catch (_: Throwable) {
            throw OAuthException.IdentityResolutionFailed()
        }
        if (identifier.startsWith("did:") && identifier != identity.did) {
            throw OAuthException.IdentityChanged()
        }
        val pdsOrigin = DpopProof.canonicalOrigin(identity.pdsUrl, allowFragment = false)
            ?: throw OAuthException.IdentityResolutionFailed()
        val server = discoverPds(pdsOrigin)
        return pushAuthorizationInternal(
            server = server,
            expectedDid = identity.did,
            expectedPds = pdsOrigin,
            loginHint = identifier,
            options = options,
        )
    }

    suspend fun startAuthorizationForServer(
        serverUrl: String,
        loginHint: String? = null,
        options: OAuthStartOptions = OAuthStartOptions(),
    ): PendingOAuthFlow {
        val server = discoverServer(serverUrl)
        return pushAuthorizationInternal(
            server = server,
            expectedDid = null,
            expectedPds = null,
            loginHint = loginHint,
            options = options,
        )
    }

    private suspend fun pushAuthorizationInternal(
        server: ValidatedAuthorizationServer,
        expectedDid: String?,
        expectedPds: String?,
        loginHint: String?,
        options: OAuthStartOptions,
    ): PendingOAuthFlow {
        val scopeSet = if (options.scope != null) {
            val s = runCatching { ScopeSet.parse(options.scope) }.getOrNull() ?: throw OAuthException.InvalidScope()
            if (!s.includesAtproto()) throw OAuthException.InvalidScope()
            s
        } else {
            validatedScope
        }
        if (options.statePrefix != null && !isValidStatePrefix(options.statePrefix)) {
            throw OAuthException.InvalidCallback()
        }

        val now = clockEpochSeconds()
        pendingMutex.withLock {
            val expired = pendingFlows.filter { it.createdAt > now || now - it.createdAt > 600L }
            for (entry in expired) {
                storage.consumeFlowState(entry.state, now)
                keyStore.delete(entry.keyId)
                asNonces.clearKey(entry.jkt)
                pendingFlows.remove(entry)
            }
            if (pendingFlows.size + pushesInProgress >= 8) throw OAuthException.AuthorizationRejected()
            pushesInProgress++
        }
        return try {
            pushReservedAuthorization(server, expectedDid, expectedPds, loginHint, options.statePrefix, scopeSet)
        } finally {
            kotlinx.coroutines.withContext(kotlinx.coroutines.NonCancellable) {
                pendingMutex.withLock { pushesInProgress-- }
            }
        }
    }

    private suspend fun pushReservedAuthorization(
        server: ValidatedAuthorizationServer,
        expectedDid: String?,
        expectedPds: String?,
        loginHint: String?,
        statePrefix: String?,
        scopeSet: ScopeSet,
    ): PendingOAuthFlow {
        val keyId = randomBase64Url(32)
        val rawState = randomBase64Url(32)
        val state = if (statePrefix != null) "$statePrefix.$rawState" else rawState
        val key = keyStore.create(keyId)
        val jkt = try {
            key.thumbprint()
        } catch (e: DpopException) {
            keyStore.delete(keyId)
            throw OAuthException.Dpop(e)
        }

        val verifier = Pkce.generateVerifier()
        val challenge = Pkce.computeChallengeS256(verifier)
        val params = ArrayList<Pair<String, String>>(7).apply {
            add("redirect_uri" to config.redirectUri)
            add("response_type" to "code")
            add("code_challenge_method" to "S256")
            add("code_challenge" to challenge)
            add("state" to state)
            add("scope" to scopeSet.scopeString())
            if (!loginHint.isNullOrBlank()) {
                add("login_hint" to loginHint)
            }
        }

        try {
            val (resp, bodyBytes) = sendAs(server, AsEndpoint.Par, params, key)
            requireSuccessStatus(resp, bodyBytes)
            val nonce = requiredDpopNonce(resp)
            val par = try {
                StrictJson.decode(bodyBytes, ParResponse.serializer(), setOf("expires_in")).first
            } catch (_: Exception) {
                throw OAuthException.InvalidResponse()
            }
            if (par.request_uri.isEmpty() || par.request_uri.any { it.code < 0x20 || it.code == 0x7F }) {
                throw OAuthException.InvalidResponse()
            }

            val authUri = URI(server.authorizationEndpoint)
            if (authUri.rawQuery != null) {
                val existingKeys = authUri.rawQuery.split('&').map { URLDecoder.decode(it.substringBefore('='), Charsets.UTF_8) }
                if ("client_id" in existingKeys || "request_uri" in existingKeys) {
                    throw OAuthException.InvalidResponse()
                }
            }
            val authorizeUrl = URLBuilder(server.authorizationEndpoint).apply {
                parameters.append("client_id", config.clientId)
                parameters.append("request_uri", par.request_uri)
            }.buildString()

            val created = clockEpochSeconds()
            val flowState = OAuthFlowState(
                state = state,
                codeVerifier = verifier,
                nonce = nonce,
                expectedIssuer = server.issuer,
                expectedPds = expectedPds,
                expectedDid = expectedDid,
                redirectUri = config.redirectUri,
                dpopKeyId = keyId,
                dpopJkt = jkt,
                metadata = server.metadata,
                createdAtEpochSeconds = created,
            )
            pendingMutex.withLock {
                storage.saveFlowState(state, flowState)
                pendingFlows.add(PendingEntry(state, server.issuer, keyId, jkt, created))
            }
            return PendingOAuthFlow(authorizeUrl = authorizeUrl, state = state)
        } catch (t: Throwable) {
            asNonces.clearKey(jkt)
            keyStore.delete(keyId)
            throw t
        }
    }

    suspend fun cancelAuthorization(state: String): Boolean {
        if (!isValidState(state)) throw OAuthException.UnknownState()
        val local = pendingMutex.withLock {
            val found = pendingFlows.firstOrNull { it.state == state }
            found?.denied = true
            pendingFlows.removeAll { it.state == state }
            found
        }
        val consumed = storage.consumeFlowState(state, clockEpochSeconds())
        if (consumed != null) {
            asNonces.clearKey(consumed.dpopJkt)
            keyStore.delete(consumed.dpopKeyId)
            return true
        }
        if (local != null) {
            asNonces.clearKey(local.jkt)
            keyStore.delete(local.keyId)
            return true
        }
        return false
    }

    // -----------------------------------------------------------------------
    // Callback Completion (Consume-Before-Decode + Sub/Iss/PDS Re-verification)
    // -----------------------------------------------------------------------

    suspend fun completeAuthorization(callbackUrl: String): OAuthCallbackOutcome {
        val callbackUri = runCatching { URI(callbackUrl) }.getOrNull()
            ?: throw OAuthException.InvalidCallback()
        val state = callbackParameter(callbackUri, "state")
            ?: throw OAuthException.UnknownState()
        if (!isValidState(state)) {
            throw OAuthException.UnknownState()
        }

        val wasDenied = pendingMutex.withLock {
            pendingFlows.any { it.state == state && it.denied }
        }
        if (wasDenied) {
            throw OAuthException.UnknownState()
        }

        val now = clockEpochSeconds()
        val expectedRedirectUri = URI(config.redirectUri)
        if (sameRedirect(callbackUri, expectedRedirectUri)) {
            val errorParam = callbackParameter(callbackUri, "error")
            if (errorParam != null) {
                val callbackIss = callbackParameter(callbackUri, "iss")
                    ?: throw OAuthException.InvalidCallback()
                val peeked = storage.peekFlowState(state, now)
                    ?: throw OAuthException.UnknownState()
                if (peeked.state != state || callbackIss != peeked.expectedIssuer) {
                    throw OAuthException.InvalidCallback()
                }
                val consumed = storage.consumeFlowState(state, now)
                pendingMutex.withLock { pendingFlows.removeAll { it.state == state } }
                if (consumed != null) {
                    asNonces.clearKey(consumed.dpopJkt)
                    keyStore.delete(consumed.dpopKeyId)
                }
                if (errorParam == "access_denied") {
                    throw OAuthException.Cancelled()
                } else {
                    throw OAuthException.AuthorizationRejected()
                }
            }
        }

        // CRITICAL: Consume flow state atomically BEFORE redirect/code decode or token exchange!
        val flow = storage.consumeFlowState(state, now)
            ?: throw OAuthException.UnknownState()
        val removedPending = pendingMutex.withLock {
            val idx = pendingFlows.indexOfFirst { it.state == state }
            if (idx >= 0) pendingFlows.removeAt(idx) else null
        }
        if (removedPending?.denied == true) {
            asNonces.clearKey(flow.dpopJkt)
            keyStore.delete(flow.dpopKeyId)
            throw OAuthException.UnknownState()
        }
        if (flow.state != state) {
            throw OAuthException.InvalidCallback()
        }

        try {
            if (flow.redirectUri != config.redirectUri || !sameRedirect(callbackUri, expectedRedirectUri)) {
                throw OAuthException.InvalidRedirectUri()
            }
            val iss = callbackParameter(callbackUri, "iss") ?: throw OAuthException.InvalidCallback()
            if (iss != flow.expectedIssuer || (flow.expectedDid != null) != (flow.expectedPds != null)) {
                throw OAuthException.InvalidCallback()
            }
            val code = callbackParameter(callbackUri, "code") ?: throw OAuthException.InvalidCallback()

            val key = boundKey(flow.dpopKeyId, flow.dpopJkt)
            val server = try {
                flow.metadata.validate(flow.expectedIssuer, authMethod())
            } catch (e: OAuthMetadataException) {
                throw OAuthException.Metadata(e)
            }
            if (flow.expectedPds != null) {
                try {
                    server.validatesResource(flow.expectedPds)
                } catch (e: OAuthMetadataException) {
                    throw OAuthException.Metadata(e)
                }
            }

            if (DpopProof.canonicalOrigin(server.parEndpoint) == DpopProof.canonicalOrigin(server.tokenEndpoint)) {
                asNonces.put(flow.dpopJkt, server.tokenEndpoint, flow.nonce)
            }

            val (resp, bodyBytes) = sendAs(
                server = server,
                endpoint = AsEndpoint.Token,
                parameters = listOf(
                    "grant_type" to "authorization_code",
                    "code" to code,
                    "redirect_uri" to flow.redirectUri,
                    "code_verifier" to flow.codeVerifier,
                ),
                key = key,
            )
            requireSuccessStatus(resp, bodyBytes)

            try {
                return verifyAndCommitCallbackSession(flow, server, resp, bodyBytes, state)
            } catch (t: Throwable) {
                revokeReturnedBestEffort(server, key, bodyBytes)
                throw t
            }
        } catch (t: Throwable) {
            asNonces.clearKey(flow.dpopJkt)
            keyStore.delete(flow.dpopKeyId)
            throw t
        }
    }

    private suspend fun verifyAndCommitCallbackSession(
        flow: OAuthFlowState,
        server: ValidatedAuthorizationServer,
        response: HttpResponse,
        bodyBytes: ByteArray,
        state: String,
    ): OAuthCallbackOutcome {
        requiredDpopNonce(response)
        val tokens = decodeTokenResponse(bodyBytes)
        val did = try {
            DID.parse(tokens.sub).value
        } catch (_: Exception) {
            throw OAuthException.InvalidResponse()
        }
        if (flow.expectedDid != null && flow.expectedDid != did) {
            throw OAuthException.IdentityChanged()
        }

        // Force-refresh DID -> PDS -> AS binding
        val identity = try {
            resolver.resolveIdentity(did, forceRefresh = true)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            throw OAuthException.IdentityResolutionFailed()
        }
        val pdsOrigin = DpopProof.canonicalOrigin(identity.pdsUrl, allowFragment = false)
            ?: throw OAuthException.IdentityResolutionFailed()
        if (identity.did != did || (flow.expectedPds != null && flow.expectedPds != pdsOrigin)) {
            throw OAuthException.IdentityChanged()
        }
        val verifiedAs = discoverPds(pdsOrigin)
        if (verifiedAs.issuer != server.issuer) {
            throw OAuthException.IdentityChanged()
        }
        try {
            server.validatesResource(pdsOrigin)
        } catch (e: OAuthMetadataException) {
            throw OAuthException.Metadata(e)
        }

        val session = buildValidatedSession(tokens, did, clockEpochSeconds(), oldRefresh = null, expectedJkt = flow.dpopJkt)
        val account = OAuthAccount(
            did = did,
            handle = identity.handle,
            pds = pdsOrigin,
            authorizationServer = server.metadata,
            expectedIssuer = server.issuer,
        )
        val record = OAuthSessionRecord(
            account = account,
            session = session,
            dpopKeyId = flow.dpopKeyId,
            dpopJkt = flow.dpopJkt,
        )

        val refreshState = refreshStateFor(did)
        refreshState.mutex.withLock {
            val previous = storage.getSession(did)
            storage.saveSession(record)
            refreshState.recordSuccess()
            refreshState.usedRefreshDigests.clear()
            if (previous != null && previous.dpopKeyId != record.dpopKeyId) {
                if (previous.dpopJkt != record.dpopJkt) {
                    asNonces.clearKey(previous.dpopJkt)
                    resourceNonces.clearKey(previous.dpopJkt)
                }
                runCatching { keyStore.delete(previous.dpopKeyId) }
            }
        }
        runCatching { storage.saveCurrentDid(did) }
        return OAuthCallbackOutcome(session = session, account = account, state = state)
    }

    // -----------------------------------------------------------------------
    // Optional ATProto AS Device-Delegation Extension
    // -----------------------------------------------------------------------

    /**
     * Generates a fresh ephemeral P-256 DPoP keypair inside this client's [DpopKeyStore]
     * and returns its `keyId` and 43-character RFC 7638 `jkt` thumbprint prior to login.
     */
    suspend fun prepareDeviceDelegationKey(): PreparedDeviceDelegationKey {
        val keyId = randomBase64Url(32)
        val signer = keyStore.create(keyId)
        val jkt = try {
            signer.thumbprint()
        } catch (e: DpopException) {
            runCatching { keyStore.delete(keyId) }
            throw OAuthException.Dpop(e)
        }
        return PreparedDeviceDelegationKey(keyId = keyId, jkt = jkt)
    }

    /** Discards an unused prepared device-delegation key (e.g. if QR login is cancelled). */
    suspend fun discardDeviceDelegationKey(key: PreparedDeviceDelegationKey) {
        asNonces.clearKey(key.jkt)
        keyStore.delete(key.keyId)
    }

    /**
     * Returns `true` when the Authorization Server governing [did] advertises both
     * `atproto_device_delegation_endpoint` and `urn:atproto:params:oauth:grant-type:device-delegation`.
     */
    suspend fun supportsDeviceDelegation(did: String): Boolean {
        val record = getSessionRecord(did) ?: throw OAuthException.MissingSession()
        val server = resolveServerForDelegation(record.account)
        return server.supportsDeviceDelegation
    }

    /**
     * Requests a single-use, 60-second delegated authorization code bound to `request.jkt`
     * from the signed-in account's Authorization Server.
     *
     * Throws [OAuthException.DeviceDelegationUnsupported] without posting if the AS does
     * not advertise device-delegation support.
     */
    suspend fun requestDeviceDelegation(
        did: String,
        request: DeviceDelegationRequest,
    ): DeviceDelegationResponse {
        if (!OAuthDeviceDelegation.isValidJkt(request.jkt)) {
            throw OAuthException.InvalidRequest("jkt must be a 43-character base64url SHA-256 thumbprint")
        }
        if (request.deviceLabel != null && !OAuthDeviceDelegation.isValidDeviceLabel(request.deviceLabel)) {
            throw OAuthException.InvalidRequest("device_label exceeds 128 UTF-8 bytes or contains control chars")
        }
        if (request.clientId != null &&
            (request.clientId.length > 4_096 ||
                OAuthOriginPolicy.validateEndpointUrl(request.clientId, allowLoopback = config.allowLoopback) == null)
        ) {
            throw OAuthException.InvalidClientId()
        }

        var record = getSessionRecord(did) ?: throw OAuthException.MissingSession()
        val requestedScope = (request.scope ?: record.session.scope).trim()
        val parsedScope = runCatching { ScopeSet.parse(requestedScope) }.getOrNull()
            ?: throw OAuthException.InvalidScope()
        if (!parsedScope.includesAtproto()) {
            throw OAuthException.InvalidScope()
        }

        val server = resolveServerForDelegation(record.account)
        val endpoint = server.validatedDeviceDelegationEndpoint
            ?: throw OAuthException.DeviceDelegationUnsupported(server.issuer)

        val payloadJson = StrictJson.STRICT_JSON.encodeToString(
            WireDeviceDelegationBody.serializer(),
            WireDeviceDelegationBody(
                jkt = request.jkt,
                scope = requestedScope,
                client_id = request.clientId,
                device_label = request.deviceLabel,
            ),
        ).encodeToByteArray()

        var retriedRefresh = false
        while (true) {
            val key = boundKey(record.dpopKeyId, record.dpopJkt)
            val (resp, bodyBytes) = sendDeviceDelegationRequest(
                endpoint = endpoint,
                accessToken = record.session.accessToken,
                bodyBytes = payloadJson,
                key = key,
            )

            if (resp.status.value == 401 &&
                !retriedRefresh &&
                record.session.refreshToken != null &&
                isRefreshableTokenRejection(resp, bodyBytes)
            ) {
                retriedRefresh = true
                refreshGeneration(did, force = true, record.generationHash())
                record = getSessionRecord(did) ?: throw OAuthException.MissingSession()
                continue
            }

            if (resp.status.value == 201 || resp.status.value == 200) {
                val decoded = try {
                    StrictJson.decode(bodyBytes, DeviceDelegationResponse.serializer(), setOf("expires_in")).first
                } catch (_: Exception) {
                    throw OAuthException.InvalidResponse()
                }
                val validCode = decoded.code.isNotEmpty() &&
                    decoded.code.all { it.code in 0x21..0x7E }
                val returnedScopeOk = runCatching { ScopeSet.parse(decoded.scope).includesAtproto() }.getOrDefault(false)
                val returnedTokenEndpoint = OAuthOriginPolicy.validateEndpointUrl(
                    decoded.token_endpoint,
                    allowLoopback = config.allowLoopback,
                )
                if (!validCode ||
                    decoded.expires_in <= 0L ||
                    decoded.jkt != request.jkt ||
                    decoded.issuer != server.issuer ||
                    returnedTokenEndpoint == null ||
                    returnedTokenEndpoint != server.tokenEndpoint ||
                    !returnedScopeOk
                ) {
                    throw OAuthException.InvalidResponse()
                }
                return decoded
            }

            throw mapDeviceDelegationError(resp, bodyBytes)
        }
    }

    /**
     * Redeems a single-use delegated authorization code using a [PreparedDeviceDelegationKey]
     * from [prepareDeviceDelegationKey], verifies live DID -> PDS -> AS linkage, and persists
     * the new independent OAuth session.
     */
    suspend fun redeemDeviceDelegation(
        code: String,
        issuer: String,
        key: PreparedDeviceDelegationKey,
        options: RedeemDeviceDelegationOptions = RedeemDeviceDelegationOptions(),
    ): OAuthCallbackOutcome {
        return try {
            redeemDeviceDelegationInternal(code, issuer, key.keyId, key.jkt, options)
        } catch (t: Throwable) {
            asNonces.clearKey(key.jkt)
            runCatching { keyStore.delete(key.keyId) }
            throw t
        }
    }

    /**
     * Convenience overload for redeeming a delegated code using a standalone [EphemeralDpopKey]
     * generated pre-login. Imports the key into this client's [DpopKeyStore] under a fresh key ID.
     */
    suspend fun redeemDeviceDelegation(
        code: String,
        issuer: String,
        key: EphemeralDpopKey,
        options: RedeemDeviceDelegationOptions = RedeemDeviceDelegationOptions(),
    ): OAuthCallbackOutcome {
        val keyId = randomBase64Url(32)
        val raw = key.privateKeyBytes()
        try {
            keyStore.importPrivateKey(keyId, raw)
        } catch (e: DpopException) {
            throw OAuthException.Dpop(e)
        } finally {
            raw.fill(0)
        }
        return redeemDeviceDelegation(
            code = code,
            issuer = issuer,
            key = PreparedDeviceDelegationKey(keyId = keyId, jkt = key.jkt),
            options = options,
        )
    }

    private suspend fun redeemDeviceDelegationInternal(
        code: String,
        issuer: String,
        keyId: String,
        jkt: String,
        options: RedeemDeviceDelegationOptions,
    ): OAuthCallbackOutcome {
        if (code.isEmpty() || code.length > 4_096 || !code.all { it.code in 0x21..0x7E }) {
            throw OAuthException.InvalidRequest("delegation code is empty or malformed")
        }
        if (!OAuthDeviceDelegation.isValidJkt(jkt)) {
            throw OAuthException.KeyBindingMismatch()
        }
        if (options.clientId != null && options.clientId != config.clientId) {
            throw OAuthException.InvalidClientId()
        }

        val canonicalIssuer = try {
            OAuthOriginPolicy.requireCanonicalOrigin(issuer)
        } catch (e: OAuthMetadataException) {
            throw OAuthException.Metadata(e)
        }
        val server = discoverIssuer(canonicalIssuer)
        if (!server.supportsDeviceDelegation) {
            throw OAuthException.DeviceDelegationUnsupported(server.issuer)
        }
        if (options.tokenEndpoint != null) {
            val validatedTokenEndpoint = OAuthOriginPolicy.validateEndpointUrl(
                options.tokenEndpoint,
                allowLoopback = config.allowLoopback,
            ) ?: throw OAuthException.InvalidRequest("invalid token_endpoint")
            if (validatedTokenEndpoint != server.tokenEndpoint) {
                throw OAuthException.InvalidRequest("token_endpoint mismatch against AS metadata")
            }
        }

        val signer = boundKey(keyId, jkt)
        val (resp, bodyBytes) = sendAs(
            server = server,
            endpoint = AsEndpoint.Token,
            parameters = listOf(
                "grant_type" to OAuthDeviceDelegation.GRANT_TYPE,
                "code" to code,
            ),
            key = signer,
        )
        requireSuccessStatus(resp, bodyBytes)

        return try {
            verifyAndSaveDelegated(server, keyId, jkt, options.expectedDid, bodyBytes)
        } catch (t: Throwable) {
            revokeReturnedBestEffort(server, signer, bodyBytes)
            throw t
        }
    }

    private suspend fun verifyAndSaveDelegated(
        server: ValidatedAuthorizationServer,
        keyId: String,
        jkt: String,
        expectedDid: String?,
        bodyBytes: ByteArray,
    ): OAuthCallbackOutcome {
        val tokens = decodeTokenResponse(bodyBytes)
        val did = try {
            DID.parse(tokens.sub).value
        } catch (_: Exception) {
            throw OAuthException.InvalidResponse()
        }
        if (expectedDid != null && expectedDid != did) {
            throw OAuthException.IdentityChanged()
        }
        val identity = try {
            resolver.resolveIdentity(did, forceRefresh = true)
        } catch (e: CancellationException) {
            throw e
        } catch (e: OAuthException) {
            throw e
        } catch (_: Throwable) {
            throw OAuthException.IdentityResolutionFailed()
        }
        val pdsOrigin = DpopProof.canonicalOrigin(identity.pdsUrl, allowFragment = false)
            ?: throw OAuthException.IdentityResolutionFailed()
        if (identity.did != did) {
            throw OAuthException.IdentityChanged()
        }
        val verifiedAs = discoverPds(pdsOrigin)
        if (verifiedAs.issuer != server.issuer) {
            throw OAuthException.IdentityChanged()
        }
        try {
            server.validatesResource(pdsOrigin)
        } catch (e: OAuthMetadataException) {
            throw OAuthException.Metadata(e)
        }

        val session = buildValidatedSession(tokens, did, clockEpochSeconds(), oldRefresh = null, expectedJkt = jkt)
        val account = OAuthAccount(
            did = did,
            handle = identity.handle,
            pds = pdsOrigin,
            authorizationServer = server.metadata,
            expectedIssuer = server.issuer,
        )
        val record = OAuthSessionRecord(
            account = account,
            session = session,
            dpopKeyId = keyId,
            dpopJkt = jkt,
        )

        val refreshState = refreshStateFor(did)
        refreshState.mutex.withLock {
            val previous = storage.getSession(did)
            storage.saveSession(record)
            refreshState.recordSuccess()
            refreshState.usedRefreshDigests.clear()
            if (previous != null && previous.dpopKeyId != record.dpopKeyId) {
                if (previous.dpopJkt != record.dpopJkt) {
                    asNonces.clearKey(previous.dpopJkt)
                    resourceNonces.clearKey(previous.dpopJkt)
                }
                runCatching { keyStore.delete(previous.dpopKeyId) }
            }
        }
        runCatching { storage.saveCurrentDid(did) }
        return OAuthCallbackOutcome(session = session, account = account, state = "")
    }

    private suspend fun resolveServerForDelegation(account: OAuthAccount): ValidatedAuthorizationServer {
        val server = resolveAccountServer(account)
        if (server.supportsDeviceDelegation) return server
        return runCatching {
            val fresh = discoverIssuer(server.issuer)
            fresh.validatesResource(account.pds)
            fresh
        }.getOrDefault(server)
    }

    private suspend fun sendDeviceDelegationRequest(
        endpoint: String,
        accessToken: String,
        bodyBytes: ByteArray,
        key: DpopSigner,
    ): Pair<HttpResponse, ByteArray> {
        if (!permitsUrl(endpoint)) {
            throw OAuthException.InvalidRequest("disallowed device delegation endpoint")
        }
        val jkt = try {
            key.thumbprint()
        } catch (e: DpopException) {
            throw OAuthException.Dpop(e)
        }
        var nonce = asNonces.get(jkt, endpoint)
        for (attempt in 0..1) {
            val proof = try {
                DpopProof.create(
                    signer = key,
                    method = "POST",
                    targetUrl = endpoint,
                    nowEpochSeconds = clockEpochSeconds(),
                    accessToken = accessToken,
                    nonce = nonce,
                )
            } catch (e: DpopException) {
                throw OAuthException.Dpop(e)
            }
            val (resp, respBytes) = try {
                http.preparePost(endpoint) {
                    header(HttpHeaders.ContentType, "application/json")
                    header(HttpHeaders.Accept, "application/json")
                    header(HttpHeaders.Authorization, "DPoP $accessToken")
                    header("DPoP", proof)
                    setBody(bodyBytes)
                }.execute { it to readBoundedBytes(it, MAX_OAUTH_RESPONSE_BYTES) }
            } catch (e: CancellationException) {
                throw e
            } catch (t: Throwable) {
                throw OAuthException.Transport("OAuth device-delegation request failed: ${t.message}", t)
            }
            if (resp.status.value in 300..399) {
                throw OAuthException.Redirect()
            }
            val updatedNonce = runCatching {
                DpopProof.extractNonceHeader(resp.headers.getAll("DPoP-Nonce").orEmpty())
            }.getOrNull()
            if (updatedNonce != null) {
                asNonces.put(jkt, endpoint, updatedNonce)
                if (attempt == 0 && isUseDpopNonce(resp, respBytes)) {
                    nonce = updatedNonce
                    continue
                }
            }
            return resp to respBytes
        }
        error("unreachable")
    }

    private fun mapDeviceDelegationError(response: HttpResponse, bodyBytes: ByteArray): OAuthException {
        if (isUseDpopNonce(response, bodyBytes)) {
            return OAuthException.NonceRetryExhausted()
        }
        val retryAfter = response.headers[HttpHeaders.RetryAfter]?.trim()?.toLongOrNull()
        return when (oauthErrorCode(bodyBytes)) {
            "invalid_scope" -> OAuthException.InvalidScope()
            "invalid_grant" -> OAuthException.InvalidGrant()
            "unauthorized_client" -> OAuthException.UnauthorizedClient()
            "access_denied" -> OAuthException.AuthorizationRejected()
            "slow_down" -> OAuthException.DeviceDelegationRateLimited(retryAfter)
            "invalid_token" -> OAuthException.ExpiredSession()
            "invalid_request" -> OAuthException.InvalidRequest()
            else -> when (response.status.value) {
                429 -> OAuthException.DeviceDelegationRateLimited(retryAfter)
                401 -> OAuthException.ExpiredSession()
                else -> OAuthException.ServerStatus(response.status.value)
            }
        }
    }

    // -----------------------------------------------------------------------
    // Single-Flight Per-DID Refresh & Revocation
    // -----------------------------------------------------------------------

    suspend fun getSession(did: String): OAuthSession? =
        getSessionRecord(did)?.session

    suspend fun getSessionRecord(did: String): OAuthSessionRecord? =
        refreshStateFor(did).mutex.withLock {
            storage.getSession(did)
        }

    suspend fun refresh(did: String, force: Boolean = false): OAuthSession =
        refreshWithStatus(did, force).first

    suspend fun refreshWithResult(did: String, force: Boolean = false): TokenRefreshResult {
        val (session, didRefresh) = refreshWithStatus(did, force)
        return TokenRefreshResult(
            accessToken = session.accessToken,
            refreshToken = session.refreshToken,
            expiresIn = session.expiresInSeconds,
            didRefresh = didRefresh,
        )
    }

    suspend fun refreshWithStatus(did: String, force: Boolean = false): Pair<OAuthSession, Boolean> {
        val observed = storage.getSession(did) ?: throw OAuthException.MissingSession()
        return refreshGeneration(did, force, observed.generationHash())
    }

    private suspend fun refreshGeneration(
        did: String,
        force: Boolean,
        observedGen: ByteArray,
    ): Pair<OAuthSession, Boolean> {
        val state = refreshStateFor(did)

        return state.mutex.withLock {
            val current = storage.getSession(did) ?: throw OAuthException.MissingSession()
            val currentGen = current.generationHash()
            // Coalesce concurrent callers: if another coroutine already rotated the session, return it!
            if (!currentGen.contentEquals(observedGen)) {
                return@withLock current.session to true
            }

            val now = clockEpochSeconds()
            if (!force && !current.session.needsRefresh(now)) {
                return@withLock current.session to false
            }

            val refreshToken = current.session.refreshToken
            if (refreshToken == null) {
                if (!force && now < current.session.expiresAtEpochSeconds) {
                    return@withLock current.session to false
                }
                throw OAuthException.ExpiredSession()
            }
            if (now < state.retryAfterEpochSeconds) {
                throw OAuthException.RefreshBackoff()
            }

            val server = try {
                resolveAccountServer(current.account)
            } catch (e: OAuthException) {
                state.recordFailure(now, e)
                throw e
            }
            val key = boundKey(current.dpopKeyId, current.dpopJkt)
            val digest = state.burn(refreshToken)

            var serverAnsweredSuccess = false
            try {
                val (resp, bodyBytes) = sendAs(
                    server = server,
                    endpoint = AsEndpoint.Token,
                    parameters = listOf(
                        "grant_type" to "refresh_token",
                        "refresh_token" to refreshToken,
                    ),
                    key = key,
                )
                serverAnsweredSuccess = resp.status.value in 200..299
                requireSuccessStatus(resp, bodyBytes)
                requiredDpopNonce(resp)

                val newSession = try {
                    val tokens = decodeTokenResponse(bodyBytes)
                    val subjectDid = DID.parse(tokens.sub).value
                    if (subjectDid != did) throw OAuthException.InvalidResponse()
                    buildValidatedSession(tokens, did, clockEpochSeconds(), oldRefresh = refreshToken, expectedJkt = current.dpopJkt)
                } catch (t: Throwable) {
                    revokeReturnedBestEffort(server, key, bodyBytes)
                    if (t is OAuthException) throw t else throw OAuthException.InvalidResponse()
                }

                if (newSession.refreshToken == refreshToken) {
                    state.unburn(digest)
                }
                state.recordSuccess()
                val updatedRecord = current.copy(
                    account = current.account.copy(
                        authorizationServer = server.metadata,
                        expectedIssuer = server.issuer,
                    ),
                    session = newSession,
                )
                storage.saveSession(updatedRecord)
                newSession to true
            } catch (e: CancellationException) {
                if (!serverAnsweredSuccess) state.unburn(digest)
                throw e
            } catch (e: OAuthException) {
                val consumed = serverAnsweredSuccess || e is OAuthException.InvalidGrant
                if (!consumed) {
                    state.unburn(digest)
                }
                state.recordFailure(clockEpochSeconds(), e)
                throw e
            }
        }
    }

    suspend fun revokeSession(did: String): Boolean =
        refreshStateFor(did).mutex.withLock {
            val record = storage.getSession(did) ?: return@withLock false
            revokeRecordBestEffort(record)
        }

    suspend fun logout(did: String): Boolean {
        val state = refreshStateFor(did)
        return state.mutex.withLock {
            val record = storage.getSession(did)
            val revoked = if (record != null) revokeRecordBestEffort(record) else false
            if (record != null) {
                runCatching { keyStore.delete(record.dpopKeyId) }
                asNonces.clearKey(record.dpopJkt)
                resourceNonces.clearKey(record.dpopJkt)
            }
            storage.deleteSession(did)
            if (storage.getCurrentDid() == did) {
                storage.saveCurrentDid(null)
            }
            state.usedRefreshDigests.clear()
            state.recordSuccess()
            revoked
        }
    }

    // -----------------------------------------------------------------------
    // Sender-Constrained Resource Request Execution
    // -----------------------------------------------------------------------

    /**
     * Builds `Authorization: DPoP <accessToken>` and `DPoP: <proof>` headers for a request targeting
     * the account's bound PDS origin. Returns an empty map if [targetUrl] is cross-origin.
     */
    suspend fun prepareResourceHeaders(
        did: String,
        method: String,
        targetUrl: String,
    ): Map<String, String> {
        return signedResourceRequest(did, method, targetUrl)?.second.orEmpty()
    }

    private suspend fun signedResourceRequest(
        did: String,
        method: String,
        targetUrl: String,
    ): Pair<OAuthSessionRecord, Map<String, String>>? {
        var latest = getSessionRecord(did) ?: throw OAuthException.MissingSession()
        val origin = DpopProof.canonicalOrigin(targetUrl, allowFragment = false) ?: return null
        if (origin != latest.account.pds || !permitsUrl(origin)) return null
        if (latest.session.needsRefresh(clockEpochSeconds()) && latest.session.refreshToken != null) {
            refreshGeneration(did, force = false, latest.generationHash())
            latest = getSessionRecord(did) ?: throw OAuthException.MissingSession()
            if (latest.account.pds != origin) return null
        }
        val activeSession = latest.session
        if (clockEpochSeconds() >= activeSession.expiresAtEpochSeconds) throw OAuthException.ExpiredSession()
        val key = boundKey(latest.dpopKeyId, latest.dpopJkt)
        val nonce = resourceNonces.get(latest.dpopJkt, targetUrl)
        val proof = DpopProof.create(
            signer = key,
            method = method,
            targetUrl = targetUrl,
            nowEpochSeconds = clockEpochSeconds(),
            accessToken = activeSession.accessToken,
            nonce = nonce,
        )
        return latest to mapOf(
            HttpHeaders.Authorization to "DPoP ${activeSession.accessToken}",
            "DPoP" to proof,
        )
    }

    /**
     * Executes an authenticated HTTP request against the account's PDS, automatically handling
     * `DPoP-Nonce` challenges (`use_dpop_nonce`) and single-flight `401 invalid_token` refresh retries.
     */
    suspend fun sendResourceRequest(
        did: String,
        method: HttpMethod,
        targetUrl: String,
        headers: Map<String, String> = emptyMap(),
        body: ByteArray? = null,
    ): Pair<HttpResponse, ByteArray> {
        return withResourceAuthorization(did, method.value, targetUrl) { signed ->
            val (response, bytes) = http.prepareRequest(targetUrl) {
                this.method = method
                headers.forEach { (name, value) ->
                    if (!name.equals(HttpHeaders.Authorization, true) && !name.equals("DPoP", true)) {
                        header(name, value)
                    }
                }
                signed.forEach { (name, value) -> header(name, value) }
                if (body != null) setBody(body)
            }.execute { it to readBoundedBytes(it, 10 * 1024 * 1024) }
            ResourceAttempt(response, bytes, response to bytes)
        }
    }

    internal data class ResourceAttempt<T>(val response: HttpResponse, val diagnostic: ByteArray, val result: T)

    /** Use the same nonce and refresh policy for raw requests and generated XRPC calls. */
    internal suspend fun <T> withResourceAuthorization(
        did: String,
        method: String,
        targetUrl: String,
        send: suspend (Map<String, String>) -> ResourceAttempt<T>,
    ): T {
        var retriedNonce = false
        var retriedRefresh = false
        while (true) {
            val signed = signedResourceRequest(did, method, targetUrl)
            val (response, diagnostic, result) = send(signed?.second.orEmpty())
            val record = signed?.first ?: return result
            if (DpopProof.canonicalOrigin(response.call.request.url.toString()) != record.account.pds) {
                return result
            }
            val nonce = runCatching {
                DpopProof.extractNonceHeader(response.headers.getAll("DPoP-Nonce").orEmpty())
            }.getOrNull()
            if (nonce == null && response.status.value in 200..299) throw OAuthException.MissingNonce()
            if (nonce != null) resourceNonces.put(record.dpopJkt, targetUrl, nonce)
            if (!retriedNonce && nonce != null && isUseDpopNonce(response, diagnostic)) {
                retriedNonce = true
                continue
            }
            if (!retriedRefresh && isRefreshableTokenRejection(response, diagnostic)) {
                retriedRefresh = true
                refreshGeneration(did, force = true, record.generationHash())
                continue
            }
            return result
        }
    }

    // -----------------------------------------------------------------------
    // Internal AS Protocol & CAB Helpers
    // -----------------------------------------------------------------------

    private suspend fun sendAs(
        server: ValidatedAuthorizationServer,
        endpoint: AsEndpoint,
        parameters: List<Pair<String, String>>,
        key: DpopSigner,
    ): Pair<HttpResponse, ByteArray> {
        val url = when (endpoint) {
            AsEndpoint.Par -> server.parEndpoint
            AsEndpoint.Token -> server.tokenEndpoint
            AsEndpoint.Revoke -> server.revocationEndpoint ?: throw OAuthException.InvalidResponse()
        }
        if (!permitsUrl(url) || parameters.any { it.first in RESERVED_CLIENT_AUTH_PARAMS }) {
            throw OAuthException.InvalidResponse()
        }

        val jkt = try {
            key.thumbprint()
        } catch (e: DpopException) {
            throw OAuthException.Dpop(e)
        }
        var nonce = asNonces.get(jkt, url)

        for (attempt in 0..1) {
            // Fresh client assertion and fresh DPoP proof on EVERY attempt!
            val assertion = buildClientAssertion(server.issuer, key)
            val formBody = buildAsForm(parameters, config.clientId, assertion)
            val proof = try {
                DpopProof.create(
                    signer = key,
                    method = "POST",
                    targetUrl = url,
                    nowEpochSeconds = clockEpochSeconds(),
                    accessToken = null,
                    nonce = nonce,
                )
            } catch (e: DpopException) {
                throw OAuthException.Dpop(e)
            }

            val (resp, bodyBytes) = try {
                http.preparePost(url) {
                    header(HttpHeaders.ContentType, "application/x-www-form-urlencoded")
                    header(HttpHeaders.Accept, "application/json")
                    header("DPoP", proof)
                    setBody(formBody)
                }.execute { it to readBoundedBytes(it, MAX_OAUTH_RESPONSE_BYTES) }
            } catch (e: CancellationException) {
                throw e
            } catch (t: Throwable) {
                throw OAuthException.Transport("OAuth AS request failed: ${t.message}", t)
            }

            if (resp.status.value in 300..399) {
                throw OAuthException.Redirect()
            }
            val updatedNonce = runCatching {
                DpopProof.extractNonceHeader(resp.headers.getAll("DPoP-Nonce").orEmpty())
            }.getOrNull()

            if (updatedNonce != null) {
                asNonces.put(jkt, url, updatedNonce)
                if (attempt == 0 && isUseDpopNonce(resp, bodyBytes)) {
                    nonce = updatedNonce
                    continue
                }
            }
            return resp to bodyBytes
        }
        error("unreachable")
    }

    private suspend fun buildClientAssertion(issuer: String, dpopKey: DpopSigner): String? =
        when (val auth = config.authentication) {
            is ClientAuth.Public -> null
            is ClientAuth.PrivateKeyJwt -> {
                val now = clockEpochSeconds()
                val hdr = ClientAssertionHeader(alg = "ES256", typ = "JWT", kid = auth.signer.keyId)
                val clm = ClientAssertionClaims(
                    iss = config.clientId,
                    sub = config.clientId,
                    aud = issuer,
                    jti = randomBase64Url(24),
                    iat = now,
                    exp = now + 60L,
                )
                val hB64 = JwtBase64Url.encode(
                    StrictJson.STRICT_JSON.encodeToString(ClientAssertionHeader.serializer(), hdr).encodeToByteArray(),
                )
                val pB64 = JwtBase64Url.encode(
                    StrictJson.STRICT_JSON.encodeToString(ClientAssertionClaims.serializer(), clm).encodeToByteArray(),
                )
                val input = "$hB64.$pB64"
                val sig = auth.signer.sign(input.encodeToByteArray())
                if (!ATProtoCrypto.isLowS(sig, ATProtoCurve.P256)) {
                    throw OAuthException.Dpop(DpopException.CryptoFailure("AssertionSigner did not return low-S P-256 signature"))
                }
                "$input.${JwtBase64Url.encode(sig)}"
            }
            is ClientAuth.Cab -> {
                if (auth.clientId != config.clientId) {
                    throw OAuthException.AssertionBackend(AssertionBackendException.ClientIdMismatch())
                }
                fetchCabAssertion(auth.backendUrl, issuer, dpopKey)
            }
        }

    private suspend fun fetchCabAssertion(
        backendBaseUrl: String,
        issuer: String,
        dpopKey: DpopSigner,
    ): String {
        val validatedBase = OAuthOriginPolicy.validateEndpointUrl(backendBaseUrl, allowLoopback = config.allowLoopback)
            ?: throw OAuthException.AssertionBackend(AssertionBackendException.InvalidUrl())
        val baseUri = URI(validatedBase)
        if (baseUri.rawQuery != null) {
            throw OAuthException.AssertionBackend(AssertionBackendException.InvalidUrl())
        }
        val cabUrl = "${validatedBase.trimEnd('/')}/oauth/client-assertion"
        val expectedJkt = dpopKey.thumbprint()

        var cabNonce: String? = null
        for (attempt in 0..1) {
            val proof = DpopProof.create(
                signer = dpopKey,
                method = "POST",
                targetUrl = cabUrl,
                nowEpochSeconds = clockEpochSeconds(),
                accessToken = null,
                nonce = cabNonce,
            )
            val body = encodeForm(listOf("aud" to issuer))
            val (resp, respBytes) = try {
                http.preparePost(cabUrl) {
                    header(HttpHeaders.ContentType, "application/x-www-form-urlencoded")
                    header(HttpHeaders.Accept, "application/json")
                    header("DPoP", proof)
                    setBody(body)
                }.execute { it to readBoundedBytes(it, MAX_OAUTH_RESPONSE_BYTES) }
            } catch (e: CancellationException) {
                throw e
            } catch (t: Throwable) {
                throw OAuthException.Transport("CAB request failed: ${t.message}", t)
            }

            if (resp.status.value in 300..399) {
                throw OAuthException.Redirect()
            }
            if (resp.status.value == 200) {
                if (!isJsonContentType(resp)) {
                    throw OAuthException.AssertionBackend(AssertionBackendException.MalformedResponse())
                }
                val cab = try {
                    StrictJson.decode(respBytes, CabSuccessResponse.serializer()).first
                } catch (_: Exception) {
                    throw OAuthException.AssertionBackend(AssertionBackendException.MalformedResponse())
                }
                if (cab.client_id != config.clientId) {
                    throw OAuthException.AssertionBackend(AssertionBackendException.ClientIdMismatch())
                }
                validateCabAssertionJwt(cab.client_assertion, config.clientId, issuer, expectedJkt, clockEpochSeconds())
                return cab.client_assertion
            }

            val code = when (oauthErrorCode(respBytes)) {
                "use_dpop_nonce" -> AssertionBackendErrorCode.UseDpopNonce
                "invalid_dpop_proof" -> AssertionBackendErrorCode.InvalidDpopProof
                "invalid_request" -> AssertionBackendErrorCode.InvalidRequest
                "access_denied" -> AssertionBackendErrorCode.AccessDenied
                "rate_limited" -> AssertionBackendErrorCode.RateLimited
                else -> null
            }
            if (attempt == 0 && resp.status.value == 400 && code == AssertionBackendErrorCode.UseDpopNonce) {
                val fresh = try {
                    DpopProof.extractNonceHeader(resp.headers.getAll("DPoP-Nonce").orEmpty())
                } catch (e: DpopException) {
                    throw OAuthException.Dpop(e)
                } ?: throw OAuthException.AssertionBackend(AssertionBackendException.MissingNonce())
                cabNonce = fresh
                continue
            }
            throw OAuthException.AssertionBackend(AssertionBackendException.Rejected(resp.status.value, code))
        }
        error("unreachable")
    }

    private fun validateCabAssertionJwt(
        assertion: String,
        expectedClientId: String,
        expectedIssuer: String,
        expectedJkt: String,
        now: Long,
    ) {
        if (assertion.isEmpty()) throw OAuthException.AssertionBackend(AssertionBackendException.MalformedResponse())
        val parts = assertion.split('.')
        if (parts.size != 3) throw OAuthException.AssertionBackend(AssertionBackendException.MalformedResponse())
        val headerBytes = runCatching { JwtBase64Url.decode(parts[0], 4096) }.getOrNull()
            ?: throw OAuthException.AssertionBackend(AssertionBackendException.MalformedResponse())
        val claimBytes = runCatching { JwtBase64Url.decode(parts[1], 8192) }.getOrNull()
            ?: throw OAuthException.AssertionBackend(AssertionBackendException.MalformedResponse())
        val sigBytes = runCatching { JwtBase64Url.decode(parts[2], 64) }.getOrNull()
            ?: throw OAuthException.AssertionBackend(AssertionBackendException.MalformedResponse())
        if (sigBytes.size != 64) throw OAuthException.AssertionBackend(AssertionBackendException.MalformedResponse())

        val header = runCatching {
            StrictJson.decode(headerBytes, ClientAssertionHeader.serializer()).first
        }.getOrNull() ?: throw OAuthException.AssertionBackend(AssertionBackendException.MalformedResponse())
        if (header.alg != "ES256" || header.kid.isNullOrEmpty()) {
            throw OAuthException.AssertionBackend(AssertionBackendException.MalformedResponse())
        }

        val claims = runCatching {
            StrictJson.decode(claimBytes, ClientAssertionClaims.serializer(), setOf("iat", "exp")).first
        }.getOrNull() ?: throw OAuthException.AssertionBackend(AssertionBackendException.MalformedResponse())

        if (claims.iss != expectedClientId ||
            claims.sub != expectedClientId ||
            claims.aud != expectedIssuer ||
            claims.exp <= now ||
            (claims.iat != null && claims.iat > claims.exp)
        ) {
            throw OAuthException.AssertionBackend(AssertionBackendException.MalformedResponse())
        }
        if (claims.cnf != null && claims.cnf.jkt != expectedJkt) {
            throw OAuthException.AssertionBackend(AssertionBackendException.MalformedResponse())
        }
    }

    private suspend fun resolveAccountServer(account: OAuthAccount): ValidatedAuthorizationServer {
        val pdsOrigin = try {
            OAuthOriginPolicy.requireCanonicalOrigin(account.pds)
        } catch (e: OAuthMetadataException) {
            throw OAuthException.Metadata(e)
        }
        if (!permitsUrl(pdsOrigin)) throw OAuthException.IdentityResolutionFailed()

        val expectedIssuer = account.expectedIssuer
        if (expectedIssuer != null) {
            val canonIssuer = try {
                OAuthOriginPolicy.requireCanonicalOrigin(expectedIssuer)
            } catch (e: OAuthMetadataException) {
                throw OAuthException.Metadata(e)
            }
            if (!permitsUrl(canonIssuer) ||
                (OAuthOriginPolicy.isCanonicalLoopbackOriginOrUrl(canonIssuer) &&
                    !OAuthOriginPolicy.isCanonicalLoopbackOriginOrUrl(pdsOrigin))
            ) {
                throw OAuthException.IdentityResolutionFailed()
            }
        }

        val storedMeta = account.authorizationServer
        if (storedMeta == null) {
            val iss = expectedIssuer ?: throw OAuthException.MissingIssuer()
            return discoverPds(pdsOrigin, expectedIssuer = iss)
        }

        val server = try {
            storedMeta.validate(expectedIssuer ?: storedMeta.issuer, authMethod())
        } catch (e: OAuthMetadataException) {
            throw OAuthException.Metadata(e)
        }
        if (!permitsUrl(server.issuer)) throw OAuthException.IdentityResolutionFailed()
        try {
            server.validatesResource(pdsOrigin)
        } catch (e: OAuthMetadataException) {
            throw OAuthException.Metadata(e)
        }
        return server
    }

    private suspend fun revokeRecordBestEffort(record: OAuthSessionRecord): Boolean {
        val server = runCatching { resolveAccountServer(record.account) }.getOrNull() ?: return false
        if (server.revocationEndpoint == null) return false
        val key = runCatching { boundKey(record.dpopKeyId, record.dpopJkt) }.getOrNull() ?: return false
        val token = record.session.refreshToken ?: record.session.accessToken
        return runCatching {
            val (resp, _) = sendAs(server, AsEndpoint.Revoke, listOf("token" to token), key)
            resp.status.value == 200
        }.getOrDefault(false)
    }

    private suspend fun revokeReturnedBestEffort(
        server: ValidatedAuthorizationServer,
        key: DpopSigner,
        bodyBytes: ByteArray,
    ) {
        if (server.revocationEndpoint == null) return
        val obj = runCatching {
            StrictJson.decodeObject(bodyBytes).first
        }.getOrNull() ?: return
        for (field in listOf("refresh_token", "access_token")) {
            val tok = (obj[field] as? JsonPrimitive)?.takeIf { it.isString }?.content
            if (!tok.isNullOrEmpty()) {
                runCatching { sendAs(server, AsEndpoint.Revoke, listOf("token" to tok), key) }
                break
            }
        }
    }

    private suspend fun boundKey(keyId: String, expectedJkt: String): DpopSigner {
        val key = keyStore.get(keyId) ?: throw OAuthException.KeyBindingMismatch()
        val actualJkt = runCatching { key.thumbprint() }.getOrNull() ?: throw OAuthException.KeyBindingMismatch()
        if (actualJkt != expectedJkt) throw OAuthException.KeyBindingMismatch()
        return key
    }

    private fun refreshStateFor(did: String): PerDidRefreshState =
        refreshStates.computeIfAbsent(did) { PerDidRefreshState() }

    private fun authMethod(): ClientAuthenticationMethod = when (config.authentication) {
        is ClientAuth.Public -> ClientAuthenticationMethod.Public
        is ClientAuth.PrivateKeyJwt, is ClientAuth.Cab -> ClientAuthenticationMethod.PrivateKeyJwt
    }

    private fun permitsUrl(url: String): Boolean =
        !OAuthOriginPolicy.isCanonicalLoopbackOriginOrUrl(url) || config.allowLoopback

    companion object {
        private const val ASSERTION_TYPE = "urn:ietf:params:oauth:client-assertion-type:jwt-bearer"
        private const val MAX_OAUTH_RESPONSE_BYTES = 128 * 1024
        private val RESERVED_CLIENT_AUTH_PARAMS = setOf("client_id", "client_assertion_type", "client_assertion")
        private val SECURE_RANDOM = SecureRandom()

        private fun randomBase64Url(numBytes: Int): String {
            val bytes = ByteArray(numBytes)
            SECURE_RANDOM.nextBytes(bytes)
            return JwtBase64Url.encode(bytes)
        }

        private fun buildAsForm(
            parameters: List<Pair<String, String>>,
            clientId: String,
            assertion: String?,
        ): String {
            val all = ArrayList<Pair<String, String>>(parameters.size + 3)
            all.addAll(parameters)
            all.add("client_id" to clientId)
            if (assertion != null) {
                all.add("client_assertion_type" to ASSERTION_TYPE)
                all.add("client_assertion" to assertion)
            }
            return encodeForm(all)
        }

        internal fun encodeForm(pairs: List<Pair<String, String>>): String =
            pairs.joinToString("&") { (k, v) ->
                "${URLEncoder.encode(k, Charsets.UTF_8)}=${URLEncoder.encode(v, Charsets.UTF_8)}"
            }

        private fun isJsonContentType(response: HttpResponse): Boolean {
            val ct = response.headers[HttpHeaders.ContentType] ?: return false
            return ct.substringBefore(';').trim().equals("application/json", ignoreCase = true)
        }

        private suspend fun readBoundedBytes(response: HttpResponse, maxBytes: Int): ByteArray {
            val declared = response.headers[HttpHeaders.ContentLength]?.toLongOrNull()
            if (declared != null && declared > maxBytes) {
                throw OAuthException.InvalidResponse()
            }
            val channel = response.bodyAsChannel()
            val out = ByteArrayOutputStream()
            val buf = ByteArray(8192)
            var total = 0
            while (!channel.isClosedForRead) {
                val n = channel.readAvailable(buf, 0, buf.size)
                if (n < 0) break
                if (n > 0) {
                    total += n
                    if (total > maxBytes) {
                        throw OAuthException.InvalidResponse()
                    }
                    out.write(buf, 0, n)
                }
            }
            return out.toByteArray()
        }

        private fun oauthErrorCode(bodyBytes: ByteArray): String? =
            runCatching {
                StrictJson.decode(bodyBytes, OAuthErrorBody.serializer()).first.error
            }.getOrNull()

        private fun isUseDpopNonce(response: HttpResponse, bodyBytes: ByteArray): Boolean {
            if (response.status.value != 400 && response.status.value != 401) return false
            return oauthErrorCode(bodyBytes) == "use_dpop_nonce" ||
                DpopProof.wwwAuthenticateHasError(response.headers.getAll(HttpHeaders.WWWAuthenticate).orEmpty(), "use_dpop_nonce")
        }

        internal fun isRefreshableTokenRejection(response: HttpResponse, bodyBytes: ByteArray): Boolean {
            val code = oauthErrorCode(bodyBytes)
            val wwwAuth = response.headers.getAll(HttpHeaders.WWWAuthenticate).orEmpty()
            return when (response.status.value) {
                400 -> code == "ExpiredToken"
                401 -> {
                    if (DpopProof.wwwAuthenticateHasError(wwwAuth, "insufficient_scope") ||
                        DpopProof.wwwAuthenticateHasError(wwwAuth, "invalid_dpop_proof") ||
                        DpopProof.wwwAuthenticateHasError(wwwAuth, "use_dpop_nonce")
                    ) {
                        return false
                    }
                    when (code) {
                        "invalid_token", "ExpiredToken", "InvalidToken" -> true
                        null -> DpopProof.wwwAuthenticateHasError(wwwAuth, "invalid_token")
                        else -> false
                    }
                }
                else -> false
            }
        }

        private fun requireSuccessStatus(response: HttpResponse, bodyBytes: ByteArray) {
            if (response.status.value in 200..299) return
            if ((response.status.value == 400 || response.status.value == 401) &&
                oauthErrorCode(bodyBytes) == "invalid_grant"
            ) {
                throw OAuthException.InvalidGrant()
            }
            if (isUseDpopNonce(response, bodyBytes)) {
                throw OAuthException.NonceRetryExhausted()
            }
            throw OAuthException.ServerStatus(response.status.value)
        }

        private fun requiredDpopNonce(response: HttpResponse): String =
            runCatching {
                DpopProof.extractNonceHeader(response.headers.getAll("DPoP-Nonce").orEmpty())
            }.getOrNull() ?: throw OAuthException.MissingNonce()

        private fun decodeTokenResponse(bodyBytes: ByteArray): TokenResponse =
            try {
                StrictJson.decode(bodyBytes, TokenResponse.serializer(), setOf("expires_in")).first
            } catch (_: Exception) {
                throw OAuthException.InvalidResponse()
            }

        private fun buildValidatedSession(
            tokens: TokenResponse,
            did: String,
            now: Long,
            oldRefresh: String?,
            expectedJkt: String,
        ): OAuthSession {
            if (!tokens.token_type.equals("DPoP", ignoreCase = true) ||
                !isValidAccessToken(tokens.access_token) ||
                tokens.refresh_token?.isEmpty() == true ||
                (tokens.dpop_jkt != null && tokens.dpop_jkt != expectedJkt)
            ) {
                throw OAuthException.InvalidResponse()
            }
            val scope = runCatching { ScopeSet.parse(tokens.scope) }.getOrNull()
                ?: throw OAuthException.InvalidResponse()
            if (!scope.includesAtproto()) {
                throw OAuthException.InvalidResponse()
            }
            val expiresIn = tokens.expires_in ?: 300L
            if (expiresIn <= 0L || runCatching { Math.addExact(now, expiresIn) }.isFailure) {
                throw OAuthException.InvalidResponse()
            }
            return OAuthSession(
                did = did,
                accessToken = tokens.access_token,
                refreshToken = tokens.refresh_token ?: oldRefresh,
                createdAtEpochSeconds = now,
                expiresInSeconds = expiresIn,
                scope = scope.scopeString(),
            )
        }

        internal fun isValidAccessToken(token: String): Boolean {
            val base = token.trimEnd('=')
            return base.isNotEmpty() && base.all { c ->
                (c in 'A'..'Z') || (c in 'a'..'z') || (c in '0'..'9') ||
                    c == '-' || c == '.' || c == '_' || c == '~' || c == '+' || c == '/'
            }
        }

        private fun isValidStatePrefix(prefix: String): Boolean =
            prefix.isNotEmpty() && prefix.length <= 64 && prefix.all { c ->
                (c in 'A'..'Z') || (c in 'a'..'z') || (c in '0'..'9') ||
                    c == '-' || c == '_' || c == '.' || c == '~'
            }

        private fun isValidState(state: String): Boolean {
            val lastDot = state.lastIndexOf('.')
            val suffix = if (lastDot >= 0) {
                val prefix = state.substring(0, lastDot)
                if (!isValidStatePrefix(prefix)) return false
                state.substring(lastDot + 1)
            } else {
                state
            }
            return suffix.length == 43 && suffix.all { c ->
                (c in 'A'..'Z') || (c in 'a'..'z') || (c in '0'..'9') || c == '-' || c == '_'
            }
        }

        private fun callbackParameter(uri: URI, name: String): String? {
            val rawQuery = uri.rawQuery ?: return null
            var found: String? = null
            for (pair in rawQuery.split('&')) {
                if (pair.isEmpty()) continue
                val eq = pair.indexOf('=')
                val k = URLDecoder.decode(if (eq >= 0) pair.substring(0, eq) else pair, Charsets.UTF_8)
                if (k == name) {
                    if (found != null) throw OAuthException.InvalidCallback()
                    val v = if (eq >= 0) URLDecoder.decode(pair.substring(eq + 1), Charsets.UTF_8) else ""
                    if (v.isEmpty()) throw OAuthException.InvalidCallback()
                    found = v
                }
            }
            return found
        }

        private fun sameRedirect(callback: URI, expected: URI): Boolean {
            val cbScheme = callback.scheme?.lowercase() ?: return false
            val exScheme = expected.scheme?.lowercase() ?: return false
            if (cbScheme != exScheme) return false
            if ((callback.host?.lowercase()) != (expected.host?.lowercase())) return false
            if (normalizedPort(callback) != normalizedPort(expected)) return false
            val cbPath = callback.rawPath?.ifEmpty { "/" } ?: "/"
            val exPath = expected.rawPath?.ifEmpty { "/" } ?: "/"
            if (cbPath != exPath) return false
            if (callback.rawUserInfo != null || callback.rawFragment != null) return false

            val exQuery = expected.rawQuery
            if (exQuery != null) {
                for (pair in exQuery.split('&')) {
                    if (pair.isEmpty()) continue
                    val eq = pair.indexOf('=')
                    val k = URLDecoder.decode(if (eq >= 0) pair.substring(0, eq) else pair, Charsets.UTF_8)
                    val v = if (eq >= 0) URLDecoder.decode(pair.substring(eq + 1), Charsets.UTF_8) else ""
                    val actual = runCatching { callbackParameter(callback, k) }.getOrNull()
                    if (actual != v) return false
                }
            }
            return true
        }

        private fun normalizedPort(uri: URI): Int {
            if (uri.port > 0) return uri.port
            return when (uri.scheme?.lowercase()) {
                "https" -> 443
                "http" -> 80
                else -> -1
            }
        }
    }
}
