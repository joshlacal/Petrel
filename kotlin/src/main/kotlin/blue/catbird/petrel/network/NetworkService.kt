package blue.catbird.petrel.network

import blue.catbird.petrel.auth.oauth.OAuthClient
import io.ktor.client.*
import io.ktor.client.call.*
import io.ktor.client.plugins.logging.*
import io.ktor.client.request.*
import io.ktor.client.statement.*
import io.ktor.http.*
import io.ktor.utils.io.ByteReadChannel
import io.ktor.utils.io.jvm.javaio.toInputStream
import io.ktor.utils.io.readAvailable
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.util.zip.GZIPInputStream
import java.util.zip.InflaterInputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlin.random.Random
import kotlinx.coroutines.delay
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.withContext
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.decodeFromStream
import kotlinx.serialization.serializer

data class ATProtoResponse<T>(
    val responseCode: Int,
    val data: T?,
    val errorBody: String? = null
)

data class NetworkOrigin(
    val scheme: String,
    val host: String,
    val port: Int,
) {
    val isSecure: Boolean get() = scheme == "https" || scheme == "wss"

    @OptIn(InternalPetrelApi::class)
    val isLoopback: Boolean get() = SsrfHostPolicy.isLoopbackHost(host)

    fun matches(url: Url): Boolean = this == fromUrl(url)

    companion object {
        fun fromUrl(url: Url): NetworkOrigin {
            val scheme = url.protocol.name.lowercase()
            val defaultPort = when (scheme) {
                "https", "wss" -> 443
                "http", "ws" -> 80
                else -> url.port
            }
            val effectivePort = if (url.port > 0) url.port else defaultPort
            val host = url.host.lowercase().removePrefix("[").removeSuffix("]")
            return NetworkOrigin(scheme, host, effectivePort)
        }

        fun parse(urlString: String): NetworkOrigin? = runCatching {
            fromUrl(Url(urlString))
        }.getOrNull()
    }
}

data class NetworkResponseLimits(
    val maxWireBytes: Long = DEFAULT_MAX_WIRE_BYTES,
    val maxDecodedBytes: Long = DEFAULT_MAX_DECODED_BYTES,
    val maxCompressionRatio: Double = DEFAULT_MAX_COMPRESSION_RATIO,
    val maxErrorDiagnosticBytes: Long = DEFAULT_MAX_ERROR_DIAGNOSTIC_BYTES,
) {
    companion object {
        const val DEFAULT_MAX_WIRE_BYTES: Long = 10 * 1024 * 1024L // 10 MiB
        const val DEFAULT_MAX_DECODED_BYTES: Long = 10 * 1024 * 1024L // 10 MiB
        const val DEFAULT_MAX_COMPRESSION_RATIO: Double = 20.0 // 20x
        const val DEFAULT_MAX_ERROR_DIAGNOSTIC_BYTES: Long = 8 * 1024L // 8 KiB
    }
}

open class NetworkSecurityException(message: String, cause: Throwable? = null) :
    SecurityException(message, cause)

class ResponseSizeExceededException(message: String) : NetworkSecurityException(message)

class CleartextNotPermittedException(message: String) : NetworkSecurityException(message)

class SsrfBlockedException(message: String) : NetworkSecurityException(message)

class InvalidEndpointPathException(message: String) : NetworkSecurityException(message)

/**
 * Pure-Kotlin SSRF & endpoint path validation (zero DNS lookups, safe with offline `MockEngine` tests).
 */
@InternalPetrelApi
object SsrfHostPolicy {

    fun isSensitiveCredentialHeader(headerName: String): Boolean =
        headerName.equals(HttpHeaders.Authorization, ignoreCase = true) ||
            headerName.equals("DPoP", ignoreCase = true) ||
            headerName.equals("atproto-proxy", ignoreCase = true)

    fun isLoopbackHost(rawHost: String): Boolean {
        val h = rawHost.lowercase().removePrefix("[").removeSuffix("]")
        if (h == "localhost" || h.endsWith(".localhost") || h == "::1" || h == "0:0:0:0:0:0:0:1") {
            return true
        }
        val v4 = parseIpv4Literal(h)
        if (v4 != null) {
            return (v4[0].toInt() and 0xFF) == 127
        }
        val v6 = parseIpv6Literal(h)
        if (v6 != null) {
            return isIpv6Loopback(v6)
        }
        return false
    }

    /**
     * Returns `true` if [rawHost] must be blocked under SSRF rules when `allowPrivateNetworks == false`.
     * When [allowLoopback] is `true` (because the client's configured `baseUrl` is itself loopback),
     * loopback targets (`127.0.0.0/8`, `::1`, `localhost`) remain permitted while RFC 1918, link-local
     * metadata (`169.254.0.0/16`), CGNAT (`100.64.0.0/10`), `0.0.0.0/8`, `fc00::/7`, and `fe80::/10` stay blocked.
     */
    fun isBlockedTargetHost(rawHost: String, allowLoopback: Boolean): Boolean {
        val h = rawHost.lowercase().removePrefix("[").removeSuffix("]").trim()
        if (h.isEmpty()) return true

        if (h == "localhost" || h.endsWith(".localhost")) {
            return !allowLoopback
        }
        if (h.endsWith(".local") || h.endsWith(".internal") || h == "metadata.google.internal") {
            return true
        }

        val v4 = parseIpv4Literal(h)
        if (v4 != null) {
            return isBlockedIpv4Bytes(v4, allowLoopback)
        }

        if (h.all { it in '0'..'9' || it == '.' }) return true
        if (':' in h) {
            if ('%' in h) return true
            val address = parseIpv6Literal(h) ?: return true
            return isBlockedIpv6Bytes(address, allowLoopback)
        }

        return false
    }

    fun isBlockedAddress(bytes: ByteArray, allowLoopback: Boolean): Boolean = when (bytes.size) {
        4 -> isBlockedIpv4Bytes(bytes, allowLoopback)
        16 -> isBlockedIpv6Bytes(bytes, allowLoopback)
        else -> true
    }

    private fun isBlockedIpv4Bytes(b: ByteArray, allowLoopback: Boolean): Boolean {
        val o0 = b[0].toInt() and 0xFF
        val o1 = b[1].toInt() and 0xFF
        val o2 = b[2].toInt() and 0xFF
        return when {
            o0 == 127 -> !allowLoopback
            o0 == 0 -> true // 0.0.0.0/8
            o0 == 10 -> true // 10.0.0.0/8
            o0 == 172 && o1 in 16..31 -> true // 172.16.0.0/12
            o0 == 192 && o1 == 168 -> true // 192.168.0.0/16
            o0 == 169 && o1 == 254 -> true // 169.254.0.0/16 (link-local / cloud metadata)
            o0 == 100 && o1 in 64..127 -> true // 100.64.0.0/10 (CGNAT)
            o0 == 192 && o1 == 0 && (o2 == 0 || o2 == 2) -> true
            o0 == 192 && o1 == 88 && o2 == 99 -> true
            o0 == 198 && (o1 == 18 || o1 == 19) -> true
            o0 == 198 && o1 == 51 && o2 == 100 -> true
            o0 == 203 && o1 == 0 && o2 == 113 -> true
            o0 >= 224 -> true // Multicast / reserved / broadcast
            else -> false
        }
    }

    private fun isIpv6Loopback(b: ByteArray): Boolean {
        for (i in 0 until 15) {
            if (b[i].toInt() != 0) return false
        }
        return b[15].toInt() == 1
    }

    private fun isBlockedIpv6Bytes(b: ByteArray, allowLoopback: Boolean): Boolean {
        if (isIpv6Loopback(b)) return !allowLoopback
        if ((0 until 10).all { b[it] == 0.toByte() } && b[10] == (-1).toByte() && b[11] == (-1).toByte()) {
            return isBlockedIpv4Bytes(b.copyOfRange(12, 16), allowLoopback)
        }

        val first = b[0].toInt() and 0xff
        val second = b[1].toInt() and 0xff
        val third = b[2].toInt() and 0xff
        return when {
            first and 0xe0 != 0x20 -> true // Outside global unicast 2000::/3.
            first == 0x20 && second == 0x01 && third < 2 -> true // IETF 2001::/23.
            first == 0x20 && second == 0x01 && third == 0x0d && b[3] == 0xb8.toByte() -> true
            first == 0x20 && second == 0x02 -> true // 6to4.
            first == 0x3f && second == 0xff && third < 0x10 -> true // Documentation.
            else -> false
        }
    }

    internal fun parseIpv4Literal(host: String): ByteArray? {
        val parts = host.split('.')
        if (parts.size != 4) return null
        val out = ByteArray(4)
        for (i in 0 until 4) {
            val p = parts[i]
            if (p.isEmpty() || p.length > 3 || (p.length > 1 && p[0] == '0') || !p.all { it in '0'..'9' }) return null
            val v = p.toIntOrNull() ?: return null
            if (v !in 0..255) return null
            out[i] = v.toByte()
        }
        return out
    }

    internal fun parseIpv6Literal(rawHost: String): ByteArray? {
        val zoneIdx = rawHost.indexOf('%')
        val host = if (zoneIdx >= 0) rawHost.substring(0, zoneIdx) else rawHost
        if (!host.contains(':')) return null

        val doubleColonIdx = host.indexOf("::")
        if (doubleColonIdx >= 0 && host.indexOf("::", doubleColonIdx + 2) >= 0) {
            return null // At most one "::"
        }

        val leftPart = if (doubleColonIdx >= 0) host.substring(0, doubleColonIdx) else host
        val rightPart = if (doubleColonIdx >= 0) host.substring(doubleColonIdx + 2) else ""

        val leftGroups = if (leftPart.isEmpty()) emptyList() else leftPart.split(':')
        val rightGroupsRaw = if (rightPart.isEmpty()) emptyList() else rightPart.split(':')

        val rightHextets = ArrayList<Int>()
        for ((idx, grp) in rightGroupsRaw.withIndex()) {
            if (idx == rightGroupsRaw.lastIndex && grp.contains('.')) {
                val v4 = parseIpv4Literal(grp) ?: return null
                rightHextets.add(((v4[0].toInt() and 0xFF) shl 8) or (v4[1].toInt() and 0xFF))
                rightHextets.add(((v4[2].toInt() and 0xFF) shl 8) or (v4[3].toInt() and 0xFF))
            } else {
                val h = parseHextet(grp) ?: return null
                rightHextets.add(h)
            }
        }

        val leftHextets = ArrayList<Int>()
        for ((idx, grp) in leftGroups.withIndex()) {
            if (doubleColonIdx < 0 && idx == leftGroups.lastIndex && grp.contains('.')) {
                val v4 = parseIpv4Literal(grp) ?: return null
                leftHextets.add(((v4[0].toInt() and 0xFF) shl 8) or (v4[1].toInt() and 0xFF))
                leftHextets.add(((v4[2].toInt() and 0xFF) shl 8) or (v4[3].toInt() and 0xFF))
            } else {
                val h = parseHextet(grp) ?: return null
                leftHextets.add(h)
            }
        }

        val totalExplicit = leftHextets.size + rightHextets.size
        val hextets: List<Int> = if (doubleColonIdx >= 0) {
            if (totalExplicit >= 8) return null
            val zeroFill = List(8 - totalExplicit) { 0 }
            leftHextets + zeroFill + rightHextets
        } else {
            if (totalExplicit != 8) return null
            leftHextets
        }

        val out = ByteArray(16)
        for (i in 0 until 8) {
            val v = hextets[i]
            out[i * 2] = ((v ushr 8) and 0xFF).toByte()
            out[i * 2 + 1] = (v and 0xFF).toByte()
        }
        return out
    }

    private fun parseHextet(s: String): Int? {
        if (s.isEmpty() || s.length > 4) return null
        var v = 0
        for (c in s) {
            val d = when (c) {
                in '0'..'9' -> c - '0'
                in 'a'..'f' -> c - 'a' + 10
                in 'A'..'F' -> c - 'A' + 10
                else -> return null
            }
            v = (v shl 4) or d
        }
        return v
    }

    /**
     * Validates an XRPC endpoint name or absolute URL against path traversal (`..`, `/`, `\`, encoded slashes/dots).
     */
    fun isValidEndpointOrUrl(endpoint: String): Boolean {
        if (endpoint.isEmpty()) return false
        val lower = endpoint.lowercase()
        if (lower.startsWith("http://") || lower.startsWith("https://")) {
            val url = runCatching { Url(endpoint) }.getOrNull() ?: return false
            if (lower.contains("%2e") || lower.contains("%2f") || lower.contains("%5c") || endpoint.contains('\\')) {
                return false
            }
            val segments = url.encodedPath.split('/')
            return segments.none { it == "." || it == ".." }
        }
        // Relative XRPC endpoint identifier (e.g. "app.bsky.feed.getTimeline"):
        // forbid slashes, backslashes, '..', query/fragment injection, percent-encoding, and whitespace/controls.
        if (endpoint == "." || endpoint.contains("..")) return false
        for (c in endpoint) {
            if (c == '/' || c == '\\' || c == '?' || c == '#' || c == '%' || c.code <= 0x20 || c.code == 0x7F) {
                return false
            }
        }
        return true
    }
}

private class BoundedCountingInputStream(
    private val delegate: InputStream,
    private val maxBytes: Long,
) : InputStream() {
    var bytesRead: Long = 0L
        private set

    override fun read(): Int {
        val b = delegate.read()
        if (b != -1) {
            bytesRead++
            if (bytesRead > maxBytes) {
                throw ResponseSizeExceededException("Response payload exceeded limit of $maxBytes bytes")
            }
        }
        return b
    }

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        val n = delegate.read(b, off, len)
        if (n > 0) {
            bytesRead += n
            if (bytesRead > maxBytes) {
                throw ResponseSizeExceededException("Response payload exceeded limit of $maxBytes bytes")
            }
        }
        return n
    }

    override fun skip(n: Long): Long {
        val skipped = delegate.skip(n)
        if (skipped > 0) {
            bytesRead += skipped
            if (bytesRead > maxBytes) {
                throw ResponseSizeExceededException("Response payload exceeded limit of $maxBytes bytes")
            }
        }
        return skipped
    }

    override fun available(): Int = delegate.available()
    override fun close() = delegate.close()
}

private class DecompressLimitingInputStream(
    private val delegate: InputStream,
    private val wireStream: BoundedCountingInputStream,
    private val maxDecodedBytes: Long,
    private val maxRatio: Double,
) : InputStream() {
    var decodedBytes: Long = 0L
        private set

    private fun checkLimits(added: Long) {
        decodedBytes += added
        if (decodedBytes > maxDecodedBytes) {
            throw ResponseSizeExceededException(
                "Decoded response ($decodedBytes bytes) exceeded limit ($maxDecodedBytes bytes)"
            )
        }
        val wireRead = wireStream.bytesRead
        if (wireRead > 0 && decodedBytes > 64 * 1024L && decodedBytes > (wireRead * maxRatio)) {
            throw ResponseSizeExceededException(
                "Decompressed response exceeded compression ratio limit of ${maxRatio}x"
            )
        }
    }

    override fun read(): Int {
        val b = delegate.read()
        if (b != -1) {
            checkLimits(1L)
        }
        return b
    }

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        val n = delegate.read(b, off, len)
        if (n > 0) {
            checkLimits(n.toLong())
        }
        return n
    }

    override fun skip(n: Long): Long {
        val skipped = delegate.skip(n)
        if (skipped > 0) {
            checkLimits(skipped)
        }
        return skipped
    }

    override fun available(): Int = delegate.available()
    override fun close() = delegate.close()
}

val DEFAULT_JSON: Json = Json {
    prettyPrint = false
    isLenient = true
    ignoreUnknownKeys = true
}

private val SENSITIVE_LOG_HEADERS = setOf(
    "authorization",
    "proxy-authorization",
    "dpop",
    "cookie",
    "set-cookie",
    "x-api-key",
    "api-key",
    "x-auth-token",
)

private val SENSITIVE_AUTH_XRPC_ENDPOINTS = setOf(
    "com.atproto.server.createSession",
    "com.atproto.server.refreshSession",
    "com.atproto.server.deleteSession",
    "com.atproto.server.createAccount",
    "com.atproto.server.createAppPassword",
    "com.atproto.server.revokeAppPassword",
    "com.atproto.server.resetPassword",
    "com.atproto.server.requestPasswordReset",
    "com.atproto.server.confirmEmail",
    "com.atproto.server.updateEmail",
    "com.atproto.server.requestEmailUpdate",
    "com.atproto.server.requestAccountDelete",
    "com.atproto.server.deleteAccount",
    "com.atproto.server.deactivateAccount",
    "com.atproto.server.getServiceAuth",
    "com.atproto.server.createInviteCode",
    "com.atproto.server.createInviteCodes",
    "com.atproto.identity.signPlcOperation",
    "com.atproto.identity.requestPlcOperationSignature",
)

private val SENSITIVE_JSON_FIELD_PATTERN = Regex(
    """("(?:password|newPassword|appPassword|accessJwt|refreshJwt|access_token|refresh_token|id_token|client_secret|client_assertion|code_verifier|code|token|secret)"\s*:\s*")([^"]*)(")""",
    RegexOption.IGNORE_CASE,
)

private val SENSITIVE_FORM_FIELD_PATTERN = Regex(
    """((?:^|[?&])(?:password|access_token|refresh_token|id_token|client_secret|client_assertion|code_verifier|code|token|secret)=)([^&\s]*)""",
    RegexOption.IGNORE_CASE,
)

internal fun isSensitiveLogHeader(header: String): Boolean =
    header.lowercase() in SENSITIVE_LOG_HEADERS

internal fun isSensitiveAuthEndpoint(encodedPath: String): Boolean {
    val path = encodedPath.lowercase()
    if (path.startsWith("/oauth/") || path == "/oauth" || path.startsWith("/auth/") || path == "/auth") {
        return true
    }
    val xrpcPrefix = "/xrpc/"
    val idx = encodedPath.indexOf(xrpcPrefix, ignoreCase = true)
    if (idx >= 0) {
        val nsid = encodedPath.substring(idx + xrpcPrefix.length).substringBefore('?').trimEnd('/')
        if (nsid in SENSITIVE_AUTH_XRPC_ENDPOINTS || SENSITIVE_AUTH_XRPC_ENDPOINTS.any { it.equals(nsid, ignoreCase = true) }) {
            return true
        }
    }
    return false
}

internal fun redactSensitiveHttpLogMessage(message: String): String =
    SENSITIVE_FORM_FIELD_PATTERN.replace(
        SENSITIVE_JSON_FIELD_PATTERN.replace(message) { match -> "${match.groupValues[1]}***${match.groupValues[3]}" }
    ) { match -> "${match.groupValues[1]}***" }

internal class RedactingHttpLogger(private val delegate: Logger) : Logger {
    override fun log(message: String) {
        delegate.log(redactSensitiveHttpLogMessage(message))
    }
}

internal fun configureSafeHttpLogging(
    config: LoggingConfig,
    logLevel: LogLevel,
    delegateLogger: Logger = Logger.DEFAULT,
) {
    config.logger = RedactingHttpLogger(delegateLogger)
    config.level = logLevel
    config.sanitizeHeader { header -> isSensitiveLogHeader(header) }
    if (logLevel == LogLevel.BODY || logLevel == LogLevel.ALL) {
        config.filter { request -> !isSensitiveAuthEndpoint(request.url.encodedPath) }
    }
}

@OptIn(InternalPetrelApi::class)
private fun createDefaultHttpClient(
    logLevel: LogLevel,
    json: Json = DEFAULT_JSON,
    allowDevelopmentLoopback: Boolean = false,
    allowPrivateNetworks: Boolean = false,
): HttpClient = PublicNetworkHttpClient.create(
    allowDevelopmentLoopback = allowDevelopmentLoopback,
    allowPrivateNetworks = allowPrivateNetworks,
    followRedirects = true,
    callTimeoutMillis = null,
    json = json,
    logLevel = logLevel,
)

private val NETWORK_SERVICE_OWNER_KEY =
    io.ktor.util.AttributeKey<NetworkService>("PetrelNetworkServiceOwner")

internal data class DirectOAuthSession(val client: OAuthClient, val did: String, val pds: String)

@OptIn(InternalPetrelApi::class)
open class NetworkService(
    private val baseUrl: String = "https://bsky.social",
    private val logLevel: LogLevel = LogLevel.NONE,
    client: HttpClient? = null,
    val responseLimits: NetworkResponseLimits = NetworkResponseLimits(),
    @PublishedApi
    internal val json: Json = DEFAULT_JSON,
    val allowPrivateNetworks: Boolean = false,
) {
    @PublishedApi
    internal val client: HttpClient = client ?: createDefaultHttpClient(
        logLevel = logLevel,
        json = json,
        allowDevelopmentLoopback = NetworkOrigin.parse(baseUrl)?.isLoopback == true,
        allowPrivateNetworks = allowPrivateNetworks,
    )
    @PublishedApi
    internal val serviceDIDs: MutableMap<String, String> = java.util.concurrent.ConcurrentHashMap()
    var authenticatedDID: String? = null
    var authorizationHeader: String? = null
    @Volatile internal var directOAuthSession: DirectOAuthSession? = null

    var authorizedOrigin: NetworkOrigin? = NetworkOrigin.parse(baseUrl)

    init {
        this.client.sendPipeline.intercept(HttpSendPipeline.State) {
            val owner = context.attributes.getOrNull(NETWORK_SERVICE_OWNER_KEY)
            if (owner != null && owner !== this@NetworkService) {
                return@intercept
            }
            val requestUrl = context.url.build()
            val destOrigin = NetworkOrigin.fromUrl(requestUrl)
            val auth = authorizedOrigin

            if (!destOrigin.isSecure && !destOrigin.isLoopback) {
                throw CleartextNotPermittedException("Cleartext HTTP is not permitted for remote origin: $requestUrl")
            }

            if (!allowPrivateNetworks) {
                val allowLoopback = auth?.isLoopback == true
                if (SsrfHostPolicy.isBlockedTargetHost(destOrigin.host, allowLoopback = allowLoopback)) {
                    throw SsrfBlockedException("Blocked disallowed private or loopback SSRF target: $requestUrl")
                }
            }

            // Strip Authorization, DPoP, and atproto-proxy (case-insensitively) on any cross-origin request or redirect
            if (auth == null || !auth.matches(requestUrl)) {
                val sensitiveNames = context.headers.names().filter { SsrfHostPolicy.isSensitiveCredentialHeader(it) }
                for (headerName in sensitiveNames) {
                    context.headers.remove(headerName)
                }
            }
        }
    }

    @PublishedApi
    internal val baseUrlHost: String? = runCatching { Url(baseUrl).host }.getOrNull()

    var unauthorizedHandler: (suspend (host: String?, authorization: String?, body: ByteArray) -> Unit)? = null

    var defaultHeadersProvider: (() -> Map<String, String>)? = null

    fun setServiceDID(did: String, namespace: String) {
        serviceDIDs[namespace] = did
    }

    fun getDid(): String? = authenticatedDID

    fun getBaseUrl(): String = baseUrl

    /**
     * Run [operation] through this service as the active direct OAuth account [expectedDid].
     * Every request must use the captured session's PDS and SDK-signed proof. The scope
     * throws if the account is unavailable or changes before the result is delivered.
     */
    suspend fun <T> withDirectOAuthAccount(expectedDid: String, operation: suspend () -> T): T {
        val session = directOAuthSession
        check(session != null && session.did == expectedDid) { "Expected direct OAuth account is unavailable" }
        val outer = currentCoroutineContext()[DirectAccountBinding]
        check(outer == null || (outer.service === this && outer.session === session)) { "Conflicting direct OAuth account scope" }
        val value = withContext(DirectAccountBinding(this, session)) { operation() }
        check(directOAuthSession === session) { "Direct OAuth account changed during request" }
        return value
    }

    suspend inline fun <reified T> performRequest(
        method: String,
        endpoint: String,
        queryParams: Map<String, String>? = null,
        headers: Map<String, String> = emptyMap(),
        body: Any? = null,
        queryItems: Any? = null
    ): ATProtoResponse<T> {
        return performRequestInternal(
            typeInfo = io.ktor.util.reflect.typeInfo<T>(),
            method = method,
            endpoint = endpoint,
            queryParams = queryParams,
            headers = headers,
            body = body,
            queryItems = queryItems
        )
    }

    @Suppress("UNCHECKED_CAST")
    open suspend fun <T> performRequestInternal(
        typeInfo: io.ktor.util.reflect.TypeInfo,
        method: String,
        endpoint: String,
        queryParams: Map<String, String>? = null,
        headers: Map<String, String> = emptyMap(),
        body: Any? = null,
        queryItems: Any? = null
    ): ATProtoResponse<T> {
        if (!SsrfHostPolicy.isValidEndpointOrUrl(endpoint)) {
            return ATProtoResponse(0, null, errorBody = "Invalid or traversal XRPC endpoint")
        }

        val resolvedQueryItems: List<Pair<String, String>>? = when (queryItems) {
            is List<*> -> queryItems as? List<Pair<String, String>>
            is Map<*, *> -> (queryItems as? Map<String, String>)?.map { (k, v) -> k to v }
            else -> null
        }
        val resolvedParams: List<Pair<String, String>>? = queryParams
            ?.map { (k, v) -> k to v }
            ?: resolvedQueryItems

        val binding = currentCoroutineContext()[DirectAccountBinding]
        val directSession = directOAuthSession
        if (binding != null && (binding.service !== this || binding.session !== directSession)) {
            return ATProtoResponse(0, null, errorBody = "Direct OAuth account scope does not match this session")
        }
        val targetUrlString = try {
            buildUrl(endpoint, resolvedParams, directSession?.pds ?: baseUrl)
        } catch (e: NetworkSecurityException) {
            return ATProtoResponse(0, null, errorBody = e.message)
        }
        val targetUrl = runCatching { Url(targetUrlString) }.getOrNull()
            ?: return ATProtoResponse(0, null)
        val targetOrigin = NetworkOrigin.fromUrl(targetUrl)

        if (!targetOrigin.isSecure && !targetOrigin.isLoopback) {
            return ATProtoResponse(0, null, errorBody = "Cleartext HTTP is not permitted for remote traffic")
        }

        if (!allowPrivateNetworks) {
            val allowLoopback = authorizedOrigin?.isLoopback == true
            if (SsrfHostPolicy.isBlockedTargetHost(targetOrigin.host, allowLoopback = allowLoopback)) {
                return ATProtoResponse(0, null, errorBody = "SSRF protection blocked private or loopback network target")
            }
        }

        val isOriginAuthorized = authorizedOrigin?.matches(targetUrl) == true
        val shouldAttachAuth = isOriginAuthorized && (targetOrigin.isSecure || targetOrigin.isLoopback)

        // A caller's own header first, then one installed for this coroutine
        // (see RequestAuthorization) when bound to this service and target
        // origin, then the shared header below.
        val contextAuthHeader = currentCoroutineContext()[RequestAuthorization]
            ?.takeIf { it.appliesTo(this, targetUrl) }
            ?.header
        val explicitAuthHeader = headers.entries.firstOrNull { it.key.equals(HttpHeaders.Authorization, ignoreCase = true) }?.value
            ?: contextAuthHeader
        if (binding != null && (!shouldAttachAuth || explicitAuthHeader != null || headers.keys.any { it.equals("DPoP", true) })) {
            return ATProtoResponse(0, null, errorBody = "Account-bound requests require SDK-managed authorization to the PDS")
        }
        val effectiveAuth = if (shouldAttachAuth) {
            explicitAuthHeader ?: authorizationHeader
        } else {
            null
        }

        val proxyDid = if (isOriginAuthorized) getServiceDID(endpoint) else null

        val collector = currentCoroutineContext()[ResponseMetadataCollector]
        val mayRetry = body == null && (method.equals("GET", true) || method.equals("HEAD", true))
        var lastMetadata: XrpcResponseMetadata? = null
        var callerSigned = false

        suspend fun send(signed: Map<String, String>): OAuthClient.ResourceAttempt<ATProtoResponse<T>> =
            (if (signed.isEmpty()) client else requireNotNull(directSession).client.http).prepareRequest(targetUrlString) {
                if (binding != null && (signed.isEmpty() || binding.session !== directOAuthSession)) {
                    throw IllegalStateException("Direct OAuth account is unavailable for this request")
                }
                attributes.put(NETWORK_SERVICE_OWNER_KEY, this@NetworkService)
                this.method = HttpMethod.parse(method)

                signed.forEach { (name, value) -> header(name, value) }
                if (effectiveAuth != null && signed.isEmpty()) {
                    header(HttpHeaders.Authorization, effectiveAuth)
                }

                defaultHeadersProvider?.invoke()?.forEach { (key, value) ->
                    if (!signed.keys.any { it.equals(key, true) } && !headers.keys.any { it.equals(key, ignoreCase = true) }) {
                        if (shouldAttachAuth || !SsrfHostPolicy.isSensitiveCredentialHeader(key)) {
                            header(key, value)
                        }
                    }
                }

                headers.forEach { (key, value) ->
                    when {
                        signed.keys.any { it.equals(key, true) } || key.equals(HttpHeaders.Authorization, ignoreCase = true) -> {
                            // Handled above via effectiveAuth
                        }
                        SsrfHostPolicy.isSensitiveCredentialHeader(key) -> {
                            if (shouldAttachAuth) {
                                header(key, value)
                            }
                        }
                        else -> header(key, value)
                    }
                }

                if (isOriginAuthorized && !this.headers.contains("atproto-proxy")) {
                    proxyDid?.let { header("atproto-proxy", it) }
                }

                body?.let {
                    when (it) {
                        is String -> setBody(it)
                        is ByteArray -> setBody(it)
                        else -> setBody(it)
                    }
                }
            }.execute { response ->
                val statusCode = response.status.value
                lastMetadata = XrpcResponseMetadata(statusCode, response.headers)
                collector?.latest = lastMetadata
                callerSigned = signed.isEmpty() && response.request.headers.contains("DPoP")

                val result: ATProtoResponse<T> = if (statusCode in 200..299) {
                    try {
                        val declaredLength = response.headers[HttpHeaders.ContentLength]?.toLongOrNull()
                        if (declaredLength != null && declaredLength > responseLimits.maxWireBytes) {
                            throw ResponseSizeExceededException(
                                "Declared Content-Length ($declaredLength) exceeds limit (${responseLimits.maxWireBytes})"
                            )
                        }

                        if (typeInfo.type == Unit::class) {
                            ATProtoResponse(statusCode, Unit as T)
                        } else {
                            val data = withContext(Dispatchers.IO) {
                                deserializeResponse<T>(response, typeInfo)
                            }
                            ATProtoResponse(statusCode, data)
                        }
                    } catch (e: Exception) {
                        if (e is CancellationException) throw e
                        System.err.println("[NetworkService] Processing failed for $endpoint: ${e.message}")
                        ATProtoResponse(statusCode, null)
                    }
                } else {
                    val errorText = try {
                        val errorBytes = readBoundedBytes(
                            channel = response.bodyAsChannel(),
                            maxBytes = responseLimits.maxErrorDiagnosticBytes,
                            truncate = true
                        )
                        errorBytes.decodeToString()
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        null
                    }
                    if (statusCode == 401) {
                        unauthorizedHandler?.let { handler ->
                            try {
                                val actualRequest = response.request
                                val actualHost = actualRequest.url.host
                                val actualAuthorization = actualRequest.headers[HttpHeaders.Authorization]
                                handler(actualHost, actualAuthorization, errorText?.toByteArray() ?: ByteArray(0))
                            } catch (e: Throwable) {
                                if (e is CancellationException) throw e
                            }
                        }
                    }
                    ATProtoResponse(statusCode, null, errorBody = errorText)
                }
                OAuthClient.ResourceAttempt(response, result.errorBody?.encodeToByteArray() ?: ByteArray(0), result)
            }

        try {
            var attempts = 0
            while (true) {
                attempts++
                val result = if (directSession != null && shouldAttachAuth && explicitAuthHeader == null) {
                    // Re-enter authorization on each attempt to mint a fresh proof and use its latest nonce.
                    directSession.client.withResourceAuthorization(directSession.did, method, targetUrlString, ::send)
                } else {
                    send(emptyMap()).result
                }
                if (!mayRetry || callerSigned || attempts >= 3 || result.responseCode !in 500..599 || result.responseCode == 501) {
                    return result
                }

                val seconds = lastMetadata?.retryAfterSeconds?.coerceAtMost(30.0)
                    ?: (1 shl attempts) * Random.nextDouble(0.8, 1.2)
                delay((seconds * 1000).toLong())
                // An account can change while waiting. Never revive its stale request after sign-out.
                if (directOAuthSession !== directSession ||
                    (isOriginAuthorized && authorizedOrigin?.matches(targetUrl) != true) ||
                    (shouldAttachAuth && explicitAuthHeader == null && directSession == null && authorizationHeader != effectiveAuth)
                ) return result
            }
        } catch (e: Exception) {
            if (e is CancellationException) throw e
            return ATProtoResponse(0, null, errorBody = e.message)
        }
    }

    suspend fun getServiceDID(endpoint: String): String? {
        if (endpoint == "app.bsky.actor.getPreferences" || endpoint == "app.bsky.actor.putPreferences") return null
        return serviceDIDs.entries
            .filter { (prefix, _) -> endpoint == prefix || endpoint.startsWith("$prefix.") }
            .maxByOrNull { it.key.length }?.value
    }

    @PublishedApi
    internal fun buildUrl(endpoint: String, queryParams: List<Pair<String, String>>?): String =
        buildUrl(endpoint, queryParams, baseUrl)

    private fun buildUrl(endpoint: String, queryParams: List<Pair<String, String>>?, origin: String): String {
        if (!SsrfHostPolicy.isValidEndpointOrUrl(endpoint)) {
            throw InvalidEndpointPathException("Invalid XRPC endpoint: $endpoint")
        }
        val url = if (endpoint.startsWith("http://", ignoreCase = true) || endpoint.startsWith("https://", ignoreCase = true)) {
            URLBuilder(endpoint).apply {
                queryParams?.forEach { (key, value) ->
                    parameters.append(key, value)
                }
            }
        } else {
            URLBuilder(origin).apply {
                path("xrpc", endpoint)
                queryParams?.forEach { (key, value) ->
                    parameters.append(key, value)
                }
            }
        }
        return url.buildString()
    }

    @Suppress("UNCHECKED_CAST")
    @OptIn(ExperimentalSerializationApi::class)
    private suspend fun <T> deserializeResponse(
        response: HttpResponse,
        typeInfo: io.ktor.util.reflect.TypeInfo,
    ): T? {
        val countingWireStream = BoundedCountingInputStream(
            delegate = response.bodyAsChannel().toInputStream(),
            maxBytes = responseLimits.maxWireBytes
        )
        val bufferedWireStream = BufferedInputStream(countingWireStream, 8192)

        val contentEncoding = response.headers[HttpHeaders.ContentEncoding]?.lowercase()?.trim()
        val (decompressedStream, isCompressed) = when (contentEncoding) {
            "gzip", "x-gzip" -> {
                bufferedWireStream.mark(512)
                try {
                    GZIPInputStream(bufferedWireStream) to true
                } catch (_: Exception) {
                    bufferedWireStream.reset()
                    bufferedWireStream to false
                }
            }
            "deflate" -> {
                bufferedWireStream.mark(512)
                try {
                    InflaterInputStream(bufferedWireStream) to true
                } catch (_: Exception) {
                    bufferedWireStream.reset()
                    bufferedWireStream to false
                }
            }
            else -> bufferedWireStream to false
        }

        val decodedStream: InputStream = if (isCompressed) {
            DecompressLimitingInputStream(
                delegate = decompressedStream,
                wireStream = countingWireStream,
                maxDecodedBytes = responseLimits.maxDecodedBytes,
                maxRatio = responseLimits.maxCompressionRatio
            )
        } else {
            decompressedStream
        }

        val bufferedStream = if (decodedStream is BufferedInputStream) decodedStream else BufferedInputStream(decodedStream, 8192)

        return bufferedStream.use { stream ->
            if (typeInfo.type == ByteArray::class) {
                val bytes = readAllBounded(stream, responseLimits.maxDecodedBytes)
                return@use bytes as T
            }
            if (typeInfo.type == String::class) {
                val bytes = readAllBounded(stream, responseLimits.maxDecodedBytes)
                val text = bytes.decodeToString()
                return@use text as T
            }

            stream.mark(1)
            val firstByte = stream.read()
            if (firstByte == -1) {
                return@use null
            }
            stream.reset()

            try {
                val serializer = typeInfo.kotlinType?.let {
                    json.serializersModule.serializer(it)
                } ?: kotlinx.serialization.serializer(typeInfo.type.java)
                json.decodeFromStream(serializer, stream) as T
            } catch (e: Exception) {
                System.err.println("[NetworkService] Deserialization failed: ${e.message}")
                null
            }
        }
    }

    private suspend fun readBoundedBytes(
        channel: ByteReadChannel,
        maxBytes: Long,
        truncate: Boolean = false,
        chunkSize: Int = 8192
    ): ByteArray {
        val baos = ByteArrayOutputStream()
        val buffer = ByteArray(chunkSize)
        var totalRead = 0L

        while (!channel.isClosedForRead) {
            val read = channel.readAvailable(buffer, 0, buffer.size)
            if (read < 0) break
            if (read > 0) {
                if (totalRead + read > maxBytes) {
                    if (truncate) {
                        val allowed = (maxBytes - totalRead).toInt().coerceAtLeast(0)
                        if (allowed > 0) {
                            baos.write(buffer, 0, allowed)
                        }
                        break
                    } else {
                        throw ResponseSizeExceededException("Response payload exceeded limit of $maxBytes bytes")
                    }
                }
                totalRead += read
                baos.write(buffer, 0, read)
            }
        }
        return baos.toByteArray()
    }

    private fun readAllBounded(stream: InputStream, maxBytes: Long): ByteArray {
        val baos = ByteArrayOutputStream()
        val buffer = ByteArray(8192)
        var total = 0L
        while (true) {
            val read = stream.read(buffer)
            if (read < 0) break
            total += read
            if (total > maxBytes) {
                throw ResponseSizeExceededException("Decoded response ($total bytes) exceeded limit ($maxBytes bytes)")
            }
            baos.write(buffer, 0, read)
        }
        return baos.toByteArray()
    }

    fun close() {
        client.close()
    }
}
