package blue.catbird.petrel.runtime.subscription

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.timeout
import kotlin.math.pow
import kotlin.random.Random
import kotlin.time.Duration
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds

/**
 * Capped exponential backoff with symmetric jitter for stream reconnects.
 *
 * The delay before reconnect attempt `n` (1-based, counting consecutive failures without a
 * delivered event) is `min(maxDelay, initialDelay * multiplier^(n-1))`, then scaled by a random
 * factor in `[1 - jitter, 1 + jitter]` and capped at [maxDelay] again.
 */
data class ReconnectPolicy(
    val initialDelay: Duration = 1.seconds,
    val maxDelay: Duration = 30.seconds,
    val multiplier: Double = 2.0,
    val jitter: Double = 0.2,
    /** Consecutive failed connections (no event delivered) tolerated before giving up; `null` retries forever. */
    val maxConsecutiveFailures: Int? = null,
) {
    init {
        require(initialDelay.isPositive()) { "initialDelay must be positive" }
        require(maxDelay >= initialDelay) { "maxDelay must be >= initialDelay" }
        require(multiplier >= 1.0) { "multiplier must be >= 1" }
        require(jitter in 0.0..1.0) { "jitter must be within 0..1" }
        require(maxConsecutiveFailures == null || maxConsecutiveFailures >= 0) { "maxConsecutiveFailures must be >= 0" }
    }

    fun delayFor(attempt: Int, random: Random = Random.Default): Duration {
        require(attempt >= 1) { "attempt is 1-based" }
        val base = initialDelay.inWholeMilliseconds * multiplier.pow((attempt - 1).coerceAtMost(62))
        val capped = base.coerceAtMost(maxDelay.inWholeMilliseconds.toDouble())
        val factor = if (jitter == 0.0) 1.0 else 1.0 - jitter + 2.0 * jitter * random.nextDouble()
        return (capped * factor).coerceAtMost(maxDelay.inWholeMilliseconds.toDouble()).toLong().milliseconds
    }
}

/** Connection lifecycle of a resilient stream, observable through [ResilientSubscription.connectionState]. */
sealed interface StreamConnectionState {
    data object Idle : StreamConnectionState
    data class Connecting(val cursor: Long?) : StreamConnectionState
    data object Connected : StreamConnectionState
    data class Reconnecting(val attempt: Int, val delay: Duration, val cause: Throwable) : StreamConnectionState
    data class Failed(val cause: Throwable) : StreamConnectionState
    data object Stopped : StreamConnectionState
}

/** Shared configuration for resilient firehose, label and Jetstream streams. */
data class StreamOptions(
    val reconnect: ReconnectPolicy = ReconnectPolicy(),
    /** Reconnect when no data frame arrives for this long; `null` disables the watchdog. */
    val idleTimeout: Duration? = 60.seconds,
    /** Injectable sleep, so tests can observe the backoff sequence without waiting. */
    val sleep: suspend (Duration) -> Unit = { kotlinx.coroutines.delay(it) },
    val random: Random = Random.Default,
)

/** A stream error that reconnecting cannot fix (for example `FutureCursor`). The flow fails with it. */
open class StreamTerminalException(message: String, cause: Throwable? = null) : Exception(message, cause)

/** The server sent an error frame that ends the subscription. */
class StreamErrorFrameException(val name: String, val serverMessage: String?) :
    StreamTerminalException("Stream error frame $name${serverMessage?.let { ": $it" } ?: ""}")

/** [ReconnectPolicy.maxConsecutiveFailures] was exceeded; [cause] is the last connection failure. */
class StreamRetriesExhaustedException(val attempts: Int, cause: Throwable) :
    StreamTerminalException("Stream gave up after $attempts consecutive failed connections", cause)

/** No frame arrived within [StreamOptions.idleTimeout]; the stream reconnects. */
class StreamIdleTimeoutException(val timeout: Duration) : Exception("No frame received for $timeout")

/** The server closed the socket cleanly; the stream reconnects from the cursor. */
class StreamClosedException : Exception("Server closed the stream")

/** How the resilient runner handles one decoded item. */
internal sealed interface StreamStep<out E> {
    /**
     * Deliver [event]; [seq] (if non-null) is checked for monotonicity and becomes the cursor.
     * [key] is set by streams whose position is a timestamp several events can share: it tells
     * those events apart, so an event at the cursor is a replay only if its key was delivered.
     */
    data class Deliver<E>(val event: E, val seq: Long?, val key: String? = null) : StreamStep<E>
    data class Reconnect(val cause: Throwable) : StreamStep<Nothing>
    data class Terminal(val cause: Throwable) : StreamStep<Nothing>
}

/**
 * The SHA-256 digests of the events already delivered at the cursor position, for a stream whose
 * cursor is a timestamp rather than a sequence number. It belongs to the subscription, so it
 * survives both reconnects and a second collection of the flow while bounding retained memory to
 * `MAX_KEYS * 32` bytes (`128 KiB` of digest material, `<= 256 KiB` total).
 */
internal class DeliveredAtCursor {
    private class KeyDigest(val bytes: ByteArray) {
        override fun equals(other: Any?): Boolean =
            this === other || (other is KeyDigest && bytes.contentEquals(other.bytes))

        override fun hashCode(): Int = bytes.contentHashCode()
    }

    private var position: Long? = null
    private var keys = HashSet<KeyDigest>()

    @Synchronized
    fun isReplay(seq: Long, key: String): Boolean = seq == position && digestOf(key) in keys

    /** Records a delivery and returns the undo for a collector that failed while handling it. */
    @Synchronized
    fun record(seq: Long, key: String): () -> Unit {
        val digest = digestOf(key)
        if (seq == position) {
            // Past the bound an event is delivered without being remembered: a replay may then
            // repeat it, which is the safe direction, and a host cannot grow the set without limit.
            val added = keys.size < MAX_KEYS && keys.add(digest)
            return { if (added) synchronized(this) { keys.remove(digest) } }
        }
        val previousPosition = position
        val previousKeys = keys
        position = seq
        keys = hashSetOf(digest)
        return {
            synchronized(this) {
                position = previousPosition
                keys = previousKeys
            }
        }
    }

    private fun digestOf(key: String): KeyDigest =
        KeyDigest(java.security.MessageDigest.getInstance("SHA-256").digest(key.toByteArray(Charsets.UTF_8)))

    private companion object {
        const val MAX_KEYS = 4096
    }
}

private class ReconnectSignal(override val cause: Throwable) : Exception(cause)

/**
 * Cold flow of events that reconnects with backoff, resumes from the last delivered sequence
 * number, drops replayed events, and fails only on terminal errors, exhausted retries, or
 * downstream exceptions.
 *
 * An event below the cursor is always a replay. An event at the cursor is a replay too, unless
 * the stream supplies keys and [delivered]: then it is dropped only if that key was delivered.
 */
@OptIn(FlowPreview::class)
internal fun <R, E> resilientFlow(
    options: StreamOptions,
    cursor: MutableStateFlow<Long?>,
    state: MutableStateFlow<StreamConnectionState>,
    isTerminal: (Throwable) -> Boolean,
    connect: (cursor: Long?) -> Flow<R>,
    classify: (R) -> StreamStep<E>,
    delivered: DeliveredAtCursor? = null,
): Flow<E> = flow {
    var failures = 0
    try {
        while (true) {
            state.value = StreamConnectionState.Connecting(cursor.value)
            var upstream = connect(cursor.value)
            options.idleTimeout?.let { upstream = upstream.timeout(it) }
            // What the collector threw from `emit`, if anything: its own failure, or the signal
            // that it needs no more events (`first`, `take`, cancellation).
            var collectorExit: Throwable? = null
            val failure: Throwable = try {
                upstream.collect { raw ->
                    if (state.value !is StreamConnectionState.Connected) state.value = StreamConnectionState.Connected
                    when (val step = classify(raw)) {
                        is StreamStep.Deliver -> {
                            val last = cursor.value
                            val seq = step.seq
                            val keyed = if (delivered != null) step.key else null
                            if (seq != null && last != null) {
                                if (seq < last) return@collect
                                if (seq == last && (keyed == null || delivered!!.isReplay(seq, keyed))) return@collect
                            }
                            // The cursor names the last event handed to the collector. A collector that
                            // stops after it (take, first, cancellation) has received it; one that throws
                            // while handling it has not, so the cursor and the delivery record revert.
                            val undo = if (seq != null && keyed != null) delivered!!.record(seq, keyed) else null
                            if (seq != null) cursor.value = seq
                            try {
                                emit(step.event)
                            } catch (e: Throwable) {
                                if (e !is CancellationException) {
                                    cursor.value = last
                                    undo?.invoke()
                                }
                                collectorExit = e
                                throw e
                            }
                            failures = 0
                        }
                        is StreamStep.Reconnect -> throw ReconnectSignal(step.cause)
                        is StreamStep.Terminal -> throw step.cause
                    }
                }
                StreamClosedException()
            } catch (e: Throwable) {
                // Once the collector has stopped or failed, the stream ends with what it threw.
                // Tearing the connection down can fail a read that was still in flight, and that
                // error can arrive here in place of the collector's; it is not a lost connection.
                collectorExit?.let { throw it }
                when {
                    e is ReconnectSignal -> e.cause
                    e is TimeoutCancellationException -> StreamIdleTimeoutException(options.idleTimeout ?: Duration.ZERO)
                    e is CancellationException || e is StreamTerminalException || isTerminal(e) -> throw e
                    else -> e
                }
            }
            failures += 1
            val max = options.reconnect.maxConsecutiveFailures
            if (max != null && failures > max) throw StreamRetriesExhaustedException(failures, failure)
            val wait = options.reconnect.delayFor(failures, options.random)
            state.value = StreamConnectionState.Reconnecting(failures, wait, failure)
            options.sleep(wait)
        }
    } catch (e: CancellationException) {
        state.value = StreamConnectionState.Stopped
        throw e
    } catch (e: Throwable) {
        state.value = StreamConnectionState.Failed(e)
        throw e
    }
}
