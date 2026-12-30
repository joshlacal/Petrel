@file:OptIn(blue.catbird.petrel.network.InternalPetrelApi::class)

package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.network.CleartextNotPermittedException
import blue.catbird.petrel.network.InvalidEndpointPathException
import blue.catbird.petrel.network.NetworkOrigin
import blue.catbird.petrel.network.NetworkSecurityException
import blue.catbird.petrel.network.SsrfBlockedException
import blue.catbird.petrel.network.SsrfHostPolicy
import io.ktor.client.HttpClient
import kotlinx.coroutines.currentCoroutineContext
import java.net.URLEncoder
import java.util.logging.Logger
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext

/**
 * Shared WebSocket transport for ATProto subscription endpoints.
 */

private val transportLogger = Logger.getLogger("blue.catbird.petrel.runtime.subscription.SubscriptionTransport")

const val DEFAULT_SUBSCRIPTION_MAX_FRAME_SIZE: Long = 5L * 1024 * 1024

/**
 * Carries the resilient streams' [CborLimits] to [openSubscription] through the generated
 * `subscribe*` functions, which do not take limits themselves.
 */
internal class SubscriptionLimitsElement(val limits: CborLimits) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<SubscriptionLimitsElement>
}

/**
 * Opens a subscription and delivers each parsed binary frame to [onFrame] until the server closes
 * the stream.
 *
 * Without [websocketClient] the SDK's own WebSocket client is used: it connects only to DNS
 * answers that passed the SSRF address check, uses the platform TLS stack with hostname
 * verification, and refuses a message over [CborLimits.maxFrameBytes] from its announced length
 * with [CborLimitExceeded], before reading or allocating its body. With [websocketClient] that Ktor
 * client's engine does the networking (its own DNS, TLS and buffering); each delivered message is
 * then checked against the same limit.
 */
suspend fun ATProtoClient.openSubscription(
    endpoint: String,
    queryItems: List<Pair<String, String>>,
    hostOverride: String?,
    websocketClient: HttpClient?,
    limits: CborLimits = CborLimits(),
    onFrame: suspend (CborFrame) -> Unit,
) {
    openSubscriptionLoop(endpoint, queryItems, hostOverride, websocketClient, limits) { data, effectiveLimits ->
        parseBinaryFrame(data, effectiveLimits)?.let { onFrame(it) }
    }
}

/**
 * [openSubscription] with a direct decode step, used by the generated `subscribe*` functions.
 *
 * For each binary message with a well-formed `op = 1` header, [decodeDirect] is given the
 * header type and a [CborPayload] it can decode straight into a generated model. A non-null
 * result goes to [onDirect]. A `null` result, any exception from [decodeDirect], and every
 * other message (error frames, malformed or over-limit input) take the [parseBinaryFrame]
 * route to [onFrame], exactly as [openSubscription] would.
 */
suspend fun <T : Any> ATProtoClient.openSubscription(
    endpoint: String,
    queryItems: List<Pair<String, String>>,
    hostOverride: String?,
    websocketClient: HttpClient?,
    limits: CborLimits = CborLimits(),
    decodeDirect: (type: String, payload: CborPayload) -> T?,
    onDirect: suspend (T) -> Unit,
    onFrame: suspend (CborFrame) -> Unit,
) {
    openSubscriptionLoop(endpoint, queryItems, hostOverride, websocketClient, limits) { data, effectiveLimits ->
        val direct = decodeFrameDirect(data, effectiveLimits, decodeDirect)
        if (direct != null) {
            onDirect(direct)
        } else {
            parseBinaryFrame(data, effectiveLimits)?.let { onFrame(it) }
        }
    }
}

private suspend fun ATProtoClient.openSubscriptionLoop(
    endpoint: String,
    queryItems: List<Pair<String, String>>,
    hostOverride: String?,
    websocketClient: HttpClient?,
    limits: CborLimits,
    onBinary: suspend (ByteArray, CborLimits) -> Unit,
) {
    val wsUrl = buildSubscriptionUrl(
        baseUrl = networkService.getBaseUrl(),
        endpoint = endpoint,
        queryItems = queryItems,
        hostOverride = hostOverride,
        allowPrivateNetworks = networkService.allowPrivateNetworks,
    )
    val effectiveLimits = currentCoroutineContext()[SubscriptionLimitsElement]?.limits ?: limits
    val config = NativeSocketConfig(
        allowLoopback = NetworkOrigin.parse(networkService.getBaseUrl())?.isLoopback == true,
        allowPrivateNetworks = networkService.allowPrivateNetworks,
    )
    withStreamSocket(wsUrl, websocketClient, config, effectiveLimits.maxFrameBytes, ::subscriptionFrameTooBig) { socket ->
        while (true) {
            when (val message = socket.receive() ?: break) {
                is SocketMessage.Binary -> onBinary(message.data, effectiveLimits)
                is SocketMessage.Text -> transportLogger.fine("Ignoring text frame of ${message.text.length} chars")
            }
        }
    }
}

/**
 * Assemble and validate the `wss://.../xrpc/<endpoint>?...` subscription URL.
 * Rejects cleartext `ws://` to non-loopback hosts, path traversal in [endpoint], and SSRF targets.
 */
internal fun buildSubscriptionUrl(
    baseUrl: String,
    endpoint: String,
    queryItems: List<Pair<String, String>>,
    hostOverride: String?,
    allowPrivateNetworks: Boolean = false,
): String {
    if (!SsrfHostPolicy.isValidEndpointOrUrl(endpoint)) {
        throw InvalidEndpointPathException("Invalid subscription XRPC endpoint: $endpoint")
    }

    val host = when {
        hostOverride != null && (hostOverride.startsWith("ws://", ignoreCase = true) || hostOverride.startsWith("wss://", ignoreCase = true)) ->
            hostOverride.trimEnd('/')
        hostOverride != null && (hostOverride.startsWith("http://", ignoreCase = true) || hostOverride.startsWith("https://", ignoreCase = true)) ->
            hostOverride
                .replaceFirst(Regex("^https://", RegexOption.IGNORE_CASE), "wss://")
                .replaceFirst(Regex("^http://", RegexOption.IGNORE_CASE), "ws://")
                .trimEnd('/')
        hostOverride != null -> "wss://${hostOverride.trimEnd('/')}"
        else -> baseUrl
            .replaceFirst(Regex("^https://", RegexOption.IGNORE_CASE), "wss://")
            .replaceFirst(Regex("^http://", RegexOption.IGNORE_CASE), "ws://")
            .trimEnd('/')
    }

    val path = if (host.contains("/xrpc/")) "" else "/xrpc/$endpoint"

    val query = if (queryItems.isEmpty()) "" else buildString {
        append('?')
        queryItems.forEachIndexed { i, (k, v) ->
            if (i > 0) append('&')
            append(URLEncoder.encode(k, Charsets.UTF_8))
            append('=')
            append(URLEncoder.encode(v, Charsets.UTF_8))
        }
    }

    val fullUrl = "$host$path$query"
    val origin = NetworkOrigin.parse(fullUrl)
        ?: throw NetworkSecurityException("Malformed WebSocket subscription URL: $fullUrl")
    if (origin.scheme != "wss" && origin.scheme != "ws") {
        throw NetworkSecurityException("Unsupported WebSocket scheme '${origin.scheme}' in $fullUrl")
    }
    if (!origin.isSecure && !origin.isLoopback) {
        throw CleartextNotPermittedException(
            "Cleartext WebSocket (ws://) is not permitted for non-loopback origin: $fullUrl"
        )
    }
    if (!allowPrivateNetworks) {
        val baseOrigin = NetworkOrigin.parse(baseUrl)
        val allowLoopback = baseOrigin?.isLoopback == true
        if (SsrfHostPolicy.isBlockedTargetHost(origin.host, allowLoopback = allowLoopback)) {
            throw SsrfBlockedException("Blocked private or loopback WebSocket SSRF target: $fullUrl")
        }
    }

    return fullUrl
}

/**
 * Validates an absolute WebSocket URL: `ws`/`wss` only, cleartext only to loopback, no userinfo,
 * and no private, link-local or loopback targets unless [allowLoopback] / [allowPrivateNetworks].
 */
internal fun validateWebSocketUrl(url: String, allowLoopback: Boolean, allowPrivateNetworks: Boolean): NetworkOrigin {
    val origin = NetworkOrigin.parse(url)
        ?: throw NetworkSecurityException("Malformed WebSocket URL: $url")
    if (origin.scheme != "wss" && origin.scheme != "ws") {
        throw NetworkSecurityException("Unsupported WebSocket scheme '${origin.scheme}' in $url")
    }
    if (!origin.isSecure && !origin.isLoopback) {
        throw CleartextNotPermittedException("Cleartext WebSocket (ws://) is not permitted for non-loopback origin: $url")
    }
    val userInfo = runCatching { java.net.URI(url).rawUserInfo }.getOrNull()
    if (!userInfo.isNullOrEmpty()) throw NetworkSecurityException("WebSocket URL must not carry credentials")
    if (!allowPrivateNetworks && SsrfHostPolicy.isBlockedTargetHost(origin.host, allowLoopback = allowLoopback)) {
        throw SsrfBlockedException("Blocked private or loopback WebSocket SSRF target: $url")
    }
    return origin
}
