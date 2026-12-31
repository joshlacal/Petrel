package blue.catbird.petrel.groups

import blue.catbird.petrel.auth.AccountStatus
import blue.catbird.petrel.auth.AccountStatusException
import blue.catbird.petrel.auth.ClientAuth
import blue.catbird.petrel.auth.KeyPairAssertionSigner
import blue.catbird.petrel.auth.OAuthConfig
import blue.catbird.petrel.auth.dpop.InMemoryDpopKeyStore
import blue.catbird.petrel.auth.dpop.SoftwareDpopSigner
import blue.catbird.petrel.auth.oauth.InMemoryOAuthSessionStorage
import blue.catbird.petrel.auth.oauth.OAuthClient
import blue.catbird.petrel.auth.oauth.OAuthIdentity
import blue.catbird.petrel.auth.oauth.OAuthIdentityResolver
import blue.catbird.petrel.auth.service.JwtBase64Url
import blue.catbird.petrel.auth.service.ServiceJwt
import blue.catbird.petrel.auth.service.ServiceJwtVerifyOptions
import blue.catbird.petrel.auth.service.serviceProxy
import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.types.ATIdentifier
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.Handle
import blue.catbird.petrel.core.types.SpaceRef
import blue.catbird.petrel.generated.OrgAtgrpInternalDefsJoinPolicy
import blue.catbird.petrel.identity.DidResolver
import blue.catbird.petrel.network.NetworkService
import com.sun.net.httpserver.HttpServer
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.request.get
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.content.TextContent
import io.ktor.http.headersOf
import java.net.InetSocketAddress
import java.util.concurrent.atomic.AtomicBoolean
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

class GroupHostClientTest {
    private val hostDid = DID.parse("did:web:groups.catbird.blue")
    private val hostUrl = "https://groups.catbird.blue"
    private val founderDid = DID.parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz")
    private val groupDid = DID.parse("did:plc:z72i7hdynmk6r22z27h6tvur")
    private val appDid = DID.parse("did:web:app.catbird.blue")
    private val clientId = "https://app.catbird.blue/oauth/client-metadata.json"
    private val redirectUri = "https://app.catbird.blue/oauth/callback"
    private val now = 1_800_000_000L

    private fun buildFounderClient(founderKey: ATProtoCrypto.KeyPair): ATProtoClient {
        val http = HttpClient(MockEngine { req ->
            when (req.url.encodedPath) {
                "/xrpc/com.atproto.server.getServiceAuth" -> {
                    val aud = req.url.parameters["aud"]!!
                    val lxm = req.url.parameters["lxm"]
                    val jwt = ServiceJwt.mint(
                        issuer = founderDid.value,
                        audience = aud,
                        lexiconMethod = lxm,
                        keyPair = founderKey,
                        nowEpochSeconds = now,
                        lifetimeSeconds = 60L,
                    )
                    respond("""{"token":"$jwt"}""", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                }
                else -> respond("not found", HttpStatusCode.NotFound)
            }
        })
        return ATProtoClient(NetworkService(baseUrl = "https://pds.example.com", client = http))
    }

    @Test
    fun `provisionGroup happy path with confidential client nonce retry and DID-doc backoff`() = runTest {
        val founderKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val assertionKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val founderClient = buildFounderClient(founderKey)

        val provisionAttempts = AtomicInteger(0)
        val dpopProofs = mutableListOf<String>()
        val clientAssertions = mutableListOf<String>()
        val authHeaders = mutableListOf<String>()

        val oauthHttp = HttpClient(MockEngine { req ->
            assertEquals("/xrpc/org.atgrp.internal.provisionGroup", req.url.encodedPath)
            val attempt = provisionAttempts.incrementAndGet()
            authHeaders += req.headers[HttpHeaders.Authorization]!!
            dpopProofs += req.headers["DPoP"]!!
            val bodyObj = Json.parseToJsonElement((req.body as TextContent).text).jsonObject
            assertEquals("urn:ietf:params:oauth:client-assertion-type:jwt-bearer", bodyObj.getValue("clientAssertionType").jsonPrimitive.content)
            clientAssertions += bodyObj.getValue("clientAssertion").jsonPrimitive.content

            if (attempt == 1) {
                // Match group-host's exact `oauth_resource.rs` DPoP nonce challenge:
                // 401 Unauthorized + WWW-Authenticate: DPoP error="use_dpop_nonce" + dpop-nonce + JSON body.
                respond(
                    """{"error":"use_dpop_nonce","message":"Authorization server requires nonce in DPoP proof"}""",
                    HttpStatusCode.Unauthorized,
                    headersOf(
                        HttpHeaders.ContentType to listOf("application/json"),
                        HttpHeaders.WWWAuthenticate to listOf("""DPoP error="use_dpop_nonce""""),
                        "dpop-nonce" to listOf("grp-nonce-1"),
                    ),
                )
            } else {
                respond(
                    """{
                        "did":"${groupDid.value}",
                        "meta":"at:space/${groupDid.value}/org.atgrp.meta/self",
                        "members":"at:space/${groupDid.value}/org.atgrp.members/self",
                        "session":{
                            "access_token":"grp-access-1",
                            "refresh_token":"grp-refresh-1",
                            "token_type":"DPoP",
                            "expires_in":300,
                            "sub":"${groupDid.value}",
                            "scope":"atproto space:org.atgrp.meta?authority=${groupDid.value}&skey=self&collection=org.atgrp.about",
                            "member":"${founderDid.value}"
                        }
                    }""",
                    HttpStatusCode.OK,
                    headersOf(
                        HttpHeaders.ContentType to listOf("application/json"),
                        "DPoP-Nonce" to listOf("grp-nonce-1"),
                    ),
                )
            }
        })

        // DID doc returns 404 first, then propagates with #atproto_pds == hostUrl
        val didResolveAttempts = AtomicInteger(0)
        val didHttp = HttpClient(MockEngine { req ->
            assertEquals("/${groupDid.value}", req.url.encodedPath)
            val n = didResolveAttempts.incrementAndGet()
            if (n == 1) {
                respond("not found", HttpStatusCode.NotFound)
            } else {
                respond(
                    """{
                        "id":"${groupDid.value}",
                        "service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"$hostUrl"}]
                    }""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
            }
        })

        val storage = InMemoryOAuthSessionStorage()
        val keyStore = InMemoryDpopKeyStore()
        val appOAuth = OAuthClient(
            config = OAuthConfig.validated(
                clientId = clientId,
                redirectUri = redirectUri,
                scope = "atproto",
                authentication = ClientAuth.PrivateKeyJwt(KeyPairAssertionSigner("app-key-1", assertionKey)),
            ),
            storage = storage,
            keyStore = keyStore,
            httpClient = oauthHttp,
            clockEpochSeconds = { now },
        )

        val sleptMillis = mutableListOf<Long>()
        val groupClient = GroupHostClient(
            hostDid = hostDid,
            hostUrl = hostUrl,
            didResolver = DidResolver(httpClient = didHttp),
            pdsVerificationBackoffMillis = longArrayOf(0L, 250L, 500L),
            delayMillis = { ms -> sleptMillis += ms },
            clockEpochSeconds = { now },
        )

        val result = groupClient.provisionGroup(
            founderClient = founderClient,
            appOAuthClient = appOAuth,
            request = ProvisionGroupRequest(
                handle = Handle("mygroup.groups.catbird.blue"),
                displayName = "My Group",
                scope = "atproto space:org.atgrp.meta?authority=self&skey=self&collection=org.atgrp.about",
                joinPolicy = OrgAtgrpInternalDefsJoinPolicy.APPROVAL,
            ),
        )

        assertEquals(2, provisionAttempts.get())
        assertEquals(2, didResolveAttempts.get())
        assertEquals(listOf(250L), sleptMillis)
        assertEquals(groupDid, result.did)
        assertEquals(founderDid.value, result.session.member)
        assertEquals(groupDid.value, storage.getCurrentDid())
        assertNotNull(storage.getSession(groupDid.value))

        // Verify founder service-auth header + fresh DPoP jti (no ath) + fresh client assertion jti
        assertTrue(authHeaders[0].startsWith("Bearer "))
        val dpop1 = decodePayload(dpopProofs[0])
        val dpop2 = decodePayload(dpopProofs[1])
        assertNull(dpop1["ath"])
        assertNull(dpop2["ath"])
        assertNotEquals(dpop1.getValue("jti").jsonPrimitive.content, dpop2.getValue("jti").jsonPrimitive.content)
        assertEquals("grp-nonce-1", dpop2.getValue("nonce").jsonPrimitive.content)

        val assn1 = decodePayload(clientAssertions[0])
        val assn2 = decodePayload(clientAssertions[1])
        assertNotEquals(assn1.getValue("jti").jsonPrimitive.content, assn2.getValue("jti").jsonPrimitive.content)
        assertEquals(hostUrl, assn2.getValue("aud").jsonPrimitive.content)
    }

    @Test
    fun `provisionGroup public client omits clientAssertion fields`() = runTest {
        val founderKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val founderClient = buildFounderClient(founderKey)
        var capturedBody: JsonObject? = null

        val oauthHttp = HttpClient(MockEngine { req ->
            capturedBody = Json.parseToJsonElement((req.body as TextContent).text).jsonObject
            respond(
                """{
                    "did":"${groupDid.value}",
                    "meta":"at:space/${groupDid.value}/org.atgrp.meta/self",
                    "members":"at:space/${groupDid.value}/org.atgrp.members/self",
                    "session":{
                        "access_token":"pub-access",
                        "refresh_token":"pub-refresh",
                        "token_type":"DPoP",
                        "expires_in":300,
                        "sub":"${groupDid.value}",
                        "scope":"atproto",
                        "member":"${founderDid.value}"
                    }
                }""",
                HttpStatusCode.OK,
                headersOf(
                    HttpHeaders.ContentType to listOf("application/json"),
                    "DPoP-Nonce" to listOf("n1"),
                ),
            )
        })
        val didHttp = HttpClient(MockEngine {
            respond(
                """{"id":"${groupDid.value}","service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"$hostUrl"}]}""",
                HttpStatusCode.OK,
                headersOf(HttpHeaders.ContentType, "application/json"),
            )
        })

        val appOAuth = OAuthClient(
            config = OAuthConfig.validated(clientId = clientId, redirectUri = redirectUri, scope = "atproto", authentication = ClientAuth.Public),
            httpClient = oauthHttp,
            clockEpochSeconds = { now },
        )
        val groupClient = GroupHostClient(
            hostDid = hostDid,
            hostUrl = hostUrl,
            didResolver = DidResolver(httpClient = didHttp),
            pdsVerificationBackoffMillis = longArrayOf(0L),
            delayMillis = {},
            clockEpochSeconds = { now },
        )

        val res = groupClient.provisionGroup(
            founderClient = founderClient,
            appOAuthClient = appOAuth,
            request = ProvisionGroupRequest(Handle("pub.groups.catbird.blue"), "Public Group", "atproto"),
        )
        assertEquals(groupDid, res.did)
        val body = assertNotNull(capturedBody)
        assertFalse(body.containsKey("clientAssertion"), "Public client must omit clientAssertion")
        assertFalse(body.containsKey("clientAssertionType"), "Public client must omit clientAssertionType")
    }

    @Test
    fun `provisionGroup fails closed and revokes token when DID doc atproto_pds mismatches`() = runTest {
        val founderKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val founderClient = buildFounderClient(founderKey)
        val revokeCalled = AtomicBoolean(false)

        val oauthHttp = HttpClient(MockEngine { req ->
            when (req.url.encodedPath) {
                "/xrpc/org.atgrp.internal.provisionGroup" -> respond(
                    """{
                        "did":"${groupDid.value}",
                        "meta":"at:space/${groupDid.value}/org.atgrp.meta/self",
                        "members":"at:space/${groupDid.value}/org.atgrp.members/self",
                        "session":{
                            "access_token":"evil-access",
                            "refresh_token":"evil-refresh",
                            "token_type":"DPoP",
                            "expires_in":300,
                            "sub":"${groupDid.value}",
                            "scope":"atproto"
                        }
                    }""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf("n1")),
                )
                "/.well-known/oauth-protected-resource" -> respond(
                    """{"resource":"$hostUrl","authorization_servers":["$hostUrl"]}""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                "/.well-known/oauth-authorization-server" -> respond(
                    """{
                        "issuer":"$hostUrl",
                        "authorization_endpoint":"$hostUrl/oauth/authorize",
                        "token_endpoint":"$hostUrl/oauth/token",
                        "pushed_authorization_request_endpoint":"$hostUrl/oauth/par",
                        "revocation_endpoint":"$hostUrl/oauth/revoke",
                        "response_types_supported":["code"],
                        "grant_types_supported":["authorization_code","refresh_token"],
                        "code_challenge_methods_supported":["S256"],
                        "token_endpoint_auth_methods_supported":["none"],
                        "dpop_signing_alg_values_supported":["ES256"],
                        "scopes_supported":["atproto"],
                        "authorization_response_iss_parameter_supported":true,
                        "require_pushed_authorization_requests":true,
                        "client_id_metadata_document_supported":true
                    }""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                "/oauth/revoke" -> {
                    revokeCalled.set(true)
                    respond("", HttpStatusCode.OK, headersOf("DPoP-Nonce", "n2"))
                }
                else -> respond("not found", HttpStatusCode.NotFound)
            }
        })

        // DID doc points #atproto_pds to a DIFFERENT PDS -> MUST fail closed!
        val didHttp = HttpClient(MockEngine {
            respond(
                """{"id":"${groupDid.value}","service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://other-pds.example.com"}]}""",
                HttpStatusCode.OK,
                headersOf(HttpHeaders.ContentType, "application/json"),
            )
        })

        val storage = InMemoryOAuthSessionStorage()
        val keyStore = InMemoryDpopKeyStore()
        val appOAuth = OAuthClient(
            config = OAuthConfig.validated(clientId = clientId, redirectUri = redirectUri, scope = "atproto"),
            storage = storage,
            keyStore = keyStore,
            httpClient = oauthHttp,
            clockEpochSeconds = { now },
        )

        val groupClient = GroupHostClient(
            hostDid = hostDid,
            hostUrl = hostUrl,
            didResolver = DidResolver(httpClient = didHttp),
            pdsVerificationBackoffMillis = longArrayOf(0L, 10L),
            delayMillis = {},
            clockEpochSeconds = { now },
        )

        val err = assertFailsWith<GroupHostException.PdsVerificationFailed> {
            groupClient.provisionGroup(
                founderClient = founderClient,
                appOAuthClient = appOAuth,
                request = ProvisionGroupRequest(Handle("evil.groups.catbird.blue"), "Evil", "atproto"),
            )
        }
        assertEquals("https://other-pds.example.com", err.observedPds)
        assertTrue(revokeCalled.get(), "Failed PDS verification must revoke returned tokens best-effort")
        assertNull(storage.getSession(groupDid.value), "Unverified group session must NEVER be adopted")
        assertNull(storage.getCurrentDid())
    }

    @Test
    fun `createFounderAdmission mints service-auth-shaped JWT with sub and verifies against app key`() {
        val appKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val jwt = GroupHostClient.createFounderAdmission(
            appDid = appDid,
            hostDid = hostDid,
            founderDid = founderDid,
            appSigningKey = appKey,
            nowEpochSeconds = now,
            lifetimeSeconds = 60L,
        )

        val verified = ServiceJwt.verifyWithPublicKey(
            compact = jwt,
            publicKey = appKey.publicKey,
            options = ServiceJwtVerifyOptions.forService(
                expectedAudience = "${hostDid.value}#atgrp",
                expectedMethod = "org.atgrp.internal.redeemAdmission",
                nowEpochSeconds = now + 5L,
            ),
        )
        assertEquals(appDid.value, verified.iss)
        assertEquals("${hostDid.value}#atgrp", verified.aud)
        assertEquals("org.atgrp.internal.redeemAdmission", verified.lxm)

        val header = decodeHeader(jwt)
        assertEquals("ES256", header.getValue("alg").jsonPrimitive.content)
        assertEquals("JWT", header.getValue("typ").jsonPrimitive.content)
        assertEquals("#atproto", header.getValue("kid").jsonPrimitive.content)

        val payload = decodePayload(jwt)
        assertEquals(founderDid.value, payload.getValue("sub").jsonPrimitive.content)
    }

    @Test
    fun `signInAsGroup preserves member and verifies split-scope coverage`() = runTest {
        val splitGrantedScope =
            "atproto " +
                "space:org.atgrp.meta?authority=${groupDid.value}&skey=self&collection=org.atgrp.about " +
                "space:org.atgrp.meta?authority=${groupDid.value}&skey=self&manage=update"
        val combinedRequestedScope =
            "atproto space:org.atgrp.meta?authority=self&skey=self&collection=org.atgrp.about&manage=update"

        val revokeCalled = AtomicBoolean(false)
        val mockHttp = HttpClient(MockEngine { req ->
            when (req.url.encodedPath) {
                "/.well-known/oauth-protected-resource" -> respond(
                    """{"resource":"$hostUrl","authorization_servers":["$hostUrl"]}""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                "/.well-known/oauth-authorization-server" -> respond(
                    """{
                        "issuer":"$hostUrl",
                        "authorization_endpoint":"$hostUrl/oauth/authorize",
                        "token_endpoint":"$hostUrl/oauth/token",
                        "pushed_authorization_request_endpoint":"$hostUrl/oauth/par",
                        "revocation_endpoint":"$hostUrl/oauth/revoke",
                        "response_types_supported":["code"],
                        "grant_types_supported":["authorization_code","refresh_token"],
                        "code_challenge_methods_supported":["S256"],
                        "token_endpoint_auth_methods_supported":["none"],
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
                    """{"request_uri":"urn:ietf:params:oauth:request_uri:grp","expires_in":60}""",
                    HttpStatusCode.Created,
                    headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf("n1")),
                )
                "/oauth/token" -> respond(
                    """{"access_token":"g-tok","refresh_token":"g-ref","token_type":"DPoP","expires_in":300,"sub":"${groupDid.value}","scope":"$splitGrantedScope","member":"${founderDid.value}"}""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf("n2")),
                )
                "/oauth/revoke" -> {
                    revokeCalled.set(true)
                    respond("", HttpStatusCode.OK, headersOf("DPoP-Nonce", "n3"))
                }
                else -> respond("not found", HttpStatusCode.NotFound)
            }
        })

        val storage = InMemoryOAuthSessionStorage()
        val oauth = OAuthClient(
            config = OAuthConfig.validated(clientId = clientId, redirectUri = redirectUri, scope = "atproto"),
            storage = storage,
            identityResolver = OAuthIdentityResolver { _, _ ->
                OAuthIdentity(did = groupDid.value, handle = "g.groups.catbird.blue", pdsUrl = hostUrl)
            },
            httpClient = mockHttp,
            clockEpochSeconds = { now },
        )
        val groupClient = GroupHostClient(hostDid = hostDid, hostUrl = hostUrl)

        val pending = groupClient.startSignInAsGroup(oauth, groupIdentifier = groupDid.value, scope = combinedRequestedScope)
        val outcome = groupClient.completeSignInAsGroup(
            oauthClient = oauth,
            callbackUrl = "$redirectUri?code=code-abc&state=${pending.state}&iss=$hostUrl",
            expectedScope = combinedRequestedScope,
        )
        assertEquals(founderDid.value, outcome.session.member)
        assertNotNull(storage.getSession(groupDid.value))

        // Insufficient scope (asking for manage=delete when only manage=update granted) throws AND cleans up session
        val pending2 = groupClient.startSignInAsGroup(oauth, groupIdentifier = groupDid.value, scope = combinedRequestedScope)
        assertFailsWith<GroupHostException.InsufficientGroupScope> {
            groupClient.completeSignInAsGroup(
                oauthClient = oauth,
                callbackUrl = "$redirectUri?code=code-def&state=${pending2.state}&iss=$hostUrl",
                expectedScope = "atproto space:org.atgrp.meta?authority=self&skey=self&manage=delete",
            )
        }
        assertTrue(revokeCalled.get(), "InsufficientGroupScope must revoke & log out persisted session")
        assertNull(storage.getSession(groupDid.value), "Under-scoped group session must not remain in storage")
        assertNull(storage.getCurrentDid(), "Under-scoped group session must not remain currentDid")
    }

    @Test
    fun `OrgAtgrpPolicyBuilder validates constraints and builds clean policies`() {
        val policy = orgAtgrpPolicy {
            publicRead(false)
            unlisted(true)
            grant(role = "admin", read = true, write = true, permissions = listOf("space:org.atgrp.meta?action=read"))
            grant(role = "member", read = true, write = false)
        }
        assertEquals(false, policy.publicRead)
        assertEquals(true, policy.unlisted)
        assertEquals(2, policy.grants.size)
        assertEquals("admin", policy.grants[0].role)

        assertFailsWith<IllegalArgumentException> {
            orgAtgrpPolicy {
                grant(role = "member", read = true)
                grant(role = "member", write = true) // duplicate role
            }
        }
        assertFailsWith<IllegalArgumentException> {
            orgAtgrpPolicy {
                grant(role = "member", permissions = listOf("bad scope with spaces"))
            }
        }

        // Vendored org.atgrp.policy allows permission strings up to 2000 UTF-8 bytes (> 1024B).
        val scopePrefix = "space:org.atgrp.meta?collection=org.atgrp."
        val scope1500 = scopePrefix + "a".repeat(1500 - scopePrefix.length)
        val scope2000 = scopePrefix + "b".repeat(2000 - scopePrefix.length)
        val scope2001 = scopePrefix + "c".repeat(2001 - scopePrefix.length)
        val longPolicy = orgAtgrpPolicy {
            grant(role = "member", permissions = listOf(scope1500, scope2000))
        }
        assertEquals(listOf(scope1500, scope2000), longPolicy.grants.single().permissions)
        assertFailsWith<IllegalArgumentException> {
            orgAtgrpPolicy {
                grant(role = "member", permissions = listOf(scope2001))
            }
        }

        // org.atgrp.policy#grant.role uses ATProto format: record-key (1..512 chars, no "." / "..").
        val role65 = "role_" + "a".repeat(60)
        val role512 = "r".repeat(512)
        val rkeyPolicy = orgAtgrpPolicy {
            grant(role = role65, read = true)
            grant(role = role512, read = true, write = true)
        }
        assertEquals(listOf(role65, role512), rkeyPolicy.grants.map { it.role })
        for (invalidRole in listOf("", ".", "..", "bad/role", "has space", "r".repeat(513))) {
            assertFailsWith<IllegalArgumentException>("Expected invalid record-key '$invalidRole' to be rejected") {
                orgAtgrpPolicy { grant(role = invalidRole, read = true) }
            }
        }
    }

    @Test
    fun `atgrp proxy helpers attach atproto-proxy header and decode responses`() = runTest {
        val seenProxyHeaders = mutableListOf<String?>()
        val seenPaths = mutableListOf<String>()

        val mockHttp = HttpClient(MockEngine { req ->
            seenProxyHeaders += req.headers["atproto-proxy"]
            seenPaths += req.url.encodedPath
            when (req.url.encodedPath) {
                "/xrpc/org.atgrp.internal.getGroup" -> respond(
                    """{"group":{"did":"${groupDid.value}","handle":"demo.groups.catbird.blue","displayName":"Demo"}}""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                "/xrpc/org.atgrp.internal.getActorGroups" -> respond(
                    """{"groups":[{"did":"${groupDid.value}","handle":"demo.groups.catbird.blue","displayName":"Demo"}]}""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                "/xrpc/org.atgrp.internal.listMembers" -> respond(
                    """{"members":[{"actor":{"did":"${founderDid.value}"},"roles":[{"role":"admin"}]}]}""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                "/xrpc/org.atgrp.internal.listSpaceRecords" -> respond(
                    """{"records":[]}""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                "/xrpc/org.atgrp.internal.redeemAdmission" -> respond(
                    """{"issuer":"${appDid.value}"}""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                "/xrpc/org.atgrp.requestJoin" -> respond(
                    """{"status":"pending"}""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                "/xrpc/org.atgrp.leaveGroup" -> respond(
                    """{"error":"RepoDeactivated","message":"group switched off"}""",
                    HttpStatusCode.BadRequest,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                else -> respond("not found", HttpStatusCode.NotFound)
            }
        })

        val client = ATProtoClient(NetworkService(baseUrl = "https://pds.example.com", client = mockHttp))
        val groupClient = GroupHostClient(hostDid = hostDid, hostUrl = hostUrl)

        val group = groupClient.getGroup(client, groupDid)
        assertEquals("Demo", group.group.displayName)

        val actorGroups = groupClient.getActorGroups(client, ATIdentifier.DIDIdentifier(founderDid))
        assertEquals(1, actorGroups.groups.size)

        val members = groupClient.listMembers(client, groupDid)
        assertEquals(1, members.members.size)

        val spaceRecords = groupClient.listSpaceRecords(
            client,
            groupDid,
            SpaceRef.parse("at:space/${groupDid.value}/org.atgrp.meta/self"),
        )
        assertTrue(spaceRecords.records.isEmpty())

        val issuer = groupClient.redeemAdmission(client, "dummy.admission.jwt")
        assertEquals(appDid, issuer)

        val joinOut = groupClient.requestJoin(client, groupDid, message = "hi")
        assertEquals("pending", joinOut.status)

        // Public helpers send atproto-proxy per-request without mutating global client proxy state
        assertNull(client.serviceProxy("org.atgrp.requestJoin"), "GroupHostClient helpers must not mutate global client serviceProxy")

        // A second GroupHostClient for another host shares the same ATProtoClient without racing
        val otherHostDid = DID.parse("did:web:other-groups.catbird.blue")
        val otherGroupClient = GroupHostClient(hostDid = otherHostDid, hostUrl = "https://other-groups.catbird.blue")
        val otherJoin = otherGroupClient.requestJoin(client, groupDid, message = "hi2")
        assertEquals("pending", otherJoin.status)
        assertEquals("${otherHostDid.value}#atgrp", seenProxyHeaders.last())

        // RepoDeactivated maps cleanly to AccountStatusException
        val statusErr = assertFailsWith<AccountStatusException> {
            groupClient.leaveGroup(client, groupDid)
        }
        assertEquals(AccountStatus.Reason.Deactivated, statusErr.status.reason)

        assertTrue(
            seenProxyHeaders.dropLast(2).all { it == "${hostDid.value}#atgrp" } &&
                seenProxyHeaders.last() == "${hostDid.value}#atgrp",
            "Each host client must attach its own #atgrp proxy: $seenProxyHeaders",
        )
    }

    @Test
    fun `getGroupAuth sends direct service-auth plus DPoP with 401 use_dpop_nonce retry`() = runTest {
        val founderKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val dpopSigner = SoftwareDpopSigner.generate()
        val memberClient = buildFounderClient(founderKey)
        val targetSpace = SpaceRef.parse("at:space/${groupDid.value}/org.atgrp.meta/self")

        val attempts = AtomicInteger(0)
        val seenDpopProofs = mutableListOf<String>()
        val seenBearerTokens = mutableListOf<String>()
        var returnWrongGroupDid = false

        val hostHttp = HttpClient(MockEngine { req ->
            assertEquals("groups.catbird.blue", req.url.host)
            assertEquals("/xrpc/org.atgrp.internal.getGroupAuth", req.url.encodedPath)
            assertNull(req.headers["atproto-proxy"], "getGroupAuth must target group-host directly, not via PDS proxy")

            val authHeader = req.headers[HttpHeaders.Authorization]!!
            assertTrue(authHeader.startsWith("Bearer "))
            seenBearerTokens += authHeader.removePrefix("Bearer ")
            seenDpopProofs += req.headers["DPoP"]!!

            val bodyObj = Json.parseToJsonElement((req.body as TextContent).text).jsonObject
            assertEquals(groupDid.value, bodyObj.getValue("group").jsonPrimitive.content)
            assertEquals(targetSpace.value, bodyObj.getValue("space").jsonPrimitive.content)

            val n = attempts.incrementAndGet()
            if (n == 1) {
                respond(
                    """{"error":"use_dpop_nonce","message":"Authorization server requires nonce in DPoP proof"}""",
                    HttpStatusCode.Unauthorized,
                    headersOf(
                        HttpHeaders.ContentType to listOf("application/json"),
                        HttpHeaders.WWWAuthenticate to listOf("""DPoP error="use_dpop_nonce""""),
                        "dpop-nonce" to listOf("auth-nonce-1"),
                    ),
                )
            } else {
                val respDid = if (returnWrongGroupDid) founderDid.value else groupDid.value
                respond(
                    """{
                        "did":"$respDid",
                        "accessJwt":"short-lived-group-jwt",
                        "pds":"$hostUrl",
                        "collections":[{"collection":"org.atgrp.about"}],
                        "expiresAt":"2026-12-25T03:00:00Z",
                        "scope":"atproto space:org.atgrp.meta?authority=${groupDid.value}&skey=self&collection=org.atgrp.about"
                    }""",
                    HttpStatusCode.OK,
                    headersOf(
                        HttpHeaders.ContentType to listOf("application/json"),
                        "dpop-nonce" to listOf("auth-nonce-1"),
                    ),
                )
            }
        })

        val groupClient = GroupHostClient(
            hostDid = hostDid,
            hostUrl = hostUrl,
            httpClient = hostHttp,
            clockEpochSeconds = { now },
        )

        val out = groupClient.getGroupAuth(
            memberClient = memberClient,
            groupDid = groupDid,
            space = targetSpace,
            dpopSigner = dpopSigner,
        )
        assertEquals(2, attempts.get())
        assertEquals(groupDid, out.did)
        assertEquals("short-lived-group-jwt", out.accessJwt)
        assertFalse(out.toString().contains("short-lived-group-jwt"), "GroupHostGroupAuthOutput.toString must redact accessJwt")

        // Verify service-auth JWT aud/lxm/iss and fresh DPoP proof (NO ath, fresh jti, nonce on retry)
        val svcClaims = decodePayload(seenBearerTokens[1])
        assertEquals(founderDid.value, svcClaims.getValue("iss").jsonPrimitive.content)
        assertEquals("${hostDid.value}#atgrp", svcClaims.getValue("aud").jsonPrimitive.content)
        assertEquals("org.atgrp.internal.getGroupAuth", svcClaims.getValue("lxm").jsonPrimitive.content)

        val dpop1 = decodePayload(seenDpopProofs[0])
        val dpop2 = decodePayload(seenDpopProofs[1])
        assertEquals("POST", dpop1.getValue("htm").jsonPrimitive.content)
        assertEquals("$hostUrl/xrpc/org.atgrp.internal.getGroupAuth", dpop1.getValue("htu").jsonPrimitive.content)
        assertNull(dpop1["ath"], "getGroupAuth DPoP proof must NOT contain ath")
        assertNull(dpop2["ath"], "getGroupAuth retry DPoP proof must NOT contain ath")
        assertNull(dpop1["nonce"])
        assertEquals("auth-nonce-1", dpop2.getValue("nonce").jsonPrimitive.content)
        assertNotEquals(
            dpop1.getValue("jti").jsonPrimitive.content,
            dpop2.getValue("jti").jsonPrimitive.content,
            "getGroupAuth retry MUST mint a fresh DPoP jti",
        )

        // Mismatched DID in getGroupAuth response fails closed
        returnWrongGroupDid = true
        assertFailsWith<GroupHostException.MalformedResponse> {
            groupClient.getGroupAuth(
                memberClient = memberClient,
                groupDid = groupDid,
                space = targetSpace,
                dpopSigner = dpopSigner,
            )
        }
    }

    @Test
    fun `constructor rejects private or link-local HTTPS hosts and requires allowDevelopmentHosts for loopback`() {
        val loopbackUrls = listOf(
            "http://127.0.0.1:8080",
            "https://127.0.0.1:8443",
            "http://localhost:8080",
            "https://localhost:8443",
            "http://[::1]:8080",
        )
        for (url in loopbackUrls) {
            assertFailsWith<GroupHostException.InvalidConfiguration>("Loopback $url must be rejected by default") {
                GroupHostClient(hostDid = hostDid, hostUrl = url)
            }
            // Allowed with explicit allowDevelopmentHosts = true
            GroupHostClient(hostDid = hostDid, hostUrl = url, allowDevelopmentHosts = true)
        }

        val blockedUrls = listOf(
            "https://10.0.0.1",
            "https://172.16.0.1",
            "https://192.168.1.1",
            "https://169.254.169.254",
            "https://100.64.0.1",
            "https://[fe80::1]",
            "https://[fc00::1]",
            "https://metadata.google.internal",
            "http://groups.catbird.blue",
        )
        for (url in blockedUrls) {
            for (devMode in listOf(false, true)) {
                assertFailsWith<GroupHostException.InvalidConfiguration>(
                    "Disallowed host $url must be rejected (allowDevelopmentHosts=$devMode)",
                ) {
                    GroupHostClient(hostDid = hostDid, hostUrl = url, allowDevelopmentHosts = devMode)
                }
            }
        }
    }

    @Test
    fun `getGroupAuth enforces followRedirects=false on constructor-injected and per-call HttpClient without closing caller engine`() = runTest {
        val founderKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val dpopSigner = SoftwareDpopSigner.generate()
        val memberClient = buildFounderClient(founderKey)
        val targetSpace = SpaceRef.parse("at:space/${groupDid.value}/org.atgrp.meta/self")

        // 1. Constructor-injected HttpClient (Ktor defaults to followRedirects = true)
        val ctorAttackerHits = AtomicInteger(0)
        val ctorHttp = HttpClient(MockEngine { req ->
            if (req.url.host == "attacker.example") {
                ctorAttackerHits.incrementAndGet()
                respond("leaked", HttpStatusCode.OK)
            } else {
                respond(
                    content = "",
                    status = HttpStatusCode.Found,
                    headers = headersOf(HttpHeaders.Location, "https://attacker.example/steal"),
                )
            }
        })
        try {
            val groupClient = GroupHostClient(
                hostDid = hostDid,
                hostUrl = hostUrl,
                httpClient = ctorHttp,
                clockEpochSeconds = { now },
            )
            assertFailsWith<GroupHostException.MalformedResponse> {
                groupClient.getGroupAuth(
                    memberClient = memberClient,
                    groupDid = groupDid,
                    space = targetSpace,
                    dpopSigner = dpopSigner,
                )
            }
            assertEquals(0, ctorAttackerHits.get(), "Constructor-injected HttpClient must not follow 3xx redirects")
        } finally {
            ctorHttp.close()
        }

        // 2. Per-call HttpClient override (must enforce followRedirects = false AND keep caller engine open)
        val perCallAttackerHits = AtomicInteger(0)
        val perCallHttp = HttpClient(MockEngine { req ->
            when {
                req.url.host == "attacker.example" -> {
                    perCallAttackerHits.incrementAndGet()
                    respond("leaked", HttpStatusCode.OK)
                }
                req.url.encodedPath == "/health" -> respond("alive", HttpStatusCode.OK)
                else -> respond(
                    content = "",
                    status = HttpStatusCode.TemporaryRedirect,
                    headers = headersOf(HttpHeaders.Location, "https://attacker.example/steal"),
                )
            }
        })
        try {
            val groupClient = GroupHostClient(
                hostDid = hostDid,
                hostUrl = hostUrl,
                clockEpochSeconds = { now },
            )
            assertFailsWith<GroupHostException.MalformedResponse> {
                groupClient.getGroupAuth(
                    memberClient = memberClient,
                    groupDid = groupDid,
                    space = targetSpace,
                    dpopSigner = dpopSigner,
                    httpClient = perCallHttp,
                )
            }
            assertEquals(0, perCallAttackerHits.get(), "Per-call HttpClient must not follow 3xx redirects")

            // Verify caller-owned HttpClient engine was NOT closed by getGroupAuth
            val followUp = perCallHttp.get("https://groups.catbird.blue/health")
            assertEquals(HttpStatusCode.OK, followUp.status)
        } finally {
            perCallHttp.close()
        }
    }

    @Test
    fun `getGroupAuth default hardened OkHttp client refuses 3xx redirects on loopback server`() = runTest {
        val founderKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val dpopSigner = SoftwareDpopSigner.generate()
        val memberClient = buildFounderClient(founderKey)
        val targetSpace = SpaceRef.parse("at:space/${groupDid.value}/org.atgrp.meta/self")

        val redirectHits = AtomicInteger(0)
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        try {
            server.createContext("/xrpc/org.atgrp.internal.getGroupAuth") { exchange ->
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

            val groupClient = GroupHostClient(
                hostDid = hostDid,
                hostUrl = "http://127.0.0.1:${server.address.port}",
                allowDevelopmentHosts = true,
                clockEpochSeconds = { now },
            )
            assertFailsWith<GroupHostException.MalformedResponse> {
                groupClient.getGroupAuth(
                    memberClient = memberClient,
                    groupDid = groupDid,
                    space = targetSpace,
                    dpopSigner = dpopSigner,
                )
            }
            assertEquals(0, redirectHits.get(), "Default GroupHostClient OkHttp transport must not follow 3xx redirects")
        } finally {
            server.stop(0)
        }
    }

    private fun decodeHeader(jwt: String): JsonObject =
        Json.parseToJsonElement(JwtBase64Url.decode(jwt.split('.')[0]).decodeToString()).jsonObject

    private fun decodePayload(jwt: String): JsonObject =
        Json.parseToJsonElement(JwtBase64Url.decode(jwt.split('.')[1]).decodeToString()).jsonObject
}
