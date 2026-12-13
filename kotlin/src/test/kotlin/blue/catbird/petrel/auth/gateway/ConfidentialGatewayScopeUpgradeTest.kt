package blue.catbird.petrel.auth.gateway

import blue.catbird.petrel.network.NetworkService
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.engine.mock.respondError
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.content.OutgoingContent
import io.ktor.http.headersOf
import java.util.UUID
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest

class ConfidentialGatewayScopeUpgradeTest {
    private val callbackUrl = "https://catbird.blue/oauth/callback"
    private val permissionCallbackUrl = "https://catbird.blue/oauth/permission-callback"
    private val aliceDid = "did:plc:alice0000000000000000000"
    private val code = "C".repeat(43)
    private val mailboxScope =
        "space:blue.catbird.labyrinth.mailbox?action=create&action=delete&action=read&action=update" +
            "&collection=blue.catbird.labyrinth.attachmentManifest" +
            "&collection=blue.catbird.labyrinth.circleOwnerState" +
            "&collection=blue.catbird.labyrinth.device" +
            "&collection=blue.catbird.labyrinth.epoch" +
            "&collection=blue.catbird.labyrinth.epochMember" +
            "&collection=blue.catbird.labyrinth.inviteLinkSecret" +
            "&collection=blue.catbird.labyrinth.otcSession" +
            "&collection=blue.catbird.labyrinth.ownerBatch" +
            "&collection=blue.catbird.labyrinth.readState" +
            "&collection=blue.catbird.labyrinth.virtualDevice" +
            "&manage=create&manage=delete"
    private val circleEncryptedScope =
        "space:blue.catbird.circle.encrypted?action=create&action=delete&action=read_self&action=update" +
            "&authority=*&collection=*&manage=create&manage=delete&manage=update"

    @Test
    fun `space scope grant matching equates absent or self authority to account DID`() {
        val grantedWithDid = mailboxScope + "&authority=$aliceDid"
        val grants = setOf("atproto", grantedWithDid, circleEncryptedScope)

        assertTrue(
            GatewayScopeGrantMatching.grants(
                granted = grants,
                coverAll = setOf("atproto", mailboxScope, circleEncryptedScope),
                accountDid = aliceDid,
            ),
        )
        assertTrue(
            GatewayScopeGrantMatching.grants(
                granted = grants,
                cover = "$mailboxScope&authority=self",
                accountDid = aliceDid,
            ),
        )
        assertFalse(
            GatewayScopeGrantMatching.grants(
                granted = setOf("atproto", mailboxScope + "&authority=did:plc:bob000000000000000000000"),
                cover = mailboxScope,
                accountDid = aliceDid,
            ),
        )
        assertFalse(
            GatewayScopeGrantMatching.grants(
                granted = setOf("atproto", "space:blue.catbird.circle.encrypted?action=read_self&authority=$aliceDid"),
                cover = circleEncryptedScope,
                accountDid = aliceDid,
            ),
        )
    }

    @Test
    fun `progressive scope upgrade stages candidate commits promotes bearer and matches rewritten space authority`() = runTest {
        val oldSession = UUID.randomUUID().toString().lowercase()
        val candidateSession = UUID.randomUUID().toString().lowercase()
        val requests = mutableListOf<CapturedRequest>()
        val grantedWithDid = "$mailboxScope&authority=$aliceDid"

        val client = HttpClient(MockEngine { req ->
            val body = (req.body as? OutgoingContent.ByteArrayContent)?.bytes()?.decodeToString().orEmpty()
            requests += CapturedRequest(
                path = req.url.encodedPath,
                origin = req.headers[HttpHeaders.Origin],
                authorization = req.headers[HttpHeaders.Authorization],
                body = body,
            )
            when (req.url.encodedPath) {
                "/auth/session" -> respondJson(
                    """{"did":"$aliceDid","handle":"alice.test","active":true,"granted_scopes":["atproto","transition:generic"]}""",
                )
                "/auth/upgrade" -> respondJson(
                    """{"authorization_url":"https://swan.place/oauth/authorize?request_uri=urn:ietf:params:oauth:request_uri:abc"}""",
                )
                "/auth/upgrade/exchange" -> respondJson(
                    """{"candidate_session_id":"$candidateSession","did":"$aliceDid","granted_scopes":["atproto","transition:generic","$grantedWithDid","$circleEncryptedScope"]}""",
                )
                "/auth/upgrade/commit" -> respondJson(
                    """{"status":"committed","session_id":"$candidateSession","did":"$aliceDid","granted_scopes":["atproto","transition:generic","$grantedWithDid","$circleEncryptedScope"]}""",
                )
                else -> respondError(HttpStatusCode.NotFound)
            }
        })

        val (strategy, storage, net) = buildStrategy(client, oldSession)
        assertTrue(strategy.isPermissionCallbackUrl("$permissionCallbackUrl?code=$code"))
        assertFalse(strategy.isPermissionCallbackUrl("$callbackUrl?code=$code"))

        val authUrl = strategy.startScopeUpgrade(
            requesting = setOf(mailboxScope, circleEncryptedScope),
            expectedDid = aliceDid,
        )
        assertTrue(authUrl.startsWith("https://swan.place/oauth/authorize"))
        assertNotNull(storage.getPendingUpgradeData(aliceDid))

        val finalScopes = strategy.completeScopeUpgrade(
            callbackUrl = "$permissionCallbackUrl?code=$code",
            expectedDid = aliceDid,
        )

        assertTrue(grantedWithDid in finalScopes)
        assertTrue(circleEncryptedScope in finalScopes)
        assertEquals(candidateSession, storage.getSession(aliceDid))
        assertNull(storage.getPendingUpgradeData(aliceDid))
        assertEquals("Bearer $candidateSession", net.authorizationHeader)
        assertEquals(
            listOf("/auth/session", "/auth/upgrade", "/auth/upgrade/exchange", "/auth/upgrade/commit"),
            requests.map { it.path },
        )
        assertEquals("https://catbird.blue", requests[2].origin)
        assertEquals("Bearer $oldSession", requests[2].authorization)
        assertEquals("Bearer $candidateSession", requests[3].authorization)
    }

    @Test
    fun `error callback clears pre-candidate pending upgrade and throws UpgradeCancelled`() = runTest {
        val oldSession = UUID.randomUUID().toString().lowercase()
        val client = HttpClient(MockEngine { req ->
            when (req.url.encodedPath) {
                "/auth/session" -> respondJson(
                    """{"did":"$aliceDid","active":true,"granted_scopes":["atproto","transition:generic"]}""",
                )
                "/auth/upgrade" -> respondJson(
                    """{"authorization_url":"https://swan.place/oauth/authorize?request_uri=urn:abc"}""",
                )
                else -> respondError(HttpStatusCode.NotFound)
            }
        })
        val (strategy, storage, _) = buildStrategy(client, oldSession)
        strategy.startScopeUpgrade(setOf(circleEncryptedScope), aliceDid)
        assertNotNull(storage.getPendingUpgradeData(aliceDid))

        assertFailsWith<GatewayException.UpgradeCancelled> {
            strategy.completeScopeUpgrade(
                "$permissionCallbackUrl?error=access_denied&error_description=User%20cancelled",
                aliceDid,
            )
        }
        assertNull(storage.getPendingUpgradeData(aliceDid))
        assertEquals(oldSession, storage.getSession(aliceDid))
    }

    @Test
    fun `new upgrade start supersedes unfinished pre-candidate upgrade even without createdAt`() = runTest {
        val oldSession = UUID.randomUUID().toString().lowercase()
        var upgradeCalls = 0
        val client = HttpClient(MockEngine { req ->
            when (req.url.encodedPath) {
                "/auth/session" -> respondJson(
                    """{"did":"$aliceDid","active":true,"granted_scopes":["atproto","transition:generic"]}""",
                )
                "/auth/upgrade" -> {
                    upgradeCalls++
                    respondJson("""{"authorization_url":"https://swan.place/oauth/authorize?attempt=$upgradeCalls"}""")
                }
                else -> respondError(HttpStatusCode.NotFound)
            }
        })
        val (strategy, storage, _) = buildStrategy(client, oldSession)
        storage.savePendingUpgradeData(
            aliceDid,
            """{"oldSession":"$oldSession","expectedDID":"$aliceDid","requestedScopes":["identity:handle"],"priorScopes":["atproto"],"browserNonce":"${"N".repeat(43)}","callbackURL":"$permissionCallbackUrl"}""",
        )

        val nextUrl = strategy.startScopeUpgrade(setOf(circleEncryptedScope), aliceDid)
        assertEquals("https://swan.place/oauth/authorize?attempt=1", nextUrl)
        assertEquals(1, upgradeCalls)
        assertTrue(storage.getPendingUpgradeData(aliceDid)!!.contains(circleEncryptedScope))
    }

    @Test
    fun `refused candidate commit with live old session abandons upgrade retires candidate and keeps old session`() = runTest {
        for (commitStatus in listOf(HttpStatusCode.BadRequest, HttpStatusCode.Unauthorized, HttpStatusCode.NotFound)) {
            val oldSession = UUID.randomUUID().toString().lowercase()
            val candidateSession = UUID.randomUUID().toString().lowercase()
            val logoutBearers = mutableListOf<String?>()

            val client = HttpClient(MockEngine { req ->
                val bearer = req.headers[HttpHeaders.Authorization]
                when (req.url.encodedPath) {
                    "/auth/upgrade/commit" -> respond(
                        content = """{"error":"candidate_not_found"}""",
                        status = commitStatus,
                        headers = headersOf(HttpHeaders.ContentType, "application/json"),
                    )
                    "/auth/session" -> if (bearer == "Bearer $oldSession") {
                        respondJson(
                            """{"did":"$aliceDid","handle":"alice.test","active":true,"granted_scopes":["atproto","transition:generic"]}""",
                        )
                    } else {
                        respondError(HttpStatusCode.Unauthorized)
                    }
                    "/auth/logout" -> {
                        logoutBearers += bearer
                        respond("", HttpStatusCode.OK)
                    }
                    else -> respondError(HttpStatusCode.NotFound)
                }
            })

            val (strategy, storage, _) = buildStrategy(client, oldSession)
            storage.savePendingUpgradeData(
                aliceDid,
                """{"oldSession":"$oldSession","expectedDID":"$aliceDid","requestedScopes":["identity:handle"],"priorScopes":["atproto","transition:generic"],"browserNonce":"${"B".repeat(43)}","callbackURL":"$permissionCallbackUrl","candidateSession":"$candidateSession","candidateGrantedScopes":["atproto","transition:generic","identity:handle"]}""",
            )

            val scopes = strategy.fetchGrantedScopes(aliceDid)
            assertEquals(setOf("atproto", "transition:generic"), scopes)
            assertEquals(oldSession, storage.getSession(aliceDid))
            assertNull(storage.getPendingUpgradeData(aliceDid))
            assertEquals(listOf<String?>("Bearer $candidateSession"), logoutBearers)
        }
    }

    @Test
    fun `refused candidate commit with inactive old session stays fail-closed`() = runTest {
        val oldSession = UUID.randomUUID().toString().lowercase()
        val candidateSession = UUID.randomUUID().toString().lowercase()
        val logoutBearers = mutableListOf<String?>()

        val client = HttpClient(MockEngine { req ->
            when (req.url.encodedPath) {
                "/auth/upgrade/commit" -> respond(
                    content = """{"error":"candidate_not_found"}""",
                    status = HttpStatusCode.BadRequest,
                    headers = headersOf(HttpHeaders.ContentType, "application/json"),
                )
                "/auth/session" -> respondJson(
                    """{"did":"$aliceDid","handle":"alice.test","active":false,"granted_scopes":["atproto"]}""",
                )
                "/auth/logout" -> {
                    logoutBearers += req.headers[HttpHeaders.Authorization]
                    respond("", HttpStatusCode.OK)
                }
                else -> respondError(HttpStatusCode.NotFound)
            }
        })

        val (strategy, storage, _) = buildStrategy(client, oldSession)
        storage.savePendingUpgradeData(
            aliceDid,
            """{"oldSession":"$oldSession","expectedDID":"$aliceDid","requestedScopes":["identity:handle"],"priorScopes":["atproto"],"browserNonce":"${"B".repeat(43)}","callbackURL":"$permissionCallbackUrl","candidateSession":"$candidateSession","candidateGrantedScopes":["atproto","identity:handle"]}""",
        )

        assertFailsWith<GatewayException> {
            strategy.checkSession()
        }
        assertEquals(oldSession, storage.getSession(aliceDid))
        assertNotNull(storage.getPendingUpgradeData(aliceDid))
        assertTrue(logoutBearers.isEmpty())
    }

    @Test
    fun `completed sign-in abandons pending upgrade retires candidate and installs new session`() = runTest {
        val oldSession = UUID.randomUUID().toString().lowercase()
        val candidateSession = UUID.randomUUID().toString().lowercase()
        val freshLoginSession = UUID.randomUUID().toString().lowercase()
        val logoutBearers = mutableListOf<String?>()

        val client = HttpClient(MockEngine { req ->
            when (req.url.encodedPath) {
                "/auth/exchange" -> respondJson("""{"session_id":"$freshLoginSession"}""")
                "/auth/session" -> respondJson(
                    """{"did":"$aliceDid","handle":"alice.test","active":true,"granted_scopes":["atproto","transition:generic"]}""",
                )
                "/auth/logout" -> {
                    logoutBearers += req.headers[HttpHeaders.Authorization]
                    respond("", HttpStatusCode.OK)
                }
                else -> respondError(HttpStatusCode.NotFound)
            }
        })

        val (strategy, storage, net) = buildStrategy(client, oldSession)
        storage.savePendingUpgradeData(
            aliceDid,
            """{"oldSession":"$oldSession","expectedDID":"$aliceDid","requestedScopes":["identity:handle"],"priorScopes":["atproto"],"browserNonce":"${"B".repeat(43)}","callbackURL":"$permissionCallbackUrl","candidateSession":"$candidateSession","candidateGrantedScopes":["atproto","identity:handle"]}""",
        )

        strategy.startOAuthFlow(aliceDid)
        val result = strategy.handleOAuthCallback("$callbackUrl?code=$code")

        assertEquals(aliceDid, result.did)
        assertEquals(freshLoginSession, storage.getSession(aliceDid))
        assertNull(storage.getPendingUpgradeData(aliceDid))
        assertEquals("Bearer $freshLoginSession", net.authorizationHeader)
        assertEquals(listOf<String?>("Bearer $candidateSession"), logoutBearers)
    }

    private fun buildStrategy(
        httpClient: HttpClient,
        initialSessionId: String,
    ): Triple<ConfidentialGatewayStrategy, InMemoryGatewaySessionStorage, NetworkService> {
        val storage = InMemoryGatewaySessionStorage()
        kotlinx.coroutines.runBlocking {
            storage.saveSession(aliceDid, initialSessionId)
            storage.setCurrentDid(aliceDid)
        }
        val net = NetworkService("https://api.catbird.blue")
        val strategy = ConfidentialGatewayStrategy(
            gatewayBaseUrl = "https://api.catbird.blue",
            callbackUrl = callbackUrl,
            storage = storage,
            currentAccount = storage,
            networkService = net,
            httpClient = httpClient,
        )
        return Triple(strategy, storage, net)
    }

    private fun io.ktor.client.engine.mock.MockRequestHandleScope.respondJson(body: String) =
        respond(
            content = body,
            status = HttpStatusCode.OK,
            headers = headersOf(HttpHeaders.ContentType, "application/json"),
        )

    private data class CapturedRequest(
        val path: String,
        val origin: String?,
        val authorization: String?,
        val body: String,
    )
}
