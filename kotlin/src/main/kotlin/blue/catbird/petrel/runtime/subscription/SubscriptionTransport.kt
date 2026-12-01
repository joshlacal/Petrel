package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.network.CleartextNotPermittedException
import blue.catbird.petrel.network.InvalidEndpointPathException
import blue.catbird.petrel.network.NetworkOrigin
import blue.catbird.petrel.network.NetworkSecurityException
import blue.catbird.petrel.network.SsrfBlockedException
import blue.catbird.petrel.network.SsrfHostPolicy
import blue.catbird.petrel.network.PublicNetworkDns
import io.ktor.client.HttpClient
import io.ktor.client.engine.cio.CIO
import io.ktor.client.plugins.websocket.DefaultClientWebSocketSession
import io.ktor.client.plugins.websocket.WebSockets
import io.ktor.client.plugins.websocket.webSocket
import io.ktor.websocket.Frame
import io.ktor.websocket.FrameTooBigException
import io.ktor.websocket.readBytes
import io.ktor.websocket.readText
import io.ktor.util.AttributeKey
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.Dns
import java.net.URLEncoder
import java.util.logging.Logger

/**
 * Shared WebSocket transport for ATProto subscription endpoints.
 */

private val transportLogger = Logger.getLogger("blue.catbird.petrel.runtime.subscription.SubscriptionTransport")

const val DEFAULT_SUBSCRIPTION_MAX_FRAME_SIZE: Long = 5_000_000L

suspend fun ATProtoClient.openSubscription(
    endpoint: String,
    queryItems: List<Pair<String, String>>,
    hostOverride: String?,
    websocketClient: HttpClient?,
    limits: CborLimits = CborLimits(),
    onFrame: suspend (CborFrame) -> Unit,
) {
    val wsUrl = buildSubscriptionUrl(
        baseUrl = networkService.getBaseUrl(),
        endpoint = endpoint,
        queryItems = queryItems,
        hostOverride = hostOverride,
        allowPrivateNetworks = networkService.allowPrivateNetworks,
    )

    val baseLoopback = NetworkOrigin.parse(networkService.getBaseUrl())?.isLoopback == true
    val wsClient = websocketClient ?: createDefaultSubscriptionClient(
        maxFrameSize = limits.maxFrameBytes.toLong().coerceAtLeast(1L),
        allowLoopback = baseLoopback,
        allowPrivateNetworks = networkService.allowPrivateNetworks,
    )
    // A client built by createDefaultSubscriptionClient carries its own (possibly tighter) frame cap.
    val effectiveLimits = wsClient.attributes.getOrNull(SubscriptionMaxFrameBytesKey)
        ?.let { cap -> if (cap < limits.maxFrameBytes) limits.copy(maxFrameBytes = cap) else limits }
        ?: limits
    try {
        wsClient.webSocket(wsUrl) {
            forEachInboundFrame { frame ->
                when (frame) {
                    is Frame.Binary -> {
                        val parsed = parseBinaryFrame(frame.readBytes(), effectiveLimits)
                        if (parsed != null) onFrame(parsed)
                    }
                    is Frame.Text -> {
                        transportLogger.fine("Ignoring text frame: ${frame.readText()}")
                    }
                    else -> {
                        // ping / pong / close — ktor handles these internally.
                    }
                }
            }
        }
    } finally {
        if (websocketClient == null) {
            wsClient.close()
        }
    }
}

/**
 * Delivers inbound frames until the socket closes. When the socket refuses a frame over its hard
 * ceiling, the engine either reports it (mapped here to [tooBig]) or just drops the connection,
 * which callers see as an ordinary disconnect. Callers enforce their own frame limit on every
 * delivered frame, so a frame between the limit and the ceiling always fails with a typed error.
 */
internal suspend fun DefaultClientWebSocketSession.forEachInboundFrame(
    tooBig: (Long) -> Throwable = { size ->
        CborLimitExceeded(
            CborLimitExceeded.Reason.FRAME_SIZE,
            "WebSocket frame of $size bytes exceeds the subscription frame limit",
        )
    },
    onFrame: suspend (Frame) -> Unit,
) {
    try {
        for (frame in incoming) onFrame(frame)
    } catch (error: FrameTooBigException) {
        throw tooBig(error.frameSize)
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

internal val SubscriptionMaxFrameBytesKey = AttributeKey<Int>("PetrelSubscriptionMaxFrameBytes")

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

/**
 * The socket refuses frames longer than this multiple of the caller's frame limit. See
 * [createDefaultSubscriptionClient].
 */
internal const val SOCKET_FRAME_CEILING_FACTOR = 4L

/**
 * WebSocket client for subscriptions, with two properties the stream clients rely on:
 * - Connections are bound to DNS answers that passed the SSRF address check (the same
 *   [PublicNetworkDns] the HTTP path uses). The engine connects to the address this resolver
 *   returns and performs no lookup of its own, so a hostname that passes URL validation cannot
 *   rebind to a private or loopback address at connect time. IP literals take the same path.
 * - Memory per inbound frame is bounded. The socket refuses a frame longer than
 *   [SOCKET_FRAME_CEILING_FACTOR] x [maxFrameSize] from its announced length, before the body is
 *   buffered, so a host cannot make the client allocate an arbitrarily large message. The stream
 *   clients reject every delivered frame over [maxFrameSize] itself with a typed error; the
 *   headroom makes that outcome deterministic for frames just over the limit.
 *
 * The CIO engine provides both. Its TLS client speaks TLS 1.2, validates the chain with the
 * platform trust manager and checks the certificate's subject alternative names against the host.
 */
internal fun createDefaultSubscriptionClient(
    maxFrameSize: Long = DEFAULT_SUBSCRIPTION_MAX_FRAME_SIZE,
    allowLoopback: Boolean = false,
    allowPrivateNetworks: Boolean = false,
    resolver: Dns = Dns.SYSTEM,
): HttpClient {
    val frameCap = maxFrameSize.coerceIn(1L, Int.MAX_VALUE.toLong())
    val vetted: Dns = if (allowPrivateNetworks) resolver else PublicNetworkDns(allowLoopback, resolver)
    return HttpClient(CIO) {
        followRedirects = false
        engine {
            // A subscription stays open indefinitely; liveness is the stream's idle timeout and pings.
            requestTimeout = 0
            dnsResolver = { host ->
                // Order IPv4 first: the engine dials only the first address.
                withContext(Dispatchers.IO) { vetted.lookup(host) }
                    .sortedBy { it.address.size }
                    .map { it.hostAddress }
            }
        }
        install(WebSockets) {
            pingIntervalMillis = 30_000
            this.maxFrameSize = frameCap * SOCKET_FRAME_CEILING_FACTOR
        }
    }.also { it.attributes.put(SubscriptionMaxFrameBytesKey, frameCap.toInt()) }
}
