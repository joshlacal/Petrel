package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.jetstream.JetstreamFrameTooLargeException
import io.ktor.client.HttpClient
import io.ktor.client.engine.cio.CIO
import io.ktor.client.engine.java.Java
import io.ktor.client.engine.okhttp.OkHttp
import io.ktor.client.plugins.websocket.WebSockets
import io.ktor.client.plugins.websocket.webSocket
import io.ktor.server.websocket.DefaultWebSocketServerSession
import io.ktor.websocket.CloseReason
import io.ktor.websocket.Frame
import io.ktor.websocket.close
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.test.fail

/**
 * The subscription and Jetstream sockets over a caller-supplied Ktor client, per engine
 * (Petrel issue #142: every OkHttp connection failed because the frame cap was set on a session
 * whose engine rejects it). Every case runs against a real loopback server.
 *
 * The server waits for one frame from the client before it sends anything. That frame is sent from
 * inside the session, after [capInboundFrames] ran, so whether an engine enforces the cap can never
 * depend on how fast the server's first frame arrives.
 */
class ProvidedClientTransportTest {
    private val limit = 1_000
    private val path = "/xrpc/com.atproto.sync.subscribeRepos"

    private enum class Engine { CIO, OKHTTP, JAVA }

    private fun client(engine: Engine, withPlugin: Boolean): HttpClient = when (engine) {
        Engine.CIO -> HttpClient(CIO) { if (withPlugin) install(WebSockets) }
        Engine.OKHTTP -> HttpClient(OkHttp) { if (withPlugin) install(WebSockets) }
        Engine.JAVA -> HttpClient(Java) { if (withPlugin) install(WebSockets) }
    }

    /** Reads the client's "ready" frame, then runs [send]. */
    private fun afterReady(
        send: suspend DefaultWebSocketServerSession.(ServerConnection) -> Unit,
    ): suspend DefaultWebSocketServerSession.(ServerConnection) -> Unit = { connection ->
        val first = incoming.receive()
        connection.received.add(String(first.data))
        send(connection)
    }

    private suspend fun open(
        server: LoopbackWebSocketServer,
        provided: HttpClient?,
        tooBig: (Long) -> Throwable = ::subscriptionFrameTooBig,
        block: suspend (StreamSocket) -> Unit,
    ) = withStreamSocket(
        "${server.wsBase}$path",
        provided = provided,
        config = NativeSocketConfig(allowLoopback = true),
        maxMessageBytes = limit,
        tooBig = tooBig,
    ) { socket ->
        socket.sendText("ready")
        block(socket)
    }

    // MARK: - Messages at the limit are delivered on every transport

    private fun assertDeliversMessagesAtTheLimit(provided: HttpClient?): Unit = runBlocking {
        val binary = ByteArray(limit) { (it % 251).toByte() }
        val text = "j".repeat(limit)
        LoopbackWebSocketServer(path, listOf(afterReady { send(Frame.Binary(true, binary)); send(Frame.Text(text)) })).use { server ->
            withTimeout(10_000) {
                open(server, provided) { socket ->
                    val first = socket.receive()
                    assertTrue(first is SocketMessage.Binary, "expected a binary message, got $first")
                    assertContentEquals(binary, first.data)
                    val second = socket.receive()
                    assertTrue(second is SocketMessage.Text, "expected a text message, got $second")
                    assertEquals(text, second.text)
                    assertNull(socket.receive(), "the server's normal close ends the stream")
                }
            }
            assertEquals(listOf("ready"), server.connections.single().received)
        }
    }

    @Test fun nativeSocketDeliversMessagesAtTheLimit(): Unit = assertDeliversMessagesAtTheLimit(null)

    @Test fun cioClientDeliversMessagesAtTheLimit(): Unit =
        client(Engine.CIO, withPlugin = true).use { assertDeliversMessagesAtTheLimit(it) }

    @Test fun okHttpClientDeliversMessagesAtTheLimit(): Unit =
        client(Engine.OKHTTP, withPlugin = true).use { assertDeliversMessagesAtTheLimit(it) }

    @Test fun okHttpClientWithoutTheWebSocketsPluginDeliversMessagesAtTheLimit(): Unit =
        client(Engine.OKHTTP, withPlugin = false).use { assertDeliversMessagesAtTheLimit(it) }

    @Test fun javaClientDeliversMessagesAtTheLimit(): Unit =
        client(Engine.JAVA, withPlugin = true).use { assertDeliversMessagesAtTheLimit(it) }

    // MARK: - A message one byte over the limit fails with the caller's typed error

    private fun assertRefusesMessageOverTheLimit(provided: HttpClient?, text: Boolean): Unit = runBlocking {
        val over = limit + 1
        val frame = if (text) Frame.Text("x".repeat(over)) else Frame.Binary(true, ByteArray(over))
        LoopbackWebSocketServer(path, listOf(afterReady { send(frame); awaitClientClose(it) })).use { server ->
            val error = withTimeout(10_000) {
                assertFailsWith<CborLimitExceeded> {
                    open(server, provided) { socket ->
                        socket.receive()
                        fail("a message over the limit must never be delivered")
                    }
                }
            }
            assertEquals(CborLimitExceeded.Reason.FRAME_SIZE, error.reason)
            assertTrue(error.message!!.contains(over.toString()), error.message)
            // The socket was closed on the error path, so the server saw the client hang up.
            withTimeout(5_000) { server.connections.single().closed.await() }
        }
    }

    @Test fun nativeSocketRefusesBinaryOverTheLimit(): Unit = assertRefusesMessageOverTheLimit(null, text = false)

    @Test fun cioClientRefusesBinaryOverTheLimit(): Unit =
        client(Engine.CIO, withPlugin = true).use { assertRefusesMessageOverTheLimit(it, text = false) }

    @Test fun okHttpClientRefusesBinaryOverTheLimit(): Unit =
        client(Engine.OKHTTP, withPlugin = true).use { assertRefusesMessageOverTheLimit(it, text = false) }

    @Test fun okHttpClientRefusesTextOverTheLimit(): Unit =
        client(Engine.OKHTTP, withPlugin = true).use { assertRefusesMessageOverTheLimit(it, text = true) }

    @Test fun javaClientRefusesBinaryOverTheLimit(): Unit =
        client(Engine.JAVA, withPlugin = true).use { assertRefusesMessageOverTheLimit(it, text = false) }

    @Test
    fun okHttpClientReportsJetstreamsOwnErrorForAnOversizedMessage(): Unit = runBlocking {
        client(Engine.OKHTTP, withPlugin = true).use { provided ->
            LoopbackWebSocketServer(path, listOf(afterReady { send(Frame.Text("{" + " ".repeat(limit) + "}")); awaitClientClose(it) })).use { server ->
                val error = withTimeout(10_000) {
                    assertFailsWith<JetstreamFrameTooLargeException> {
                        open(server, provided, tooBig = { JetstreamFrameTooLargeException(it.toInt(), limit) }) { socket ->
                            socket.receive()
                            fail("a message over the limit must never be delivered")
                        }
                    }
                }
                assertTrue(error.message!!.contains((limit + 2).toString()), error.message)
            }
        }
    }

    // MARK: - Engine-aware cap

    private fun enforcesCap(provided: HttpClient): Boolean = runBlocking {
        val result = CompletableDeferred<Boolean>()
        LoopbackWebSocketServer(path, listOf({ awaitClientClose(it) })).use { server ->
            withTimeout(10_000) {
                provided.webSocket("${server.wsBase}$path") {
                    result.complete(capInboundFrames(limit.toLong()))
                }
            }
        }
        result.await()
    }

    @Test
    fun onlyCioEnforcesTheCapItself() {
        client(Engine.CIO, withPlugin = true).use { assertTrue(enforcesCap(it), "CIO enforces maxFrameSize") }
        client(Engine.OKHTTP, withPlugin = true).use { assertTrue(!enforcesCap(it), "OkHttp rejects maxFrameSize") }
        client(Engine.JAVA, withPlugin = true).use { assertTrue(!enforcesCap(it), "the Java engine ignores maxFrameSize") }
    }

    @Test
    fun cioClientKeepsTheCallersSmallerFrameCap(): Unit = runBlocking {
        HttpClient(CIO) { install(WebSockets) { maxFrameSize = 500 } }.use { provided ->
            LoopbackWebSocketServer(path, listOf(afterReady { send(Frame.Binary(true, ByteArray(800))); awaitClientClose(it) })).use { server ->
                val error = withTimeout(10_000) {
                    assertFailsWith<CborLimitExceeded> {
                        open(server, provided) { socket ->
                            socket.receive()
                            fail("the caller's 500-byte cap must still refuse an 800-byte frame")
                        }
                    }
                }
                assertTrue(error.message!!.contains("800"), error.message)
            }
        }
    }

    @Test
    fun okHttpTreatsThePeersTooBigCloseAsAnOrdinaryClose(): Unit = runBlocking {
        // OkHttp never enforces the cap, so a 1009 close is the server's word about a message this
        // client sent. It ends the stream; it is not an inbound frame over the limit.
        client(Engine.OKHTTP, withPlugin = true).use { provided ->
            LoopbackWebSocketServer(path, listOf(afterReady { close(CloseReason(CloseReason.Codes.TOO_BIG, "your 7 bytes")) })).use { server ->
                withTimeout(10_000) {
                    open(server, provided) { socket -> assertNull(socket.receive()) }
                }
            }
        }
    }

    // MARK: - Lifecycle of the derived client and cancellation

    /**
     * Runs [connections] streams over [provided], closes it, and requires its engine to shut down.
     * A derived client left open after a connection keeps a child job (and an engine reference)
     * alive, and the engine then never completes.
     */
    private fun assertEngineShutsDownAfterStreams(provided: HttpClient, connections: Int = 3): Unit = runBlocking {
        LoopbackWebSocketServer(path, listOf(afterReady { send(Frame.Text("hi")) })).use { server ->
            repeat(connections) {
                withTimeout(10_000) {
                    open(server, provided) { socket ->
                        assertTrue(socket.receive() is SocketMessage.Text)
                        assertNull(socket.receive())
                    }
                }
            }
        }
        provided.close()
        withTimeout(10_000) { provided.engine.coroutineContext[Job]!!.join() }
    }

    @Test fun okHttpEngineShutsDownWithoutTheWebSocketsPlugin(): Unit =
        assertEngineShutsDownAfterStreams(client(Engine.OKHTTP, withPlugin = false))

    @Test fun okHttpEngineShutsDownWithTheWebSocketsPlugin(): Unit =
        assertEngineShutsDownAfterStreams(client(Engine.OKHTTP, withPlugin = true))

    @Test fun cioEngineShutsDownWithoutTheWebSocketsPlugin(): Unit =
        assertEngineShutsDownAfterStreams(client(Engine.CIO, withPlugin = false))

    private fun assertCancellationWhileWaiting(provided: HttpClient): Unit = runBlocking {
        LoopbackWebSocketServer(path, listOf(afterReady { awaitClientClose(it) })).use { server ->
            coroutineScope {
                val waiting = CompletableDeferred<Unit>()
                val stream = async(start = CoroutineStart.UNDISPATCHED) {
                    open(server, provided) { socket ->
                        waiting.complete(Unit)
                        socket.receive()
                        fail("the server never sends a message")
                    }
                }
                withTimeout(10_000) { waiting.await() }
                // The server has the client's frame, so the session is fully open before the cancel.
                withTimeout(10_000) { while (server.connections.singleOrNull()?.received.isNullOrEmpty()) delay(10) }
                stream.cancelAndJoin()
                assertTrue(stream.isCancelled)
                assertFailsWith<CancellationException> { stream.await() }
            }
            // The client hung up when its coroutine was cancelled.
            withTimeout(5_000) { server.connections.single().closed.await() }
        }
        provided.close()
        withTimeout(10_000) { provided.engine.coroutineContext[Job]!!.join() }
    }

    @Test fun okHttpCancellationEndsTheConnection(): Unit =
        assertCancellationWhileWaiting(client(Engine.OKHTTP, withPlugin = false))

    @Test fun cioCancellationEndsTheConnection(): Unit =
        assertCancellationWhileWaiting(client(Engine.CIO, withPlugin = false))

    @Test fun nativeCancellationEndsTheConnection(): Unit = runBlocking {
        LoopbackWebSocketServer(path, listOf(afterReady { awaitClientClose(it) })).use { server ->
            coroutineScope {
                val stream = async(start = CoroutineStart.UNDISPATCHED) {
                    open(server, null) { socket -> socket.receive(); fail("the server never sends a message") }
                }
                withTimeout(10_000) { while (server.connections.singleOrNull()?.received.isNullOrEmpty()) delay(10) }
                stream.cancelAndJoin()
                assertTrue(stream.isCancelled)
            }
            withTimeout(5_000) { server.connections.single().closed.await() }
        }
    }
}
