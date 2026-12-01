package blue.catbird.petrel.runtime.subscription

import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import java.nio.ByteBuffer
import java.util.concurrent.TimeUnit
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Byte-level RFC 6455 behaviour of the built-in client against a hand-driven server. */
class NativeWebSocketFramingTest {
    private class TooBig(val size: Long) : Exception("too big: $size")

    private fun connect(
        peer: RawWebSocketPeer,
        maxMessageBytes: Int = 1_000,
        pingIntervalMillis: Long = 30_000,
        block: suspend (StreamSocket) -> Unit,
    ): Unit = runBlocking {
        withTimeout(10_000) {
            withStreamSocket(
                "ws://127.0.0.1:${peer.port}/xrpc/com.atproto.sync.subscribeRepos",
                provided = null,
                config = NativeSocketConfig(allowLoopback = true, pingIntervalMillis = pingIntervalMillis),
                maxMessageBytes = maxMessageBytes,
                tooBig = { TooBig(it) },
                block = block,
            )
        }
    }

    private fun peerError(peer: RawWebSocketPeer): Throwable? = peer.finished.get(5, TimeUnit.SECONDS)

    @Test
    fun deliversBinaryAndTextMessages() {
        RawWebSocketPeer(script = {
            send(0x2, byteArrayOf(1, 2, 3))
            send(0x1, "héllo".toByteArray())
            awaitEof()
        }).use { peer ->
            connect(peer) { socket ->
                assertContentEquals(byteArrayOf(1, 2, 3), assertIs<SocketMessage.Binary>(socket.receive()).data)
                assertEquals("héllo", assertIs<SocketMessage.Text>(socket.receive()).text)
            }
            assertNull(peerError(peer))
        }
    }

    @Test
    fun maskedServerFrameIsRejected() {
        RawWebSocketPeer(script = { send(0x2, byteArrayOf(1), mask = true); awaitEof() }).use { peer ->
            assertFailsWith<WebSocketProtocolException> { connect(peer) { it.receive() } }
        }
    }

    @Test
    fun reservedBitsAreRejected() {
        RawWebSocketPeer(script = { send(0x2, byteArrayOf(1), rsv = 4); awaitEof() }).use { peer ->
            assertFailsWith<WebSocketProtocolException> { connect(peer) { it.receive() } }
        }
    }

    @Test
    fun lengthWithTopBitSetIsRejected() {
        RawWebSocketPeer(script = {
            sendRaw(byteArrayOf(0x82.toByte(), 127) + ByteBuffer.allocate(8).putLong(Long.MIN_VALUE).array())
            awaitEof()
        }).use { peer ->
            assertFailsWith<WebSocketProtocolException> { connect(peer) { it.receive() } }
        }
    }

    @Test
    fun fragmentedMessageIsReassembledAndInterleavedPingIsAnswered() {
        val pong = arrayOfNulls<ClientFrame>(1)
        RawWebSocketPeer(script = {
            send(0x2, "ab".toByteArray(), fin = false)
            send(0x9, "p!".toByteArray())
            pong[0] = readClientFrame()
            send(0x0, "cd".toByteArray(), fin = false)
            send(0x0, "ef".toByteArray())
            awaitEof()
        }).use { peer ->
            connect(peer) { socket ->
                assertEquals("abcdef", String(assertIs<SocketMessage.Binary>(socket.receive()).data))
            }
            assertNull(peerError(peer))
            val frame = pong[0]!!
            assertEquals(0xA, frame.opcode)
            assertTrue(frame.masked && frame.fin)
            assertEquals("p!", String(frame.payload))
        }
    }

    @Test
    fun capAppliesToTheCumulativeSizeOfAFragmentedMessage() {
        RawWebSocketPeer(script = {
            send(0x2, ByteArray(6), fin = false)
            send(0x0, ByteArray(6))
            awaitEof()
        }).use { peer ->
            val error = assertFailsWith<TooBig> { connect(peer, maxMessageBytes = 10) { it.receive() } }
            assertEquals(12L, error.size)
        }
    }

    @Test
    fun aContinuationLengthThatOverflowsTheRunningTotalIsStillOverTheCap() {
        RawWebSocketPeer(script = {
            send(0x2, ByteArray(6), fin = false)
            // 6 + Long.MAX_VALUE wraps negative in 64 bits; the cap must not be compared after the sum.
            sendRaw(byteArrayOf(0x80.toByte(), 127) + ByteBuffer.allocate(8).putLong(Long.MAX_VALUE).array())
            awaitEof()
        }).use { peer ->
            val error = assertFailsWith<TooBig> { connect(peer, maxMessageBytes = 10) { it.receive() } }
            assertEquals(Long.MAX_VALUE, error.size)
        }
    }

    @Test
    fun messageAtTheCapIsDelivered() {
        RawWebSocketPeer(script = { send(0x2, ByteArray(10)); awaitEof() }).use { peer ->
            connect(peer, maxMessageBytes = 10) { assertEquals(10, assertIs<SocketMessage.Binary>(it.receive()).data.size) }
        }
    }

    @Test
    fun closeFrameIsEchoedAndEndsTheStream() {
        val echoed = arrayOfNulls<ClientFrame>(1)
        RawWebSocketPeer(script = {
            send(0x8, byteArrayOf(0x03, 0xE8.toByte()) + "bye".toByteArray())
            echoed[0] = readClientFrame()
            awaitEof()
        }).use { peer ->
            connect(peer) { socket ->
                assertNull(socket.receive())
                assertNull(socket.receive())
            }
            assertNull(peerError(peer))
            assertEquals(0x8, echoed[0]!!.opcode)
            assertContentEquals(byteArrayOf(0x03, 0xE8.toByte()), echoed[0]!!.payload)
        }
    }

    @Test
    fun endOfStreamAtAMessageBoundaryEndsTheStream() {
        RawWebSocketPeer(script = { send(0x2, byteArrayOf(7)) }).use { peer ->
            connect(peer) { socket ->
                assertIs<SocketMessage.Binary>(socket.receive())
                assertNull(socket.receive())
            }
        }
    }

    @Test
    fun invalidUtf8TextIsRejected() {
        RawWebSocketPeer(script = { send(0x1, byteArrayOf(0xC3.toByte(), 0x28)); awaitEof() }).use { peer ->
            assertFailsWith<WebSocketProtocolException> { connect(peer) { it.receive() } }
        }
    }

    @Test
    fun clientTextFramesAreMasked() {
        val frame = arrayOfNulls<ClientFrame>(1)
        RawWebSocketPeer(script = { frame[0] = readClientFrame(); awaitEof() }).use { peer ->
            connect(peer) { it.sendText("options_update") }
            assertNull(peerError(peer))
            assertEquals(0x1, frame[0]!!.opcode)
            assertTrue(frame[0]!!.masked)
            assertEquals("options_update", String(frame[0]!!.payload))
        }
    }

    @Test
    fun clientPingsOnItsInterval() {
        val frame = arrayOfNulls<ClientFrame>(1)
        RawWebSocketPeer(script = {
            frame[0] = readClientFrame()
            send(0x2, byteArrayOf(1))
            awaitEof()
        }).use { peer ->
            connect(peer, pingIntervalMillis = 50) { assertIs<SocketMessage.Binary>(it.receive()) }
            assertNull(peerError(peer))
            assertEquals(0x9, frame[0]!!.opcode)
        }
    }
}
