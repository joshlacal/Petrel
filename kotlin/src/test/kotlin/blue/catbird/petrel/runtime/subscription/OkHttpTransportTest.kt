package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.jetstream.JetstreamClient
import blue.catbird.petrel.jetstream.JetstreamConfig
import blue.catbird.petrel.jetstream.JetstreamFrameTooLargeException
import io.ktor.client.HttpClient
import io.ktor.client.engine.cio.CIO
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Dns
import okhttp3.OkHttpClient
import java.net.InetAddress
import java.net.ServerSocket
import java.nio.ByteBuffer
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.test.fail

/**
 * The stream socket over a caller-supplied OkHttp client: OkHttp opens the connection and Petrel's
 * reader frames it. Every case runs against a byte-level loopback server.
 *
 * The oversized-message cases send only a frame header announcing a large message and then wait
 * without sending its body, so they pass only if the client refuses from the announced length.
 * OkHttp's own WebSocket (what a Ktor client on the OkHttp engine uses) would sit reading the body.
 */
class OkHttpTransportTest {
    private class TooBig(val size: Long) : Exception("too big: $size")

    private val limit = 1_000

    private fun connect(
        peer: RawWebSocketPeer,
        client: OkHttpClient = OkHttpClient(),
        host: String = "127.0.0.1",
        pingIntervalMillis: Long = 30_000,
        block: suspend (StreamSocket) -> Unit,
    ): Unit = runBlocking {
        withTimeout(10_000) {
            withStreamSocket(
                "ws://$host:${peer.port}/xrpc/com.atproto.sync.subscribeRepos",
                provided = null,
                config = NativeSocketConfig(allowLoopback = true, pingIntervalMillis = pingIntervalMillis),
                maxMessageBytes = limit,
                tooBig = { TooBig(it) },
                okHttpClient = client,
                block = block,
            )
        }
    }

    private fun peerError(peer: RawWebSocketPeer): Throwable? = peer.finished.get(5, TimeUnit.SECONDS)

    /** A server frame header announcing an unmasked message of [length] bytes, without its body. */
    private fun header(opcode: Int, length: Long): ByteArray =
        ByteBuffer.allocate(10).put((0x80 or opcode).toByte()).put(127.toByte()).putLong(length).array()

    // MARK: - Oversized messages are refused before their body is read

    @Test
    fun oversizedBinaryMessageIsRefusedFromItsAnnouncedLength(): Unit = RawWebSocketPeer(script = {
        sendRaw(header(0x2, 64L * 1024 * 1024))
        awaitEof()
    }).use { peer ->
        var error: TooBig? = null
        connect(peer) { socket ->
            error = assertFailsWith<TooBig> { socket.receive() }
        }
        assertEquals(64L * 1024 * 1024, error!!.size)
        assertNull(peerError(peer), "the client closes the connection after refusing")
    }

    @Test
    fun oversizedTextMessageIsRefusedFromItsAnnouncedLength(): Unit = RawWebSocketPeer(script = {
        sendRaw(header(0x1, Long.MAX_VALUE))
        awaitEof()
    }).use { peer ->
        connect(peer) { socket ->
            val error = assertFailsWith<TooBig> { socket.receive() }
            assertEquals(Long.MAX_VALUE, error.size)
        }
        assertNull(peerError(peer))
    }

    @Test
    fun capAppliesAcrossFragments(): Unit = RawWebSocketPeer(script = {
        send(0x2, ByteArray(600), fin = false)
        sendRaw(ByteBuffer.allocate(4).put(0x80.toByte()).put(126.toByte()).putShort(401).array())
        awaitEof()
    }).use { peer ->
        connect(peer) { socket ->
            assertEquals(1_001L, assertFailsWith<TooBig> { socket.receive() }.size)
        }
        assertNull(peerError(peer))
    }

    @Test
    fun jetstreamOverOkHttpReportsItsOwnErrorBeforeTheBodyArrives(): Unit = RawWebSocketPeer(script = {
        sendRaw(header(0x1, 64L * 1024 * 1024))
        awaitEof()
    }).use { peer ->
        val jetstream = JetstreamClient(
            JetstreamConfig(
                endpoint = "ws://127.0.0.1:${peer.port}/subscribe",
                allowLoopback = true,
                maxFrameBytes = limit,
            ),
            okHttpClient = OkHttpClient(),
        )
        val error = runBlocking {
            withTimeout(10_000) { assertFailsWith<JetstreamFrameTooLargeException> { jetstream.subscribe().events.toList() } }
        }
        assertEquals(limit, error.limit)
        assertNull(peerError(peer))
    }

    // MARK: - Messages at the limit and the protocol

    @Test
    fun deliversBinaryAndTextMessagesAtTheLimit(): Unit = RawWebSocketPeer(script = {
        send(0x2, ByteArray(limit) { it.toByte() })
        send(0x1, "x".repeat(limit).toByteArray())
        send(0x8, ByteBuffer.allocate(2).putShort(1000).array())
        readClientFrame()
    }).use { peer ->
        connect(peer) { socket ->
            assertContentEquals(ByteArray(limit) { it.toByte() }, assertIs<SocketMessage.Binary>(socket.receive()).data)
            assertEquals("x".repeat(limit), assertIs<SocketMessage.Text>(socket.receive()).text)
            assertNull(socket.receive())
        }
        assertNull(peerError(peer))
    }

    @Test
    fun pingIsAnsweredAndTextIsSentMasked(): Unit = RawWebSocketPeer(script = {
        val hello = readClientFrame()
        check(hello.opcode == 0x1 && hello.masked && String(hello.payload) == "hello") { "bad client text frame" }
        send(0x9, "p".toByteArray())
        val pong = readClientFrame()
        check(pong.opcode == 0xA && pong.masked && String(pong.payload) == "p") { "bad pong" }
        send(0x2, byteArrayOf(7))
        awaitEof()
    }).use { peer ->
        connect(peer) { socket ->
            socket.sendText("hello")
            assertContentEquals(byteArrayOf(7), assertIs<SocketMessage.Binary>(socket.receive()).data)
        }
        assertNull(peerError(peer))
    }

    @Test
    fun closeFrameIsEchoedAndEndsTheStream(): Unit = RawWebSocketPeer(script = {
        send(0x8, ByteBuffer.allocate(2).putShort(1001).array())
        val echo = readClientFrame()
        check(echo.opcode == 0x8 && echo.payload.contentEquals(ByteBuffer.allocate(2).putShort(1001).array())) { "bad echo" }
    }).use { peer ->
        connect(peer) { socket -> assertNull(socket.receive()) }
        assertNull(peerError(peer))
    }

    // MARK: - Handshake

    @Test
    fun noExtensionIsOfferedAndOneTheServerSelectsFailsTheHandshake(): Unit = RawWebSocketPeer(
        response = { upgradeResponse(it, "Sec-WebSocket-Extensions: permessage-deflate\r\n") },
    ).use { peer ->
        val error = assertFailsWith<WebSocketHandshakeException> { connect(peer) { fail("must not open") } }
        assertEquals(101, error.status)
        assertTrue(peer.requestLines.none { it.startsWith("Sec-WebSocket-Extensions", ignoreCase = true) }, "${peer.requestLines}")
        assertTrue(peer.requestLines.any { it.equals("Sec-WebSocket-Version: 13", ignoreCase = true) }, "${peer.requestLines}")
    }

    @Test
    fun wrongAcceptFailsTheHandshake(): Unit = RawWebSocketPeer(response = { upgradeResponse("not-the-key") }).use { peer ->
        assertFailsWith<WebSocketHandshakeException> { connect(peer) { fail("must not open") } }
    }

    @Test
    fun refusedUpgradeReportsTheStatus(): Unit = RawWebSocketPeer(
        response = { "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" },
    ).use { peer ->
        val error = assertFailsWith<WebSocketHandshakeException> { connect(peer) { fail("must not open") } }
        assertEquals(403, error.status)
    }

    // MARK: - The caller's OkHttp configuration applies

    @Test
    fun callersDnsAndInterceptorsAreUsed(): Unit = RawWebSocketPeer(script = {
        send(0x2, byteArrayOf(1))
        awaitEof()
    }).use { peer ->
        val client = OkHttpClient.Builder()
            .dns { host -> if (host == "jetstream.test") listOf(InetAddress.getLoopbackAddress()) else Dns.SYSTEM.lookup(host) }
            .addInterceptor { chain -> chain.proceed(chain.request().newBuilder().header("X-Caller", "yes").build()) }
            .build()
        connect(peer, client, host = "jetstream.test") { socket ->
            assertIs<SocketMessage.Binary>(socket.receive())
        }
        assertTrue(peer.requestLines.any { it.equals("X-Caller: yes", ignoreCase = true) }, "${peer.requestLines}")
        assertTrue(peer.requestLines.any { it.startsWith("Host: jetstream.test", ignoreCase = true) }, "${peer.requestLines}")
    }

    @Test
    fun aQuietStreamOutlivesTheCallersReadTimeout(): Unit = RawWebSocketPeer(script = {
        Thread.sleep(800)
        send(0x2, byteArrayOf(9))
        awaitEof()
    }).use { peer ->
        val client = OkHttpClient.Builder().readTimeout(200, TimeUnit.MILLISECONDS).build()
        connect(peer, client) { socket ->
            assertContentEquals(byteArrayOf(9), assertIs<SocketMessage.Binary>(socket.receive()).data)
        }
    }

    @Test
    fun bothClientsAtOnceAreRefused() {
        HttpClient(CIO).use { ktor ->
            assertFailsWith<IllegalArgumentException> {
                JetstreamClient(JetstreamConfig(), websocketClient = ktor, okHttpClient = OkHttpClient())
            }
        }
    }

    // MARK: - Cancellation

    @Test
    fun cancellingWhileWaitingClosesTheConnection(): Unit = RawWebSocketPeer(script = { awaitEof() }).use { peer ->
        runBlocking {
            val opened = CompletableFuture<Unit>()
            val job = async(start = CoroutineStart.UNDISPATCHED) {
                withStreamSocket(
                    "ws://127.0.0.1:${peer.port}/",
                    provided = null,
                    config = NativeSocketConfig(allowLoopback = true),
                    maxMessageBytes = limit,
                    tooBig = { TooBig(it) },
                    okHttpClient = OkHttpClient(),
                ) { socket ->
                    opened.complete(Unit)
                    socket.receive()
                    fail("nothing was sent")
                }
            }
            withTimeout(10_000) {
                while (!opened.isDone) kotlinx.coroutines.delay(10)
                job.cancelAndJoin()
            }
        }
        assertNull(peerError(peer), "the server sees the connection close")
    }

    @Test
    fun cancellingDuringTheUpgradeCancelsTheCall() {
        val server = ServerSocket(0, 1, InetAddress.getLoopbackAddress())
        val requestArrived = CompletableFuture<Unit>()
        val sawEof = CompletableFuture<Boolean>()
        thread(isDaemon = true) {
            runCatching {
                server.accept().use { socket ->
                    // Read the request and never answer it.
                    val input = socket.getInputStream()
                    if (input.read() != -1) requestArrived.complete(Unit)
                    while (input.read() != -1) Unit
                    sawEof.complete(true)
                }
            }.onFailure { sawEof.completeExceptionally(it) }
        }
        server.use {
            runBlocking {
                val job = async {
                    withStreamSocket(
                        "ws://127.0.0.1:${server.localPort}/",
                        provided = null,
                        config = NativeSocketConfig(allowLoopback = true),
                        maxMessageBytes = limit,
                        tooBig = { TooBig(it) },
                        okHttpClient = OkHttpClient(),
                    ) { fail("the upgrade was never answered") }
                }
                withTimeout(5_000) {
                    while (!requestArrived.isDone) kotlinx.coroutines.delay(10)
                    job.cancelAndJoin()
                }
            }
            assertTrue(sawEof.get(5, TimeUnit.SECONDS))
        }
    }
}
