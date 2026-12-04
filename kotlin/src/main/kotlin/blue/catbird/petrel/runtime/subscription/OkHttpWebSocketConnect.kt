package blue.catbird.petrel.runtime.subscription

import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okio.buffer

/**
 * Opens [url] as a WebSocket through the caller's [client] (blocking) and returns the upgraded
 * connection's raw streams, which [NativeWebSocket] then frames.
 *
 * OkHttp's own WebSocket reads each whole message into memory before delivering it, with no size
 * limit, and always offers `permessage-deflate`, so a hostile server can make it allocate without
 * bound. This path sends the upgrade as an ordinary HTTP/1.1 call instead: the caller's DNS, proxy,
 * TLS, certificate pinning, interceptors, connection pool and timeouts all apply, no extension is
 * offered (a server that selects one fails the handshake), and Petrel's reader refuses an oversized
 * message from its announced length before reading its body.
 *
 * [track] receives how to cancel what is open: the call while the upgrade is in flight, then the
 * upgraded connection.
 */
internal fun connectOkHttpWebSocket(
    client: OkHttpClient,
    url: String,
    track: (() -> Unit) -> Unit,
): WebSocketStreams {
    val key = newWebSocketKey()
    val builder = try {
        Request.Builder().url(url)
    } catch (error: IllegalArgumentException) {
        throw WebSocketHandshakeException("Invalid WebSocket URL", cause = error)
    }
    val request = builder
        .header("Upgrade", "websocket")
        .header("Connection", "Upgrade")
        .header("Sec-WebSocket-Key", key)
        .header("Sec-WebSocket-Version", "13")
        .build()
    // HTTP/1.1 only: an upgrade is not possible over HTTP/2, and ALPN would otherwise pick it.
    val call = client.newBuilder().protocols(listOf(Protocol.HTTP_1_1)).build().newCall(request)
    track(call::cancel)
    val response = call.execute()
    val socket = response.socket
    try {
        checkUpgradeResponse(response.code, key) { name -> response.headers(name) }
        if (socket == null) {
            throw WebSocketHandshakeException("OkHttp did not hand over the upgraded connection", response.code)
        }
    } catch (error: Throwable) {
        response.close()
        socket?.cancel()
        throw error
    }
    track {
        socket.cancel()
        call.cancel()
    }
    // The call's read timeout still governs the raw connection. A stream can be quiet for longer than
    // that, so it is cleared, as on the built-in socket; the client's pings keep the connection alive.
    socket.source.timeout().clearTimeout()
    return WebSocketStreams(socket.source.buffer().inputStream(), socket.sink.buffer().outputStream())
}
