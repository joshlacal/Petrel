package blue.catbird.petrel.auth.oauth

import blue.catbird.petrel.auth.ClientAuth
import blue.catbird.petrel.auth.KeyPairAssertionSigner
import blue.catbird.petrel.auth.OAuthConfig
import blue.catbird.petrel.auth.dpop.DpopNonceStore
import blue.catbird.petrel.auth.dpop.DpopProof
import blue.catbird.petrel.auth.dpop.SoftwareDpopSigner
import blue.catbird.petrel.auth.service.JwtBase64Url
import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.generated.getSession
import blue.catbird.petrel.identity.BoundedTtlIdentityCache
import blue.catbird.petrel.identity.DidResolver
import blue.catbird.petrel.identity.IdentityCachePolicy
import blue.catbird.petrel.identity.IdentityResolver
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.engine.mock.toByteArray
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import java.net.URI
import java.net.URLDecoder
import java.net.URLEncoder
import java.security.MessageDigest
import java.util.Collections
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class OAuthClientTest {

    companion object {
        private const val ISSUER = "https://auth.example.com"
        private const val PDS = "https://pds.example.com"
        private const val CAB = "https://cab.example.com"
        private const val USER_DID = "did:plc:z72i7hdynmk6r22z27h6tvur"
        private const val USER_HANDLE = "alice.example.com"
        private const val CLIENT_ID = "https://app.example.com/client-metadata.json"
        private const val REDIRECT_URI = "https://app.example.com/callback"
        private const val NOW = 1_700_000_000L
    }

    @Test
    fun `OAuth uses one validated DID document even when the identity cache has expired`() = runTest {
        val requests = AtomicInteger()
        val client = HttpClient(MockEngine {
            val endpoint = if (requests.incrementAndGet() == 1) PDS else "https://other.example.com"
            respond(
                """{"id":"$USER_DID","service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"$endpoint"}]}""",
                HttpStatusCode.OK,
                headersOf(HttpHeaders.ContentType, "application/json"),
            )
        })
        val clock = AtomicLong()
        val resolver = DefaultHttpOAuthIdentityResolver(IdentityResolver(
            didResolver = DidResolver(httpClient = client),
            cache = BoundedTtlIdentityCache(IdentityCachePolicy(positiveTtlMillis = 0)),
            clockMillis = clock::incrementAndGet,
        ))
        val identity = resolver.resolveIdentity(USER_DID, forceRefresh = true)
        assertEquals(PDS, identity.pdsUrl)
        assertEquals(1, requests.get())
    }

    private fun sampleAsMetadataJson(issuer: String = ISSUER, pds: String = PDS): String = """
        {
          "issuer": "$issuer",
          "authorization_endpoint": "$issuer/oauth/authorize",
          "token_endpoint": "$issuer/oauth/token",
          "pushed_authorization_request_endpoint": "$issuer/oauth/par",
          "revocation_endpoint": "$issuer/oauth/revoke",
          "response_types_supported": ["code"],
          "grant_types_supported": ["authorization_code", "refresh_token"],
          "code_challenge_methods_supported": ["S256"],
          "token_endpoint_auth_methods_supported": ["none", "private_key_jwt"],
          "token_endpoint_auth_signing_alg_values_supported": ["ES256"],
          "scopes_supported": ["atproto", "transition:generic"],
          "dpop_signing_alg_values_supported": ["ES256"],
          "authorization_response_iss_parameter_supported": true,
          "require_pushed_authorization_requests": true,
          "client_id_metadata_document_supported": true,
          "protected_resources": ["$pds"]
        }
    """.trimIndent()

    private fun parseForm(body: String): Map<String, String> =
        body.split('&').filter { it.isNotEmpty() }.associate { pair ->
            val eq = pair.indexOf('=')
            val k = URLDecoder.decode(if (eq >= 0) pair.substring(0, eq) else pair, Charsets.UTF_8)
            val v = if (eq >= 0) URLDecoder.decode(pair.substring(eq + 1), Charsets.UTF_8) else ""
            k to v
        }

    @Test
    fun generatedFacadeKeepsConfiguredClientAndRedirect() {
        val config = OAuthConfig.validated(clientId = CLIENT_ID, redirectUri = REDIRECT_URI)
        val client = ATProtoClient()
        try {
            client.configureOAuth(config)
            assertEquals(config, client.authService?.oauthClient?.config)
        } finally {
            client.close()
        }
    }

    @Test
    fun pkceDpopThumbprintNonceStoreAndMetadataHardening() = runTest {
        // RFC 7636 Appendix B S256 test vector
        assertEquals(
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
            Pkce.computeChallengeS256("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
        )

        val dpopSigner = SoftwareDpopSigner.generate()
        val jkt = dpopSigner.thumbprint()
        assertEquals(43, jkt.length)

        val proof1 = DpopProof.create(
            signer = dpopSigner,
            method = "POST",
            targetUrl = "https://EXAMPLE.com:443/oauth/token?secret=1#frag",
            nowEpochSeconds = NOW,
            accessToken = "tok-123",
            nonce = "nonce-1",
        )
        val proof2 = DpopProof.create(
            signer = dpopSigner,
            method = "POST",
            targetUrl = "https://example.com/oauth/token",
            nowEpochSeconds = NOW + 1,
            accessToken = "tok-123",
            nonce = "nonce-2",
        )
        val parts1 = proof1.split('.')
        val parts2 = proof2.split('.')
        val hdr = Json.parseToJsonElement(JwtBase64Url.decode(parts1[0]).decodeToString()).jsonObject
        val clm1 = Json.parseToJsonElement(JwtBase64Url.decode(parts1[1]).decodeToString()).jsonObject
        val clm2 = Json.parseToJsonElement(JwtBase64Url.decode(parts2[1]).decodeToString()).jsonObject

        assertEquals("dpop+jwt", hdr.getValue("typ").jsonPrimitive.content)
        assertEquals("ES256", hdr.getValue("alg").jsonPrimitive.content)
        assertEquals(4, hdr.getValue("jwk").jsonObject.size)
        assertNotEquals(clm1.getValue("jti"), clm2.getValue("jti"))
        assertEquals("https://example.com/oauth/token", clm1.getValue("htu").jsonPrimitive.content)
        assertEquals(
            JwtBase64Url.encode(MessageDigest.getInstance("SHA-256").digest("tok-123".encodeToByteArray())),
            clm1.getValue("ath").jsonPrimitive.content,
        )

        // Nonce store scoped to (jkt, canonicalOrigin)
        val store = DpopNonceStore()
        store.put("k1", "https://auth.example.com:443/oauth/par", "n-a")
        store.put("k2", "https://auth.example.com/oauth/par", "n-b")
        assertEquals("n-a", store.get("k1", "https://auth.example.com/oauth/token"))
        assertNull(store.get("k1", "https://auth.example.com:8443/oauth/token"))
        store.clearKey("k1")
        assertNull(store.get("k1", "https://auth.example.com/oauth/token"))
        assertEquals("n-b", store.get("k2", "https://auth.example.com/oauth/token"))

        // WWW-Authenticate multi-challenge parsing
        assertTrue(DpopProof.wwwAuthenticateHasError(listOf("""Basic realm="x", DPoP error="use_dpop_nonce""""), "use_dpop_nonce"))
        assertFalse(DpopProof.wwwAuthenticateHasError(listOf("""DPoP realm="x", Basic error="use_dpop_nonce""""), "use_dpop_nonce"))

        // Metadata SSRF & cleartext & "none" signing alg rejection
        for (badOrigin in listOf(
            "http://auth.example.com",
            "https://auth.example.com/",
            "https://auth.example.com:443",
            "https://10.0.0.1",
            "https://169.254.169.254",
            "http://127.1:8080",
            "https://sub.localhost",
            "https://localhost.",
        )) {
            assertFailsWith<OAuthMetadataException.InvalidOrigin>(badOrigin) {
                OAuthOriginPolicy.requireCanonicalOrigin(badOrigin)
            }
        }
    }

    @Test
    fun fullOAuthFlowAcrossPublicPrivateKeyJwtAndCabPlusSingleFlightRefreshAndRevoke() = runTest {
        val clientAssertionKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val cabSigningKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)

        val authModes = listOf(
            "public" to OAuthConfig.loopback(port = 53124, path = "/callback"),
            "private_key_jwt" to OAuthConfig.validated(
                clientId = CLIENT_ID,
                redirectUri = REDIRECT_URI,
                authentication = ClientAuth.PrivateKeyJwt(KeyPairAssertionSigner("key-1", clientAssertionKey)),
            ),
            "cab" to OAuthConfig.validated(
                clientId = CLIENT_ID,
                redirectUri = REDIRECT_URI,
                authentication = ClientAuth.Cab(backendUrl = CAB, clientId = CLIENT_ID),
            ),
        )

        for ((label, cfg) in authModes) {
            val parNonceAnswered = AtomicInteger(0)
            val cabNonceAnswered = AtomicInteger(0)
            val refreshCount = AtomicInteger(0)
            val revokedTokens = Collections.synchronizedList(ArrayList<String>())
            val seenAssertionJtis = Collections.synchronizedSet(HashSet<String>())
            var includeResourceNonce = true
            var transientProofId: String? = null
            var savedState: String? = null
            var savedCodeChallenge: String? = null
            var issuedRefreshCount = 0

            val mock = HttpClient(MockEngine) {
                engine {
                    addHandler { req ->
                        // Ensure AS requests NEVER carry ambient Authorization headers
                        if (req.url.host == "auth.example.com" || req.url.host == "cab.example.com") {
                            assertNull(req.headers[HttpHeaders.Authorization], "AS/CAB must never receive Authorization")
                        }
                        val urlStr = req.url.toString()
                        when {
                            urlStr == "$PDS/.well-known/oauth-protected-resource" -> respond(
                                content = """{"resource":"$PDS","authorization_servers":["$ISSUER"]}""",
                                status = HttpStatusCode.OK,
                                headers = headersOf(HttpHeaders.ContentType, "application/json"),
                            )
                            urlStr == "$ISSUER/.well-known/oauth-authorization-server" -> respond(
                                content = sampleAsMetadataJson(),
                                status = HttpStatusCode.OK,
                                headers = headersOf(HttpHeaders.ContentType, "application/json"),
                            )
                            urlStr == "$CAB/oauth/client-assertion" -> {
                                val dpopHdr = req.headers["DPoP"] ?: error("missing DPoP on CAB")
                                val dpopParts = dpopHdr.split('.')
                                val dpopHdrObj = Json.parseToJsonElement(JwtBase64Url.decode(dpopParts[0]).decodeToString()).jsonObject
                                val dpopClmObj = Json.parseToJsonElement(JwtBase64Url.decode(dpopParts[1]).decodeToString()).jsonObject
                                if (cabNonceAnswered.getAndIncrement() % 2 == 0 && dpopClmObj["nonce"] == null) {
                                    respond(
                                        content = """{"error":"use_dpop_nonce"}""",
                                        status = HttpStatusCode.BadRequest,
                                        headers = headersOf(
                                            HttpHeaders.ContentType to listOf("application/json"),
                                            "DPoP-Nonce" to listOf("cab-nonce-1"),
                                        ),
                                    )
                                } else {
                                    val form = parseForm(req.body.toByteArray().decodeToString())
                                    val aud = form.getValue("aud")
                                    val jwkEl = dpopHdrObj.getValue("jwk").jsonObject
                                    val jkt = blue.catbird.petrel.auth.dpop.EcPublicJwk(
                                        x = jwkEl.getValue("x").jsonPrimitive.content,
                                        y = jwkEl.getValue("y").jsonPrimitive.content,
                                    ).thumbprint()
                                    val jti = "cab-jti-${seenAssertionJtis.size + 1}"
                                    val nowSec = dpopClmObj.getValue("iat").jsonPrimitive.content.toLong()
                                    val hdrB64 = JwtBase64Url.encode("""{"alg":"ES256","typ":"JWT","kid":"cab-1"}""".encodeToByteArray())
                                    val clmB64 = JwtBase64Url.encode(
                                        """{"iss":"$CLIENT_ID","sub":"$CLIENT_ID","aud":"$aud","jti":"$jti","iat":$nowSec,"exp":${nowSec + 60},"cnf":{"jkt":"$jkt"}}"""
                                            .encodeToByteArray(),
                                    )
                                    val input = "$hdrB64.$clmB64"
                                    val sig = cabSigningKey.sign(input.encodeToByteArray())
                                    val jwt = "$input.${JwtBase64Url.encode(sig)}"
                                    respond(
                                        content = """{"client_id":"$CLIENT_ID","client_assertion":"$jwt"}""",
                                        status = HttpStatusCode.OK,
                                        headers = headersOf(HttpHeaders.ContentType, "application/json"),
                                    )
                                }
                            }
                            urlStr == "$ISSUER/oauth/par" -> {
                                val form = parseForm(req.body.toByteArray().decodeToString())
                                if (label != "public") {
                                    val assertion = form.getValue("client_assertion")
                                    val jti = Json.parseToJsonElement(
                                        JwtBase64Url.decode(assertion.split('.')[1]).decodeToString(),
                                    ).jsonObject.getValue("jti").jsonPrimitive.content
                                    assertTrue(seenAssertionJtis.add(jti), "Client assertion jti must be fresh per attempt!")
                                }
                                if (parNonceAnswered.getAndIncrement() == 0) {
                                    respond(
                                        content = """{"error":"use_dpop_nonce"}""",
                                        status = HttpStatusCode.BadRequest,
                                        headers = headersOf(
                                            HttpHeaders.ContentType to listOf("application/json"),
                                            "DPoP-Nonce" to listOf("as-nonce-1"),
                                        ),
                                    )
                                } else {
                                    savedState = form.getValue("state")
                                    savedCodeChallenge = form.getValue("code_challenge")
                                    assertEquals("S256", form["code_challenge_method"])
                                    respond(
                                        content = """{"request_uri":"urn:ietf:params:oauth:request_uri:req-1","expires_in":90}""",
                                        status = HttpStatusCode.Created,
                                        headers = headersOf(
                                            HttpHeaders.ContentType to listOf("application/json"),
                                            "DPoP-Nonce" to listOf("as-nonce-2"),
                                        ),
                                    )
                                }
                            }
                            urlStr == "$ISSUER/oauth/token" -> {
                                val form = parseForm(req.body.toByteArray().decodeToString())
                                if (label != "public") {
                                    val assertion = form.getValue("client_assertion")
                                    val jti = Json.parseToJsonElement(
                                        JwtBase64Url.decode(assertion.split('.')[1]).decodeToString(),
                                    ).jsonObject.getValue("jti").jsonPrimitive.content
                                    assertTrue(seenAssertionJtis.add(jti), "Client assertion jti must be fresh on token endpoint!")
                                }
                                when (form["grant_type"]) {
                                    "authorization_code" -> {
                                        val verifier = form.getValue("code_verifier")
                                        assertEquals(savedCodeChallenge, Pkce.computeChallengeS256(verifier))
                                        respond(
                                            content = """
                                                {
                                                  "access_token": "at-initial-$label",
                                                  "refresh_token": "rt-initial-$label",
                                                  "token_type": "DPoP",
                                                  "expires_in": 300,
                                                  "sub": "$USER_DID",
                                                  "scope": "atproto transition:generic"
                                                }
                                            """.trimIndent(),
                                            status = HttpStatusCode.OK,
                                            headers = headersOf(
                                                HttpHeaders.ContentType to listOf("application/json"),
                                                "DPoP-Nonce" to listOf("as-nonce-3"),
                                            ),
                                        )
                                    }
                                    "refresh_token" -> {
                                        refreshCount.incrementAndGet()
                                        val n = ++issuedRefreshCount
                                        respond(
                                            content = """
                                                {
                                                  "access_token": "at-rotated-$label-$n",
                                                  "refresh_token": "rt-rotated-$label-$n",
                                                  "token_type": "DPoP",
                                                  "expires_in": 300,
                                                  "sub": "$USER_DID",
                                                  "scope": "atproto transition:generic"
                                                }
                                            """.trimIndent(),
                                            status = HttpStatusCode.OK,
                                            headers = headersOf(
                                                HttpHeaders.ContentType to listOf("application/json"),
                                                "DPoP-Nonce" to listOf("as-nonce-refresh-$n"),
                                            ),
                                        )
                                    }
                                    else -> error("unexpected grant_type")
                                }
                            }
                            urlStr == "$ISSUER/oauth/revoke" -> {
                                val form = parseForm(req.body.toByteArray().decodeToString())
                                revokedTokens.add(form.getValue("token"))
                                respond(
                                    content = "",
                                    status = HttpStatusCode.OK,
                                    headers = headersOf("DPoP-Nonce", "as-nonce-rev"),
                                )
                            }
                            urlStr == "$PDS/xrpc/com.atproto.server.getSession" -> {
                                val authHdr = req.headers[HttpHeaders.Authorization] ?: ""
                                val dpopHdr = req.headers["DPoP"] ?: error("missing DPoP on PDS")
                                val dpopClaims = Json.parseToJsonElement(
                                    JwtBase64Url.decode(dpopHdr.split('.')[1]).decodeToString(),
                                ).jsonObject
                                if (dpopClaims["nonce"] == null) {
                                    respond(
                                        content = """{"error":"use_dpop_nonce"}""",
                                        status = HttpStatusCode.Unauthorized,
                                        headers = headersOf(
                                            HttpHeaders.WWWAuthenticate to listOf("""DPoP error="use_dpop_nonce""""),
                                            "DPoP-Nonce" to listOf("pds-nonce-1"),
                                        ),
                                    )
                                } else if (authHdr == "DPoP at-initial-$label") {
                                    // Simulate expired initial token to test automatic 401 refresh + retry!
                                    respond(
                                        content = """{"error":"ExpiredToken"}""",
                                        status = HttpStatusCode.Unauthorized,
                                        headers = headersOf(
                                            HttpHeaders.ContentType to listOf("application/json"),
                                            HttpHeaders.WWWAuthenticate to listOf("""DPoP error="invalid_token""""),
                                            "DPoP-Nonce" to listOf("pds-nonce-2"),
                                        ),
                                    )
                                } else if (transientProofId == null) {
                                    transientProofId = dpopClaims.getValue("jti").jsonPrimitive.content
                                    respond("busy", HttpStatusCode.ServiceUnavailable, headersOf(
                                        HttpHeaders.RetryAfter to listOf("0"),
                                        "DPoP-Nonce" to listOf("pds-nonce-busy"),
                                    ))
                                } else {
                                    assertNotEquals(transientProofId, dpopClaims.getValue("jti").jsonPrimitive.content)
                                    respond(
                                        content = """{"did":"$USER_DID","handle":"$USER_HANDLE"}""",
                                        status = HttpStatusCode.OK,
                                        headers = if (includeResourceNonce) headersOf(
                                            HttpHeaders.ContentType to listOf("application/json"),
                                            "DPoP-Nonce" to listOf("pds-nonce-3"),
                                        ) else headersOf(HttpHeaders.ContentType, "application/json"),
                                    )
                                }
                            }
                            else -> error("Unhandled mock URL: $urlStr")
                        }
                    }
                }
            }

            val clock = AtomicLong(NOW)
            val resolver = OAuthIdentityResolver { id, _ ->
                assertTrue(id == USER_HANDLE || id == USER_DID)
                OAuthIdentity(did = USER_DID, handle = USER_HANDLE, pdsUrl = PDS)
            }
            val atprotoClient = ATProtoClient("https://entryway.example.com")
            val authService = atprotoClient.configureDirectOAuth(
                config = cfg,
                identityResolver = resolver,
                httpClient = mock,
            )
            authService.configure(
                config = cfg,
                identityResolver = resolver,
                networkService = atprotoClient.networkService,
                httpClient = mock,
                clockEpochSeconds = { clock.get() },
            )

            val authorizeUrl = atprotoClient.startOAuthFlow(USER_HANDLE)
            val authUri = URI(authorizeUrl)
            assertEquals("auth.example.com", authUri.host)
            assertEquals("/oauth/authorize", authUri.rawPath)

            val state = requireNotNull(savedState)
            val callback = "${cfg.redirectUri}?code=auth-code-1&state=${URLEncoder.encode(state, Charsets.UTF_8)}&iss=${URLEncoder.encode(ISSUER, Charsets.UTF_8)}"
            val triple = atprotoClient.handleOAuthCallback(callback)
            assertEquals(Triple(USER_DID, USER_HANDLE, PDS), triple)
            assertEquals(SessionState.Active, authService.getSessionState())
            assertEquals(USER_DID, atprotoClient.getActiveDid())

            // Replaying the exact same callback URL MUST fail with UnknownState (state consumed before decode!)
            assertFailsWith<OAuthException.UnknownState> {
                atprotoClient.handleOAuthCallback(callback)
            }

            assertEquals(SessionState.Active, authService.getSessionState())
            // Generated XRPC must route to the account PDS and sign each retry.
            val network = atprotoClient.networkService
            assertFailsWith<IllegalStateException> {
                network.withDirectOAuthAccount("did:plc:other") { throw AssertionError("wrong account ran") }
            }
            val resource = network.withDirectOAuthAccount(USER_DID) {
                assertEquals(0, network.performRequest<Unit>("GET", "https://other.example/resource").responseCode)
                assertEquals(0, network.performRequest<Unit>("GET", "com.atproto.server.getSession",
                    headers = mapOf(HttpHeaders.Authorization to "Bearer other")).responseCode)
                atprotoClient.com.atproto.server.getSession()
            }
            assertEquals(200, resource.responseCode, resource.errorBody)
            assertEquals(USER_DID, resource.data?.did?.value)
            assertNotNull(transientProofId)
            assertEquals(1, refreshCount.get(), "401 should have triggered 1 single-flight refresh")

            val boundSession = network.directOAuthSession
            try {
                assertFailsWith<IllegalStateException> {
                    network.withDirectOAuthAccount(USER_DID) {
                        network.directOAuthSession = null
                        assertEquals(0, network.performRequest<Unit>("GET", "com.atproto.server.getSession").responseCode)
                    }
                }
            } finally {
                network.directOAuthSession = boundSession
            }
            includeResourceNonce = false
            val missingNonce = atprotoClient.com.atproto.server.getSession()
            assertEquals(0, missingNonce.responseCode)
            assertNull(missingNonce.data)
            assertEquals(OAuthException.MissingNonce().message, missingNonce.errorBody)

            // Single-flight concurrent refresh: 10 concurrent callers when token is near expiry -> 1 HTTP call!
            clock.set(NOW + 260) // Within 60s refresh margin of 300s lifetime
            val concurrentResults = (1..10).map {
                async { authService.oauthClient.refresh(USER_DID, force = false) }
            }.awaitAll()
            assertEquals(1, concurrentResults.map { it.accessToken }.toSet().size)
            assertEquals(2, refreshCount.get(), "10 concurrent due refreshes must coalesce into 1 token request")

            // Cross-origin request MUST NOT receive Authorization or DPoP headers
            assertTrue(authService.prepareAuthenticatedHeaders("GET", "https://evil.example.com/xrpc/foo").isEmpty())

            // A named logout of an account that is not the active one leaves the active session attached.
            val revokedBefore = revokedTokens.size
            authService.logout("did:plc:someoneelse")
            assertEquals(SessionState.Active, authService.getSessionState(), "named logout of another account ($label)")
            assertEquals(USER_DID, authService.getActiveDid())
            assertEquals(USER_DID, atprotoClient.networkService.authenticatedDID)
            assertNotNull(atprotoClient.networkService.directOAuthSession, "active session must stay attached ($label)")
            assertEquals(revokedBefore, revokedTokens.size, "an unknown account has nothing to revoke ($label)")

            // Logout revokes upstream refresh token and clears local session.
            // The named form, given the active account, must do exactly what logout() does.
            if (label == "public") authService.logout() else authService.logout(USER_DID)
            assertNull(atprotoClient.networkService.authenticatedDID)
            assertNull(atprotoClient.networkService.directOAuthSession)
            assertEquals(SessionState.None, authService.getSessionState())
            assertNull(authService.getActiveDid())
            assertTrue(revokedTokens.any { it.startsWith("rt-rotated-$label-") }, "Logout must revoke latest refresh token ($label)")
        }
    }

    @Test
    fun redirectRefusedAndSubMismatchRevokesIssuedToken() = runTest {
        val revoked = Collections.synchronizedList(ArrayList<String>())
        val mockRedirect = HttpClient(MockEngine) {
            engine {
                addHandler {
                    respond(
                        content = "",
                        status = HttpStatusCode.Found,
                        headers = headersOf(HttpHeaders.Location, "https://evil.example.com"),
                    )
                }
            }
        }
        val cfg = OAuthConfig.loopback(53124)
        val redirectClient = OAuthClient(config = cfg, httpClient = mockRedirect)
        assertFailsWith<OAuthException.Redirect> {
            redirectClient.discoverServer(ISSUER)
        }

        // Sub mismatch after token exchange revokes returned token and rejects
        val mockMismatch = HttpClient(MockEngine) {
            engine {
                addHandler { req ->
                    when (req.url.toString()) {
                        "$PDS/.well-known/oauth-protected-resource" -> respond(
                            content = """{"resource":"$PDS","authorization_servers":["$ISSUER"]}""",
                            status = HttpStatusCode.OK,
                            headers = headersOf(HttpHeaders.ContentType, "application/json"),
                        )
                        "$ISSUER/.well-known/oauth-authorization-server" -> respond(
                            content = sampleAsMetadataJson(),
                            status = HttpStatusCode.OK,
                            headers = headersOf(HttpHeaders.ContentType, "application/json"),
                        )
                        "$ISSUER/oauth/par" -> respond(
                            content = """{"request_uri":"urn:ietf:params:oauth:request_uri:r1"}""",
                            status = HttpStatusCode.Created,
                            headers = headersOf(
                                HttpHeaders.ContentType to listOf("application/json"),
                                "DPoP-Nonce" to listOf("n1"),
                            ),
                        )
                        "$ISSUER/oauth/token" -> respond(
                            content = """
                                {
                                  "access_token": "at-wrong-sub",
                                  "refresh_token": "rt-wrong-sub",
                                  "token_type": "DPoP",
                                  "expires_in": 300,
                                  "sub": "did:plc:differentuser234567234567",
                                  "scope": "atproto"
                                }
                            """.trimIndent(),
                            status = HttpStatusCode.OK,
                            headers = headersOf(
                                HttpHeaders.ContentType to listOf("application/json"),
                                "DPoP-Nonce" to listOf("n2"),
                            ),
                        )
                        "$ISSUER/oauth/revoke" -> {
                            revoked.add(parseForm(req.body.toByteArray().decodeToString()).getValue("token"))
                            respond("", HttpStatusCode.OK, headersOf("DPoP-Nonce", "n3"))
                        }
                        else -> error("Unexpected: ${req.url}")
                    }
                }
            }
        }
        val mismatchClient = OAuthClient(
            config = cfg,
            identityResolver = { _, _ -> OAuthIdentity(USER_DID, USER_HANDLE, PDS) },
            httpClient = mockMismatch,
            clockEpochSeconds = { NOW },
        )
        val pending = mismatchClient.startAuthorizationForIdentifier(USER_HANDLE)
        val cb = "${cfg.redirectUri}?code=c1&state=${URLEncoder.encode(pending.state, Charsets.UTF_8)}&iss=${URLEncoder.encode(ISSUER, Charsets.UTF_8)}"
        assertFailsWith<OAuthException.IdentityChanged> {
            mismatchClient.completeAuthorization(cb)
        }
        assertEquals(listOf("rt-wrong-sub"), revoked, "Mismatched sub token must be revoked upstream immediately")
    }
}
