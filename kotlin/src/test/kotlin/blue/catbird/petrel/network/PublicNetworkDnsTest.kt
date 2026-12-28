@file:OptIn(blue.catbird.petrel.network.InternalPetrelApi::class)

package blue.catbird.petrel.network

import com.sun.net.httpserver.HttpServer
import io.ktor.client.engine.okhttp.OkHttpEngine
import io.ktor.client.request.get
import kotlinx.coroutines.test.runTest
import okhttp3.Dns
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.UnknownHostException
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

class PublicNetworkDnsTest {
    private val publicAddress = InetAddress.getByAddress(byteArrayOf(8, 8, 8, 8))
    private val privateAddress = InetAddress.getByAddress(byteArrayOf(10, 1, 2, 3))
    private val loopback = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1))

    private fun dns(vararg addresses: InetAddress, development: Boolean = false) =
        PublicNetworkDns(development, object : Dns {
            override fun lookup(hostname: String) = addresses.toList()
        })

    @Test
    fun returnsCheckedPublicAddressesAndRejectsMixedAnswers() {
        assertEquals(listOf(publicAddress), dns(publicAddress).lookup("example.com"))
        assertFailsWith<UnknownHostException> { dns(publicAddress, privateAddress).lookup("example.com") }
        assertFailsWith<UnknownHostException> { dns().lookup("example.com") }
    }

    @Test
    fun specialUseRangesAreExcludedForLiteralsAndDns() {
        val special = listOf(
            "192.0.0.1", "192.0.2.1", "192.88.99.1", "198.19.0.1", "198.51.100.1", "203.0.113.1",
            "100::1", "2001::1", "2001:100::1", "2001:db8::1", "2002::1", "3fff:aaa::1", "ff02::1",
        )
        for (literal in special) {
            assertTrue(SsrfHostPolicy.isBlockedTargetHost(literal, false), literal)
            assertFailsWith<UnknownHostException> { dns(InetAddress.getByName(literal)).lookup("example.com") }
        }
        // Only standard dotted decimal and unscoped IPv6 are accepted as address literals.
        for (literal in listOf("8.8.8", "008.8.8.8", "8.8.8.8.", "2001:4860::1%zone")) {
            assertTrue(SsrfHostPolicy.isBlockedTargetHost(literal, false), literal)
        }
        val publicV6 = InetAddress.getByName("2001:4860:4860::8888")
        assertEquals(listOf(publicV6), dns(publicV6).lookup("example.com"))
    }

    @Test
    fun developmentLoopbackRequiresBothExplicitOptInAndLocalName() {
        assertFailsWith<UnknownHostException> { dns(loopback).lookup("localhost") }
        assertFailsWith<UnknownHostException> { dns(loopback, development = true).lookup("example.com") }
        assertEquals(listOf(loopback), dns(loopback, development = true).lookup("localhost"))
    }

    @Test
    fun sharedFactoryUsesOkHttpAndBlocksLiteralAndDnsResolvedPrivateTargets() = runTest {
        val blockedTargets = listOf(
            InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)),
            InetAddress.getByAddress(byteArrayOf(10, 0, 0, 1)),
            InetAddress.getByAddress(byteArrayOf(100, 64, 0, 1)),
            InetAddress.getByAddress(byteArrayOf(169.toByte(), 254.toByte(), 169.toByte(), 254.toByte())),
        )
        for (ip in blockedTargets) {
            val client = PublicNetworkHttpClient.create(
                allowDevelopmentLoopback = false,
                allowPrivateNetworks = false,
                dnsResolver = object : Dns {
                    override fun lookup(hostname: String): List<InetAddress> = listOf(ip)
                },
            )
            try {
                assertTrue(client.engine is OkHttpEngine, "Factory must use OkHttpEngine")
                assertFailsWith<IOException>("DNS answer $ip must be rejected") {
                    client.get("https://rebind.example/resource")
                }
            } finally {
                client.close()
            }
        }

        val literalClient = PublicNetworkHttpClient.create(allowDevelopmentLoopback = false)
        try {
            for (url in listOf(
                "https://127.0.0.1/test",
                "https://10.0.0.1/test",
                "https://169.254.169.254/latest/meta-data",
                "https://100.64.0.1/test",
            )) {
                assertFailsWith<IOException>("Literal target $url must be rejected") {
                    literalClient.get(url)
                }
            }
        } finally {
            literalClient.close()
        }
    }

    @Test
    fun sharedFactoryDisablesRedirectsByDefaultAndAllowsLoopbackWhenOptedIn() = runTest {
        val redirectHits = AtomicInteger(0)
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        try {
            server.createContext("/start") { exchange ->
                exchange.responseHeaders.add("Location", "http://127.0.0.1:${server.address.port}/target")
                exchange.sendResponseHeaders(302, -1)
                exchange.close()
            }
            server.createContext("/target") { exchange ->
                redirectHits.incrementAndGet()
                val body = "ok".encodeToByteArray()
                exchange.sendResponseHeaders(200, body.size.toLong())
                exchange.responseBody.use { it.write(body) }
            }
            server.start()

            val noRedirectClient = PublicNetworkHttpClient.create(allowDevelopmentLoopback = true)
            try {
                val resp = noRedirectClient.get("http://127.0.0.1:${server.address.port}/start")
                assertEquals(302, resp.status.value)
                assertEquals(0, redirectHits.get(), "Default factory must not follow redirects")
            } finally {
                noRedirectClient.close()
            }

            val followClient = PublicNetworkHttpClient.create(
                allowDevelopmentLoopback = true,
                followRedirects = true,
            )
            try {
                val resp = followClient.get("http://127.0.0.1:${server.address.port}/start")
                assertEquals(200, resp.status.value)
                assertEquals(1, redirectHits.get(), "followRedirects=true should follow Ktor-level redirects")
            } finally {
                followClient.close()
            }
        } finally {
            server.stop(0)
        }
    }
}
