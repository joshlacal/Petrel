package blue.catbird.petrel.runtime.subscription

import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertTrue

/** The built-in client's HTTP upgrade: what it sends and which responses it refuses. */
class NativeWebSocketHandshakeTest {
    private fun connect(peer: RawWebSocketPeer, block: suspend (StreamSocket) -> Unit = {}): Unit = runBlocking {
        withTimeout(10_000) {
            withStreamSocket(
                "ws://127.0.0.1:${peer.port}/xrpc/com.atproto.sync.subscribeRepos?cursor=5",
                provided = null,
                config = NativeSocketConfig(allowLoopback = true),
                maxMessageBytes = 1_000,
                tooBig = ::subscriptionFrameTooBig,
                block = block,
            )
        }
    }

    private fun refused(response: (String) -> String): WebSocketHandshakeException =
        RawWebSocketPeer(response = response).use { peer ->
            assertFailsWith<WebSocketHandshakeException> { connect(peer) { error("must not be reached") } }
        }

    @Test
    fun sendsAWellFormedUpgradeRequest() {
        RawWebSocketPeer(script = { send(0x2, byteArrayOf(1)); awaitEof() }).use { peer ->
            connect(peer) { assertIs<SocketMessage.Binary>(it.receive()) }
            val lines = peer.requestLines.toList()
            assertEquals("GET /xrpc/com.atproto.sync.subscribeRepos?cursor=5 HTTP/1.1", lines.first())
            fun header(name: String) = lines.single { it.startsWith("$name:", ignoreCase = true) }.substringAfter(':').trim()
            assertEquals("127.0.0.1:${peer.port}", header("Host"))
            assertEquals("websocket", header("Upgrade"))
            assertEquals("Upgrade", header("Connection"))
            assertEquals("13", header("Sec-WebSocket-Version"))
            assertEquals(WEBSOCKET_USER_AGENT, header("User-Agent"))
            assertEquals(16, Base64.getDecoder().decode(header("Sec-WebSocket-Key")).size)
        }
    }

    @Test
    fun wrongAcceptIsRefused() {
        refused { upgradeResponse(it).replace(acceptFor(it), acceptFor("x$it")) }
    }

    @Test
    fun non101StatusIsRefusedWithItsStatus() {
        val error = refused { "HTTP/1.1 302 Found\r\nLocation: https://elsewhere.example/\r\nContent-Length: 0\r\n\r\n" }
        assertEquals(302, error.status)
    }

    @Test
    fun selectedExtensionIsRefused() {
        refused { upgradeResponse(it, "Sec-WebSocket-Extensions: permessage-deflate\r\n") }
    }

    @Test
    fun selectedSubprotocolIsRefused() {
        refused { upgradeResponse(it, "Sec-WebSocket-Protocol: chat\r\n") }
    }

    @Test
    fun oversizedHeaderLineIsRefused() {
        val error = refused { upgradeResponse(it, "X-Padding: ${"a".repeat(9 * 1024)}\r\n") }
        assertTrue(error.message!!.contains("exceeds"), error.message)
    }

    @Test
    fun tooManyHeadersAreRefused() {
        refused { key -> upgradeResponse(key, (1..65).joinToString("") { "X-$it: y\r\n" }) }
    }

    @Test
    fun missingUpgradeHeaderIsRefused() {
        refused { upgradeResponse(it).replace("Upgrade: websocket\r\n", "") }
    }
}
