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
import io.ktor.client.engine.okhttp.OkHttp
import io.ktor.client.plugins.websocket.WebSockets
import io.ktor.client.plugins.websocket.webSocket
import io.ktor.websocket.Frame
import io.ktor.websocket.readBytes
import io.ktor.websocket.readText
import io.ktor.util.AttributeKey
import okhttp3.Dns
import java.io.IOException
import java.net.Proxy
import java.net.URLEncoder
import java.util.concurrent.TimeUnit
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
            for (frame in incoming) {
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
 * WebSocket client for subscriptions. Connections are bound to DNS answers that passed the SSRF
 * address check (the same [PublicNetworkDns] the HTTP path uses), so a hostname that passes URL
 * validation cannot rebind to a private or loopback address at connect time. OkHttp does not cap
 * inbound message size itself; the frame cap is enforced on every received frame before decoding.
 */
internal fun createDefaultSubscriptionClient(
    maxFrameSize: Long = DEFAULT_SUBSCRIPTION_MAX_FRAME_SIZE,
    allowLoopback: Boolean = false,
    allowPrivateNetworks: Boolean = false,
    resolver: Dns = Dns.SYSTEM,
): HttpClient =
    HttpClient(OkHttp) {
        engine {
            config {
                proxy(Proxy.NO_PROXY)
                followRedirects(false)
                followSslRedirects(false)
                pingInterval(30, TimeUnit.SECONDS)
                readTimeout(0, TimeUnit.SECONDS)
                if (!allowPrivateNetworks) {
                    dns(PublicNetworkDns(allowLoopback, resolver))
                    addInterceptor { chain ->
                        // OkHttp connects to IP literals without consulting Dns.
                        val url = chain.request().url
                        val loopbackOk = allowLoopback && SsrfHostPolicy.isLoopbackHost(url.host)
                        if ((!url.isHttps && !loopbackOk) ||
                            SsrfHostPolicy.isBlockedTargetHost(url.host, loopbackOk)
                        ) {
                            throw IOException("Address is outside the permitted network scope")
                        }
                        chain.proceed(chain.request())
                    }
                } else {
                    dns(resolver)
                }
            }
        }
        install(WebSockets)
    }.also { it.attributes.put(SubscriptionMaxFrameBytesKey, maxFrameSize.coerceIn(1L, Int.MAX_VALUE.toLong()).toInt()) }
