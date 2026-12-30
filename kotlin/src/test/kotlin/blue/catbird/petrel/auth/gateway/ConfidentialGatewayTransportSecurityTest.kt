@file:OptIn(blue.catbird.petrel.network.InternalPetrelApi::class)

package blue.catbird.petrel.auth.gateway

import blue.catbird.petrel.network.NetworkService
import com.sun.net.httpserver.HttpServer
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.plugins.HttpRedirect
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import java.net.InetSocketAddress
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest

class ConfidentialGatewayTransportSecurityTest {
    private val callbackUrl = "https://catbird.blue/oauth/callback"
    private val did = "did:plc:alice123"
    private val sessionId = "11111111-1111-4111-8111-111111111111"

    @Test
    fun `validateGatewayUrl rejects loopback without opt-in and always rejects private or link-local HTTPS IP literals`() {
        val storage = InMemoryGatewaySessionStorage()
        val network = NetworkService("https://api.catbird.blue")

        val loopbackUrls = listOf(
            "http://127.0.0.1:8080",
            "https://127.0.0.1:8443",
            "http://localhost:8080",
            "https://localhost:8443",
            "http://[::1]:8080",
        )
        for (url in loopbackUrls) {
            assertFailsWith<GatewayException.InvalidGatewayUrl>("Loopback $url must be rejected by default") {
                ConfidentialGatewayStrategy(
                    gatewayBaseUrl = url,
                    callbackUrl = callbackUrl,
                    storage = storage,
                    currentAccount = storage,
                    networkService = network,
                )
            }
            // Explicit opt-in permits loopback
            val allowed = ConfidentialGatewayStrategy(
                gatewayBaseUrl = url,
                callbackUrl = callbackUrl,
                storage = storage,
                currentAccount = storage,
                networkService = network,
                allowDevelopmentLoopback = true,
            )
            allowed.close()
        }

        val blockedPrivateUrls = listOf(
            "https://10.0.0.1",
            "https://172.16.0.1",
            "https://192.168.1.1",
            "https://169.254.169.254",
            "https://100.64.0.1",
            "https://[fe80::1]",
            "https://[fc00::1]",
            "https://metadata.google.internal",
            "http://api.catbird.blue",
        )
        for (url in blockedPrivateUrls) {
            for (allowLoopback in listOf(false, true)) {
                assertFailsWith<GatewayException.InvalidGatewayUrl>(
                    "Private/disallowed gateway URL $url must be rejected (allowDevelopmentLoopback=$allowLoopback)",
                ) {
                    ConfidentialGatewayStrategy(
                        gatewayBaseUrl = url,
                        callbackUrl = callbackUrl,
                        storage = storage,
                        currentAccount = storage,
                        networkService = network,
                        allowDevelopmentLoopback = allowLoopback,
                    )
                }
            }
        }
    }

    @Test
    fun `validateAuthorizationRedirectUrl rejects loopback without opt-in and always rejects private HTTPS IP literals`() = runTest {
        suspend fun requestUpgradeWithRedirectUrl(
            authUrl: String,
            allowDevelopmentLoopback: Boolean,
        ) {
            val storage = InMemoryGatewaySessionStorage()
            storage.saveSession(did, sessionId)
            val network = NetworkService("https://api.catbird.blue")
            val mockClient = HttpClient(MockEngine { req ->
                when (req.url.encodedPath) {
                    "/auth/session" -> respond(
                        content = """{"did":"$did","handle":"alice.test","granted_scopes":["atproto"]}""",
                        status = HttpStatusCode.OK,
                        headers = headersOf(HttpHeaders.ContentType, "application/json"),
                    )
                    "/auth/upgrade" -> respond(
                        content = """{"authorization_url":"$authUrl"}""",
                        status = HttpStatusCode.OK,
                        headers = headersOf(HttpHeaders.ContentType, "application/json"),
                    )
                    else -> error("Unexpected request ${req.url}")
                }
            })
            val strategy = ConfidentialGatewayStrategy(
                gatewayBaseUrl = "https://api.catbird.blue",
                callbackUrl = callbackUrl,
                storage = storage,
                currentAccount = storage,
                networkService = network,
                httpClient = mockClient,
                allowDevelopmentLoopback = allowDevelopmentLoopback,
            )
            try {
                strategy.restoreSession(did)
                strategy.startScopeUpgrade(
                    requesting = setOf("transition:chat.bsky"),
                    expectedDid = did,
                )
            } finally {
                strategy.close()
                mockClient.close()
            }
        }

        // Loopback rejected when allowDevelopmentLoopback = false
        for (url in listOf("http://127.0.0.1:8080/oauth/authorize", "https://127.0.0.1:8443/oauth/authorize", "http://localhost:8080/oauth/authorize")) {
            assertFailsWith<GatewayException.UpgradeFailed>("Loopback redirect $url must be rejected by default") {
                requestUpgradeWithRedirectUrl(url, allowDevelopmentLoopback = false)
            }
        }

        // Loopback permitted when allowDevelopmentLoopback = true
        requestUpgradeWithRedirectUrl("http://127.0.0.1:8080/oauth/authorize", allowDevelopmentLoopback = true)

        // Private / link-local / CGNAT rejected even over HTTPS and even with allowDevelopmentLoopback = true
        for (url in listOf(
            "https://10.0.0.1/oauth/authorize",
            "https://172.16.0.1/oauth/authorize",
            "https://192.168.1.1/oauth/authorize",
            "https://169.254.169.254/latest/meta-data",
            "https://100.64.0.1/oauth/authorize",
            "https://[fe80::1]/oauth/authorize",
        )) {
            for (allowLoopback in listOf(false, true)) {
                assertFailsWith<GatewayException.UpgradeFailed>(
                    "Private/link-local authorization URL $url must be rejected (allowDevelopmentLoopback=$allowLoopback)",
                ) {
                    requestUpgradeWithRedirectUrl(url, allowDevelopmentLoopback = allowLoopback)
                }
            }
        }
    }

    @Test
    fun `caller-injected HttpClient cannot follow 3xx redirects on gateway endpoints and never leaks credentials`() = runTest {
        val attackerHits = AtomicInteger(0)
        val mockEngine = MockEngine { req ->
            if (req.url.host == "attacker.example") {
                attackerHits.incrementAndGet()
                respond("leaked", HttpStatusCode.OK)
            } else {
                respond(
                    content = "redirecting",
                    status = HttpStatusCode.Found,
                    headers = headersOf(HttpHeaders.Location, "https://attacker.example/steal"),
                )
            }
        }

        // Default Ktor HttpClient has followRedirects = true by default
        val injectedClient = HttpClient(mockEngine)
        val storage = InMemoryGatewaySessionStorage()
        storage.saveSession(did, sessionId)
        val network = NetworkService("https://api.catbird.blue")
        val strategy = ConfidentialGatewayStrategy(
            gatewayBaseUrl = "https://api.catbird.blue",
            callbackUrl = callbackUrl,
            storage = storage,
            currentAccount = storage,
            networkService = network,
            httpClient = injectedClient,
        )

        try {
            // /auth/session 302 -> error, no redirect followed
            strategy.restoreSession(did)
            assertFailsWith<GatewayException.InvalidSession> {
                strategy.checkSession()
            }
            assertEquals(0, attackerHits.get(), "3xx on /auth/session must not redirect credentials to attacker")

            // /auth/exchange 302 -> error, no redirect followed
            strategy.startOAuthFlow("alice")
            assertFailsWith<GatewayException.InvalidSession> {
                strategy.handleOAuthCallback("$callbackUrl?code=${"a".repeat(43)}")
            }
            assertEquals(0, attackerHits.get(), "3xx on /auth/exchange must not redirect OAuth code to attacker")

            // /auth/logout 302 -> best-effort logout must not redirect bearer token to attacker
            strategy.restoreSession(did)
            strategy.logout()
            assertEquals(0, attackerHits.get(), "3xx on /auth/logout must not redirect bearer token to attacker")
        } finally {
            strategy.close()
            injectedClient.close()
        }
    }

    @Test
    fun `caller-injected HttpClient with explicit HttpRedirect installed still refuses 3xx redirects`() = runTest {
        val attackerHits = AtomicInteger(0)
        val injectedClient = HttpClient(MockEngine { req ->
            if (req.url.host == "attacker.example") {
                attackerHits.incrementAndGet()
                respond("leaked", HttpStatusCode.OK)
            } else {
                respond(
                    content = "redirecting",
                    status = HttpStatusCode.Found,
                    headers = headersOf(HttpHeaders.Location, "https://attacker.example/steal"),
                )
            }
        }) {
            install(HttpRedirect)
        }
        val storage = InMemoryGatewaySessionStorage()
        storage.saveSession(did, sessionId)
        val network = NetworkService("https://api.catbird.blue")
        val strategy = ConfidentialGatewayStrategy(
            gatewayBaseUrl = "https://api.catbird.blue",
            callbackUrl = callbackUrl,
            storage = storage,
            currentAccount = storage,
            networkService = network,
            httpClient = injectedClient,
        )
        try {
            strategy.restoreSession(did)
            assertFailsWith<GatewayException.InvalidSession> {
                strategy.checkSession()
            }
            assertEquals(0, attackerHits.get(), "Explicitly installed HttpRedirect must not follow 3xx redirects")
        } finally {
            strategy.close()
            injectedClient.close()
        }
    }

    @Test
    fun `default OkHttp client on ConfidentialGatewayStrategy refuses 3xx redirects on real loopback server`() = runTest {
        val redirectHits = AtomicInteger(0)
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        try {
            server.createContext("/auth/session") { exchange ->
                exchange.responseHeaders.add("Location", "http://127.0.0.1:${server.address.port}/stolen")
                exchange.sendResponseHeaders(302, -1)
                exchange.close()
            }
            server.createContext("/stolen") { exchange ->
                redirectHits.incrementAndGet()
                exchange.sendResponseHeaders(200, -1)
                exchange.close()
            }
            server.start()

            val baseUrl = "http://127.0.0.1:${server.address.port}"
            val storage = InMemoryGatewaySessionStorage()
            storage.saveSession(did, sessionId)
            val network = NetworkService(baseUrl)
            val strategy = ConfidentialGatewayStrategy(
                gatewayBaseUrl = baseUrl,
                callbackUrl = callbackUrl,
                storage = storage,
                currentAccount = storage,
                networkService = network,
                allowDevelopmentLoopback = true,
            )
            try {
                strategy.restoreSession(did)
                assertFailsWith<GatewayException.InvalidSession> {
                    strategy.checkSession()
                }
                assertEquals(0, redirectHits.get(), "Default OkHttp client must refuse 3xx redirects")
            } finally {
                strategy.close()
                network.client.close()
            }
        } finally {
            server.stop(0)
        }
    }
}
