package blue.catbird.petrel.runtime.subscription

import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import okhttp3.Dns
import java.io.File
import java.net.Inet6Address
import java.net.InetAddress
import java.net.ServerSocket
import java.net.UnknownHostException
import java.nio.file.Files
import java.security.KeyStore
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLException
import javax.net.ssl.TrustManagerFactory
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertNull

/** Address vetting, address fallback and TLS of the built-in client, over real sockets. */
class NativeWebSocketTransportTest {
    private fun connect(url: String, config: NativeSocketConfig, block: suspend (StreamSocket) -> Unit): Unit = runBlocking {
        withTimeout(15_000) { withStreamSocket(url, null, config, 1_000, ::subscriptionFrameTooBig, block = block) }
    }

    private fun recordingResolver(lookups: MutableList<String>, vararg addresses: InetAddress) =
        Dns { host -> lookups.add(host); addresses.toList() }

    @Test
    fun hostnameThatRebindsToLoopbackIsRefusedAfterOneLookup() {
        val lookups = CopyOnWriteArrayList<String>()
        val config = NativeSocketConfig(resolver = recordingResolver(lookups, InetAddress.getByAddress("relay.example.com", byteArrayOf(127, 0, 0, 1))))
        assertFailsWith<UnknownHostException> { connect("wss://relay.example.com/xrpc/x", config) {} }
        assertEquals(listOf("relay.example.com"), lookups.toList())
    }

    @Test
    fun laterAddressIsTriedWhenTheFirstRefuses() {
        // The peer listens on IPv6 loopback only, so the IPv4 answer (dialled first) is refused.
        val v6 = InetAddress.getByName("::1") as Inet6Address
        RawWebSocketPeer(server = ServerSocket(0, 1, v6), script = { send(0x2, byteArrayOf(9)); awaitEof() }).use { peer ->
            val lookups = CopyOnWriteArrayList<String>()
            val resolver = recordingResolver(lookups, InetAddress.getByAddress("localhost", byteArrayOf(127, 0, 0, 1)), v6)
            connect("ws://localhost:${peer.port}/xrpc/x", NativeSocketConfig(allowLoopback = true, resolver = resolver)) { socket ->
                assertContentEquals(byteArrayOf(9), assertIs<SocketMessage.Binary>(socket.receive()).data)
            }
            assertEquals(listOf("localhost"), lookups.toList())
        }
    }

    @Test
    fun tlsToTheCertifiedHostnameSucceedsWithTls13() {
        tlsPeer().use { peer ->
            connect("wss://localhost:${peer.port}/xrpc/x", tlsConfig(trusting = true, allowPrivate = false)) { socket ->
                assertContentEquals(byteArrayOf(42), assertIs<SocketMessage.Binary>(socket.receive()).data)
            }
            assertNull(peer.finished.get(5, TimeUnit.SECONDS))
            assertEquals("TLSv1.3", peer.tlsProtocol)
        }
    }

    @Test
    fun tlsToAnotherHostnameOnTheSameAddressFailsVerification() {
        tlsPeer().use { peer ->
            assertFailsWith<SSLException> {
                connect("wss://other.example:${peer.port}/xrpc/x", tlsConfig(trusting = true, allowPrivate = true)) {}
            }
        }
    }

    @Test
    fun defaultTrustStoreRejectsTheSelfSignedCertificate() {
        tlsPeer().use { peer ->
            assertFailsWith<SSLException> {
                connect("wss://localhost:${peer.port}/xrpc/x", tlsConfig(trusting = false, allowPrivate = false)) {}
            }
        }
    }

    private fun tlsConfig(trusting: Boolean, allowPrivate: Boolean) = NativeSocketConfig(
        allowLoopback = true,
        allowPrivateNetworks = allowPrivate,
        resolver = { host -> listOf(InetAddress.getByAddress(host, byteArrayOf(127, 0, 0, 1))) },
        sslSocketFactory = if (trusting) clientContext.socketFactory else null,
    )

    private fun tlsPeer(): RawWebSocketPeer {
        val server = serverContext.serverSocketFactory.createServerSocket(0, 1, InetAddress.getLoopbackAddress())
        return RawWebSocketPeer(server = server, script = { send(0x2, byteArrayOf(42)); awaitEof() })
    }

    companion object {
        private const val PASSWORD = "petrel-test"

        /** A self-signed `CN=localhost` certificate with SAN `dns:localhost`, made by the JDK's keytool. */
        private val keyStore: KeyStore by lazy {
            val dir = Files.createTempDirectory("petrel-ws-tls").toFile().apply { deleteOnExit() }
            val file = File(dir, "server.p12").apply { deleteOnExit() }
            val keytool = File(System.getProperty("java.home"), "bin/keytool").path
            val process = ProcessBuilder(
                keytool, "-genkeypair", "-alias", "server", "-keyalg", "EC", "-groupname", "secp256r1",
                "-dname", "CN=localhost", "-ext", "SAN=dns:localhost", "-validity", "2",
                "-storetype", "PKCS12", "-keystore", file.path, "-storepass", PASSWORD, "-keypass", PASSWORD,
            ).redirectErrorStream(true).start()
            val output = process.inputStream.bufferedReader().readText()
            check(process.waitFor() == 0) { "keytool failed: $output" }
            KeyStore.getInstance("PKCS12").apply { file.inputStream().use { load(it, PASSWORD.toCharArray()) } }
        }

        private val serverContext: SSLContext by lazy {
            val kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply { init(keyStore, PASSWORD.toCharArray()) }
            SSLContext.getInstance("TLS").apply { init(kmf.keyManagers, null, null) }
        }

        private val clientContext: SSLContext by lazy {
            val trust = KeyStore.getInstance("PKCS12").apply {
                load(null)
                setCertificateEntry("server", keyStore.getCertificate("server"))
            }
            val tmf = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm()).apply { init(trust) }
            SSLContext.getInstance("TLS").apply { init(null, tmf.trustManagers, null) }
        }
    }
}
