package blue.catbird.petrel.network

import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.generated.AppBskyFeedGetTimelineParameters
import blue.catbird.petrel.generated.getTimeline
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull

@OptIn(ExperimentalCoroutinesApi::class)
class XrpcRetryTest {
    @Test
    fun `queries observe Retry-After with a bounded delay and surface the final rate limit`() = runTest {
        var attempts = 0
        val cursor = "idx+/=:%"
        val engine = MockEngine { request ->
            attempts++
            assertEquals(cursor, request.url.parameters["cursor"])
            if (attempts == 1) {
                respond("busy", HttpStatusCode.ServiceUnavailable, headersOf(HttpHeaders.RetryAfter, "90"))
            } else {
                respond("""{"feed":[],"cursor":"end+1"}""", headers = headersOf(
                    HttpHeaders.ContentType to listOf("application/json"),
                    "RateLimit-Limit" to listOf("200"),
                    "RateLimit-Remaining" to listOf("198"),
                    "RateLimit-Reset" to listOf("1800000000"),
                    "RateLimit-Policy" to listOf("200;w=60"),
                ))
            }
        }
        val client = ATProtoClient(NetworkService(client = HttpClient(engine)))
        try {
            val started = testScheduler.currentTime
            val (response, metadata) = withResponseMetadata {
                client.app.bsky.feed.getTimeline(AppBskyFeedGetTimelineParameters(cursor = cursor))
            }
            assertEquals("end+1", response.data?.cursor)
            assertEquals(30_000L, testScheduler.currentTime - started)
            assertEquals(2, attempts)
            assertEquals(XrpcRateLimit(200, 198, 1_800_000_000L, "200;w=60"), assertNotNull(metadata).rateLimit)
        } finally {
            client.close()
        }
    }

    @Test
    fun `procedures limits not implemented and externally signed queries return immediately`() = runTest {
        for ((method, status, headers) in listOf(
            Triple("POST", HttpStatusCode.ServiceUnavailable, emptyMap()),
            Triple("GET", HttpStatusCode.NotImplemented, emptyMap()),
            Triple("GET", HttpStatusCode.TooManyRequests, emptyMap()),
            Triple("GET", HttpStatusCode.ServiceUnavailable, mapOf("DPoP" to "single-use")),
        )) {
            var attempts = 0
            val network = NetworkService(client = HttpClient(MockEngine {
                attempts++
                respond("try later", status, headersOf(HttpHeaders.RetryAfter, "45"))
            }))
            try {
                val (result, metadata) = withResponseMetadata {
                    network.performRequest<Unit>(method, "com.example.call", headers = headers)
                }
                assertEquals(1, attempts)
                assertEquals(status.value, result.responseCode)
                assertEquals("try later", result.errorBody)
                assertEquals(45.0, assertNotNull(metadata).retryAfterSeconds)
                assertNull(metadata.rateLimit)
            } finally {
                network.close()
            }
        }
    }

    @Test
    fun `persistent failure stops after three attempts and cancellation stops the pending retry`() = runTest {
        val started = CompletableDeferred<Unit>()
        var attempts = 0
        val network = NetworkService(client = HttpClient(MockEngine {
            attempts++
            if (attempts == 4) started.complete(Unit)
            respond("busy", HttpStatusCode.BadGateway, headersOf(HttpHeaders.RetryAfter, "10"))
        }))
        try {
            val response = network.performRequest<Unit>("HEAD", "com.example.call")
            assertEquals(502, response.responseCode)
            assertEquals(3, attempts)
            val request = async { network.performRequest<Unit>("HEAD", "com.example.call") }
            started.await()
            request.cancelAndJoin()
            assertEquals(4, attempts)
        } finally {
            network.close()
        }
    }
}
