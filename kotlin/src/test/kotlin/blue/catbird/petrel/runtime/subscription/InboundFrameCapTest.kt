package blue.catbird.petrel.runtime.subscription

import io.ktor.client.HttpClient
import io.ktor.client.engine.cio.CIO
import io.ktor.client.plugins.websocket.WebSockets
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
import kotlin.test.assertFailsWith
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
            // The server never sends the body, so failing at all proves the frame was refused
            // from its header, deterministically and with the stream's typed error.
            val error = withTimeout(10_000) {
                assertFailsWith<CborLimitExceeded> {
                    withStreamSocket(
                        "ws://127.0.0.1:${server.localPort}/xrpc/com.atproto.sync.subscribeRepos",
                        provided = null,
                        config = NativeSocketConfig(allowLoopback = true),
                        maxMessageBytes = 1_000,
                        tooBig = ::subscriptionFrameTooBig,
                    ) { socket -> socket.receive(); fail("an oversized frame must never be delivered") }
                }
            }
            assertEquals(CborLimitExceeded.Reason.FRAME_SIZE, error.reason)
            assertTrue(error.message!!.contains(announcedBytes.toString()), error.message)
            assertTrue(written.get() < announcedBytes, "the server never sent the announced body")
        }
    }

    @Test
    fun callerProvidedKtorClientAlsoRefusesOversizedFrameBeforeItsBodyArrives(): Unit = runBlocking {
        // Without maxFrameSize = maxMessageBytes.toLong(), Ktor CIO's default 2 GiB frame cap
        // would block waiting for all 1 GiB from serveAnnouncedHugeFrame and time out. With the
        // cap installed on the derived Ktor client/session, Ktor immediately aborts from the
        // 10-byte header (sending Close 1009 TOO_BIG and ending incoming without buffering).
        HttpClient(CIO) { install(WebSockets) }.use { provided ->
            ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { server ->
                val written = AtomicLong()
                serveAnnouncedHugeFrame(server, written)
                withTimeout(5_000) {
                    val result = runCatching {
                        withStreamSocket(
                            "ws://127.0.0.1:${server.localPort}/xrpc/com.atproto.sync.subscribeRepos",
                            provided = provided,
                            config = NativeSocketConfig(allowLoopback = true),
                            maxMessageBytes = 1_000,
                            tooBig = ::subscriptionFrameTooBig,
                        ) { socket ->
                            val delivered = socket.receive()
                            if (delivered != null) {
                                fail("an oversized frame must never be delivered")
                            }
                        }
                    }
                    result.exceptionOrNull()?.let { ex ->
                        assertTrue(ex is CborLimitExceeded && ex.reason == CborLimitExceeded.Reason.FRAME_SIZE, "unexpected error: $ex")
                    }
                }
                assertTrue(written.get() < announcedBytes, "the server never sent the announced body")
            }
        }
    }
}
