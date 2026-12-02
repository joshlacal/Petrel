package blue.catbird.petrel.network

import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.plugins.logging.LogLevel
import io.ktor.client.plugins.logging.Logger
import io.ktor.client.plugins.logging.Logging
import io.ktor.client.request.header
import io.ktor.client.request.post
import io.ktor.client.request.setBody
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.contentType
import io.ktor.http.headersOf
import kotlinx.coroutines.runBlocking
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class NetworkLoggingRedactionTest {

    private fun buildClient(level: LogLevel, captured: MutableList<String>): HttpClient =
        HttpClient(MockEngine { request ->
            respond(
                content = """{"accessJwt":"secret-access-jwt","refreshJwt":"secret-refresh-jwt","handle":"alice.test"}""",
                status = HttpStatusCode.OK,
                headers = headersOf(
                    HttpHeaders.ContentType to listOf(ContentType.Application.Json.toString()),
                    HttpHeaders.SetCookie to listOf("session=super-secret-cookie"),
                ),
            )
        }) {
            install(Logging) {
                configureSafeHttpLogging(
                    config = this,
                    logLevel = level,
                    delegateLogger = object : Logger {
                        override fun log(message: String) {
                            captured.add(message)
                        }
                    },
                )
            }
        }

    @Test
    fun sanitizesAuthHeadersAndSuppressesAuthEndpointBodies() = runBlocking {
        val bodyLogs = CopyOnWriteArrayList<String>()
        buildClient(LogLevel.ALL, bodyLogs).use { client ->
            client.post("https://bsky.social/xrpc/com.atproto.server.createSession") {
                header(HttpHeaders.Authorization, "Bearer top-secret-bearer")
                header("DPoP", "secret-dpop-proof")
                header(HttpHeaders.Cookie, "sid=secret-cookie")
                header("X-API-Key", "secret-api-key")
                contentType(ContentType.Application.Json)
                setBody("""{"identifier":"alice.test","password":"hunter2-app-password"}""")
            }
            client.post("https://bsky.social/oauth/token") {
                contentType(ContentType.Application.FormUrlEncoded)
                setBody("grant_type=refresh_token&refresh_token=rt-secret-value")
            }
            client.post("https://bsky.social/xrpc/app.bsky.feed.getTimeline") {
                header(HttpHeaders.Authorization, "DPoP active-access-token")
                header("DPoP", "dpop-proof-jwt")
                contentType(ContentType.Application.Json)
                setBody("""{"note":"hello","password":"accidental-inline-secret"}""")
            }
        }

        val combinedBodyLogs = bodyLogs.joinToString("\n")
        assertFalse(combinedBodyLogs.contains("createSession"), "auth endpoint should be filtered when body logging is enabled")
        assertFalse(combinedBodyLogs.contains("/oauth/token"), "oauth token endpoint should be filtered when body logging is enabled")
        assertFalse(combinedBodyLogs.contains("hunter2-app-password"))
        assertFalse(combinedBodyLogs.contains("rt-secret-value"))
        assertFalse(combinedBodyLogs.contains("top-secret-bearer"))
        assertFalse(combinedBodyLogs.contains("active-access-token"))
        assertFalse(combinedBodyLogs.contains("dpop-proof-jwt"))
        assertFalse(combinedBodyLogs.contains("super-secret-cookie"))
        assertFalse(combinedBodyLogs.contains("secret-access-jwt"))
        assertFalse(combinedBodyLogs.contains("secret-refresh-jwt"))
        assertFalse(combinedBodyLogs.contains("accidental-inline-secret"))
        assertTrue(combinedBodyLogs.contains("app.bsky.feed.getTimeline"))

        val headerLogs = CopyOnWriteArrayList<String>()
        buildClient(LogLevel.HEADERS, headerLogs).use { client ->
            client.post("https://bsky.social/xrpc/com.atproto.server.createSession") {
                header(HttpHeaders.Authorization, "Bearer header-mode-secret")
                header("DPoP", "header-mode-dpop")
                header("X-API-Key", "header-mode-apikey")
                contentType(ContentType.Application.Json)
                setBody("""{"identifier":"alice.test","password":"header-mode-password"}""")
            }
        }
        val combinedHeaderLogs = headerLogs.joinToString("\n")
        assertTrue(combinedHeaderLogs.contains("createSession"))
        assertFalse(combinedHeaderLogs.contains("header-mode-secret"))
        assertFalse(combinedHeaderLogs.contains("header-mode-dpop"))
        assertFalse(combinedHeaderLogs.contains("header-mode-apikey"))
        assertFalse(combinedHeaderLogs.contains("header-mode-password"))
    }
}
