package blue.catbird.petrel.jetstream

import blue.catbird.petrel.runtime.subscription.DeliveredAtCursor
import blue.catbird.petrel.runtime.subscription.StreamConnectionState
import blue.catbird.petrel.runtime.subscription.StreamOptions
import blue.catbird.petrel.runtime.subscription.StreamStep
import blue.catbird.petrel.runtime.subscription.NativeSocketConfig
import blue.catbird.petrel.runtime.subscription.SocketMessage
import blue.catbird.petrel.runtime.subscription.StreamSocket
import blue.catbird.petrel.runtime.subscription.resilientFlow
import blue.catbird.petrel.runtime.subscription.validateWebSocketUrl
import blue.catbird.petrel.runtime.subscription.withStreamSocket
import io.ktor.client.HttpClient
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import okhttp3.OkHttpClient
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
    /**
     * Client-side cap on one message; larger messages fail the stream with [JetstreamFrameTooLargeException].
     * The built-in socket enforces it from the announced length, before reading the body.
     */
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
 *
 * Transports, by the networking they use and when [JetstreamConfig.maxFrameBytes] applies:
 * - Neither client: the SDK's own WebSocket client (vetted DNS, platform TLS). An oversized message
 *   is refused from its announced length, before its body is read or allocated.
 * - [okHttpClient]: the caller's OkHttp client opens the connection (its DNS, proxy, TLS, pinning,
 *   interceptors and timeouts) and the SDK's reader frames it, with the same refusal before reading.
 *   Use this on Android rather than a Ktor client on the OkHttp engine.
 * - [websocketClient]: the caller's Ktor client and its engine. Each message is checked once the
 *   engine delivers it. Ktor's CIO engine refuses an oversized frame from its header; OkHttp and the
 *   Java engine first read the whole message into memory, and OkHttp offers `permessage-deflate`, so
 *   its in-memory size is not bounded by what the server sends.
 *
 * Pass at most one of [websocketClient] and [okHttpClient]. The SDK never closes either.
 */
class JetstreamClient(
    val config: JetstreamConfig = JetstreamConfig(),
    private val websocketClient: HttpClient? = null,
    private val okHttpClient: OkHttpClient? = null,
) {
    init {
        require(websocketClient == null || okHttpClient == null) {
            "Pass a Ktor websocketClient or an okHttpClient, not both"
        }
        validateWebSocketUrl(config.endpoint, config.allowLoopback, config.allowPrivateNetworks)
    }

    /**
     * Opens a reconnecting subscription that resumes from [cursor] (a `time_us` value) if given.
     * Events at exactly that timestamp are delivered again; see [JetstreamSubscription.cursor].
     */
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

    internal val socketConfig: NativeSocketConfig
        get() = NativeSocketConfig(allowLoopback = config.allowLoopback, allowPrivateNetworks = config.allowPrivateNetworks)

    internal val providedClient: HttpClient? get() = websocketClient

    internal val providedOkHttpClient: OkHttpClient? get() = okHttpClient
}

/** A reconnecting Jetstream subscription. See [blue.catbird.petrel.runtime.subscription.ResilientSubscription]. */
class JetstreamSubscription internal constructor(
    private val client: JetstreamClient,
    initialCursor: Long?,
) {
    private val cursorState = MutableStateFlow(initialCursor)
    private val delivered = DeliveredAtCursor()
    private val connection = MutableStateFlow<StreamConnectionState>(StreamConnectionState.Idle)
    private val filterState = MutableStateFlow(client.config.filter)
    private val optionsLock = Mutex()
    private var session: StreamSocket? = null

    /**
     * `time_us` of the last delivered event; persist it and pass it to [JetstreamClient.subscribe] to
     * resume. `time_us` is a timestamp that several events can share, and a saved value does not say
     * which of them were handled, so a new subscription delivers every event at that timestamp again.
     * Within one subscription a reconnect repeats nothing.
     */
    val cursor: StateFlow<Long?> = cursorState.asStateFlow()

    val connectionState: StateFlow<StreamConnectionState> = connection.asStateFlow()

    /** The filter used for the current and future connections. */
    val filter: StateFlow<JetstreamFilter> = filterState.asStateFlow()

    /**
     * Replaces the server-side filter. The live socket (if any) receives an `options_update`
     * message; updates that land while a connection is still opening are sent as soon as that
     * socket is ready, and later reconnects use the new filter in their query string.
     */
    suspend fun updateOptions(filter: JetstreamFilter) {
        optionsLock.withLock {
            filterState.value = filter
            session?.sendText(filter.optionsUpdateMessage())
        }
    }

    val events: Flow<JetstreamEvent> = flow {
        resilientFlow(
            options = client.config.stream,
            cursor = cursorState,
            state = connection,
            isTerminal = { it is blue.catbird.petrel.network.NetworkSecurityException },
            connect = { c -> connectOnce(c) },
            classify = { event: JetstreamEvent -> StreamStep.Deliver(event, event.timeUs, event.replayKey()) },
            delivered = delivered,
        ).collect { emit(it) }
    }

    private fun connectOnce(cursor: Long?): Flow<JetstreamEvent> = flow {
        val initialFilter = filterState.value
        val limit = client.config.maxFrameBytes
        val tooBig = { size: Long -> JetstreamFrameTooLargeException(size.coerceAtMost(Int.MAX_VALUE.toLong()).toInt(), limit) }
        withStreamSocket(
            client.url(initialFilter, cursor),
            client.providedClient,
            client.socketConfig,
            limit,
            tooBig,
            client.providedOkHttpClient,
        ) { socket ->
            try {
                optionsLock.withLock {
                    session = socket
                    val latest = filterState.value
                    if (client.config.requireHello || latest != initialFilter) {
                        socket.sendText(latest.optionsUpdateMessage())
                    }
                }
                while (true) {
                    when (val message = socket.receive() ?: break) {
                        is SocketMessage.Text -> emit(JetstreamWire.decode(message.text))
                        is SocketMessage.Binary ->
                            throw JetstreamProtocolException("Unexpected binary frame (compression was not requested)")
                    }
                }
            } finally {
                withContext(NonCancellable) {
                    optionsLock.withLock {
                        if (session === socket) session = null
                    }
                }
            }
        }
    }
}
