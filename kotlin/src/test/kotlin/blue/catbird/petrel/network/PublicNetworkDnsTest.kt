package blue.catbird.petrel.network

import okhttp3.Dns
import java.net.InetAddress
import java.net.UnknownHostException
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
}
