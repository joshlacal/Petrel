package blue.catbird.petrel.runtime.subscription

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import java.io.IOException
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.time.Duration.Companion.seconds

/**
 * A collector that stops early (`first`, `take`) or is cancelled tears the connection down while a
 * read is still in flight. That read then fails, and the failure must not be mistaken for a lost
 * connection: the stream has to stop, not reconnect.
 */
class EarlyStopTest {
    private fun <E> stream(connects: AtomicInteger, connect: () -> kotlinx.coroutines.flow.Flow<E>) = resilientFlow(
        // The idle watchdog runs the connection in a child coroutine, as the default streams do.
        options = StreamOptions(reconnect = ReconnectPolicy(maxConsecutiveFailures = 3), idleTimeout = 30.seconds, sleep = {}),
        cursor = MutableStateFlow(null),
        state = MutableStateFlow<StreamConnectionState>(StreamConnectionState.Idle),
        isTerminal = { false },
        connect = { _: Long? ->
            connects.incrementAndGet()
            connect()
        },
        classify = { event: E -> StreamStep.Deliver(event, null) },
    )

    /** A transport whose pending read reports its teardown as an I/O error, as a closed socket does. */
    private fun socketLikeConnection() = flow {
        try {
            emit(1)
            emit(2)
            awaitCancellation()
        } catch (e: CancellationException) {
            throw IOException("Socket closed")
        }
    }

    @Test
    fun aCollectorThatStopsEarlyEndsTheStreamInsteadOfReconnecting(): Unit = runBlocking {
        val connects = AtomicInteger()
        withTimeout(10_000) {
            assertEquals(listOf(1, 2), stream(connects, ::socketLikeConnection).take(2).toList())
            assertEquals(1, stream(connects, ::socketLikeConnection).first())
        }
        assertEquals(2, connects.get(), "one connection per collection, no reconnect after the collector stopped")
    }

    @Test
    fun cancellingTheNativeSocketMidReadSurfacesCancellation() {
        RawWebSocketPeer(script = {
            send(0x1, "one".toByteArray())
            awaitEof()
        }).use { peer ->
            runBlocking {
                val firstRead = CompletableDeferred<Unit>()
                val secondRead = CompletableDeferred<Throwable>()
                val job = launch {
                    withStreamSocket(
                        "ws://127.0.0.1:${peer.port}/subscribe",
                        provided = null,
                        config = NativeSocketConfig(allowLoopback = true),
                        maxMessageBytes = 1_000,
                        tooBig = { IllegalStateException("too big") },
                    ) { socket ->
                        socket.receive()
                        firstRead.complete(Unit)
                        try {
                            socket.receive()
                        } catch (e: Throwable) {
                            secondRead.complete(e)
                            throw e
                        }
                    }
                }
                withTimeout(10_000) {
                    firstRead.await()
                    delay(200) // let the second read block in the socket
                    job.cancelAndJoin()
                    assertIs<CancellationException>(secondRead.await(), "a read interrupted by cancellation is not an I/O failure")
                }
            }
        }
    }
}
