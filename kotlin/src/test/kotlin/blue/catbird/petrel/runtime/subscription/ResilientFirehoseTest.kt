package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.generated.ComAtprotoLabelSubscribeLabelsMessageUnion
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnion
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnion.Commit
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnion.Identity
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnion.Info
import io.ktor.client.plugins.websocket.webSocket
import io.ktor.server.websocket.DefaultWebSocketServerSession
import io.ktor.websocket.Frame
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Dns
import java.net.InetAddress
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.random.Random
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds

class ResilientFirehoseTest {
    private val reposPath = "/xrpc/com.atproto.sync.subscribeRepos"
    private val delays = CopyOnWriteArrayList<Duration>()

    private fun options(
        idle: Duration? = null,
        maxFailures: Int? = null,
        limits: CborLimits = CborLimits(),
    ) = EventStreamOptions(
        stream = StreamOptions(
            reconnect = ReconnectPolicy(10.milliseconds, 80.milliseconds, 2.0, jitter = 0.0, maxConsecutiveFailures = maxFailures),
            idleTimeout = idle,
            sleep = { delays.add(it) },
        ),
        limits = limits,
    )

    private fun identity(seq: Long) = TestCbor.frame(
        "#identity",
        mapOf("seq" to seq, "did" to "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa", "time" to "2024-01-01T00:00:00.000Z", "handle" to "alice.test"),
    )

    private fun commit(seq: Long, blocks: ByteArray = ByteArray(4)) = TestCbor.frame(
        "#commit",
        mapOf(
            "seq" to seq, "rebase" to false, "tooBig" to false, "repo" to "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa",
            "commit" to "bafyreib2rxk3rh6kzwq", "rev" to "3l2abcdefgh22", "since" to null, "blocks" to blocks,
            "ops" to emptyList<Any>(), "blobs" to emptyList<Any>(), "time" to "2024-01-01T00:00:00.000Z",
        ),
    )

    private fun script(vararg frames: ByteArray, holdOpen: Boolean = false):
        suspend DefaultWebSocketServerSession.(ServerConnection) -> Unit = { conn ->
        frames.forEach { send(Frame.Binary(true, it)) }
        if (holdOpen) awaitClientClose(conn)
    }

    private fun seqs(events: List<ComAtprotoSyncSubscribeReposMessageUnion>) = events.map {
        when (it) {
            is Commit -> it.value.seq
            is Identity -> it.value.seq
            else -> -1L
        }
    }

    // Returns Unit: JUnit silently skips test methods whose return type is not void.
    private fun withServer(
        scripts: List<suspend DefaultWebSocketServerSession.(ServerConnection) -> Unit>,
        path: String = reposPath,
        body: suspend (LoopbackWebSocketServer, ATProtoClient) -> Unit,
    ): Unit = LoopbackWebSocketServer(path, scripts).use { server ->
        runBlocking { withTimeout(15_000) { body(server, ATProtoClient(server.httpBase)) } }
    }

    @Test
    fun deliversTypedFramesAndResumesFromCursorWithoutDuplicates() = withServer(
        listOf(script(commit(1), identity(2), identity(3)), script(identity(2), identity(3), identity(4), identity(5))),
    ) { server, client ->
        val sub = client.com.atproto.sync.subscribeReposResilient(options = options())
        val events = sub.events.take(5).toList()
        assertEquals(listOf(1L, 2L, 3L, 4L, 5L), seqs(events))
        assertIs<Commit>(events[0])
        assertIs<Identity>(events[1])
        assertEquals("alice.test", (events[1] as Identity).value.handle.toString())
        assertNull(server.connections[0].query["cursor"])
        assertEquals("3", server.connections[1].query["cursor"])
        assertEquals(5L, sub.cursor.value)
    }

    @Test
    fun backoffGrowsPerConsecutiveFailureAndResetsAfterDelivery() = withServer(
        listOf(script(), script(), script(), script(identity(1)), script(identity(2))),
    ) { _, client ->
        val events = client.com.atproto.sync.subscribeReposResilient(options = options()).events.take(2).toList()
        assertEquals(listOf(1L, 2L), seqs(events))
        assertEquals(listOf(10, 20, 40, 10).map { it.milliseconds }, delays.toList())
    }

    @Test
    fun backoffIsCappedAndJittered() {
        val policy = ReconnectPolicy(100.milliseconds, 1_000.milliseconds, 2.0, jitter = 0.5)
        val random = Random(7)
        repeat(200) {
            val d = policy.delayFor(1, random)
            assertTrue(d in 50.milliseconds..150.milliseconds, "$d")
        }
        repeat(50) { assertTrue(policy.delayFor(30, random) <= 1_000.milliseconds) }
        assertEquals(1_000.milliseconds, ReconnectPolicy(100.milliseconds, 1_000.milliseconds, jitter = 0.0).delayFor(10))
    }

    @Test
    fun futureCursorIsTerminal() = withServer(listOf(script(TestCbor.errorFrame("FutureCursor", "cursor in the future")))) { server, client ->
        val sub = client.com.atproto.sync.subscribeReposResilient(cursor = 99, options = options())
        val error = assertFailsWith<StreamErrorFrameException> { sub.events.toList() }
        assertEquals("FutureCursor", error.name)
        assertEquals(1, server.connections.size)
        assertIs<StreamConnectionState.Failed>(sub.connectionState.value)
    }

    @Test
    fun consumerTooSlowReconnectsFromCursor() = withServer(
        listOf(script(identity(1), TestCbor.errorFrame("ConsumerTooSlow", null)), script(identity(2))),
    ) { server, client ->
        val events = client.com.atproto.sync.subscribeReposResilient(options = options()).events.take(2).toList()
        assertEquals(listOf(1L, 2L), seqs(events))
        assertEquals("1", server.connections[1].query["cursor"])
    }

    @Test
    fun idleTimeoutReconnects() = withServer(
        listOf(script(identity(1), holdOpen = true), script(identity(2))),
    ) { server, client ->
        val events = client.com.atproto.sync.subscribeReposResilient(options = options(idle = 300.milliseconds)).events.take(2).toList()
        assertEquals(listOf(1L, 2L), seqs(events))
        assertEquals("1", server.connections[1].query["cursor"])
        withTimeout(2_000) { server.connections[0].closed.await() }
    }

    @Test
    fun cancellationClosesSocketPromptly() = withServer(listOf(script(identity(1), holdOpen = true))) { server, client ->
        val sub = client.com.atproto.sync.subscribeReposResilient(options = options())
        sub.events.first()
        withTimeout(2_000) { server.connections[0].closed.await() }
        assertEquals(StreamConnectionState.Stopped, sub.connectionState.value)
        assertEquals(1L, sub.cursor.value)
    }

    @Test
    fun oversizedFrameIsRejectedWithoutRetry() = withServer(listOf(script(commit(1, ByteArray(2_000))))) { server, client ->
        val sub = client.com.atproto.sync.subscribeReposResilient(options = options(limits = CborLimits(maxFrameBytes = 1_000)))
        val error = assertFailsWith<CborLimitExceeded> { sub.events.toList() }
        assertEquals(CborLimitExceeded.Reason.FRAME_SIZE, error.reason)
        assertEquals(1, server.connections.size)
    }

    @Test
    fun outdatedCursorInfoIsSurfacedWithoutMovingCursor() = withServer(
        listOf(script(TestCbor.frame("#info", mapOf("name" to "OutdatedCursor", "message" to "too old")), identity(5), holdOpen = true)),
    ) { server, client ->
        val sub = client.com.atproto.sync.subscribeReposResilient(cursor = 3, options = options())
        val events = sub.events.take(2).toList()
        assertEquals("OutdatedCursor", (events[0] as Info).value.name)
        assertEquals(5L, (events[1] as Identity).value.seq)
        assertEquals("3", server.connections[0].query["cursor"])
        assertEquals(5L, sub.cursor.value)
    }

    @Test
    fun retriesAreBounded() = withServer(listOf(script())) { server, client ->
        val sub = client.com.atproto.sync.subscribeReposResilient(options = options(maxFailures = 2))
        val error = assertFailsWith<StreamRetriesExhaustedException> { sub.events.toList() }
        assertEquals(3, error.attempts)
        assertEquals(3, server.connections.size)
        assertIs<StreamClosedException>(error.cause)
    }

    @Test
    fun labelStreamResumesFromSeq() = withServer(
        listOf(
            script(TestCbor.frame("#labels", mapOf("seq" to 7L, "labels" to emptyList<Any>()))),
            script(TestCbor.frame("#labels", mapOf("seq" to 8L, "labels" to emptyList<Any>()))),
        ),
        path = "/xrpc/com.atproto.label.subscribeLabels",
    ) { server, client ->
        val sub = client.com.atproto.label.subscribeLabelsResilient(options = options())
        val events = sub.events.take(2).toList()
        assertEquals(listOf(7L, 8L), events.map { (it as ComAtprotoLabelSubscribeLabelsMessageUnion.Labels).value.seq })
        assertEquals("7", server.connections[1].query["cursor"])
    }

    @Test
    fun defaultSocketClientBindsToVettedDnsAnswers(): Unit = runBlocking {
        val lookups = CopyOnWriteArrayList<String>()
        val rebinding = Dns { host -> lookups.add(host); listOf(InetAddress.getByAddress(host, byteArrayOf(127, 0, 0, 1))) }
        val ws = createDefaultSubscriptionClient(resolver = rebinding)
        try {
            assertFailsWith<Exception> { ws.webSocket("wss://relay.example.com/xrpc/com.atproto.sync.subscribeRepos") {} }
            assertEquals(listOf("relay.example.com"), lookups.toList())
        } finally {
            ws.close()
        }
    }
}
