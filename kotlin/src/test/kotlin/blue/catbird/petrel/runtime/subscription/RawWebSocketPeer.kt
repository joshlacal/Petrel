package blue.catbird.petrel.runtime.subscription

import java.io.EOFException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.Base64
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CopyOnWriteArrayList
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread

/** The 101 response a correct server sends for [key], followed by [extraHeaders]. */
fun upgradeResponse(key: String, extraHeaders: String = ""): String =
    "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
        "Sec-WebSocket-Accept: ${acceptFor(key)}\r\n$extraHeaders\r\n"

fun acceptFor(key: String): String = Base64.getEncoder().encodeToString(
    MessageDigest.getInstance("SHA-1").digest((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").toByteArray(Charsets.ISO_8859_1)),
)

/** A client frame as the server read it (already unmasked). */
class ClientFrame(val fin: Boolean, val opcode: Int, val masked: Boolean, val payload: ByteArray)

/** The server side of one connection, at byte level. */
class RawPeerSession(val socket: Socket, private val input: InputStream, private val out: OutputStream) {
    fun send(opcode: Int, payload: ByteArray, fin: Boolean = true, mask: Boolean = false, rsv: Int = 0) {
        val head = ByteBuffer.allocate(14)
        head.put(((if (fin) 0x80 else 0) or (rsv shl 4) or opcode).toByte())
        val maskBit = if (mask) 0x80 else 0
        when {
            payload.size < 126 -> head.put((maskBit or payload.size).toByte())
            payload.size <= 0xffff -> head.put((maskBit or 126).toByte()).putShort(payload.size.toShort())
            else -> head.put((maskBit or 127).toByte()).putLong(payload.size.toLong())
        }
        val key = byteArrayOf(1, 2, 3, 4)
        if (mask) head.put(key)
        val body = if (mask) ByteArray(payload.size) { (payload[it].toInt() xor key[it and 3].toInt()).toByte() } else payload
        out.write(head.array(), 0, head.position())
        out.write(body)
        out.flush()
    }

    fun sendRaw(bytes: ByteArray) {
        out.write(bytes)
        out.flush()
    }

    fun readClientFrame(): ClientFrame {
        val b0 = readByte()
        val b1 = readByte()
        var length = (b1 and 0x7f).toLong()
        if (length == 126L) length = ((readByte() shl 8) or readByte()).toLong()
        if (length == 127L) length = (0 until 8).fold(0L) { acc, _ -> (acc shl 8) or readByte().toLong() }
        val masked = b1 and 0x80 != 0
        val key = if (masked) ByteArray(4) { readByte().toByte() } else ByteArray(4)
        val payload = ByteArray(length.toInt()) { i -> (readByte() xor key[i and 3].toInt()).toByte() }
        return ClientFrame(b0 and 0x80 != 0, b0 and 0x0f, masked, payload)
    }

    /** Blocks until the client closes the connection. */
    fun awaitEof() {
        runCatching { while (input.read() != -1) Unit }
    }

    private fun readByte(): Int = input.read().also { if (it < 0) throw EOFException() }
}

/**
 * One-connection WebSocket server on loopback, at byte level. It reads the upgrade request,
 * answers with [response] (given the client's key) and runs [script]. Pass an `SSLServerSocket`
 * as [server] to serve TLS. [finished] completes with the script's error, or `null`.
 */
class RawWebSocketPeer(
    private val server: ServerSocket = ServerSocket(0, 1, InetAddress.getLoopbackAddress()),
    private val response: (String) -> String = { upgradeResponse(it) },
    private val script: RawPeerSession.() -> Unit = {},
) : AutoCloseable {
    val port: Int get() = server.localPort
    val requestLines = CopyOnWriteArrayList<String>()
    val finished = CompletableFuture<Throwable?>()

    @Volatile
    var tlsProtocol: String? = null

    init {
        thread(isDaemon = true) {
            val error = runCatching {
                server.accept().use { socket ->
                    if (socket is SSLSocket) {
                        socket.startHandshake()
                        tlsProtocol = socket.session.protocol
                    }
                    val input = socket.getInputStream()
                    var key = ""
                    while (true) {
                        val line = readLine(input)
                        if (line.isEmpty()) break
                        requestLines.add(line)
                        if (line.startsWith("Sec-WebSocket-Key:", ignoreCase = true)) key = line.substringAfter(':').trim()
                    }
                    val out = socket.getOutputStream()
                    out.write(response(key).toByteArray(Charsets.ISO_8859_1))
                    out.flush()
                    RawPeerSession(socket, input, out).script()
                }
            }.exceptionOrNull()
            finished.complete(error)
        }
    }

    private fun readLine(input: InputStream): String {
        val line = StringBuilder()
        while (true) {
            val b = input.read()
            if (b < 0) throw EOFException()
            if (b == '\n'.code) return line.toString().removeSuffix("\r")
            line.append(b.toChar())
        }
    }

    override fun close() = server.close()
}
