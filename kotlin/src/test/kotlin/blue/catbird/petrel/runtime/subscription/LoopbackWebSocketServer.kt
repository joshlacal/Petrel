package blue.catbird.petrel.runtime.subscription

import io.ktor.http.Parameters
import io.ktor.server.application.ApplicationCallPipeline
import io.ktor.server.application.install
import io.ktor.server.cio.CIO
import io.ktor.server.engine.EmbeddedServer
import io.ktor.server.engine.embeddedServer
import io.ktor.server.routing.routing
import io.ktor.server.websocket.DefaultWebSocketServerSession
import io.ktor.server.websocket.WebSockets
import io.ktor.server.websocket.webSocket
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.channels.ClosedReceiveChannelException
import kotlinx.coroutines.runBlocking
import java.io.ByteArrayOutputStream
import java.util.concurrent.CopyOnWriteArrayList

/** One accepted WebSocket connection as the server saw it. */
class ServerConnection(val query: Parameters) {
    val closed = CompletableDeferred<Long>()
    val received = CopyOnWriteArrayList<String>()
}

/**
 * Real-socket WebSocket server on 127.0.0.1 with a random port. Connection `i` runs `scripts[i]`
 * (the last script repeats). A script returning closes the socket normally.
 */
class LoopbackWebSocketServer(
    path: String,
    private val scripts: List<suspend DefaultWebSocketServerSession.(ServerConnection) -> Unit>,
    private val beforeUpgrade: (suspend () -> Unit)? = null,
) : AutoCloseable {
    val connections = CopyOnWriteArrayList<ServerConnection>()
    private val server: EmbeddedServer<*, *> = embeddedServer(CIO, port = 0, host = "127.0.0.1") {
        install(WebSockets) { maxFrameSize = Long.MAX_VALUE }
        if (beforeUpgrade != null) {
            intercept(ApplicationCallPipeline.Plugins) {
                beforeUpgrade.invoke()
            }
        }
        routing {
            webSocket(path) {
                val connection = ServerConnection(call.request.queryParameters)
                val index = synchronized(connections) { connections.add(connection); connections.size - 1 }
                try {
                    scripts[minOf(index, scripts.size - 1)](connection)
                } finally {
                    connection.closed.complete(System.nanoTime())
                }
            }
        }
    }.start(wait = false)

    val port: Int = runBlocking { server.engine.resolvedConnectors().first().port }
    val httpBase: String get() = "http://127.0.0.1:$port"
    val wsBase: String get() = "ws://127.0.0.1:$port"

    override fun close() = server.stop(0, 500)
}

/** Waits until the client closes the socket (the server's incoming channel ends). */
suspend fun DefaultWebSocketServerSession.awaitClientClose(connection: ServerConnection) {
    try {
        for (frame in incoming) {
            if (frame is io.ktor.websocket.Frame.Text) connection.received.add(String(frame.data))
        }
    } catch (_: ClosedReceiveChannelException) {
    }
}

/** Minimal DAG-CBOR encoder for test frames (maps keep insertion order). */
object TestCbor {
    fun encode(value: Any?): ByteArray = ByteArrayOutputStream().also { write(it, value) }.toByteArray()

    fun frame(t: String, payload: Map<String, Any?>): ByteArray = encode(mapOf("op" to 1, "t" to t)) + encode(payload)

    fun errorFrame(name: String, message: String?): ByteArray =
        encode(mapOf("op" to -1)) + encode(buildMap { put("error", name); if (message != null) put("message", message) })

    private fun head(out: ByteArrayOutputStream, major: Int, n: Long) {
        val m = major shl 5
        when {
            n < 24 -> out.write(m or n.toInt())
            n < 0x100 -> { out.write(m or 24); out.write(n.toInt()) }
            n < 0x10000 -> { out.write(m or 25); out.write((n shr 8).toInt() and 0xff); out.write(n.toInt() and 0xff) }
            n < 0x100000000L -> { out.write(m or 26); for (s in 24 downTo 0 step 8) out.write((n shr s).toInt() and 0xff) }
            else -> { out.write(m or 27); for (s in 56 downTo 0 step 8) out.write((n shr s).toInt() and 0xff) }
        }
    }

    private fun write(out: ByteArrayOutputStream, value: Any?) {
        when (value) {
            null -> out.write(0xf6)
            true -> out.write(0xf5)
            false -> out.write(0xf4)
            is Int -> write(out, value.toLong())
            is Long -> if (value >= 0) head(out, 0, value) else head(out, 1, -1 - value)
            is String -> value.toByteArray().let { head(out, 3, it.size.toLong()); out.write(it) }
            is ByteArray -> { head(out, 2, value.size.toLong()); out.write(value) }
            is List<*> -> { head(out, 4, value.size.toLong()); value.forEach { write(out, it) } }
            is Map<*, *> -> { head(out, 5, value.size.toLong()); value.forEach { (k, v) -> write(out, k); write(out, v) } }
            else -> error("unsupported $value")
        }
    }
}
