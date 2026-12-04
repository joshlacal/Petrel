package blue.catbird.petrel.jetstream

import blue.catbird.petrel.network.CleartextNotPermittedException
import blue.catbird.petrel.network.SsrfBlockedException
import blue.catbird.petrel.runtime.subscription.LoopbackWebSocketServer
import blue.catbird.petrel.runtime.subscription.ReconnectPolicy
import blue.catbird.petrel.runtime.subscription.ServerConnection
import blue.catbird.petrel.runtime.subscription.StreamConnectionState
import blue.catbird.petrel.runtime.subscription.StreamOptions
import blue.catbird.petrel.runtime.subscription.awaitClientClose
import io.ktor.server.websocket.DefaultWebSocketServerSession
import io.ktor.websocket.Frame
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds

class JetstreamClientTest {
    private val delays = CopyOnWriteArrayList<Duration>()

    private fun commit(timeUs: Long, op: String = "create", rkey: String = "3k$timeUs", collection: String = "app.bsky.feed.post") =
        """{"did":"did:plc:abc","time_us":$timeUs,"kind":"commit","commit":{"rev":"3l2abc","operation":"$op",""" +
            """"collection":"$collection","rkey":"$rkey",""" +
            (if (op == "delete") "" else """"record":{"${'$'}type":"app.bsky.feed.post","text":"hi"},"cid":"bafyrei$timeUs",""") +
            """"x":1}}"""

    private fun identity(timeUs: Long) =
        """{"did":"did:plc:abc","time_us":$timeUs,"kind":"identity","identity":{"did":"did:plc:abc","handle":"alice.test","seq":9,"time":"2024-01-01T00:00:00.000Z"}}"""

    private fun account(timeUs: Long) =
        """{"did":"did:plc:abc","time_us":$timeUs,"kind":"account","account":{"active":false,"did":"did:plc:abc","seq":10,"status":"takendown","time":"2024-01-01T00:00:00.000Z"}}"""

    private fun script(vararg frames: String, holdOpen: Boolean = false):
        suspend DefaultWebSocketServerSession.(ServerConnection) -> Unit = { conn ->
        frames.forEach { send(Frame.Text(it)) }
        if (holdOpen) awaitClientClose(conn)
    }

    private fun withServer(
        scripts: List<suspend DefaultWebSocketServerSession.(ServerConnection) -> Unit>,
        filter: JetstreamFilter = JetstreamFilter(),
        requireHello: Boolean = false,
        idle: Duration? = null,
        maxFrameBytes: Int = 64 * 1024,
        beforeUpgrade: (suspend () -> Unit)? = null,
        body: suspend (LoopbackWebSocketServer, JetstreamClient) -> Unit,
    ): Unit = LoopbackWebSocketServer("/subscribe", scripts, beforeUpgrade = beforeUpgrade).use { server ->
        val config = JetstreamConfig(
            endpoint = "${server.wsBase}/subscribe",
            filter = filter,
            requireHello = requireHello,
            stream = StreamOptions(
                reconnect = ReconnectPolicy(10.milliseconds, 80.milliseconds, jitter = 0.0),
                idleTimeout = idle,
                // Yields so a reconnect loop that never suspends still honours the test timeout.
                sleep = { delays.add(it); yield() },
            ),
            maxFrameBytes = maxFrameBytes,
            allowLoopback = true,
        )
        runBlocking { withTimeout(15_000) { body(server, JetstreamClient(config)) } }
    }

    @Test
    fun decodesTypedEventsAndSendsFilterParameters() = withServer(
        listOf(script(commit(1), commit(2, "delete"), identity(3), account(4), """{"did":"did:plc:abc","time_us":5,"kind":"future"}""")),
        filter = JetstreamFilter(listOf("app.bsky.feed.post", "app.bsky.graph.*"), listOf("did:plc:abc"), maxMessageSizeBytes = 1000),
    ) { server, client ->
        val events = client.subscribe().events.take(5).toList()
        val create = assertIs<JetstreamEvent.Commit>(events[0])
        assertEquals(JetstreamOperation.CREATE, create.operation)
        assertEquals("app.bsky.feed.post", create.collection)
        assertEquals("hi", create.record!!["text"]!!.jsonPrimitive.content)
        assertEquals("bafyrei1", create.cid)
        assertEquals("3l2abc", create.rev)
        val delete = assertIs<JetstreamEvent.Commit>(events[1])
        assertEquals(JetstreamOperation.DELETE, delete.operation)
        assertNull(delete.record)
        assertEquals("alice.test", assertIs<JetstreamEvent.Identity>(events[2]).identity!!.handle.toString())
        assertEquals("takendown", assertIs<JetstreamEvent.Account>(events[3]).account!!.status)
        assertEquals("future", assertIs<JetstreamEvent.Unrecognized>(events[4]).kind)
        val query = server.connections[0].query
        assertEquals(listOf("app.bsky.feed.post", "app.bsky.graph.*"), query.getAll("wantedCollections"))
        assertEquals(listOf("did:plc:abc"), query.getAll("wantedDids"))
        assertEquals("1000", query["maxMessageSizeBytes"])
        assertNull(query["cursor"])
    }

    @Test
    fun reconnectsFromTimeUsCursorWithoutDuplicatesAndBacksOff() = withServer(
        listOf(script(commit(10), commit(20)), script(), script(commit(20), commit(30))),
    ) { server, client ->
        val sub = client.subscribe()
        val events = sub.events.take(3).toList()
        assertEquals(listOf(10L, 20L, 30L), events.map { it.timeUs })
        assertEquals("20", server.connections[1].query["cursor"])
        assertEquals("20", server.connections[2].query["cursor"])
        assertEquals(listOf(10.milliseconds, 20.milliseconds), delays.toList())
        assertEquals(30L, sub.cursor.value)
    }

    private fun describe(event: JetstreamEvent): String = when (event) {
        is JetstreamEvent.Commit -> "${event.timeUs} ${event.collection.substringAfterLast('.')} ${event.rkey}"
        else -> "${event.timeUs} ${event::class.simpleName}"
    }

    @Test
    fun resumesFromInitialCursor() = withServer(
        listOf(script(commit(4), commit(5), commit(6), holdOpen = true)),
    ) { server, client ->
        // A saved cursor says which timestamp was reached, not which events at it were handled,
        // so the events at that timestamp are delivered again. Earlier ones are not.
        val events = client.subscribe(cursor = 5).events.take(2).toList()
        assertEquals(listOf(5L, 6L), events.map { it.timeUs })
        assertEquals("5", server.connections[0].query["cursor"])
    }

    @Test
    fun distinctEventsSharingATimeUsAreAllDelivered() = withServer(
        listOf(
            script(
                commit(100, rkey = "a"),
                commit(100, rkey = "b"),
                commit(100, rkey = "a", collection = "app.bsky.feed.like"),
                identity(100),
                account(100),
                commit(101, rkey = "a"),
                holdOpen = true,
            ),
        ),
    ) { _, client ->
        // time_us is a timestamp, not an event identifier: several events can carry the same one.
        val sub = client.subscribe()
        assertEquals(
            listOf("100 post a", "100 post b", "100 like a", "100 Identity", "100 Account", "101 post a"),
            sub.events.take(6).toList().map(::describe),
        )
        assertEquals(101L, sub.cursor.value)
    }

    @Test
    fun replayAtTheResumeTimeUsDropsOnlyEventsAlreadyDelivered() = withServer(
        listOf(
            // The connection drops after the first of two events at time_us 200. The server replays
            // from 200 inclusive: the event already delivered is dropped, its sibling is not.
            script(commit(100, rkey = "a"), commit(200, rkey = "a")),
            script(commit(100, rkey = "a"), commit(200, rkey = "a"), commit(200, rkey = "b"), commit(300, rkey = "a"), holdOpen = true),
        ),
    ) { server, client ->
        val events = client.subscribe().events.take(4).toList()
        assertEquals(listOf("100 post a", "200 post a", "200 post b", "300 post a"), events.map(::describe))
        assertEquals(listOf(null, "200"), server.connections.take(2).map { it.query["cursor"] })
    }

    @Test
    fun collectingAgainResumesWithoutRepeatingTheLastEvent() = withServer(
        listOf(
            script(commit(100, rkey = "a"), holdOpen = true),
            script(commit(100, rkey = "a"), commit(100, rkey = "b"), holdOpen = true),
        ),
    ) { _, client ->
        val sub = client.subscribe()
        assertEquals("100 post a", describe(sub.events.first()))
        // The subscription, not one collection of its flow, remembers what it delivered at the cursor.
        assertEquals("100 post b", describe(sub.events.first()))
    }

    @Test
    fun aCollectorThatFailsOnAnEventReceivesItAgain() = withServer(
        listOf(
            script(commit(100, rkey = "a"), commit(100, rkey = "b"), holdOpen = true),
            script(commit(100, rkey = "a"), commit(100, rkey = "b"), commit(200, rkey = "a"), holdOpen = true),
        ),
    ) { _, client ->
        val sub = client.subscribe()
        assertFailsWith<IllegalStateException> {
            sub.events.collect { if (it is JetstreamEvent.Commit && it.rkey == "b") error("handler failed") }
        }
        assertEquals(100L, sub.cursor.value)
        assertEquals(listOf("100 post b", "200 post a"), sub.events.take(2).toList().map(::describe))
    }

    @Test
    fun requireHelloSendsOptionsUpdateBeforeEvents() = withServer(
        listOf<suspend DefaultWebSocketServerSession.(ServerConnection) -> Unit>({ conn ->
            val hello = incoming.receive() as Frame.Text
            conn.received.add(String(hello.data))
            send(Frame.Text(commit(1)))
            awaitClientClose(conn)
        }),
        filter = JetstreamFilter(listOf("app.bsky.feed.post")),
        requireHello = true,
    ) { server, client ->
        assertEquals(1L, client.subscribe().events.first().timeUs)
        assertEquals("true", server.connections[0].query["requireHello"])
        val hello = Json.parseToJsonElement(server.connections[0].received.first()).jsonObject
        assertEquals("options_update", hello["type"]!!.jsonPrimitive.content)
        assertEquals("app.bsky.feed.post", hello["payload"]!!.jsonObject["wantedCollections"]!!.jsonArray[0].jsonPrimitive.content)
    }

    @Test
    fun updateOptionsSendsMessageOnLiveSocketAndAppliesOnReconnect() = withServer(
        listOf(
            { conn ->
                send(Frame.Text(commit(1)))
                val update = incoming.receive() as Frame.Text
                conn.received.add(String(update.data))
                send(Frame.Text(commit(2)))
            },
            script(commit(3)),
        ),
    ) { server, client ->
        val sub = client.subscribe()
        coroutineScope {
            val collected = async { sub.events.take(3).toList() }
            while (sub.cursor.value != 1L) delay(10)
            sub.updateOptions(JetstreamFilter(listOf("app.bsky.feed.like")))
            assertEquals(listOf(1L, 2L, 3L), collected.await().map { it.timeUs })
        }
        assertEquals("options_update", Json.parseToJsonElement(server.connections[0].received.single()).jsonObject["type"]!!.jsonPrimitive.content)
        assertEquals(listOf("app.bsky.feed.like"), server.connections[1].query.getAll("wantedCollections"))
    }

    @Test
    fun updateOptionsDuringHandshakeIsSentUponConnect() {
        val handshakeEntered = CompletableDeferred<Unit>()
        val releaseHandshake = CompletableDeferred<Unit>()
        withServer(
            listOf<suspend DefaultWebSocketServerSession.(ServerConnection) -> Unit>({ conn ->
                val update = incoming.receive() as Frame.Text
                conn.received.add(String(update.data))
                send(Frame.Text(commit(1)))
                awaitClientClose(conn)
            }),
            filter = JetstreamFilter(listOf("app.bsky.feed.post")),
            requireHello = false,
            beforeUpgrade = {
                handshakeEntered.complete(Unit)
                releaseHandshake.await()
            },
        ) { server, client ->
            val sub = client.subscribe()
            coroutineScope {
                val firstEvent = async { sub.events.first() }
                handshakeEntered.await()
                sub.updateOptions(JetstreamFilter(listOf("app.bsky.feed.like")))
                releaseHandshake.complete(Unit)
                assertEquals(1L, firstEvent.await().timeUs)
            }
            assertEquals(listOf("app.bsky.feed.post"), server.connections[0].query.getAll("wantedCollections"))
            val update = Json.parseToJsonElement(server.connections[0].received.single()).jsonObject
            assertEquals("options_update", update["type"]!!.jsonPrimitive.content)
            assertEquals(
                listOf("app.bsky.feed.like"),
                update["payload"]!!.jsonObject["wantedCollections"]!!.jsonArray.map { it.jsonPrimitive.content },
            )
        }
    }

    @Test
    fun updateOptionsDuringHandshakeSendsLatestFilterWhenRequireHello() {
        val handshakeEntered = CompletableDeferred<Unit>()
        val releaseHandshake = CompletableDeferred<Unit>()
        withServer(
            listOf<suspend DefaultWebSocketServerSession.(ServerConnection) -> Unit>({ conn ->
                val hello = incoming.receive() as Frame.Text
                conn.received.add(String(hello.data))
                send(Frame.Text(commit(1)))
                awaitClientClose(conn)
            }),
            filter = JetstreamFilter(listOf("app.bsky.feed.post")),
            requireHello = true,
            beforeUpgrade = {
                handshakeEntered.complete(Unit)
                releaseHandshake.await()
            },
        ) { server, client ->
            val sub = client.subscribe()
            coroutineScope {
                val firstEvent = async { sub.events.first() }
                handshakeEntered.await()
                sub.updateOptions(JetstreamFilter(listOf("app.bsky.feed.like")))
                releaseHandshake.complete(Unit)
                assertEquals(1L, firstEvent.await().timeUs)
            }
            assertEquals("true", server.connections[0].query["requireHello"])
            val hello = Json.parseToJsonElement(server.connections[0].received.single()).jsonObject
            assertEquals("options_update", hello["type"]!!.jsonPrimitive.content)
            assertEquals(
                listOf("app.bsky.feed.like"),
                hello["payload"]!!.jsonObject["wantedCollections"]!!.jsonArray.map { it.jsonPrimitive.content },
            )
        }
    }

    @Test
    fun idleTimeoutReconnects() = withServer(
        listOf(script(commit(1), holdOpen = true), script(commit(2))),
        idle = 300.milliseconds,
    ) { server, client ->
        assertEquals(listOf(1L, 2L), client.subscribe().events.take(2).toList().map { it.timeUs })
        withTimeout(2_000) { server.connections[0].closed.await() }
    }

    @Test
    fun cancellationClosesSocketPromptly() = withServer(listOf(script(commit(1), holdOpen = true))) { server, client ->
        val sub = client.subscribe()
        sub.events.first()
        withTimeout(2_000) { server.connections[0].closed.await() }
        assertEquals(StreamConnectionState.Stopped, sub.connectionState.value)
    }

    @Test
    fun oversizedFrameIsRejectedWithoutRetry() = withServer(
        listOf(script(commit(1).replace("\"hi\"", "\"" + "x".repeat(2_000) + "\""))),
        maxFrameBytes = 1_000,
    ) { server, client ->
        assertFailsWith<JetstreamFrameTooLargeException> { client.subscribe().events.toList() }
        assertEquals(1, server.connections.size)
    }

    @Test
    fun malformedFrameIsTerminal() = withServer(listOf(script("not json"))) { server, client ->
        assertFailsWith<JetstreamProtocolException> { client.subscribe().events.toList() }
        assertEquals(1, server.connections.size)
    }

    @Test
    fun endpointPolicyRejectsCleartextAndPrivateTargets() {
        assertFailsWith<CleartextNotPermittedException> { JetstreamClient(JetstreamConfig(endpoint = "ws://jetstream.example.com/subscribe")) }
        assertFailsWith<SsrfBlockedException> { JetstreamClient(JetstreamConfig(endpoint = "wss://10.0.0.5/subscribe")) }
        assertFailsWith<SsrfBlockedException> { JetstreamClient(JetstreamConfig(endpoint = "wss://127.0.0.1/subscribe")) }
        assertFailsWith<IllegalArgumentException> { JetstreamFilter(wantedCollections = List(101) { "app.bsky.feed.post" }) }
        assertFailsWith<IllegalArgumentException> { JetstreamFilter(wantedCollections = listOf("not a nsid")) }
        assertFailsWith<IllegalArgumentException> { JetstreamFilter(wantedDids = listOf("alice.test")) }
    }

    @Test
    fun enforcesAtprotoIdentifierBoundsAndDigestBoundedReplayCache() {
        val overlongDid = "did:plc:" + "a".repeat(2050)
        assertFailsWith<JetstreamProtocolException> {
            JetstreamWire.decode("""{"did":"$overlongDid","time_us":10,"kind":"commit"}""")
        }

        val overlongRkey = "r".repeat(513)
        val badRkeyEvent = JetstreamWire.decode(commit(10, rkey = overlongRkey))
        val unrecRkey = assertIs<JetstreamEvent.Unrecognized>(badRkeyEvent)
        assertEquals("commit with invalid rkey", unrecRkey.reason)

        val overlongCollection = "com.example." + "a".repeat(320)
        val badCollEvent = JetstreamWire.decode(commit(10, collection = overlongCollection))
        assertEquals("commit with invalid collection", assertIs<JetstreamEvent.Unrecognized>(badCollEvent).reason)

        val badRevFrame = """{"did":"did:plc:abc","time_us":10,"kind":"commit","commit":{"rev":"${"z".repeat(65)}","operation":"create","collection":"app.bsky.feed.post","rkey":"3k1"}}"""
        assertEquals("commit with invalid rev", assertIs<JetstreamEvent.Unrecognized>(JetstreamWire.decode(badRevFrame)).reason)

        val cursorCache = blue.catbird.petrel.runtime.subscription.DeliveredAtCursor()
        val bigKey1 = "k1-" + "x".repeat(200_000)
        val bigKey2 = "k2-" + "y".repeat(200_000)
        val undo = cursorCache.record(42L, bigKey1)
        kotlin.test.assertTrue(cursorCache.isReplay(42L, bigKey1))
        kotlin.test.assertFalse(cursorCache.isReplay(42L, bigKey2))
        undo()
        kotlin.test.assertFalse(cursorCache.isReplay(42L, bigKey1))
    }
}
