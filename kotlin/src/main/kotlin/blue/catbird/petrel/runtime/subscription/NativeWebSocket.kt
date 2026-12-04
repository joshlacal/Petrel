package blue.catbird.petrel.runtime.subscription

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelChildren
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.security.SecureRandom

/** The two directions of an upgraded connection. */
internal class WebSocketStreams(val input: InputStream, val output: OutputStream)

/**
 * Runs blocking socket I/O off the caller's thread. Cancellation works by closing the socket, which
 * makes the blocked call fail with an I/O error. That error is the cancellation, so it is reported
 * as one: a caller must be able to tell "I was stopped" from "the connection broke".
 */
private suspend fun <T> blockingIo(block: () -> T): T = try {
    withContext(Dispatchers.IO) { block() }
} catch (error: CancellationException) {
    throw error
} catch (error: Throwable) {
    currentCoroutineContext().ensureActive()
    throw error
}

/**
 * Minimal RFC 6455 client over an upgraded connection: a platform socket (TLS from the platform's
 * `SSLSocketFactory`, so TLS 1.3, Android's network security config and hostname verification all
 * apply) or a connection the caller's OkHttp client upgraded (see [connectOkHttpWebSocket]).
 *
 * - A data message whose announced length (cumulative across fragments) exceeds the cap fails
 *   with the caller's error before any of its body is read or allocated.
 * - Masked or reserved-bit server frames, bad lengths, unknown opcodes and invalid UTF-8 text fail
 *   with [WebSocketProtocolException]. No extension or subprotocol is negotiated.
 * - Pings are answered, a close frame is echoed and ends the stream, and the client pings every
 *   [NativeSocketConfig.pingIntervalMillis].
 * - Blocking I/O runs on [Dispatchers.IO]; cancelling the caller closes the connection at once.
 */
internal class NativeWebSocket private constructor(
    private val maxMessageBytes: Int,
    private val tooBig: (Long) -> Throwable,
) : StreamSocket {
    private val lock = Any()
    private var closeConnection: (() -> Unit)? = null
    private var aborted = false
    private var input: InputStream? = null
    private var output: OutputStream? = null
    private val random = SecureRandom()

    @Volatile
    private var peerClosed = false

    /**
     * Records how to close the connection being set up (each socket in turn, or an OkHttp call and
     * then its upgraded socket) so [abort] closes whichever one is in use.
     */
    fun track(close: () -> Unit) {
        val abortNow = synchronized(lock) {
            closeConnection = close
            aborted
        }
        if (abortNow) runCatching { close() }
    }

    private fun abort() {
        val current = synchronized(lock) {
            aborted = true
            closeConnection
        }
        runCatching { current?.invoke() }
    }

    override suspend fun receive(): SocketMessage? {
        if (peerClosed) return null
        return blockingIo { readMessage() }
    }

    override suspend fun sendText(text: String) {
        val bytes = text.toByteArray(Charsets.UTF_8)
        blockingIo { writeFrame(OP_TEXT, bytes) }
    }

    private fun readMessage(): SocketMessage? {
        val input = checkNotNull(input)
        var opcode = -1
        var parts: ByteArrayOutputStream? = null
        var total = 0L
        while (true) {
            val b0 = input.read()
            if (b0 < 0) {
                if (opcode >= 0) throw EOFException("Connection closed inside a fragmented message")
                peerClosed = true
                return null
            }
            val b1 = readByte(input)
            val fin = b0 and 0x80 != 0
            val op = b0 and 0x0f
            if (b0 and 0x70 != 0) throw WebSocketProtocolException("Server frame has reserved bits set")
            if (b1 and 0x80 != 0) throw WebSocketProtocolException("Server frame is masked")
            val length = when (val short = (b1 and 0x7f).toLong()) {
                126L -> (readByte(input).toLong() shl 8) or readByte(input).toLong()
                127L -> readLong(input).also {
                    if (it < 0) throw WebSocketProtocolException("Server frame length has its top bit set")
                }
                else -> short
            }

            if (op >= 0x8) {
                if (!fin || length > 125) throw WebSocketProtocolException("Control frame is fragmented or longer than 125 bytes")
                val payload = readFully(input, length.toInt())
                when (op) {
                    OP_CLOSE -> {
                        handleClose(payload)
                        return null
                    }
                    OP_PING -> writeFrame(OP_PONG, payload)
                    OP_PONG -> Unit
                    else -> throw WebSocketProtocolException("Unknown control opcode $op")
                }
                continue
            }

            when (op) {
                OP_CONTINUATION -> if (opcode < 0) throw WebSocketProtocolException("Continuation frame without a message")
                OP_TEXT, OP_BINARY ->
                    if (opcode >= 0) throw WebSocketProtocolException("New message inside a fragmented message") else opcode = op
                else -> throw WebSocketProtocolException("Unknown data opcode $op")
            }
            // Compared before the sum: a length near Long.MAX_VALUE would wrap the total negative.
            if (length > maxMessageBytes - total) {
                throw tooBig(if (length > Long.MAX_VALUE - total) Long.MAX_VALUE else total + length)
            }
            total += length
            val payload = readFully(input, length.toInt())
            if (fin && parts == null) return message(opcode, payload)
            val buffer = parts ?: ByteArrayOutputStream().also { parts = it }
            buffer.write(payload)
            if (fin) return message(opcode, buffer.toByteArray())
        }
    }

    private fun message(opcode: Int, payload: ByteArray): SocketMessage =
        if (opcode == OP_BINARY) SocketMessage.Binary(payload) else SocketMessage.Text(decodeUtf8(payload))

    private fun handleClose(payload: ByteArray) {
        if (payload.size == 1) throw WebSocketProtocolException("Close frame with a one-byte body")
        if (payload.size > 2) decodeUtf8(payload.copyOfRange(2, payload.size))
        peerClosed = true
        // Echo the status code (RFC 6455 §5.5.1), then hang up; the server has finished sending.
        runCatching { writeFrame(OP_CLOSE, if (payload.size >= 2) payload.copyOfRange(0, 2) else ByteArray(0)) }
        abort()
    }

    private fun writeFrame(opcode: Int, payload: ByteArray) {
        val out = checkNotNull(output)
        val header = ByteArrayOutputStream(14)
        header.write(0x80 or opcode)
        when {
            payload.size < 126 -> header.write(0x80 or payload.size)
            payload.size <= 0xffff -> {
                header.write(0x80 or 126)
                header.write(payload.size ushr 8)
                header.write(payload.size and 0xff)
            }
            else -> {
                header.write(0x80 or 127)
                header.write(ByteBuffer.allocate(8).putLong(payload.size.toLong()).array())
            }
        }
        val mask = ByteArray(4).also(random::nextBytes)
        header.write(mask)
        val frame = header.toByteArray() + ByteArray(payload.size) { i -> (payload[i].toInt() xor mask[i and 3].toInt()).toByte() }
        synchronized(out) {
            out.write(frame)
            out.flush()
        }
    }

    private suspend fun pingLoop(intervalMillis: Long) {
        while (true) {
            delay(intervalMillis)
            try {
                blockingIo { writeFrame(OP_PING, ByteArray(0)) }
            } catch (_: IOException) {
                return // The reader sees the broken connection.
            }
        }
    }

    companion object {
        private const val OP_CONTINUATION = 0x0
        private const val OP_TEXT = 0x1
        private const val OP_BINARY = 0x2
        private const val OP_CLOSE = 0x8
        private const val OP_PING = 0x9
        private const val OP_PONG = 0xA

        /** Connects to [url] over a platform socket, runs [block] and closes the socket on every exit path. */
        suspend fun use(
            url: String,
            config: NativeSocketConfig,
            maxMessageBytes: Int,
            tooBig: (Long) -> Throwable,
            block: suspend (StreamSocket) -> Unit,
        ) = run(config.pingIntervalMillis, maxMessageBytes, tooBig, block) { ws ->
            val connection = connectNativeWebSocket(url, config) { socket -> ws.track(socket::close) }
            WebSocketStreams(connection.input, connection.socket.getOutputStream())
        }

        /**
         * Opens a connection with [connect] (blocking; it must hand each closeable resource to
         * [track] as soon as it exists), runs [block] over it and closes it on every exit path.
         */
        suspend fun run(
            pingIntervalMillis: Long,
            maxMessageBytes: Int,
            tooBig: (Long) -> Throwable,
            block: suspend (StreamSocket) -> Unit,
            connect: (NativeWebSocket) -> WebSocketStreams,
        ) = coroutineScope {
            val ws = NativeWebSocket(maxMessageBytes, tooBig)
            // Blocking I/O ignores coroutine cancellation; closing the connection unblocks it.
            launch(start = CoroutineStart.UNDISPATCHED) {
                try {
                    awaitCancellation()
                } finally {
                    ws.abort()
                }
            }
            try {
                val streams = blockingIo { connect(ws) }
                ws.input = streams.input
                ws.output = streams.output
                launch { ws.pingLoop(pingIntervalMillis) }
                block(ws)
            } finally {
                coroutineContext.cancelChildren()
                ws.abort()
            }
        }

        private fun readByte(input: InputStream): Int {
            val b = input.read()
            if (b < 0) throw EOFException("Connection closed inside a frame")
            return b
        }

        private fun readLong(input: InputStream): Long {
            var value = 0L
            repeat(8) { value = (value shl 8) or readByte(input).toLong() }
            return value
        }

        private fun readFully(input: InputStream, length: Int): ByteArray {
            val bytes = ByteArray(length)
            var offset = 0
            while (offset < length) {
                val n = input.read(bytes, offset, length - offset)
                if (n < 0) throw EOFException("Connection closed inside a frame")
                offset += n
            }
            return bytes
        }

        private fun decodeUtf8(bytes: ByteArray): String = try {
            Charsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes))
                .toString()
        } catch (error: CharacterCodingException) {
            throw WebSocketProtocolException("Text is not valid UTF-8", error)
        }
    }
}
