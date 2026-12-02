package blue.catbird.petrel.runtime.subscription

import io.ktor.client.HttpClient
import io.ktor.client.plugins.websocket.DefaultClientWebSocketSession
import io.ktor.client.plugins.websocket.WebSockets
import io.ktor.client.plugins.websocket.webSocket
import io.ktor.websocket.CloseReason
import io.ktor.websocket.Frame
import io.ktor.websocket.FrameTooBigException
import io.ktor.websocket.readBytes
import io.ktor.websocket.readText
import kotlinx.coroutines.channels.ClosedReceiveChannelException
import kotlinx.coroutines.withTimeoutOrNull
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
 * With [provided] the caller's Ktor client is used: its engine decides how much it buffers, and
 * each delivered message is then checked against [maxMessageBytes].
 */
internal suspend fun withStreamSocket(
    url: String,
    provided: HttpClient?,
    config: NativeSocketConfig,
    maxMessageBytes: Int,
    tooBig: (Long) -> Throwable,
    block: suspend (StreamSocket) -> Unit,
) {
    if (provided == null) {
        NativeWebSocket.use(url, config, maxMessageBytes, tooBig, block)
    } else {
        val frameCap = maxMessageBytes.toLong()
        val cappedClient = provided.config {
            install(WebSockets) {
                maxFrameSize = frameCap
            }
        }
        cappedClient.webSocket(url) {
            maxFrameSize = frameCap
            block(KtorStreamSocket(this, maxMessageBytes, tooBig))
        }
    }
}

/** Adapter over a caller-supplied Ktor session. */
internal class KtorStreamSocket(
    private val session: DefaultClientWebSocketSession,
    private val maxMessageBytes: Int,
    private val tooBig: (Long) -> Throwable,
) : StreamSocket {
    override suspend fun receive(): SocketMessage? {
        while (true) {
            val frame = try {
                session.incoming.receive()
            } catch (_: ClosedReceiveChannelException) {
                val reason = withTimeoutOrNull(250) { session.closeReason.await() }
                if (reason?.code == CloseReason.Codes.TOO_BIG.code) {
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
