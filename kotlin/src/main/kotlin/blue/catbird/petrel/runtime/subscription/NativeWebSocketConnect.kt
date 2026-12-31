@file:OptIn(blue.catbird.petrel.network.InternalPetrelApi::class)

package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.network.PublicNetworkDns
import okhttp3.Dns
import java.io.BufferedInputStream
import java.io.IOException
import java.io.InputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.Socket
import java.net.URI
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory

/** How the built-in socket reaches a host. Tests inject the resolver and the TLS socket factory. */
internal data class NativeSocketConfig(
    /** Permit a loopback host (local development and tests). */
    val allowLoopback: Boolean = false,
    /** Permit private-network hosts and use [resolver] without the public-address check. */
    val allowPrivateNetworks: Boolean = false,
    val resolver: Dns = Dns.SYSTEM,
    /** `null` = the platform default (`SSLSocketFactory.getDefault()`). */
    val sslSocketFactory: SSLSocketFactory? = null,
    val connectTimeoutMillis: Int = 10_000,
    /** Bounds the TLS handshake and the HTTP upgrade together. */
    val handshakeTimeoutMillis: Int = 10_000,
    val pingIntervalMillis: Long = 30_000,
)

/** An upgraded connection: the socket plus the buffered stream the upgrade response was read from. */
internal class UpgradedConnection(val socket: Socket, val input: InputStream)

internal const val WEBSOCKET_USER_AGENT = "Petrel-Kotlin"
private const val WEBSOCKET_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
private const val MAX_RESPONSE_LINE_BYTES = 8 * 1024
private const val MAX_RESPONSE_HEADERS = 64

/**
 * Connects and upgrades [url] (blocking). The host is resolved once through the vetted resolver
 * ([PublicNetworkDns] unless private networks are allowed); each answer is tried in order and the
 * name is never looked up again. The connection is direct (no proxy). `wss` runs TLS over the
 * connected socket with hostname verification and SNI for the URL's host.
 */
internal fun connectNativeWebSocket(
    url: String,
    config: NativeSocketConfig,
    onSocket: (Socket) -> Unit,
): UpgradedConnection {
    validateWebSocketUrl(url, config.allowLoopback, config.allowPrivateNetworks)
    val uri = URI(url)
    val secure = uri.scheme.equals("wss", ignoreCase = true)
    val host = uri.host.removePrefix("[").removeSuffix("]")
    val port = if (uri.port > 0) uri.port else if (secure) 443 else 80

    val plain = connectToVettedAddress(host, port, config, onSocket)
    try {
        plain.soTimeout = config.handshakeTimeoutMillis
        val socket = if (secure) startTls(plain, host, port, config) else plain
        onSocket(socket)
        val input = BufferedInputStream(socket.getInputStream(), 64 * 1024)
        upgrade(socket, input, uri, host, port, secure)
        socket.soTimeout = 0
        return UpgradedConnection(socket, input)
    } catch (error: Throwable) {
        runCatching { plain.close() }
        throw error
    }
}

private fun connectToVettedAddress(host: String, port: Int, config: NativeSocketConfig, onSocket: (Socket) -> Unit): Socket {
    val resolver = if (config.allowPrivateNetworks) config.resolver else PublicNetworkDns(config.allowLoopback, config.resolver)
    // IPv4 first: a host with broken IPv6 routing otherwise costs a connect timeout per attempt.
    val addresses: List<InetAddress> = resolver.lookup(host).sortedBy { it.address.size }
    var failure: IOException? = null
    for (address in addresses) {
        val socket = Socket(Proxy.NO_PROXY)
        onSocket(socket)
        try {
            socket.connect(InetSocketAddress(address, port), config.connectTimeoutMillis)
            return socket
        } catch (error: IOException) {
            runCatching { socket.close() }
            failure?.let(error::addSuppressed)
            failure = error
        }
    }
    throw failure ?: IOException("No address to connect to for $host")
}

private fun startTls(plain: Socket, host: String, port: Int, config: NativeSocketConfig): SSLSocket {
    val factory = config.sslSocketFactory ?: (SSLSocketFactory.getDefault() as SSLSocketFactory)
    val tls = factory.createSocket(plain, host, port, true) as SSLSocket
    val parameters = tls.sslParameters
    parameters.endpointIdentificationAlgorithm = "HTTPS"
    if (!isIpLiteral(host)) parameters.serverNames = listOf(SNIHostName(host))
    tls.sslParameters = parameters
    tls.startHandshake()
    return tls
}

private fun isIpLiteral(host: String): Boolean =
    host.contains(':') || host.all { it.isDigit() || it == '.' }

private fun upgrade(socket: Socket, input: InputStream, uri: URI, host: String, port: Int, secure: Boolean) {
    val key = newWebSocketKey()
    val path = (uri.rawPath?.takeIf { it.isNotEmpty() } ?: "/") + (uri.rawQuery?.let { "?$it" } ?: "")
    val hostName = if (host.contains(':')) "[$host]" else host
    val hostHeader = if (port == (if (secure) 443 else 80)) hostName else "$hostName:$port"
    val request = "GET $path HTTP/1.1\r\n" +
        "Host: $hostHeader\r\n" +
        "Upgrade: websocket\r\n" +
        "Connection: Upgrade\r\n" +
        "Sec-WebSocket-Key: $key\r\n" +
        "Sec-WebSocket-Version: 13\r\n" +
        "User-Agent: $WEBSOCKET_USER_AGENT\r\n\r\n"
    socket.getOutputStream().apply {
        write(request.toByteArray(Charsets.ISO_8859_1))
        flush()
    }

    val statusLine = readResponseLine(input)
    val status = Regex("^HTTP/1\\.[01] (\\d{3})(?: .*)?$").find(statusLine)?.groupValues?.get(1)?.toInt()
        ?: throw WebSocketHandshakeException("Malformed upgrade status line")
    val headers = mutableListOf<Pair<String, String>>()
    while (true) {
        val line = readResponseLine(input)
        if (line.isEmpty()) break
        if (headers.size >= MAX_RESPONSE_HEADERS) {
            throw WebSocketHandshakeException("Upgrade response has more than $MAX_RESPONSE_HEADERS headers", status)
        }
        val colon = line.indexOf(':')
        if (colon <= 0) throw WebSocketHandshakeException("Malformed upgrade response header", status)
        headers += line.substring(0, colon).trim().lowercase() to line.substring(colon + 1).trim()
    }
    checkUpgradeResponse(status, key) { name -> headers.filter { it.first == name }.map { it.second } }
}

/** A fresh `Sec-WebSocket-Key`: 16 random bytes, base64. */
internal fun newWebSocketKey(): String =
    Base64.getEncoder().encodeToString(ByteArray(16).also(SecureRandom()::nextBytes))

/**
 * Checks an upgrade response for a request that offered no extension and no subprotocol.
 * [values] returns every value of a header, by lower-case name.
 */
internal fun checkUpgradeResponse(status: Int, key: String, values: (String) -> List<String>) {
    if (status != 101) throw WebSocketHandshakeException("WebSocket upgrade refused with HTTP $status", status)
    if (values("upgrade").none { it.equals("websocket", ignoreCase = true) }) {
        throw WebSocketHandshakeException("Upgrade response lacks 'Upgrade: websocket'", status)
    }
    if (values("connection").flatMap { it.split(',') }.none { it.trim().equals("upgrade", ignoreCase = true) }) {
        throw WebSocketHandshakeException("Upgrade response lacks 'Connection: Upgrade'", status)
    }
    val expected = Base64.getEncoder().encodeToString(
        MessageDigest.getInstance("SHA-1").digest((key + WEBSOCKET_GUID).toByteArray(Charsets.ISO_8859_1)),
    )
    if (values("sec-websocket-accept") != listOf(expected)) {
        throw WebSocketHandshakeException("Upgrade response has a wrong Sec-WebSocket-Accept", status)
    }
    // Nothing was offered, so the server may not select an extension or a subprotocol.
    if (values("sec-websocket-extensions").isNotEmpty()) {
        throw WebSocketHandshakeException("Server selected an extension the client did not offer", status)
    }
    if (values("sec-websocket-protocol").isNotEmpty()) {
        throw WebSocketHandshakeException("Server selected a subprotocol the client did not offer", status)
    }
}

/** Reads one CRLF- (or LF-) terminated line of at most [MAX_RESPONSE_LINE_BYTES] bytes. */
private fun readResponseLine(input: InputStream): String {
    val line = StringBuilder()
    while (true) {
        val b = input.read()
        if (b < 0) throw WebSocketHandshakeException("Connection closed during the WebSocket upgrade")
        if (b == '\n'.code) return line.toString().removeSuffix("\r")
        if (line.length >= MAX_RESPONSE_LINE_BYTES) {
            throw WebSocketHandshakeException("Upgrade response line exceeds $MAX_RESPONSE_LINE_BYTES bytes")
        }
        line.append(b.toChar())
    }
}
