@file:OptIn(blue.catbird.petrel.network.InternalPetrelApi::class)

package blue.catbird.petrel.auth.oauth

import blue.catbird.petrel.auth.OAuthConfig
import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.generated.getSession
import blue.catbird.petrel.network.PublicNetworkHttpClient
import blue.catbird.petrel.oauth.server.JdkOAuthLoopbackServer
import com.sun.net.httpserver.HttpServer
import java.net.InetSocketAddress
import java.net.URI
import java.net.URLEncoder
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.nio.charset.StandardCharsets.UTF_8
import java.time.Duration
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking
import org.junit.jupiter.api.Assumptions.assumeTrue

/** Public-client flows run over TCP. Each server exposes the same development account. */
class CrossSdkOAuthClientTest {
    @Test
    fun kotlinServer() {
        JdkOAuthLoopbackServer.start().use { verifyServer(it.origin) }
    }

    @Test
    fun swiftServer() = verifyExternalServer("PETREL_SWIFT_OAUTH_ORIGIN")

    @Test
    fun rustServer() = verifyExternalServer("PETREL_RUST_OAUTH_ORIGIN")

    private fun verifyExternalServer(variable: String) {
        val origin = System.getenv(variable)
        assumeTrue(origin != null, "Set $variable to a running development server")
        val target = URI(requireNotNull(origin))
        require(target.scheme == "http" && target.host == "127.0.0.1" && target.port in 1..65535 &&
            target.rawUserInfo == null && target.rawPath == "" && target.rawQuery == null && target.rawFragment == null)
        verifyServer(origin)
    }

    private fun verifyServer(origin: String) = runBlocking {
        val did = JdkOAuthLoopbackServer.DEMO_DID
        val lookups = AtomicInteger()
        val plc = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        plc.createContext("/$did") { exchange ->
            exchange.use {
                val document = """{"id":"$did","service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"$origin"}]}"""
                val bytes = document.toByteArray(UTF_8)
                exchange.responseHeaders.set("Content-Type", "application/did+ld+json")
                exchange.sendResponseHeaders(200, bytes.size.toLong())
                exchange.responseBody.use { it.write(bytes) }
                lookups.incrementAndGet()
            }
        }
        plc.start()
        val transport = PublicNetworkHttpClient.create(allowDevelopmentLoopback = true)
        val client = ATProtoClient()
        try {
            val service = client.configureDirectOAuth(
                OAuthConfig.loopback(port = 53124),
                identityResolver = DefaultHttpOAuthIdentityResolver(
                    transport, "http://127.0.0.1:${plc.address.port}", allowLoopback = true,
                ),
            )
            val authorization = client.startOAuthFlow(origin)
            val callback = approve(origin, authorization)
            val result = client.handleOAuthCallback(callback)
            assertEquals(did, result.first)
            assertEquals(origin, result.third)
            assertTrue(lookups.get() > 0, "Callback identity must resolve through the PLC fixture")

            suspend fun getSessionDid(): String {
                val response = client.com.atproto.server.getSession()
                assertEquals(200, response.responseCode, response.errorBody)
                return assertNotNull(response.data).did.value
            }
            assertEquals(did, getSessionDid())
            assertTrue(assertNotNull(client.refreshOAuthToken(forceRefresh = true)).didRefresh)
            assertEquals(did, getSessionDid())
            assertTrue(service.oauthClient.revokeSession(did), "Upstream revocation")
            assertFailsWith<OAuthException.InvalidGrant> { client.refreshOAuthToken(forceRefresh = true) }
            service.logout()
        } finally {
            client.close()
            transport.close()
            plc.stop(0)
        }
    }

    /** Exercise the development servers' HTML forms without launching a graphical browser. */
    private fun approve(origin: String, authorization: String): String {
        val browser = HttpClient.newBuilder()
            .version(HttpClient.Version.HTTP_1_1)
            .connectTimeout(Duration.ofSeconds(5))
            .build()
        val cookies = mutableMapOf<String, String>()
        fun request(url: String, fields: Map<String, String>? = null): HttpResponse<String> {
            val builder = HttpRequest.newBuilder(URI(url)).timeout(Duration.ofSeconds(10))
            if (cookies.isNotEmpty()) builder.header("Cookie", cookies.entries.joinToString("; ") { "${it.key}=${it.value}" })
            if (fields != null) {
                val body = fields.entries.joinToString("&") { (key, value) ->
                    "${URLEncoder.encode(key, UTF_8)}=${URLEncoder.encode(value, UTF_8)}"
                }
                builder.header("Origin", origin).header("Content-Type", "application/x-www-form-urlencoded")
                    .POST(HttpRequest.BodyPublishers.ofString(body))
            }
            val response = browser.send(builder.build(), HttpResponse.BodyHandlers.ofString())
            for (cookie in response.headers().allValues("Set-Cookie")) {
                val pair = cookie.substringBefore(';')
                cookies[pair.substringBefore('=')] = pair.substringAfter('=')
            }
            return response
        }

        fun hidden(page: HttpResponse<String>, name: String): String {
            assertEquals(200, page.statusCode())
            return assertNotNull(Regex("""name="$name" value="([^"]+)"""").find(page.body()), "Missing $name").groupValues[1]
        }

        val page = request(authorization)
        val signIn = mapOf("identifier" to "demo.test", "password" to "petrel-demo")
        val result = if ("name=\"flow_id\"" in page.body()) {
            request("$origin/oauth/authorize", signIn + mapOf(
                "flow_id" to hidden(page, "flow_id"), "csrf_token" to hidden(page, "csrf_token"), "decision" to "approve",
            ))
        } else {
            val consent = request("$origin/oauth/authorize/sign-in", signIn + ("csrf" to hidden(page, "csrf")))
            request("$origin/oauth/authorize/consent", mapOf("csrf" to hidden(consent, "csrf"), "decision" to "approve"))
        }
        assertEquals(303, result.statusCode())
        return result.headers().firstValue("Location").orElseThrow()
    }
}
