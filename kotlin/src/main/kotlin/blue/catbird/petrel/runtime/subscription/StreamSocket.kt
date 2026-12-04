package blue.catbird.petrel.runtime.subscription

import io.ktor.client.HttpClient
import io.ktor.client.plugins.websocket.DefaultClientWebSocketSession
import io.ktor.client.plugins.pluginOrNull
import io.ktor.client.plugins.websocket.WebSocketException
import io.ktor.client.plugins.websocket.WebSockets
import io.ktor.client.plugins.websocket.webSocket
import io.ktor.websocket.CloseReason
import io.ktor.websocket.Frame
import io.ktor.websocket.FrameTooBigException
import io.ktor.websocket.WebSocketSession
import io.ktor.websocket.readBytes
import io.ktor.websocket.readText
import kotlinx.coroutines.channels.ClosedReceiveChannelException
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.OkHttpClient
import java.io.IOException

/** The server refused or botched the WebSocket upgrade. [status] is its HTTP status when it sent one. */
class WebSocketHandshakeException(message: String, val status: Int? = null, cause: Throwable? = null) :
    IOException(message, cause)

/** The server broke RFC 6455 framing (masked or reserved-bit frames, bad lengths, invalid UTF-8 text). */
class WebSocketProtocolException(message: String, cause: Throwable? = null) : IOException(message, cause)

/** One complete inbound data message. */
internal sealed class SocketMessage {
    class Binary(val data: ByteArray) : SocketMessage()
    class Text(val text: String) : SocketMessage()
}

/** The slice of a WebSocket the stream clients use. Ping, pong and close are handled underneath. */
internal interface StreamSocket {
    /**
     * Next data message, or `null` once the peer closed the connection (close frame or EOF at a
     * message boundary). A message over the socket's limit fails with the caller's typed error.
     */
    suspend fun receive(): SocketMessage?

    suspend fun sendText(text: String)
}

/** The firehose and label streams' error for a message over [CborLimits.maxFrameBytes]. */
internal fun subscriptionFrameTooBig(size: Long): Throwable = CborLimitExceeded(
    CborLimitExceeded.Reason.FRAME_SIZE,
    "WebSocket message of $size bytes exceeds the subscription frame limit",
)

/**
 * Opens [url], runs [block] with the socket and closes it on every exit path.
 *
 * Without [provided] the built-in RFC 6455 client is used (see [NativeWebSocket]): it refuses a
 * message over [maxMessageBytes] from its announced length, before reading or allocating the body.
 *
 * With [okHttpClient] the caller's OkHttp client opens the connection, with its DNS, proxy, TLS,
 * interceptors and timeouts, and the same built-in reader frames it, so the same limit applies
 * before any body is read (see [connectOkHttpWebSocket]).
 *
 * With [provided] the caller's Ktor client is used, with its engine, DNS, TLS, proxy and plugin
 * configuration, and every delivered message is checked against [maxMessageBytes]. Whether the
 * engine can also refuse an oversized frame from its header depends on the engine, so the cap is
 * applied per session (see [capInboundFrames]): Ktor's CIO engine enforces it; OkHttp rejects the
 * setting and the Java engine ignores it, and both buffer each whole message before delivering it.
 * OkHttp also offers `permessage-deflate`, so there a message's size in memory is not bounded by
 * the bytes the server sends; pass the OkHttp client itself as [okHttpClient] instead.
 */
internal suspend fun withStreamSocket(
    url: String,
    provided: HttpClient?,
    config: NativeSocketConfig,
    maxMessageBytes: Int,
    tooBig: (Long) -> Throwable,
    okHttpClient: OkHttpClient? = null,
    block: suspend (StreamSocket) -> Unit,
) {
    require(provided == null || okHttpClient == null) { "Pass a Ktor client or an OkHttp client, not both" }
    if (okHttpClient != null) {
        NativeWebSocket.run(config.pingIntervalMillis, maxMessageBytes, tooBig, block) { ws ->
            connectOkHttpWebSocket(okHttpClient, url, ws::track)
        }
        return
    }
    if (provided == null) {
        NativeWebSocket.use(url, config, maxMessageBytes, tooBig, block)
        return
    }
    // The frame cap is never put on the WebSockets plugin: the plugin applies a non-default
    // maxFrameSize to every session it opens, and on OkHttp that setter throws, which failed every
    // connection (Petrel issue #142). A client without the plugin gets a derived copy that adds it
    // with the caller's other configuration; the copy shares the caller's engine and is closed when
    // this connection ends, so it never holds that engine open after the caller closes their client.
    val derived = if (provided.pluginOrNull(WebSockets) == null) provided.config { install(WebSockets) } else null
    try {
        (derived ?: provided).webSocket(url) {
            val engineEnforcesCap = capInboundFrames(maxMessageBytes.toLong())
            block(KtorStreamSocket(this, maxMessageBytes, tooBig, engineEnforcesCap))
        }
    } finally {
        derived?.close()
    }
}

/**
 * Lowers this session's inbound frame limit to [cap] where the engine supports it, keeping a
 * smaller limit the caller already set. Returns whether the engine now reports a limit of at most
 * [cap], which means it refuses a larger frame itself (Ktor closes with 1009 TOO_BIG).
 *
 * Ktor 3.6.1: CIO enforces the setting. OkHttp throws [WebSocketException] from the setter and
 * reports `Long.MAX_VALUE`. The Java engine ignores the setter and reports `Long.MAX_VALUE`.
 */
internal fun WebSocketSession.capInboundFrames(cap: Long): Boolean {
    if (maxFrameSize <= cap) return true
    try {
        maxFrameSize = cap
    } catch (_: WebSocketException) {
        return false
    }
    return maxFrameSize <= cap
}

/** Adapter over a caller-supplied Ktor session. */
internal class KtorStreamSocket(
    private val session: DefaultClientWebSocketSession,
    private val maxMessageBytes: Int,
    private val tooBig: (Long) -> Throwable,
    /** Whether the engine itself refuses frames over the cap (see [capInboundFrames]). */
    private val engineEnforcesCap: Boolean,
) : StreamSocket {
    override suspend fun receive(): SocketMessage? {
        while (true) {
            val frame = try {
                session.incoming.receive()
            } catch (_: ClosedReceiveChannelException) {
                // 1009 TOO_BIG here is Ktor's own close for a frame over the cap. An engine that
                // does not enforce the cap never closes with it, so there 1009 came from the peer
                // (about a message this client sent) and is an ordinary close.
                val reason = withTimeoutOrNull(250) { session.closeReason.await() }
                if (engineEnforcesCap && reason?.code == CloseReason.Codes.TOO_BIG.code) {
                    val reportedSize = Regex("""(\d+)""")
                        .find(reason.message)
                        ?.groupValues
                        ?.getOrNull(1)
                        ?.toLongOrNull()
                        ?: (maxMessageBytes.toLong() + 1L)
                    throw tooBig(reportedSize)
                }
                return null
            } catch (error: FrameTooBigException) {
                throw tooBig(error.frameSize)
            } catch (error: Throwable) {
                val ftb = generateSequence(error) { it.cause }.filterIsInstance<FrameTooBigException>().firstOrNull()
                if (ftb != null) throw tooBig(ftb.frameSize)
                throw error
            }
            when (frame) {
                is Frame.Binary -> return SocketMessage.Binary(checked(frame).readBytes())
                is Frame.Text -> return SocketMessage.Text(checked(frame).readText())
                else -> Unit // ping, pong and close are handled by Ktor.
            }
        }
    }

    private fun <F : Frame> checked(frame: F): F {
        if (frame.data.size > maxMessageBytes) throw tooBig(frame.data.size.toLong())
        return frame
    }

    override suspend fun sendText(text: String) = session.send(Frame.Text(text))
}
