package blue.catbird.petrel.auth.oauth

import blue.catbird.petrel.auth.AccountStatus
import blue.catbird.petrel.auth.AccountStatusException
import blue.catbird.petrel.auth.ClientAuth
import blue.catbird.petrel.auth.KeyPairAssertionSigner
import blue.catbird.petrel.auth.OAuthConfig
import blue.catbird.petrel.auth.dpop.InMemoryDpopKeyStore
import blue.catbird.petrel.auth.service.JwtBase64Url
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.network.NetworkService
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.content.TextContent
import io.ktor.http.headersOf
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class OAuthGroupSessionTest {
    private val groupDid = "did:plc:group0000000000000000000"
    private val memberDid = "did:plc:alice0000000000000000000"
    private val hostOrigin = "https://groups.catbird.blue"
    private val clientId = "https://app.catbird.blue/oauth/client-metadata.json"
    private val redirectUri = "https://app.catbird.blue/oauth/callback"
    private val now = 1_800_000_000L

    @Test
    fun `OAuthSession member claim decodes backward-compatibly and redacts tokens`() {
        val legacyJson = """{"did":"$groupDid","accessToken":"secret-access","refreshToken":"secret-refresh","createdAtEpochSeconds":1700000000,"expiresInSeconds":3600,"scope":"atproto"}"""
        val legacy = Json.decodeFromString(OAuthSession.serializer(), legacyJson)
        assertNull(legacy.member)
        assertEquals(groupDid, legacy.did)
        assertFalse(legacy.toString().contains("secret-access"))
        assertFalse(legacy.toString().contains("secret-refresh"))

        val withMember = legacy.copy(member = memberDid)
        val encoded = Json.encodeToString(OAuthSession.serializer(), withMember)
        val decoded = Json.decodeFromString(OAuthSession.serializer(), encoded)
        assertEquals(memberDid, decoded.member)
        assertTrue(decoded.toString().contains(memberDid))
    }

    @Test
    fun `AccountStatusException parses Account and Repo status errors`() {
        val cases = listOf(
            "AccountTakedown" to AccountStatus.Reason.Takendown,
            "RepoTakendown" to AccountStatus.Reason.Takendown,
            "AccountDeactivated" to AccountStatus.Reason.Deactivated,
            "RepoDeactivated" to AccountStatus.Reason.Deactivated,
            "AccountSuspended" to AccountStatus.Reason.Suspended,
            "AccountDeleted" to AccountStatus.Reason.Deleted,
        )
        for ((errName, expectedReason) in cases) {
            val parsed = AccountStatusException.fromXrpcErrorBody("""{"error":"$errName","message":"blocked"}""")
            assertNotNull(parsed, "Expected AccountStatusException for $errName")
            assertFalse(parsed.status.isActive)
            assertEquals(expectedReason, parsed.status.reason)
            assertEquals(errName, parsed.errorName)
        }
        assertNull(AccountStatusException.fromXrpcErrorBody("""{"error":"InvalidRequest"}"""))
    }

    @Test
    fun `OAuth callback and refresh persist member claim including preservation when omitted on refresh`() = runTest {
        val tokenCalls = AtomicInteger(0)
        val mockHttp = HttpClient(MockEngine { req ->
            when (req.url.encodedPath) {
                "/.well-known/oauth-protected-resource" -> respond(
                    """{"resource":"$hostOrigin","authorization_servers":["$hostOrigin"]}""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                "/.well-known/oauth-authorization-server" -> respond(
                    """{
                        "issuer":"$hostOrigin",
                        "authorization_endpoint":"$hostOrigin/oauth/authorize",
                        "token_endpoint":"$hostOrigin/oauth/token",
                        "pushed_authorization_request_endpoint":"$hostOrigin/oauth/par",
                        "revocation_endpoint":"$hostOrigin/oauth/revoke",
                        "response_types_supported":["code"],
                        "grant_types_supported":["authorization_code","refresh_token"],
                        "code_challenge_methods_supported":["S256"],
                        "token_endpoint_auth_methods_supported":["none","private_key_jwt"],
                        "token_endpoint_auth_signing_alg_values_supported":["ES256"],
                        "dpop_signing_alg_values_supported":["ES256"],
                        "scopes_supported":["atproto"],
                        "authorization_response_iss_parameter_supported":true,
                        "require_pushed_authorization_requests":true,
                        "client_id_metadata_document_supported":true
                    }""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                "/oauth/par" -> respond(
                    """{"request_uri":"urn:ietf:params:oauth:request_uri:abc","expires_in":60}""",
                    HttpStatusCode.Created,
                    headersOf(
                        HttpHeaders.ContentType to listOf("application/json"),
                        "DPoP-Nonce" to listOf("nonce-par-1"),
                    ),
                )
                "/oauth/token" -> {
                    val n = tokenCalls.incrementAndGet()
                    val body = when (n) {
                        1 -> """{"access_token":"tok-1","refresh_token":"ref-1","token_type":"DPoP","expires_in":300,"sub":"$groupDid","scope":"atproto","member":"$memberDid"}"""
                        // Refresh omits member -> client must preserve previously recorded memberDid
                        else -> """{"access_token":"tok-2","refresh_token":"ref-2","token_type":"DPoP","expires_in":300,"sub":"$groupDid","scope":"atproto"}"""
                    }
                    respond(
                        body,
                        HttpStatusCode.OK,
                        headersOf(
                            HttpHeaders.ContentType to listOf("application/json"),
                            "DPoP-Nonce" to listOf("nonce-tok-$n"),
                        ),
                    )
                }
                else -> respond("not found", HttpStatusCode.NotFound)
            }
        })

        val client = OAuthClient(
            config = OAuthConfig.validated(clientId = clientId, redirectUri = redirectUri, scope = "atproto"),
            identityResolver = OAuthIdentityResolver { _, _ ->
                OAuthIdentity(did = groupDid, handle = "group.catbird.blue", pdsUrl = hostOrigin)
            },
            httpClient = mockHttp,
            clockEpochSeconds = { now },
        )

        val pending = client.startAuthorizationForServer(hostOrigin)
        val outcome = client.completeAuthorization(
            "$redirectUri?code=auth-code-123&state=${pending.state}&iss=$hostOrigin",
        )
        assertEquals(memberDid, outcome.session.member)
        assertEquals(memberDid, client.getSession(groupDid)?.member)

        val refreshed = client.refresh(groupDid, force = true)
        assertEquals("tok-2", refreshed.accessToken)
        assertEquals(memberDid, refreshed.member, "Refresh omitting member must preserve prior member DID")
    }

    @Test
    fun `executeDpopProtectedPost retries use_dpop_nonce with fresh jti fresh client assertion and no ath`() = runTest {
        val assertionKp = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val capturedDpopProofs = mutableListOf<String>()
        val capturedAssertions = mutableListOf<String>()
        val attempts = AtomicInteger(0)

        val mockHttp = HttpClient(MockEngine { req ->
            val n = attempts.incrementAndGet()
            capturedDpopProofs += req.headers["DPoP"]!!
            val bodyJson = Json.parseToJsonElement((req.body as TextContent).text).jsonObject
            capturedAssertions += bodyJson.getValue("clientAssertion").jsonPrimitive.content
            if (n == 1) {
                respond(
                    """{"error":"use_dpop_nonce"}""",
                    HttpStatusCode.BadRequest,
                    headersOf(
                        HttpHeaders.ContentType to listOf("application/json"),
                        "DPoP-Nonce" to listOf("fresh-nonce-xyz"),
                    ),
                )
            } else {
                respond(
                    """{"ok":true}""",
                    HttpStatusCode.OK,
                    headersOf(
                        HttpHeaders.ContentType to listOf("application/json"),
                        "DPoP-Nonce" to listOf("fresh-nonce-xyz"),
                    ),
                )
            }
        })

        val storage = InMemoryOAuthSessionStorage()
        val keyStore = InMemoryDpopKeyStore()
        val client = OAuthClient(
            config = OAuthConfig.validated(
                clientId = clientId,
                redirectUri = redirectUri,
                scope = "atproto",
                authentication = ClientAuth.PrivateKeyJwt(KeyPairAssertionSigner("app-k1", assertionKp)),
            ),
            storage = storage,
            keyStore = keyStore,
            httpClient = mockHttp,
            clockEpochSeconds = { now },
        )

        val ephKey = client.createEphemeralDpopKey()
        val (resp, _) = client.executeDpopProtectedPost(
            key = ephKey,
            targetUrl = "$hostOrigin/xrpc/org.atgrp.internal.provisionGroup",
            assertionAudience = hostOrigin,
        ) { auth ->
            """{"clientId":"${auth.clientId}","clientAssertionType":"${auth.clientAssertionType}","clientAssertion":"${auth.clientAssertion}"}"""
        }

        assertEquals(200, resp.status.value)
        assertEquals(2, attempts.get())

        val dpop1Claims = decodeJwtPayload(capturedDpopProofs[0])
        val dpop2Claims = decodeJwtPayload(capturedDpopProofs[1])
        assertNull(dpop1Claims["ath"], "Provisioning DPoP proof must NOT contain ath")
        assertNull(dpop2Claims["ath"], "Retry DPoP proof must NOT contain ath")
        assertNotEquals(
            dpop1Claims.getValue("jti").jsonPrimitive.content,
            dpop2Claims.getValue("jti").jsonPrimitive.content,
            "Retry DPoP proof must carry a fresh jti",
        )
        assertEquals("fresh-nonce-xyz", dpop2Claims.getValue("nonce").jsonPrimitive.content)

        val assn1Claims = decodeJwtPayload(capturedAssertions[0])
        val assn2Claims = decodeJwtPayload(capturedAssertions[1])
        assertNotEquals(
            assn1Claims.getValue("jti").jsonPrimitive.content,
            assn2Claims.getValue("jti").jsonPrimitive.content,
            "Retry must mint a fresh client_assertion with a new jti",
        )

        // Adopt valid session & verify AuthenticationService wiring + rejection of sub mismatch
        val net = NetworkService(baseUrl = hostOrigin)
        val authSvc = AuthenticationService(
            baseUrl = hostOrigin,
            config = client.config,
            storage = storage,
            keyStore = keyStore,
            networkService = net,
            httpClient = mockHttp,
            clockEpochSeconds = { now },
        )

        // Mismatched sub must fail closed
        assertFailsWith<OAuthException.InvalidResponse> {
            client.adoptOAuthSession(
                did = groupDid,
                pdsUrl = hostOrigin,
                expectedIssuer = hostOrigin,
                key = ephKey,
                tokenResponseBytes = """{"access_token":"acc-1","refresh_token":"ref-1","token_type":"DPoP","expires_in":300,"sub":"$memberDid","scope":"atproto"}""".encodeToByteArray(),
            )
        }

        val adopted = authSvc.adoptOAuthSession(
            did = groupDid,
            pdsUrl = hostOrigin,
            expectedIssuer = hostOrigin,
            key = ephKey,
            tokenResponseBytes = """{"access_token":"acc-1","refresh_token":"ref-1","token_type":"DPoP","expires_in":300,"sub":"$groupDid","scope":"atproto","member":"$memberDid"}""".encodeToByteArray(),
            handle = "demo.groups.catbird.blue",
        )
        assertEquals(groupDid, adopted.session.did)
        assertEquals(memberDid, adopted.session.member)
        assertEquals(groupDid, authSvc.getActiveDid())
        assertEquals(groupDid, net.authenticatedDID)
        assertEquals(SessionState.Active, authSvc.getSessionState())
    }

    private fun decodeJwtPayload(jwt: String): JsonObject {
        val parts = jwt.split('.')
        val bytes = JwtBase64Url.decode(parts[1])
        return Json.parseToJsonElement(bytes.decodeToString()).jsonObject
    }
}
