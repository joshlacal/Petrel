package blue.catbird.petrel.oauth.server

import blue.catbird.petrel.auth.dpop.DpopProof
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.auth.dpop.EcPublicJwk
import blue.catbird.petrel.auth.service.JwtBase64Url
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.oauth.scopes.AtProtoScope
import java.net.URI
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.PriorityQueue
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * Case-insensitive HTTP header multi-map for framework-agnostic OAuth 2.1 request/response handling.
 */
class OAuthHttpHeaders(initial: List<Pair<String, String>> = emptyList()) {
    private val entries = ArrayList<Pair<String, String>>(initial.size)

    init {
        for ((k, v) in initial) {
            entries.add(k to v)
        }
    }

    fun add(name: String, value: String) {
        entries.add(name to value)
    }

    fun set(name: String, value: String) {
        entries.removeAll { it.first.equals(name, ignoreCase = true) }
        entries.add(name to value)
    }

    fun values(name: String): List<String> =
        entries.filter { it.first.equals(name, ignoreCase = true) }.map { it.second }

    fun single(name: String): String? {
        val found = values(name)
        return if (found.size == 1) found[0] else null
    }

    fun first(name: String): String? =
        entries.firstOrNull { it.first.equals(name, ignoreCase = true) }?.second

    fun all(): List<Pair<String, String>> = entries.toList()

    /**
     * Rejects control characters (`\r`, `\n`, `\u0000`) in header names or values.
     */
    fun validate() {
        require(entries.size <= 128) { "too many HTTP headers" }
        for ((name, value) in entries) {
            require(name.isNotEmpty() && name.length <= 256) { "invalid header name" }
            require(name.all { it.code in 0x21..0x7E && it != ':' }) { "invalid characters in header name" }
            require(value.length <= 16 * 1024) { "header value exceeds maximum size" }
            require(value.none { it == '\r' || it == '\n' || it == '\u0000' }) { "control characters in header value" }
        }
    }
}

/**
 * Framework-agnostic inbound HTTP request passed to [OAuthAuthorizationServer.handle].
 */
class OAuthHttpRequest(
    val method: String,
    val path: String,
    val query: String? = null,
    val headers: OAuthHttpHeaders = OAuthHttpHeaders(),
    val body: ByteArray = ByteArray(0),
    val remoteAddress: String? = null,
)

/**
 * Framework-agnostic outbound HTTP response returned by [OAuthAuthorizationServer.handle].
 */
class OAuthHttpResponse(
    val status: Int,
    val headers: OAuthHttpHeaders = OAuthHttpHeaders(),
    val body: ByteArray = ByteArray(0),
) {
    fun bodyUtf8(): String = body.decodeToString()
}

/**
 * Route descriptor for embedding [OAuthAuthorizationServer] into any HTTP router.
 */
data class OAuthRoute(
    val method: String,
    val path: String,
)

/**
 * Access-token wire representation issued by [OAuthAuthorizationServer].
 */
sealed class OAuthAccessTokenFormat {
    /**
     * High-entropy 256-bit random opaque tokens validated via shared [OAuthServerStore].
     */
    data object Opaque : OAuthAccessTokenFormat()

    /**
     * RFC 9068 `at+jwt` signed access tokens (`ES256` or `ES256K`), verifiable statelessly via `/oauth/jwks`
     * or statefully with immediate revocation via shared [OAuthServerStore].
     */
    data class SignedJwt(
        val keyPair: ATProtoCrypto.KeyPair,
        val keyId: String,
    ) : OAuthAccessTokenFormat() {
        init {
            require(keyId.isNotBlank() && keyId.length <= 128) { "SignedJwt keyId must be non-blank" }
        }
    }
}

/**
 * Clock abstraction for deterministic unit and adversarial testing of [OAuthAuthorizationServer].
 */
fun interface OAuthServerClock {
    fun nowEpochSeconds(): Long
}

object SystemOAuthServerClock : OAuthServerClock {
    override fun nowEpochSeconds(): Long = System.currentTimeMillis() / 1000L
}

/**
 * Validated configuration for an AT Protocol OAuth 2.1 Authorization Server.
 */
data class OAuthServerConfig(
    val issuer: String,
    val serverSecret: ByteArray = generateRandomSecret(),
    val resource: String = issuer,
    val accessTokenFormat: OAuthAccessTokenFormat = OAuthAccessTokenFormat.Opaque,
    val retiringVerificationKeys: List<ServerJwk> = emptyList(),
    val scopesSupported: List<String> = listOf(
        "atproto",
        "transition:generic",
        "transition:email",
        "transition:chat.bsky",
    ),
    val serviceName: String = "Petrel OAuth Server",
    val accessTokenTtlSeconds: Long = 300L,
    val publicClientRefreshTtlSeconds: Long = 14L * 86_400L,
    val confidentialClientRefreshTtlSeconds: Long = 90L * 86_400L,
    val publicClientSessionLifetimeSeconds: Long = 14L * 86_400L,
    val confidentialClientSessionLifetimeSeconds: Long = 365L * 86_400L,
    val deviceDelegationEnabled: Boolean = false,
    val parTtlSeconds: Long = 90L,
    val codeTtlSeconds: Long = 60L,
    val browserFlowTtlSeconds: Long = 600L,
    val dpopNonceRotationSeconds: Long = 60L,
    val dpopNonceAcceptedPreviousBuckets: Int = 2,
    val requireDpopNonceOnPar: Boolean = true,
    val requireDpopNonceOnToken: Boolean = true,
    val allowLoopbackHttp: Boolean = false,
    val secureCookies: Boolean = issuer.startsWith("https://"),
    val trustedClientIds: Set<String> = emptySet(),
    val maxFormBodyBytes: Int = 32 * 1024,
) {
    init {
        validateOriginUrl(issuer, role = "issuer", requireOriginOnly = true, allowLoopbackHttp = allowLoopbackHttp)
        validateOriginUrl(resource, role = "resource", requireOriginOnly = false, allowLoopbackHttp = allowLoopbackHttp)
        if (issuer.startsWith("https://")) {
            require(secureCookies && requireDpopNonceOnPar && requireDpopNonceOnToken) {
                "HTTPS issuers require secure cookies and DPoP nonces"
            }
        }
        require(serverSecret.size >= 32) { "serverSecret must be at least 32 bytes" }
        require(scopesSupported.isNotEmpty() && scopesSupported.size <= 64) { "scopesSupported must have 1..64 scopes" }
        require(scopesSupported.toSet().size == scopesSupported.size) { "scopesSupported must not contain duplicates" }
        require(scopesSupported.all { s -> s.isNotEmpty() && s.length <= 256 && s.all { it.code in 0x21..0x7E } }) {
            "scopesSupported entries must be printable ASCII tokens"
        }
        require(scopesSupported.any { runCatching { AtProtoScope.parse(it) }.getOrNull() is AtProtoScope.Atproto }) {
            "scopesSupported must include 'atproto'"
        }
        require(accessTokenTtlSeconds in 1L..900L) {
            "accessTokenTtlSeconds must be in 1..900 seconds per ATProto OAuth profile"
        }
        require(parTtlSeconds in 10L..600L) { "parTtlSeconds must be in 10..600" }
        require(codeTtlSeconds in 10L..300L) { "codeTtlSeconds must be in 10..300" }
        require(browserFlowTtlSeconds in 30L..1800L) { "browserFlowTtlSeconds must be in 30..1800" }
        require(dpopNonceRotationSeconds in 5L..600L) { "dpopNonceRotationSeconds must be in 5..600" }
        require(dpopNonceAcceptedPreviousBuckets in 0..5) { "dpopNonceAcceptedPreviousBuckets must be in 0..5" }
    }

    override fun equals(other: Any?): Boolean =
        this === other || (other is OAuthServerConfig && issuer == other.issuer && resource == other.resource)

    override fun hashCode(): Int = 31 * issuer.hashCode() + resource.hashCode()

    companion object {
        private val RNG = SecureRandom()

        fun generateRandomSecret(): ByteArray = ByteArray(32).also { RNG.nextBytes(it) }

        internal fun validateOriginUrl(
            url: String,
            role: String,
            requireOriginOnly: Boolean,
            allowLoopbackHttp: Boolean,
        ) {
            require(!url.endsWith("/")) { "OAuth $role URL must not have a trailing slash: $url" }
            require(url.length <= 2048) { "OAuth $role URL exceeds maximum length" }
            val canonical = DpopProof.canonicalOrigin(url, allowFragment = false)
                ?: throw IllegalArgumentException("Invalid OAuth $role URL: $url")
            val uri = URI(url)
            val scheme = uri.scheme.lowercase()
            if (scheme == "http") {
                require(allowLoopbackHttp) {
                    "HTTP OAuth $role URL requires allowLoopbackHttp = true: $url"
                }
            }
            if (scheme == "https") {
                require(uri.port != 443) { "OAuth $role URL must omit default port 443: $url" }
            }
            require(uri.rawQuery == null && uri.rawFragment == null && uri.rawUserInfo == null) {
                "OAuth $role URL must not carry query, fragment, or userinfo: $url"
            }
            if (requireOriginOnly) {
                require(uri.rawPath.isNullOrEmpty()) { "OAuth $role URL must be a bare origin without path: $url" }
                require(url == canonical) { "OAuth $role URL must be in canonical origin form ($canonical): $url" }
            }
        }
    }
}

/**
 * Authenticated local account returned by [OAuthAccountAuthenticator].
 */
data class OAuthServerAccount(
    val did: String,
    val handle: String? = null,
) {
    init {
        require(DID.isValidDID(did)) { "Invalid OAuth account DID" }
    }
}

/**
 * Pluggable account backend used by [OAuthAuthorizationServer] during browser sign-in and token validation.
 */
interface OAuthAccountAuthenticator {
    suspend fun authenticate(
        identifier: String,
        password: String,
        clientId: String,
        remoteAddress: String?,
    ): OAuthServerAccount?

    suspend fun getAccount(did: String): OAuthServerAccount?

    suspend fun resolveLoginHint(hint: String): String? = null
}

/**
 * Domain-separated HMAC-SHA256 digest helper ensuring raw tokens, codes, and nonces are never stored in cleartext.
 */
class OAuthKeyedDigest(secret: ByteArray) {
    private val keyBytes = secret.copyOf()

    enum class Purpose(val tag: String) {
        PKCE("pkce-challenge"),
        STATE("oauth-state"),
        REQUEST_URI("par-request-uri"),
        AUTH_CODE("auth-code"),
        ACCESS_TOKEN("access-token"),
        REFRESH_TOKEN("refresh-token"),
        BROWSER_FLOW("browser-flow"),
        REPLAY_JTI("replay-jti"),
    }

    fun digest(value: String, purpose: Purpose): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(keyBytes, "HmacSHA256"))
        mac.update("petrel-oauth-v1:".encodeToByteArray())
        mac.update(purpose.tag.encodeToByteArray())
        mac.update(byteArrayOf(0))
        mac.update(value.encodeToByteArray())
        return JwtBase64Url.encode(mac.doFinal())
    }

    companion object {
        fun constantTimeEquals(a: String, b: String): Boolean =
            MessageDigest.isEqual(a.encodeToByteArray(), b.encodeToByteArray())
    }
}

enum class OAuthResponseMode(val wireValue: String) {
    QUERY("query"),
    FRAGMENT("fragment"),
    ;

    companion object {
        fun parse(raw: String): OAuthResponseMode? = when (raw) {
            "query" -> QUERY
            "fragment" -> FRAGMENT
            else -> null
        }
    }
}

/**
 * Confidential client signing key binding recorded at PAR and verified on code exchange and refresh.
 */
data class OAuthClientKeyBinding(
    val keyId: String?,
    val thumbprint: String,
    val algorithm: String,
)

data class OAuthStoredPar(
    val requestUriDigest: String,
    val clientId: String,
    val redirectUri: String,
    val requestedScope: String,
    val codeChallenge: String,
    val state: String?,
    val responseMode: OAuthResponseMode,
    val dpopJkt: String,
    val clientKey: OAuthClientKeyBinding?,
    val loginHint: String?,
    val createdAtEpochSeconds: Long,
    val expiresAtEpochSeconds: Long,
    val effectiveScopes: List<String>,
    val signInAttempts: Int = 0,
)

data class OAuthBrowserFlow(
    val csrfToken: String,
    val cookieSecretDigest: String,
    val requestUri: String,
    val requestUriDigest: String,
    val clientId: String,
    val redirectUri: String,
    val authenticatedSubject: String? = null,
    val authenticatedAtEpochSeconds: Long? = null,
    val createdAtEpochSeconds: Long,
    val expiresAtEpochSeconds: Long,
)

data class OAuthStoredAuthCode(
    val codeDigest: String,
    val sessionId: String,
    val subject: String,
    val handle: String?,
    val clientId: String,
    val redirectUri: String,
    val requestedScope: String,
    val grantedScopes: List<String>,
    val codeChallenge: String,
    val dpopJkt: String,
    val clientKey: OAuthClientKeyBinding?,
    val refreshAllowed: Boolean,
    val expiresAtEpochSeconds: Long,
)

data class OAuthIssuedTokenDigests(
    val accessTokenDigest: String,
    val accessExpiresAtEpochSeconds: Long,
    val refreshTokenDigest: String?,
    val refreshExpiresAtEpochSeconds: Long?,
)

data class OAuthStoredSession(
    val sessionId: String,
    val subject: String,
    val handle: String?,
    val clientId: String,
    val requestedScope: String,
    val grantedScopes: List<String>,
    val dpopJkt: String,
    val clientKey: OAuthClientKeyBinding?,
    val accessTokenDigest: String,
    val accessExpiresAtEpochSeconds: Long,
    val refreshTokenDigest: String?,
    val refreshExpiresAtEpochSeconds: Long?,
    val sessionExpiresAtEpochSeconds: Long,
    val revokedAtEpochSeconds: Long? = null,
) {
    fun isActiveAt(nowEpochSeconds: Long): Boolean =
        revokedAtEpochSeconds == null && nowEpochSeconds < sessionExpiresAtEpochSeconds
}

sealed class OAuthCodeRedeemResult {
    data class Redeemed(val code: OAuthStoredAuthCode) : OAuthCodeRedeemResult()
    data object Replayed : OAuthCodeRedeemResult()
    data object Invalid : OAuthCodeRedeemResult()
}

sealed class OAuthRefreshRotateResult {
    data class Rotated(val session: OAuthStoredSession) : OAuthRefreshRotateResult()
    data object Replayed : OAuthRefreshRotateResult()
    data object Revoked : OAuthRefreshRotateResult()
    data object Invalid : OAuthRefreshRotateResult()
}

/**
 * Storage contract for [OAuthAuthorizationServer] and [OAuthResourceServerVerifier].
 */
interface OAuthServerStore {
    suspend fun storePar(record: OAuthStoredPar)
    suspend fun getPar(requestUriDigest: String, nowEpochSeconds: Long): OAuthStoredPar?
    suspend fun consumePar(requestUriDigest: String, nowEpochSeconds: Long): OAuthStoredPar?

    suspend fun reserveSignInAttempt(requestUriDigest: String, nowEpochSeconds: Long, limit: Int): Boolean

    suspend fun storeBrowserFlow(flow: OAuthBrowserFlow)
    suspend fun getBrowserFlow(csrfToken: String, nowEpochSeconds: Long): OAuthBrowserFlow?
    suspend fun updateBrowserFlow(flow: OAuthBrowserFlow)
    suspend fun deleteBrowserFlow(csrfToken: String)

    suspend fun storeAuthCode(code: OAuthStoredAuthCode, nowEpochSeconds: Long)
    suspend fun redeemAuthCode(
        codeDigest: String,
        nowEpochSeconds: Long,
        issuedTokens: (OAuthStoredAuthCode) -> Pair<OAuthIssuedTokenDigests, Long>,
        verifyBinding: (OAuthStoredAuthCode) -> Boolean,
    ): OAuthCodeRedeemResult

    suspend fun getActiveSessionByAccessToken(accessTokenDigest: String, nowEpochSeconds: Long): OAuthStoredSession?
    suspend fun getSessionByRefreshToken(refreshTokenDigest: String): OAuthStoredSession?
    suspend fun lookupSessionByAnyToken(tokenDigest: String): OAuthStoredSession?

    suspend fun rotateRefreshToken(
        presentedRefreshDigest: String,
        nowEpochSeconds: Long,
        mintReplacement: (OAuthStoredSession) -> OAuthIssuedTokenDigests,
        verifyBinding: (OAuthStoredSession) -> Boolean,
    ): OAuthRefreshRotateResult

    suspend fun revokeSession(sessionId: String, nowEpochSeconds: Long)

    /**
     * Atomically reserves `(namespace, jtiDigest)` until [expiresAtEpochSeconds].
     * Returns `true` if fresh, or `false` if replayed or capacity is exhausted (fail-closed).
     */
    suspend fun reserveReplay(namespace: String, jtiDigest: String, nowEpochSeconds: Long, expiresAtEpochSeconds: Long): Boolean
}

class OAuthStoreCapacityException : IllegalStateException("OAuth store is at capacity")

/**
 * Thread-safe bounded in-memory [OAuthServerStore] with single-use PAR/code linearizability,
 * refresh-token family replay detection, immediate access/refresh revocation, and min-heap JTI replay eviction.
 */
class InMemoryOAuthServerStore(
    private val maxReplayEntries: Int = 65_536,
    private val maxEntriesPerIndex: Int = 65_536,
) : OAuthServerStore {
    init {
        require(maxReplayEntries > 0 && maxEntriesPerIndex > 0)
    }

    private val lock = Any()

    private val pars = HashMap<String, OAuthStoredPar>()
    private val flows = HashMap<String, OAuthBrowserFlow>()

    private data class CodeEntry(
        val record: OAuthStoredAuthCode,
        var redeemedSessionId: String? = null,
    )

    private val codes = HashMap<String, CodeEntry>()
    private val sessions = HashMap<String, OAuthStoredSession>()
    private val accessIndex = HashMap<String, String>() // accessTokenDigest -> sessionId
    private val refreshHistoryIndex = HashMap<String, String>() // current & historical refreshTokenDigest -> sessionId

    private data class ReplayHeapNode(val key: String, val expiresAt: Long) : Comparable<ReplayHeapNode> {
        override fun compareTo(other: ReplayHeapNode): Int = expiresAt.compareTo(other.expiresAt)
    }

    private val replayMap = HashMap<String, Long>()
    private val replayHeap = PriorityQueue<ReplayHeapNode>()

    private var nextCleanup = Long.MIN_VALUE

    // Called under lock before inserts. Keep refresh history until its session ends.
    private fun ensureSpace(index: Map<*, *>, now: Long) {
        if (index.size < maxEntriesPerIndex) return
        if (now >= nextCleanup) {
            pars.entries.removeIf { now >= it.value.expiresAtEpochSeconds }
            flows.entries.removeIf { now >= it.value.expiresAtEpochSeconds }
            codes.entries.removeIf { now >= it.value.record.expiresAtEpochSeconds }
            sessions.entries.removeIf { !it.value.isActiveAt(now) }
            accessIndex.entries.removeIf { it.value !in sessions }
            refreshHistoryIndex.entries.removeIf { it.value !in sessions }
            nextCleanup = now + 1
        }
        if (index.size >= maxEntriesPerIndex) throw OAuthStoreCapacityException()
    }

    override suspend fun storePar(record: OAuthStoredPar) {
        synchronized(lock) {
            ensureSpace(pars, record.createdAtEpochSeconds)
            pars[record.requestUriDigest] = record
        }
    }

    override suspend fun getPar(requestUriDigest: String, nowEpochSeconds: Long): OAuthStoredPar? =
        synchronized(lock) {
            val rec = pars[requestUriDigest] ?: return null
            if (nowEpochSeconds >= rec.expiresAtEpochSeconds) {
                pars.remove(requestUriDigest)
                return null
            }
            rec
        }

    override suspend fun consumePar(requestUriDigest: String, nowEpochSeconds: Long): OAuthStoredPar? =
        synchronized(lock) {
            val rec = pars.remove(requestUriDigest) ?: return null
            if (nowEpochSeconds >= rec.expiresAtEpochSeconds) return null
            rec
        }

    override suspend fun reserveSignInAttempt(requestUriDigest: String, nowEpochSeconds: Long, limit: Int): Boolean =
        synchronized(lock) {
            val par = pars[requestUriDigest] ?: return false
            if (nowEpochSeconds >= par.expiresAtEpochSeconds || par.signInAttempts >= limit) return false
            pars[requestUriDigest] = par.copy(signInAttempts = par.signInAttempts + 1)
            true
        }

    override suspend fun storeBrowserFlow(flow: OAuthBrowserFlow) {
        synchronized(lock) {
            ensureSpace(flows, flow.createdAtEpochSeconds)
            flows[flow.csrfToken] = flow
        }
    }

    override suspend fun getBrowserFlow(csrfToken: String, nowEpochSeconds: Long): OAuthBrowserFlow? =
        synchronized(lock) {
            val flow = flows[csrfToken] ?: return null
            if (nowEpochSeconds >= flow.expiresAtEpochSeconds) {
                flows.remove(csrfToken)
                return null
            }
            flow
        }

    override suspend fun updateBrowserFlow(flow: OAuthBrowserFlow) {
        synchronized(lock) {
            flows.replace(flow.csrfToken, flow)
        }
    }

    override suspend fun deleteBrowserFlow(csrfToken: String) {
        synchronized(lock) {
            flows.remove(csrfToken)
        }
    }

    override suspend fun storeAuthCode(code: OAuthStoredAuthCode, nowEpochSeconds: Long) {
        synchronized(lock) {
            ensureSpace(codes, nowEpochSeconds)
            codes[code.codeDigest] = CodeEntry(code)
        }
    }

    override suspend fun redeemAuthCode(
        codeDigest: String,
        nowEpochSeconds: Long,
        issuedTokens: (OAuthStoredAuthCode) -> Pair<OAuthIssuedTokenDigests, Long>,
        verifyBinding: (OAuthStoredAuthCode) -> Boolean,
    ): OAuthCodeRedeemResult = synchronized(lock) {
        val entry = codes[codeDigest] ?: return OAuthCodeRedeemResult.Invalid
        if (nowEpochSeconds >= entry.record.expiresAtEpochSeconds) {
            codes.remove(codeDigest)
            return OAuthCodeRedeemResult.Invalid
        }
        if (!verifyBinding(entry.record)) return OAuthCodeRedeemResult.Invalid
        entry.redeemedSessionId?.let {
            revokeSessionLocked(it, nowEpochSeconds)
            return OAuthCodeRedeemResult.Replayed
        }
        ensureSpace(sessions, nowEpochSeconds)
        if (entry.record.refreshAllowed) ensureSpace(refreshHistoryIndex, nowEpochSeconds)
        val (tokens, sessionExpiresAt) = issuedTokens(entry.record)
        val sessionId = entry.record.sessionId
        entry.redeemedSessionId = sessionId
        val session = OAuthStoredSession(
            sessionId = sessionId,
            subject = entry.record.subject,
            handle = entry.record.handle,
            clientId = entry.record.clientId,
            requestedScope = entry.record.requestedScope,
            grantedScopes = entry.record.grantedScopes,
            dpopJkt = entry.record.dpopJkt,
            clientKey = entry.record.clientKey,
            accessTokenDigest = tokens.accessTokenDigest,
            accessExpiresAtEpochSeconds = tokens.accessExpiresAtEpochSeconds,
            refreshTokenDigest = tokens.refreshTokenDigest,
            refreshExpiresAtEpochSeconds = tokens.refreshExpiresAtEpochSeconds,
            sessionExpiresAtEpochSeconds = sessionExpiresAt,
            revokedAtEpochSeconds = null,
        )
        sessions[sessionId] = session
        accessIndex[tokens.accessTokenDigest] = sessionId
        if (tokens.refreshTokenDigest != null) {
            refreshHistoryIndex[tokens.refreshTokenDigest] = sessionId
        }
        OAuthCodeRedeemResult.Redeemed(entry.record)
    }

    override suspend fun getActiveSessionByAccessToken(
        accessTokenDigest: String,
        nowEpochSeconds: Long,
    ): OAuthStoredSession? = synchronized(lock) {
        val sessionId = accessIndex[accessTokenDigest] ?: return null
        val session = sessions[sessionId] ?: return null
        if (!session.isActiveAt(nowEpochSeconds)) return null
        if (!OAuthKeyedDigest.constantTimeEquals(session.accessTokenDigest, accessTokenDigest)) return null
        if (nowEpochSeconds >= session.accessExpiresAtEpochSeconds) return null
        session
    }

    override suspend fun getSessionByRefreshToken(refreshTokenDigest: String): OAuthStoredSession? =
        synchronized(lock) {
            val sessionId = refreshHistoryIndex[refreshTokenDigest] ?: return null
            sessions[sessionId]
        }

    override suspend fun lookupSessionByAnyToken(tokenDigest: String): OAuthStoredSession? =
        synchronized(lock) {
            val sessionId = refreshHistoryIndex[tokenDigest] ?: accessIndex[tokenDigest] ?: return null
            sessions[sessionId]
        }

    override suspend fun rotateRefreshToken(
        presentedRefreshDigest: String,
        nowEpochSeconds: Long,
        mintReplacement: (OAuthStoredSession) -> OAuthIssuedTokenDigests,
        verifyBinding: (OAuthStoredSession) -> Boolean,
    ): OAuthRefreshRotateResult = synchronized(lock) {
        val sessionId = refreshHistoryIndex[presentedRefreshDigest] ?: return OAuthRefreshRotateResult.Invalid
        val session = sessions[sessionId] ?: return OAuthRefreshRotateResult.Invalid
        if (session.revokedAtEpochSeconds != null) {
            return OAuthRefreshRotateResult.Revoked
        }
        if (nowEpochSeconds >= session.sessionExpiresAtEpochSeconds) {
            return OAuthRefreshRotateResult.Invalid
        }
        if (!verifyBinding(session)) return OAuthRefreshRotateResult.Invalid
        val activeRefreshDigest = session.refreshTokenDigest ?: return OAuthRefreshRotateResult.Invalid
        if (!OAuthKeyedDigest.constantTimeEquals(activeRefreshDigest, presentedRefreshDigest)) {
            // Replay of a rotated refresh token compromises the token family -> revoke immediately!
            revokeSessionLocked(sessionId, nowEpochSeconds)
            return OAuthRefreshRotateResult.Replayed
        }
        val refreshExp = session.refreshExpiresAtEpochSeconds
        if (refreshExp != null && nowEpochSeconds >= refreshExp) {
            return OAuthRefreshRotateResult.Invalid
        }
        ensureSpace(refreshHistoryIndex, nowEpochSeconds)
        val replacement = mintReplacement(session)
        // Retire previous active access token so rotated access tokens are no longer active
        accessIndex.remove(session.accessTokenDigest)
        val updated = session.copy(
            accessTokenDigest = replacement.accessTokenDigest,
            accessExpiresAtEpochSeconds = replacement.accessExpiresAtEpochSeconds,
            refreshTokenDigest = replacement.refreshTokenDigest,
            refreshExpiresAtEpochSeconds = replacement.refreshExpiresAtEpochSeconds,
        )
        sessions[sessionId] = updated
        accessIndex[replacement.accessTokenDigest] = sessionId
        if (replacement.refreshTokenDigest != null) {
            refreshHistoryIndex[replacement.refreshTokenDigest] = sessionId
        }
        OAuthRefreshRotateResult.Rotated(updated)
    }

    override suspend fun revokeSession(sessionId: String, nowEpochSeconds: Long) {
        synchronized(lock) {
            revokeSessionLocked(sessionId, nowEpochSeconds)
        }
    }

    private fun revokeSessionLocked(sessionId: String, nowEpochSeconds: Long) {
        val existing = sessions[sessionId] ?: return
        accessIndex.remove(existing.accessTokenDigest)
        if (existing.revokedAtEpochSeconds == null) {
            sessions[sessionId] = existing.copy(revokedAtEpochSeconds = nowEpochSeconds)
        }
    }

    override suspend fun reserveReplay(
        namespace: String,
        jtiDigest: String,
        nowEpochSeconds: Long,
        expiresAtEpochSeconds: Long,
    ): Boolean = synchronized(lock) {
        while (replayHeap.isNotEmpty() && replayHeap.peek().expiresAt <= nowEpochSeconds) {
            val expired = replayHeap.poll()
            val storedExp = replayMap[expired.key]
            if (storedExp != null && storedExp <= nowEpochSeconds) {
                replayMap.remove(expired.key)
            }
        }
        val compositeKey = "$namespace\u0000$jtiDigest"
        val existing = replayMap[compositeKey]
        if (existing != null && existing > nowEpochSeconds) {
            return false
        }
        if (replayMap.size >= maxReplayEntries) {
            // Fail closed when replay store capacity is saturated
            return false
        }
        replayMap[compositeKey] = expiresAtEpochSeconds
        replayHeap.add(ReplayHeapNode(compositeKey, expiresAtEpochSeconds))
        true
    }
}
