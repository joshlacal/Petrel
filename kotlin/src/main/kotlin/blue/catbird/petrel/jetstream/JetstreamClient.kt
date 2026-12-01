package blue.catbird.petrel.jetstream

import blue.catbird.petrel.runtime.subscription.StreamConnectionState
import blue.catbird.petrel.runtime.subscription.StreamOptions
import blue.catbird.petrel.runtime.subscription.StreamStep
import blue.catbird.petrel.runtime.subscription.createDefaultSubscriptionClient
import blue.catbird.petrel.runtime.subscription.forEachInboundFrame
import blue.catbird.petrel.runtime.subscription.resilientFlow
import blue.catbird.petrel.runtime.subscription.validateWebSocketUrl
import io.ktor.client.HttpClient
import io.ktor.client.plugins.websocket.DefaultClientWebSocketSession
import io.ktor.client.plugins.websocket.webSocket
import io.ktor.websocket.Frame
import io.ktor.websocket.readText
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.flow
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import java.net.URLEncoder

/**
 * Server-side filters for a Jetstream subscription. Sent as query parameters on every connect and,
 * with [requireHello] or [JetstreamSubscription.updateOptions], as an `options_update` message.
 */
data class JetstreamFilter(
    /** Collection NSIDs or prefixes ending in `.*` (for example `app.bsky.graph.*`); at most 100. */
    val wantedCollections: List<String> = emptyList(),
    /** Repository DIDs; at most 10,000. */
    val wantedDids: List<String> = emptyList(),
    /** Ask the server to drop events larger than this many bytes; `null` or 0 means no server limit. */
    val maxMessageSizeBytes: Int? = null,
) {
    init {
        require(wantedCollections.size <= MAX_WANTED_COLLECTIONS) { "at most $MAX_WANTED_COLLECTIONS wantedCollections" }
        require(wantedDids.size <= MAX_WANTED_DIDS) { "at most $MAX_WANTED_DIDS wantedDids" }
        wantedCollections.forEach { require(COLLECTION_PATTERN.matches(it)) { "invalid wantedCollections entry: $it" } }
        wantedDids.forEach { require(DID_PATTERN.matches(it)) { "invalid wantedDids entry: $it" } }
        require(maxMessageSizeBytes == null || maxMessageSizeBytes >= 0) { "maxMessageSizeBytes must be >= 0" }
    }

    internal fun optionsUpdateMessage(): String = buildJsonObject {
        put("type", "options_update")
        put(
            "payload",
            buildJsonObject {
                putJsonArray("wantedCollections") { wantedCollections.forEach { add(JsonPrimitive(it)) } }
                putJsonArray("wantedDids") { wantedDids.forEach { add(JsonPrimitive(it)) } }
                put("maxMessageSizeBytes", maxMessageSizeBytes ?: 0)
            },
        )
    }.toString()

    companion object {
        const val MAX_WANTED_COLLECTIONS = 100
        const val MAX_WANTED_DIDS = 10_000
        private val COLLECTION_PATTERN = Regex("^[a-zA-Z][a-zA-Z0-9-]*(\\.[a-zA-Z0-9-]+)+(\\.\\*)?$|^[a-zA-Z][a-zA-Z0-9-]*(\\.[a-zA-Z0-9-]+)*\\.\\*$")
        private val DID_PATTERN = Regex("^did:[a-z]+:[a-zA-Z0-9._:%-]+$")
    }
}

/** Configuration for [JetstreamClient]. */
data class JetstreamConfig(
    /** Full `/subscribe` URL (`wss://`; `ws://` only to loopback). */
    val endpoint: String = DEFAULT_ENDPOINT,
    val filter: JetstreamFilter = JetstreamFilter(),
    /** Wait for an `options_update` before the server sends events; the client sends it on every connect. */
    val requireHello: Boolean = false,
    val stream: StreamOptions = StreamOptions(),
    /** Client-side cap on one frame; larger frames fail the stream with [JetstreamFrameTooLargeException]. */
    val maxFrameBytes: Int = 2 * 1024 * 1024,
    /** Permit loopback endpoints (local development and tests). */
    val allowLoopback: Boolean = false,
    /** Permit private-network endpoints and skip the vetted-DNS binding. */
    val allowPrivateNetworks: Boolean = false,
) {
    init {
        require(maxFrameBytes > 0) { "maxFrameBytes must be positive" }
    }

    companion object {
        const val DEFAULT_ENDPOINT = "wss://jetstream2.us-east.bsky.network/subscribe"
    }
}

/**
 * Client for the Jetstream JSON firehose (`/subscribe`). zstd-compressed mode (`compress=true`)
 * is not supported: there is no pure-JVM zstd decoder with custom-dictionary support that also
 * runs on Android, so the client always requests uncompressed JSON.
 */
class JetstreamClient(
    val config: JetstreamConfig = JetstreamConfig(),
    private val websocketClient: HttpClient? = null,
) {
    init {
        validateWebSocketUrl(config.endpoint, config.allowLoopback, config.allowPrivateNetworks)
    }

    /** Opens a reconnecting subscription that resumes from [cursor] (a `time_us` value) if given. */
    fun subscribe(cursor: Long? = null): JetstreamSubscription = JetstreamSubscription(this, cursor)

    internal fun url(filter: JetstreamFilter, cursor: Long?): String {
        val params = buildList {
            filter.wantedCollections.forEach { add("wantedCollections" to it) }
            filter.wantedDids.forEach { add("wantedDids" to it) }
            filter.maxMessageSizeBytes?.takeIf { it > 0 }?.let { add("maxMessageSizeBytes" to it.toString()) }
            cursor?.let { add("cursor" to it.toString()) }
            if (config.requireHello) add("requireHello" to "true")
        }
        if (params.isEmpty()) return config.endpoint
        val query = params.joinToString("&") { (k, v) ->
            "${URLEncoder.encode(k, Charsets.UTF_8)}=${URLEncoder.encode(v, Charsets.UTF_8)}"
        }
        val separator = if (config.endpoint.contains('?')) '&' else '?'
        return "${config.endpoint}$separator$query"
    }

    internal fun newSocketClient(): HttpClient = createDefaultSubscriptionClient(
        maxFrameSize = config.maxFrameBytes.toLong(),
        allowLoopback = config.allowLoopback,
        allowPrivateNetworks = config.allowPrivateNetworks,
    )

    internal val providedClient: HttpClient? get() = websocketClient
}

/** A reconnecting Jetstream subscription. See [blue.catbird.petrel.runtime.subscription.ResilientSubscription]. */
class JetstreamSubscription internal constructor(
    private val client: JetstreamClient,
    initialCursor: Long?,
) {
    private val cursorState = MutableStateFlow(initialCursor)
    private val connection = MutableStateFlow<StreamConnectionState>(StreamConnectionState.Idle)
    private val filterState = MutableStateFlow(client.config.filter)

    @Volatile
    private var session: DefaultClientWebSocketSession? = null

    /** `time_us` of the last delivered event; persist it and pass it to [JetstreamClient.subscribe] to resume. */
    val cursor: StateFlow<Long?> = cursorState.asStateFlow()

    val connectionState: StateFlow<StreamConnectionState> = connection.asStateFlow()

    /** The filter used for the current and future connections. */
    val filter: StateFlow<JetstreamFilter> = filterState.asStateFlow()

    /**
     * Replaces the server-side filter. The live socket (if any) receives an `options_update`
     * message; later reconnects use the new filter in their query string.
     */
    suspend fun updateOptions(filter: JetstreamFilter) {
        filterState.value = filter
        session?.send(Frame.Text(filter.optionsUpdateMessage()))
    }

    val events: Flow<JetstreamEvent> = flow {
        val provided = client.providedClient
        val ws = provided ?: client.newSocketClient()
        try {
            resilientFlow(
                options = client.config.stream,
                cursor = cursorState,
                state = connection,
                isTerminal = { it is blue.catbird.petrel.network.NetworkSecurityException },
                connect = { c -> connectOnce(ws, c) },
                classify = { event: JetstreamEvent -> StreamStep.Deliver(event, event.timeUs) },
            ).collect { emit(it) }
        } finally {
            session = null
            if (provided == null) ws.close()
        }
    }

    private fun connectOnce(ws: HttpClient, cursor: Long?): Flow<JetstreamEvent> = flow {
        val filter = filterState.value
        val limit = client.config.maxFrameBytes
        ws.webSocket(client.url(filter, cursor)) {
            session = this
            try {
                if (client.config.requireHello) send(Frame.Text(filter.optionsUpdateMessage()))
                forEachInboundFrame(tooBig = { size ->
                    JetstreamFrameTooLargeException(size.coerceAtMost(Int.MAX_VALUE.toLong()).toInt(), limit)
                }) { frame ->
                    when (frame) {
                        is Frame.Text -> {
                            if (frame.data.size > limit) throw JetstreamFrameTooLargeException(frame.data.size, limit)
                            emit(JetstreamWire.decode(frame.readText()))
                        }
                        is Frame.Binary -> {
                            if (frame.data.size > limit) throw JetstreamFrameTooLargeException(frame.data.size, limit)
                            throw JetstreamProtocolException("Unexpected binary frame (compression was not requested)")
                        }
                        else -> Unit
                    }
                }
            } finally {
                session = null
            }
        }
    }
}
