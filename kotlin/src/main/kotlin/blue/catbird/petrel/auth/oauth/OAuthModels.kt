package blue.catbird.petrel.auth.oauth

import blue.catbird.petrel.auth.dpop.DpopException
import blue.catbird.petrel.auth.service.JwtBase64Url
import blue.catbird.petrel.identity.DidResolver
import blue.catbird.petrel.identity.DohDnsTxtResolver
import blue.catbird.petrel.identity.FallbackDnsTxtResolver
import blue.catbird.petrel.identity.HandleResolver
import blue.catbird.petrel.identity.IdentityResolver
import io.ktor.client.HttpClient
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.Serializable

/**
 * RFC 7636 PKCE (`S256`) code verifier and challenge generator.
 */
object Pkce {
    private val SECURE_RANDOM = SecureRandom()

    fun generateVerifier(): String {
        val bytes = ByteArray(32)
        SECURE_RANDOM.nextBytes(bytes)
        return JwtBase64Url.encode(bytes)
    }

    fun computeChallengeS256(verifier: String): String {
        require(isValidVerifier(verifier)) { "Invalid RFC 7636 PKCE code_verifier" }
        val sha = MessageDigest.getInstance("SHA-256").digest(verifier.encodeToByteArray())
        return JwtBase64Url.encode(sha)
    }

    fun isValidVerifier(verifier: String): Boolean =
        verifier.length in 43..128 && verifier.all { c ->
            (c in 'A'..'Z') || (c in 'a'..'z') || (c in '0'..'9') || c == '-' || c == '.' || c == '_' || c == '~'
        }
}

enum class AssertionBackendErrorCode {
    UseDpopNonce,
    InvalidDpopProof,
    InvalidRequest,
    AccessDenied,
    RateLimited,
}

sealed class AssertionBackendException(message: String) : Exception(message) {
    class InvalidUrl : AssertionBackendException("the client assertion backend URL is invalid")
    data class Rejected(val status: Int, val code: AssertionBackendErrorCode?) :
        AssertionBackendException("client assertion backend returned HTTP $status ($code)")
    class MissingNonce : AssertionBackendException("client assertion backend did not return a fresh DPoP nonce")
    class ClientIdMismatch : AssertionBackendException("client assertion backend returned another client ID")
    class MalformedResponse : AssertionBackendException("client assertion backend did not return a valid response")
}

sealed class OAuthException(message: String, cause: Throwable? = null) : Exception(message, cause) {
    data class Metadata(val error: OAuthMetadataException) : OAuthException(error.message ?: "metadata error", error)
    data class Dpop(val error: DpopException) : OAuthException(error.message ?: "DPoP error", error)
    data class AssertionBackend(val error: AssertionBackendException) : OAuthException(error.message ?: "CAB error", error)
    data class Transport(override val message: String, override val cause: Throwable? = null) : OAuthException(message, cause)
    class Redirect : OAuthException("OAuth endpoint returned a redirect")
    class InvalidClientId : OAuthException("invalid OAuth client ID")
    class InvalidRedirectUri : OAuthException("invalid OAuth redirect URI")
    class InvalidScope : OAuthException("OAuth scope is malformed or lacks atproto")
    class InvalidCallback : OAuthException("OAuth callback is invalid")
    class UnknownState : OAuthException("OAuth callback does not name an active authorization")
    class Cancelled : OAuthException("authorization was cancelled")
    class AuthorizationRejected : OAuthException("authorization was rejected")
    class MissingNonce : OAuthException("OAuth response did not contain a valid DPoP nonce")
    class NonceRetryExhausted : OAuthException("authorization server still requires a DPoP nonce after the nonce retry")
    class InvalidGrant : OAuthException("authorization server rejected the grant")
    data class ServerStatus(val status: Int) : OAuthException("authorization server returned HTTP $status")
    class InvalidResponse : OAuthException("authorization server response is malformed or violates the session binding")
    class IdentityResolutionFailed : OAuthException("account identity could not be resolved")
    class IdentityChanged : OAuthException("account PDS or issuer changed during authorization")
    class KeyBindingMismatch : OAuthException("the session DPoP key is missing or mismatched")
    class MissingSession : OAuthException("no OAuth session for the account")
    class MissingIssuer : OAuthException("session lacks a trusted issuer for OAuth metadata recovery")
    class ExpiredSession : OAuthException("the OAuth session has expired")
    class UsedRefreshToken : OAuthException("the authorization server did not rotate the refresh token")
    class RefreshBackoff : OAuthException("another refresh is deferred by the per-account circuit breaker")
    data class DeviceDelegationUnsupported(val issuer: String) :
        OAuthException("authorization server $issuer does not support ATProto OAuth device delegation")
    data class DeviceDelegationRateLimited(val retryAfterSeconds: Long? = null) :
        OAuthException("authorization server rate-limited device delegation")
    class UnauthorizedClient : OAuthException("client is not authorized for device delegation")
    class InvalidRequest(detail: String = "invalid OAuth request parameter") : OAuthException(detail)
}

/**
 * Constants and validation helpers for the optional ATProto OAuth AS
 * Device-Delegation Extension.
 */
object OAuthDeviceDelegation {
    const val GRANT_TYPE: String = "urn:atproto:params:oauth:grant-type:device-delegation"
    const val METADATA_ENDPOINT_FIELD: String = "atproto_device_delegation_endpoint"
    const val MAX_DEVICE_LABEL_BYTES: Int = 128

    /** Validates an unpadded 43-character base64url 32-byte RFC 7638 SHA-256 JWK thumbprint. */
    fun isValidJkt(jkt: String): Boolean {
        if (jkt.length != 43) return false
        if (!jkt.all { c ->
                (c in 'A'..'Z') || (c in 'a'..'z') || (c in '0'..'9') || c == '-' || c == '_'
            }
        ) {
            return false
        }
        val decoded = runCatching { JwtBase64Url.decode(jkt, 64) }.getOrNull() ?: return false
        return decoded.size == 32
    }

    /** Validates a non-authoritative `device_label` hint (<= 128 UTF-8 bytes, no control chars). */
    fun isValidDeviceLabel(label: String): Boolean {
        val utf8 = label.encodeToByteArray()
        if (utf8.size > MAX_DEVICE_LABEL_BYTES) return false
        return utf8.all { b ->
            val u = b.toInt() and 0xFF
            u >= 0x20 && u != 0x7F
        }
    }
}

/**
 * Standalone pre-login ES256 (P-256) DPoP keypair and its 43-character RFC 7638 `jkt`.
 */
class EphemeralDpopKey private constructor(
    val signer: blue.catbird.petrel.auth.dpop.SoftwareDpopSigner,
    val jkt: String,
) {
    fun privateKeyBytes(): ByteArray = signer.toPrivateKeyBytes().copyOf()

    companion object {
        fun generate(): EphemeralDpopKey {
            val signer = blue.catbird.petrel.auth.dpop.SoftwareDpopSigner.generate()
            return EphemeralDpopKey(signer = signer, jkt = signer.thumbprint())
        }

        fun fromPrivateKeyBytes(bytes: ByteArray): EphemeralDpopKey {
            val signer = blue.catbird.petrel.auth.dpop.SoftwareDpopSigner.fromPrivateKeyBytes(bytes)
            return EphemeralDpopKey(signer = signer, jkt = signer.thumbprint())
        }
    }
}

/**
 * Handle to an ephemeral DPoP keypair already created in [OAuthClient]'s [DpopKeyStore].
 */
data class PreparedDeviceDelegationKey(
    val keyId: String,
    val jkt: String,
)

/**
 * Parameters for `POST <atproto_device_delegation_endpoint>`.
 */
data class DeviceDelegationRequest(
    val jkt: String,
    val scope: String? = null,
    val clientId: String? = null,
    val deviceLabel: String? = null,
)

/**
 * Response from `POST <atproto_device_delegation_endpoint>`.
 */
@Serializable
data class DeviceDelegationResponse(
    val code: String,
    val expires_in: Long,
    val scope: String,
    val jkt: String,
    val issuer: String,
    val token_endpoint: String,
)

/**
 * Optional binding checks when redeeming a delegated code on a New Device.
 */
data class RedeemDeviceDelegationOptions(
    val tokenEndpoint: String? = null,
    val clientId: String? = null,
    val expectedDid: String? = null,
)

@Serializable
data class OAuthAccount(
    val did: String,
    val handle: String? = null,
    val pds: String,
    val authorizationServer: AuthorizationServerMetadata? = null,
    val expectedIssuer: String? = null,
)

@Serializable
data class OAuthSession(
    val did: String,
    val accessToken: String,
    val refreshToken: String? = null,
    val createdAtEpochSeconds: Long,
    val expiresInSeconds: Long,
    val scope: String,
) {
    val expiresAtEpochSeconds: Long
        get() = (createdAtEpochSeconds + expiresInSeconds).coerceAtLeast(createdAtEpochSeconds)

    fun needsRefresh(nowEpochSeconds: Long): Boolean {
        val margin = if (refreshToken != null) minOf(expiresInSeconds / 5L, 60L) else 0L
        return nowEpochSeconds >= (expiresAtEpochSeconds - margin)
    }

    override fun toString(): String =
        "OAuthSession(did=$did, createdAt=$createdAtEpochSeconds, expiresIn=$expiresInSeconds)"
}

@Serializable
data class OAuthSessionRecord(
    val account: OAuthAccount,
    val session: OAuthSession,
    val dpopKeyId: String,
    val dpopJkt: String,
) {
    fun generationHash(): ByteArray {
        val md = MessageDigest.getInstance("SHA-256")
        for (s in listOf(session.did, dpopKeyId, session.accessToken, session.refreshToken ?: "")) {
            val b = s.encodeToByteArray()
            md.update(ByteBuffer.allocate(8).putLong(b.size.toLong()).array())
            md.update(b)
        }
        md.update(ByteBuffer.allocate(16).putLong(session.createdAtEpochSeconds).putLong(session.expiresInSeconds).array())
        return md.digest()
    }
}

@Serializable
data class OAuthFlowState(
    val state: String,
    val codeVerifier: String,
    val nonce: String,
    val expectedIssuer: String,
    val expectedPds: String? = null,
    val expectedDid: String? = null,
    val redirectUri: String,
    val dpopKeyId: String,
    val dpopJkt: String,
    val metadata: AuthorizationServerMetadata,
    val createdAtEpochSeconds: Long,
)

/**
 * Storage contract for pending OAuth flow states and active per-DID OAuth sessions.
 */
interface OAuthSessionStorage {
    suspend fun saveFlowState(state: String, flow: OAuthFlowState)
    /** Atomically removes and returns the flow state for [state], or `null` if absent or expired (>10 min). */
    suspend fun consumeFlowState(state: String, nowEpochSeconds: Long): OAuthFlowState?
    suspend fun peekFlowState(state: String, nowEpochSeconds: Long): OAuthFlowState?

    suspend fun saveSession(record: OAuthSessionRecord)
    suspend fun getSession(did: String): OAuthSessionRecord?
    suspend fun deleteSession(did: String)

    suspend fun saveCurrentDid(did: String?)
    suspend fun getCurrentDid(): String?
}

class InMemoryOAuthSessionStorage(
    private val maxFlowAgeSeconds: Long = 600L,
) : OAuthSessionStorage {
    private val mutex = Mutex()
    private val flows = HashMap<String, OAuthFlowState>()
    private val sessions = ConcurrentHashMap<String, OAuthSessionRecord>()
    @Volatile private var currentDid: String? = null

    override suspend fun saveFlowState(state: String, flow: OAuthFlowState) = mutex.withLock {
        flows[state] = flow
    }

    override suspend fun consumeFlowState(state: String, nowEpochSeconds: Long): OAuthFlowState? = mutex.withLock {
        val flow = flows.remove(state) ?: return@withLock null
        if (nowEpochSeconds < flow.createdAtEpochSeconds ||
            nowEpochSeconds - flow.createdAtEpochSeconds > maxFlowAgeSeconds
        ) {
            return@withLock null
        }
        flow
    }

    override suspend fun peekFlowState(state: String, nowEpochSeconds: Long): OAuthFlowState? = mutex.withLock {
        val flow = flows[state] ?: return@withLock null
        if (nowEpochSeconds < flow.createdAtEpochSeconds ||
            nowEpochSeconds - flow.createdAtEpochSeconds > maxFlowAgeSeconds
        ) {
            flows.remove(state)
            return@withLock null
        }
        flow
    }

    override suspend fun saveSession(record: OAuthSessionRecord) {
        sessions[record.session.did] = record
    }

    override suspend fun getSession(did: String): OAuthSessionRecord? = sessions[did]

    override suspend fun deleteSession(did: String) {
        sessions.remove(did)
    }

    override suspend fun saveCurrentDid(did: String?) {
        currentDid = did
    }

    override suspend fun getCurrentDid(): String? = currentDid
}

/**
 * Resolved AT Protocol identity (`did`, optional `handle`, and canonical `pdsUrl`).
 */
data class OAuthIdentity(
    val did: String,
    val handle: String?,
    val pdsUrl: String,
)

/**
 * Clean single-method interface for resolving handles and DIDs during OAuth sign-in and callback verification.
 * `IdentityResolver` from `blue.catbird.petrel.identity` plugs into this interface trivially.
 */
fun interface OAuthIdentityResolver {
    suspend fun resolveIdentity(identifier: String, forceRefresh: Boolean): OAuthIdentity
}

/** Resolves and verifies both directions of a handle binding through the SDK identity resolver. */
class DefaultHttpOAuthIdentityResolver internal constructor(
    private val resolver: IdentityResolver,
) : OAuthIdentityResolver {
    constructor(
        httpClient: HttpClient,
        plcDirectoryUrl: String = "https://plc.directory",
        allowLoopback: Boolean = false,
    ) : this(
        IdentityResolver(
            didResolver = DidResolver(plcDirectoryUrl, httpClient, allowDevelopmentHosts = allowLoopback),
            handleResolver = HandleResolver(
                dnsResolver = FallbackDnsTxtResolver(fallback = DohDnsTxtResolver(httpClient = httpClient)),
                httpClient = httpClient,
                allowDevelopmentHosts = allowLoopback,
            ),
        ),
    )

    override suspend fun resolveIdentity(identifier: String, forceRefresh: Boolean): OAuthIdentity {
        val identity = resolver.resolveIdentity(identifier, forceRefresh)
        return OAuthIdentity(
            did = identity.did.value,
            handle = identity.handle.value.takeIf { identity.isHandleVerified },
            pdsUrl = resolver.pdsUrl(identity.document),
        )
    }
}
