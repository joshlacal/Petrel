package blue.catbird.petrel.client

import blue.catbird.petrel.auth.gateway.GatewayException
import blue.catbird.petrel.auth.gateway.InMemoryGatewaySessionStorage
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.generated.AppBskyNotificationUnregisterPushInput
import blue.catbird.petrel.generated.unregisterPush
import blue.catbird.petrel.network.NetworkOrigin
import blue.catbird.petrel.network.NetworkService
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.engine.mock.respond
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.HttpResponseData
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest

/**
 * `gatewayAs(did) { … }` sends the requests made inside it as the named
 * account, without changing which account the client is authorised as.
 */
class GatewayNamedRequestTest {
    private val aliceDid = "did:plc:alice"
    private val aliceSession = "11111111-e89b-12d3-a456-426614174000"
    private val bobDid = "did:plc:bob"
    private val bobSession = "22222222-e89b-12d3-a456-426614174000"

    private class Fixture(
        val storage: InMemoryGatewaySessionStorage,
        val network: NetworkService,
        val client: ATProtoClient,
        val bearers: MutableList<String?>,
        val invalidatedDids: MutableList<String>,
    )

    private val ok: suspend MockRequestHandleScope.(HttpRequestData) -> HttpResponseData = {
        respond("""{"ok":"true"}""", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
    }

    /** Alice and Bob both have stored sessions; Alice is restored unless [restoreAlice] is false. */
    private suspend fun fixture(
        restoreAlice: Boolean = true,
        respondTo: suspend MockRequestHandleScope.(HttpRequestData) -> HttpResponseData = ok,
    ): Fixture {
        val bearers = mutableListOf<String?>()
        val invalidated = mutableListOf<String>()
        val engine = MockEngine { request ->
            bearers += request.headers[HttpHeaders.Authorization]
            respondTo(request)
        }
        val storage = InMemoryGatewaySessionStorage()
        val network = NetworkService("https://api.catbird.blue", client = HttpClient(engine))
        val client = ATProtoClient(network)
        client.configureGateway(
            gatewayBaseUrl = "https://api.catbird.blue",
            callbackUrl = "https://catbird.blue/oauth/callback",
            storage = storage,
            currentAccount = storage,
            httpClient = HttpClient(engine),
        )
        client.onSessionInvalidated = { invalidated += it }
        storage.saveSession(aliceDid, aliceSession)
        storage.saveSession(bobDid, bobSession)
        if (restoreAlice) client.gatewayRestoreSession(aliceDid)
        return Fixture(storage, network, client, bearers, invalidated)
    }

    private suspend fun Fixture.getProfile() =
        network.performRequest<Map<String, String>>("GET", "app.bsky.actor.getProfile")

    @Test
    fun `request inside gatewayAs carries the named account's bearer`() = runTest {
        val f = fixture()

        f.client.gatewayAs(bobDid) { f.getProfile() }

        assertEquals(listOf<String?>("Bearer $bobSession"), f.bearers)
    }

    @Test
    fun `generated call inside gatewayAs carries the named account's bearer`() = runTest {
        val f = fixture()
        val input = AppBskyNotificationUnregisterPushInput(
            serviceDid = DID.parse("did:web:api.bsky.app"),
            token = "fcm-token",
            platform = "android",
            appId = "blue.catbird",
        )

        f.client.gatewayAs(bobDid) { f.client.app.bsky.notification.unregisterPush(input) }

        assertEquals(listOf<String?>("Bearer $bobSession"), f.bearers)
    }

    @Test
    fun `gatewayAs leaves the shared authorisation alone`() = runTest {
        val f = fixture()

        f.client.gatewayAs(bobDid) { f.getProfile() }

        assertEquals(aliceDid, f.storage.getCurrentDid())
        assertEquals(aliceDid, f.network.authenticatedDID)
        assertEquals("Bearer $aliceSession", f.network.authorizationHeader)
    }

    @Test
    fun `request after gatewayAs returns goes out as the current account again`() = runTest {
        val f = fixture()

        f.client.gatewayAs(bobDid) { f.getProfile() }
        f.getProfile()

        assertEquals(listOf<String?>("Bearer $bobSession", "Bearer $aliceSession"), f.bearers)
    }

    @Test
    fun `gatewayAs returns the block's result`() = runTest {
        val f = fixture()

        val result = f.client.gatewayAs(bobDid) { 42 }

        assertEquals(42, result)
    }

    @Test
    fun `gatewayAs for an account with no stored session throws and sends nothing`() = runTest {
        val f = fixture()

        assertFailsWith<GatewayException.MissingSession> {
            f.client.gatewayAs("did:plc:nobody") { error("must not run") }
        }

        assertTrue(f.bearers.isEmpty())
    }

    @Test
    fun `gatewayAs works on a client that never restored a session`() = runTest {
        val f = fixture(restoreAlice = false)

        f.client.gatewayAs(bobDid) { f.getProfile() }

        assertEquals(listOf<String?>("Bearer $bobSession"), f.bearers)
        assertNull(f.storage.getCurrentDid(), "Sending as an account must not select it")
        assertNull(f.network.authorizationHeader)
    }

    @Test
    fun `terminal 401 inside gatewayAs invalidates the named account only`() = runTest {
        val f = fixture(respondTo = {
            respond(
                """{"error":"expiredtoken","message":"Token expired"}""",
                HttpStatusCode.Unauthorized,
                headersOf(HttpHeaders.ContentType, "application/json"),
            )
        })

        f.client.gatewayAs(bobDid) { f.getProfile() }

        assertNull(f.storage.getSession(bobDid))
        assertEquals(aliceSession, f.storage.getSession(aliceDid))
        assertEquals(listOf(bobDid), f.invalidatedDids)
        assertEquals(aliceDid, f.storage.getCurrentDid())
        assertEquals("Bearer $aliceSession", f.network.authorizationHeader)
    }

    @Test
    fun `caller-supplied Authorization header still wins over gatewayAs`() = runTest {
        val f = fixture()

        f.client.gatewayAs(bobDid) {
            f.network.performRequest<Map<String, String>>(
                "GET",
                "app.bsky.actor.getProfile",
                headers = mapOf("Authorization" to "Bearer explicit"),
            )
        }

        assertEquals(listOf<String?>("Bearer explicit"), f.bearers)
    }

    @Test
    fun `gatewayAs does not leak its bearer to another NetworkService`() = runTest {
        val f = fixture()
        val otherOriginBearers = mutableListOf<String?>()
        val sameOriginOtherClientBearers = mutableListOf<String?>()

        val otherOriginNetwork = NetworkService(
            "https://other.example",
            client = HttpClient(MockEngine { request ->
                otherOriginBearers += request.headers[HttpHeaders.Authorization]
                ok(request)
            }),
        ).apply {
            authorizedOrigin = NetworkOrigin.parse("https://other.example")
            authorizationHeader = "Bearer other-token"
        }

        val sameOriginOtherNetwork = NetworkService(
            "https://api.catbird.blue",
            client = HttpClient(MockEngine { request ->
                sameOriginOtherClientBearers += request.headers[HttpHeaders.Authorization]
                ok(request)
            }),
        ).apply {
            authorizedOrigin = NetworkOrigin.parse("https://api.catbird.blue")
            authorizationHeader = "Bearer second-client-token"
        }

        f.client.gatewayAs(bobDid) {
            otherOriginNetwork.performRequest<Map<String, String>>("GET", "app.bsky.actor.getProfile")
            sameOriginOtherNetwork.performRequest<Map<String, String>>("GET", "app.bsky.actor.getProfile")
            f.getProfile()
        }

        assertEquals(listOf<String?>("Bearer other-token"), otherOriginBearers)
        assertEquals(listOf<String?>("Bearer second-client-token"), sameOriginOtherClientBearers)
        assertEquals(listOf<String?>("Bearer $bobSession"), f.bearers)
    }

    @Test
    fun `gatewayAs ignores the override if the service authorizedOrigin moves to another origin`() = runTest {
        val f = fixture()

        f.client.gatewayAs(bobDid) {
            f.network.authorizedOrigin = NetworkOrigin.parse("https://other.example")
            f.network.authorizationHeader = "Bearer other-origin-token"
            f.network.performRequest<Map<String, String>>("GET", "https://other.example/xrpc/app.bsky.actor.getProfile")
        }

        assertEquals(listOf<String?>("Bearer other-origin-token"), f.bearers)
    }
}
