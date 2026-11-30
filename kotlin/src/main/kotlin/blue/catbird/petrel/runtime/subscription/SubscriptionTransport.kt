package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.network.CleartextNotPermittedException
import blue.catbird.petrel.network.InvalidEndpointPathException
import blue.catbird.petrel.network.NetworkOrigin
import blue.catbird.petrel.network.NetworkSecurityException
import blue.catbird.petrel.network.SsrfBlockedException
import blue.catbird.petrel.network.SsrfHostPolicy
import io.ktor.client.HttpClient
import io.ktor.client.engine.cio.CIO
import io.ktor.client.plugins.websocket.WebSockets
import io.ktor.client.plugins.websocket.webSocket
import io.ktor.websocket.Frame
import io.ktor.websocket.readBytes
import io.ktor.websocket.readText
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

    val wsClient = websocketClient ?: createDefaultSubscriptionClient(
        maxFrameSize = limits.maxFrameBytes.toLong().coerceAtLeast(1L),
    )
    try {
        wsClient.webSocket(wsUrl) {
            for (frame in incoming) {
                when (frame) {
                    is Frame.Binary -> {
                        val parsed = parseBinaryFrame(frame.readBytes(), limits)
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

internal fun createDefaultSubscriptionClient(
    maxFrameSize: Long = DEFAULT_SUBSCRIPTION_MAX_FRAME_SIZE,
): HttpClient =
    HttpClient(CIO) {
        install(WebSockets) {
            pingIntervalMillis = 30_000
            this.maxFrameSize = maxFrameSize
        }
    }
