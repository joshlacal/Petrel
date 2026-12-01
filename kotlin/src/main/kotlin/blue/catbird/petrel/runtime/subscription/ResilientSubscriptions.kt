package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.generated.ComAtprotoLabelSubscribeLabelsMessageUnion
import blue.catbird.petrel.generated.ComAtprotoLabelSubscribeLabelsMessageUnionError
import blue.catbird.petrel.generated.ComAtprotoLabelSubscribeLabelsMessageUnionUnexpected
import blue.catbird.petrel.generated.ComAtprotoLabelSubscribeLabelsParameters
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnion
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnionError
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnionUnexpected
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposParameters
import blue.catbird.petrel.generated.subscribeLabels
import blue.catbird.petrel.generated.subscribeRepos
import io.ktor.client.HttpClient
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.flow
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.longOrNull

/**
 * A reconnecting event stream with cursor tracking.
 *
 * [events] is cold: each collection opens a connection from the current [cursor] and keeps
 * reconnecting with backoff until the collector is cancelled or a terminal error occurs. Persist
 * [cursor] (the sequence number of the last event handed to the collector; it reverts if the collector throws while handling that event) and pass it back as
 * `cursor` to resume after a restart. Events whose sequence is not greater than the cursor are
 * dropped, so a resume never delivers an event twice or out of order.
 */
class ResilientSubscription<E> internal constructor(
    initialCursor: Long?,
    private val build: (MutableStateFlow<Long?>, MutableStateFlow<StreamConnectionState>) -> Flow<E>,
) {
    private val cursorState = MutableStateFlow(initialCursor)
    private val connection = MutableStateFlow<StreamConnectionState>(StreamConnectionState.Idle)

    /** Sequence number of the last delivered event (firehose/label `seq`, Jetstream `time_us`). */
    val cursor: StateFlow<Long?> = cursorState.asStateFlow()

    val connectionState: StateFlow<StreamConnectionState> = connection.asStateFlow()

    val events: Flow<E> = flow { build(cursorState, connection).collect { emit(it) } }
}

/** Options specific to `com.atproto` event streams (firehose and labelers). */
data class EventStreamOptions(
    val stream: StreamOptions = StreamOptions(),
    val limits: CborLimits = CborLimits(),
    /** Reconnect from the cursor after a `ConsumerTooSlow` error frame instead of failing. */
    val reconnectOnConsumerTooSlow: Boolean = true,
)

internal fun <E> classifyErrorFrame(name: String, message: String?, options: EventStreamOptions): StreamStep<E> {
    val error = StreamErrorFrameException(name, message)
    return if (name == "ConsumerTooSlow" && options.reconnectOnConsumerTooSlow) {
        StreamStep.Reconnect(error)
    } else {
        StreamStep.Terminal(error)
    }
}

private fun isTerminalTransportError(e: Throwable): Boolean =
    e is CborLimitExceeded || e is blue.catbird.petrel.network.NetworkSecurityException

private fun seqOf(payload: kotlinx.serialization.json.JsonObject): Long? =
    (payload["seq"] as? JsonPrimitive)?.longOrNull

/**
 * Reconnecting `com.atproto.sync.subscribeRepos` (the repository firehose).
 *
 * - Reconnects with [ReconnectPolicy] backoff after socket errors, clean closes, idle timeouts
 *   and `ConsumerTooSlow`; resumes with `cursor=<last delivered seq>`.
 * - Fails with [StreamErrorFrameException] on `FutureCursor` or any other error frame, with
 *   [CborLimitExceeded] on an oversized or over-budget frame, and with
 *   [StreamRetriesExhaustedException] when the policy gives up.
 * - `#info` frames (for example `OutdatedCursor`) are delivered as
 *   [ComAtprotoSyncSubscribeReposMessageUnion.Info] without moving the cursor.
 */
fun ATProtoClient.Com.Atproto.Sync.subscribeReposResilient(
    cursor: Long? = null,
    hostOverride: String? = null,
    options: EventStreamOptions = EventStreamOptions(),
    websocketClient: HttpClient? = null,
): ResilientSubscription<ComAtprotoSyncSubscribeReposMessageUnion> {
    val sync = this
    return ResilientSubscription(cursor) { cursorState, state ->
        withSubscriptionClient(sync.client, websocketClient, options.limits) { ws ->
            resilientFlow(
                options = options.stream,
                cursor = cursorState,
                state = state,
                isTerminal = ::isTerminalTransportError,
                connect = { c ->
                    sync.subscribeRepos(ComAtprotoSyncSubscribeReposParameters(cursor = c), hostOverride, ws)
                },
                classify = { event ->
                    when (event) {
                        is ComAtprotoSyncSubscribeReposMessageUnion.Commit -> StreamStep.Deliver(event, event.value.seq)
                        is ComAtprotoSyncSubscribeReposMessageUnion.Sync -> StreamStep.Deliver(event, event.value.seq)
                        is ComAtprotoSyncSubscribeReposMessageUnion.Identity -> StreamStep.Deliver(event, event.value.seq)
                        is ComAtprotoSyncSubscribeReposMessageUnion.Account -> StreamStep.Deliver(event, event.value.seq)
                        is ComAtprotoSyncSubscribeReposMessageUnionError -> classifyErrorFrame(event.name, event.message, options)
                        is ComAtprotoSyncSubscribeReposMessageUnionUnexpected -> StreamStep.Deliver(event, seqOf(event.payload))
                        else -> StreamStep.Deliver(event, null)
                    }
                },
            )
        }
    }
}

/** Reconnecting `com.atproto.label.subscribeLabels`, with the same semantics as [subscribeReposResilient]. */
fun ATProtoClient.Com.Atproto.Label.subscribeLabelsResilient(
    cursor: Long? = null,
    hostOverride: String? = null,
    options: EventStreamOptions = EventStreamOptions(stream = StreamOptions(idleTimeout = null)),
    websocketClient: HttpClient? = null,
): ResilientSubscription<ComAtprotoLabelSubscribeLabelsMessageUnion> {
    val label = this
    return ResilientSubscription(cursor) { cursorState, state ->
        withSubscriptionClient(label.client, websocketClient, options.limits) { ws ->
            resilientFlow(
                options = options.stream,
                cursor = cursorState,
                state = state,
                isTerminal = ::isTerminalTransportError,
                connect = { c ->
                    label.subscribeLabels(ComAtprotoLabelSubscribeLabelsParameters(cursor = c), hostOverride, ws)
                },
                classify = { event ->
                    when (event) {
                        is ComAtprotoLabelSubscribeLabelsMessageUnion.Labels -> StreamStep.Deliver(event, event.value.seq)
                        is ComAtprotoLabelSubscribeLabelsMessageUnionError -> classifyErrorFrame(event.name, event.message, options)
                        is ComAtprotoLabelSubscribeLabelsMessageUnionUnexpected -> StreamStep.Deliver(event, seqOf(event.payload))
                        else -> StreamStep.Deliver(event, null)
                    }
                },
            )
        }
    }
}

/** Uses [provided] if given, else one DNS-pinned client shared by every reconnect and closed at the end. */
internal fun <E> withSubscriptionClient(
    client: ATProtoClient,
    provided: HttpClient?,
    limits: CborLimits,
    body: (HttpClient) -> Flow<E>,
): Flow<E> = flow {
    if (provided != null) {
        body(provided).collect { emit(it) }
        return@flow
    }
    val baseLoopback = blue.catbird.petrel.network.NetworkOrigin.parse(client.networkService.getBaseUrl())?.isLoopback == true
    val ws = createDefaultSubscriptionClient(
        maxFrameSize = limits.maxFrameBytes.toLong(),
        allowLoopback = baseLoopback,
        allowPrivateNetworks = client.networkService.allowPrivateNetworks,
    )
    try {
        body(ws).collect { emit(it) }
    } finally {
        ws.close()
    }
}
