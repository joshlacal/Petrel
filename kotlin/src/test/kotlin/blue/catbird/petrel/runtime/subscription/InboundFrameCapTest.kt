package blue.catbird.petrel.runtime.subscription

import io.ktor.client.plugins.websocket.webSocket
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import java.net.InetAddress
import java.net.ServerSocket
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.Base64
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertTrue
import kotlin.test.fail

/**
 * The default subscription socket must refuse an oversized frame from its announced length,
 * before the frame body is buffered. A host that only ever sends the frame header proves it:
 * a client that waits for the whole message would hang here instead of failing.
 */
class InboundFrameCapTest {
    private val announcedBytes = 1L shl 30
    private val sentBodyBytes = 1024

    /** Completes the WebSocket handshake by hand, announces a 1 GiB binary frame and sends 1 KiB of it. */
    private fun serveAnnouncedHugeFrame(server: ServerSocket, bodyBytesWritten: AtomicLong) = thread(isDaemon = true) {
        server.accept().use { socket ->
            val reader = socket.getInputStream().bufferedReader(Charsets.ISO_8859_1)
            var key = ""
            while (true) {
                val line = reader.readLine() ?: return@thread
                if (line.isEmpty()) break
                if (line.startsWith("Sec-WebSocket-Key:", ignoreCase = true)) key = line.substringAfter(':').trim()
            }
            val accept = Base64.getEncoder().encodeToString(
                MessageDigest.getInstance("SHA-1")
                    .digest((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").toByteArray(Charsets.ISO_8859_1)),
            )
            val out = socket.getOutputStream()
            out.write(
                (
                    "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
                        "Sec-WebSocket-Accept: $accept\r\n\r\n"
                    ).toByteArray(Charsets.ISO_8859_1),
            )
            // FIN + binary opcode, 64-bit length form, unmasked (server to client).
            out.write(byteArrayOf(0x82.toByte(), 127) + ByteBuffer.allocate(8).putLong(announcedBytes).array())
            out.write(ByteArray(sentBodyBytes))
            out.flush()
            bodyBytesWritten.set(sentBodyBytes.toLong())
            // Hold the connection open, sending nothing more, until the client hangs up.
            runCatching { while (socket.getInputStream().read() != -1) Unit }
        }
    }

    @Test
    fun announcedOversizedFrameEndsTheSessionBeforeItsBodyArrives(): Unit = runBlocking {
        ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { server ->
            val written = AtomicLong()
            serveAnnouncedHugeFrame(server, written)
            val ws = createDefaultSubscriptionClient(maxFrameSize = 1_000, allowLoopback = true)
            try {
                // The server never sends the body, so returning at all proves the frame was
                // refused from its header. The engine reports it or drops the connection.
                val outcome = withTimeout(10_000) {
                    runCatching {
                        ws.webSocket("ws://127.0.0.1:${server.localPort}/xrpc/com.atproto.sync.subscribeRepos") {
                            forEachInboundFrame { fail("an oversized frame must never be delivered") }
                        }
                    }
                }
                outcome.exceptionOrNull()?.let { error ->
                    assertEquals(CborLimitExceeded.Reason.FRAME_SIZE, assertIs<CborLimitExceeded>(error).reason)
                }
                assertTrue(written.get() < announcedBytes, "the server never sent the announced body")
            } finally {
                ws.close()
            }
        }
    }
}
