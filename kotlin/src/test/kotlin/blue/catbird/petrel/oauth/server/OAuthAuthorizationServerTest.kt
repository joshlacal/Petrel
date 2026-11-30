package blue.catbird.petrel.oauth.server

import blue.catbird.petrel.auth.ClientAuth
import blue.catbird.petrel.auth.KeyPairAssertionSigner
import blue.catbird.petrel.auth.OAuthConfig
import blue.catbird.petrel.auth.dpop.DpopProof
import blue.catbird.petrel.auth.dpop.SoftwareDpopSigner
import blue.catbird.petrel.auth.oauth.OAuthClient
import blue.catbird.petrel.auth.oauth.OAuthIdentity
import blue.catbird.petrel.auth.oauth.OAuthIdentityResolver
import blue.catbird.petrel.auth.oauth.configureDirectOAuth
import blue.catbird.petrel.auth.service.JwtBase64Url
import blue.catbird.petrel.auth.service.StrictJson
import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.oauth.scopes.LexiconPermissionSet
import blue.catbird.petrel.oauth.scopes.ScopeSet
import io.ktor.http.HttpMethod
import java.io.File
import java.net.InetAddress
import java.net.URI
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class OAuthAuthorizationServerTest {

    companion object {
        private const val ISSUER = "https://pds.example.com"
        private const val DEMO_DID = "did:plc:petrelexampledemoaccount"
        private const val DEMO_HANDLE = "demo.test"
        private const val DEMO_PASS = "petrel-demo"
    }

    private fun formBody(vararg pairs: Pair<String, String>): ByteArray =
        pairs.joinToString("&") { (k, v) ->
            "${URLEncoder.encode(k, StandardCharsets.UTF_8)}=${URLEncoder.encode(v, StandardCharsets.UTF_8)}"
        }.encodeToByteArray()

    private fun pkceChallenge(verifier: String): String =
        JwtBase64Url.encode(MessageDigest.getInstance("SHA-256").digest(verifier.encodeToByteArray()))

    private fun extractCsrf(html: String): String {
        val m = Regex("""name="csrf"\s+value="([^"]+)"""").find(html)
            ?: error("CSRF hidden field not found in HTML:\n$html")
        return m.groupValues[1]
    }

    private fun extractCookiePair(response: OAuthHttpResponse): String {
        val raw = response.headers.values("Set-Cookie").firstOrNull()
            ?: error("Missing Set-Cookie header")
        return raw.substringBefore(';')
    }

    private fun signClientAssertion(
        keyPair: ATProtoCrypto.KeyPair,
        kid: String,
        clientId: String,
        audience: String,
        jti: String,
        nowEpochSeconds: Long,
    ): String {
        val hdr = """{"alg":"${keyPair.curve.jwtAlgorithm}","typ":"JWT","kid":"$kid"}"""
        val claims = """{"iss":"$clientId","sub":"$clientId","aud":"$audience","jti":"$jti","iat":$nowEpochSeconds,"exp":${nowEpochSeconds + 60}}"""
        val input = "${JwtBase64Url.encode(hdr.encodeToByteArray())}.${JwtBase64Url.encode(claims.encodeToByteArray())}"
        val sig = keyPair.sign(input.encodeToByteArray())
        return "$input.${JwtBase64Url.encode(sig)}"
    }

    @Test
    fun metadataPublicationPkceParDpopRotationReplayRevocationAndStatelessJwt() = runTest {
        val now = AtomicLong(1_730_000_000L)
        val serverJwtKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val confidentialClientKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val confidentialJwk = ServerJwk.fromPublicKey(confidentialClientKey.publicKey, kid = "conf-k1")
        val confidentialClientId = "https://client.example.org/client-metadata.json"
        val confidentialRedirect = "https://client.example.org/callback"

        val registeredConfClient = OAuthResolvedClient(
            metadata = OAuthClientMetadataDocument(
                clientId = confidentialClientId,
                clientName = "Confidential Test App",
                redirectUris = listOf(confidentialRedirect),
                grantTypes = setOf("authorization_code", "refresh_token"),
                responseTypes = setOf("code"),
                scope = "atproto transition:generic",
                tokenEndpointAuthMethod = "private_key_jwt",
                tokenEndpointAuthSigningAlg = "ES256",
                dpopBoundAccessTokens = true,
                jwks = ServerJwks(listOf(confidentialJwk)),
            ),
            keySet = ServerJwks(listOf(confidentialJwk)),
        )

        val server = OAuthAuthorizationServer(
            config = OAuthServerConfig(
                issuer = ISSUER,
                accessTokenFormat = OAuthAccessTokenFormat.SignedJwt(serverJwtKey, "srv-key-1"),
            ),
            accounts = JdkOAuthLoopbackServer.demoAccountAuthenticator(),
            clients = CompositeOAuthClientResolver(
                registeredClients = listOf(registeredConfClient),
                enableHttpsDiscovery = false,
            ),
            clock = { now.get() },
        )
        val sharedVerifier = server.resourceVerifier()
        val statelessVerifier = OAuthResourceServerVerifier.stateless(
            issuer = ISSUER,
            jwks = server.jwks(),
            clock = { now.get() },
        )

        // 1. Metadata & JWKS endpoints
        val asMetaResp = server.handle(OAuthHttpRequest("GET", "/.well-known/oauth-authorization-server"))
        assertEquals(200, asMetaResp.status)
        val asMetaJson = Json.parseToJsonElement(asMetaResp.bodyUtf8()).jsonObject
        assertEquals(ISSUER, asMetaJson.getValue("issuer").jsonPrimitive.content)
        assertEquals("$ISSUER/oauth/jwks", asMetaJson.getValue("jwks_uri").jsonPrimitive.content)
        assertTrue(asMetaJson.getValue("require_pushed_authorization_requests").jsonPrimitive.boolean)
        assertTrue(asMetaJson.getValue("client_id_metadata_document_supported").jsonPrimitive.boolean)
        assertTrue(asMetaJson.getValue("authorization_response_iss_parameter_supported").jsonPrimitive.boolean)

        val prMetaResp = server.handle(OAuthHttpRequest("GET", "/.well-known/oauth-protected-resource"))
        assertEquals(200, prMetaResp.status)
        val prMetaJson = Json.parseToJsonElement(prMetaResp.bodyUtf8()).jsonObject
        assertEquals(ISSUER, prMetaJson.getValue("resource").jsonPrimitive.content)
        assertEquals(ISSUER, prMetaJson.getValue("authorization_servers").jsonArray[0].jsonPrimitive.content)

        val jwksResp = server.handle(OAuthHttpRequest("GET", "/oauth/jwks"))
        assertEquals(200, jwksResp.status)
        assertEquals(1, Json.parseToJsonElement(jwksResp.bodyUtf8()).jsonObject.getValue("keys").jsonArray.size)

        // 2. Unpushed GET /oauth/authorize must be refused
        val unpushed = server.handle(
            OAuthHttpRequest(
                method = "GET",
                path = "/oauth/authorize",
                query = "response_type=code&client_id=${URLEncoder.encode(confidentialClientId, StandardCharsets.UTF_8)}",
            ),
        )
        assertEquals(400, unpushed.status)

        // 3. PAR requires DPoP-Nonce first WITHOUT burning the client_assertion jti!
        val dpopSigner = SoftwareDpopSigner.generate()
        val reusedAssertionAcrossNonceChallenge = signClientAssertion(
            keyPair = confidentialClientKey,
            kid = "conf-k1",
            clientId = confidentialClientId,
            audience = ISSUER,
            jti = "assertion-jti-1",
            nowEpochSeconds = now.get(),
        )
        val verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk_extra_entropy"
        val challenge = pkceChallenge(verifier)

        val parNoNonceProof = DpopProof.create(
            signer = dpopSigner,
            method = "POST",
            targetUrl = "$ISSUER/oauth/par",
            nowEpochSeconds = now.get(),
            nonce = null,
        )
        val parChallengeResp = server.handle(
            OAuthHttpRequest(
                method = "POST",
                path = "/oauth/par",
                headers = OAuthHttpHeaders(
                    listOf(
                        "Content-Type" to "application/x-www-form-urlencoded",
                        "DPoP" to parNoNonceProof,
                    ),
                ),
                body = formBody(
                    "client_id" to confidentialClientId,
                    "client_assertion_type" to OAuthClientAssertionValidator.JWT_BEARER_ASSERTION_TYPE,
                    "client_assertion" to reusedAssertionAcrossNonceChallenge,
                    "response_type" to "code",
                    "redirect_uri" to confidentialRedirect,
                    "scope" to "atproto transition:generic",
                    "code_challenge" to challenge,
                    "code_challenge_method" to "S256",
                    "state" to "st-123",
                ),
            ),
        )
        assertEquals(400, parChallengeResp.status)
        assertEquals(
            "use_dpop_nonce",
            Json.parseToJsonElement(parChallengeResp.bodyUtf8()).jsonObject.getValue("error").jsonPrimitive.content,
        )
        val serverNonce = parChallengeResp.headers.single("DPoP-Nonce")
        assertNotNull(serverNonce)

        // Retry PAR with the server nonce and the SAME assertion-jti-1 -> succeeds with 201!
        val parProofWithNonce = DpopProof.create(
            signer = dpopSigner,
            method = "POST",
            targetUrl = "$ISSUER/oauth/par",
            nowEpochSeconds = now.get(),
            nonce = serverNonce,
        )
        val parOkResp = server.handle(
            OAuthHttpRequest(
                method = "POST",
                path = "/oauth/par",
                headers = OAuthHttpHeaders(
                    listOf(
                        "Content-Type" to "application/x-www-form-urlencoded",
                        "DPoP" to parProofWithNonce,
                    ),
                ),
                body = formBody(
                    "client_id" to confidentialClientId,
                    "client_assertion_type" to OAuthClientAssertionValidator.JWT_BEARER_ASSERTION_TYPE,
                    "client_assertion" to reusedAssertionAcrossNonceChallenge,
                    "response_type" to "code",
                    "redirect_uri" to confidentialRedirect,
                    "scope" to "atproto transition:generic",
                    "code_challenge" to challenge,
                    "code_challenge_method" to "S256",
                    "state" to "st-123",
                ),
            ),
        )
        assertEquals(201, parOkResp.status)
        val requestUri = Json.parseToJsonElement(parOkResp.bodyUtf8()).jsonObject.getValue("request_uri").jsonPrimitive.content
        assertTrue(requestUri.startsWith("urn:ietf:params:oauth:request_uri:"))

        // Replaying the DPoP proof jti -> 400 invalid_dpop_proof
        val replayedDpopResp = server.handle(
            OAuthHttpRequest(
                method = "POST",
                path = "/oauth/par",
                headers = OAuthHttpHeaders(
                    listOf(
                        "Content-Type" to "application/x-www-form-urlencoded",
                        "DPoP" to parProofWithNonce,
                    ),
                ),
                body = formBody("client_id" to confidentialClientId),
            ),
        )
        assertEquals(400, replayedDpopResp.status)
        assertEquals(
            "invalid_dpop_proof",
            Json.parseToJsonElement(replayedDpopResp.bodyUtf8()).jsonObject.getValue("error").jsonPrimitive.content,
        )

        // Replaying client_assertion jti with a fresh DPoP proof -> 401 invalid_client
        val freshDpop = DpopProof.create(dpopSigner, "POST", "$ISSUER/oauth/par", now.get(), nonce = serverNonce)
        val replayedAssertionResp = server.handle(
            OAuthHttpRequest(
                method = "POST",
                path = "/oauth/par",
                headers = OAuthHttpHeaders(
                    listOf(
                        "Content-Type" to "application/x-www-form-urlencoded",
                        "DPoP" to freshDpop,
                    ),
                ),
                body = formBody(
                    "client_id" to confidentialClientId,
                    "client_assertion_type" to OAuthClientAssertionValidator.JWT_BEARER_ASSERTION_TYPE,
                    "client_assertion" to reusedAssertionAcrossNonceChallenge,
                    "response_type" to "code",
                    "redirect_uri" to confidentialRedirect,
                    "scope" to "atproto",
                    "code_challenge" to challenge,
                    "code_challenge_method" to "S256",
                ),
            ),
        )
        assertEquals(401, replayedAssertionResp.status)
        assertEquals(
            "invalid_client",
            Json.parseToJsonElement(replayedAssertionResp.bodyUtf8()).jsonObject.getValue("error").jsonPrimitive.content,
        )

        // 4. Browser Authorization: framing headers, cross-origin POST block, sign-in & consent -> 303
        val authGet = server.handle(
            OAuthHttpRequest(
                method = "GET",
                path = "/oauth/authorize",
                query = "client_id=${URLEncoder.encode(confidentialClientId, StandardCharsets.UTF_8)}&request_uri=${URLEncoder.encode(requestUri, StandardCharsets.UTF_8)}",
            ),
        )
        assertEquals(200, authGet.status)
        assertEquals("DENY", authGet.headers.single("X-Frame-Options"))
        assertTrue(authGet.headers.single("Content-Security-Policy")!!.contains("frame-ancestors 'none'"))
        val cookiePair = extractCookiePair(authGet)
        assertTrue(cookiePair.startsWith("__Host-oauth-flow-"))
        val csrf = extractCsrf(authGet.bodyUtf8())

        // Cross-origin POST is rejected with 403
        val forgedOrigin = server.handle(
            OAuthHttpRequest(
                method = "POST",
                path = "/oauth/authorize/sign-in",
                headers = OAuthHttpHeaders(
                    listOf(
                        "Content-Type" to "application/x-www-form-urlencoded",
                        "Cookie" to cookiePair,
                        "Origin" to "https://evil.example",
                    ),
                ),
                body = formBody("csrf" to csrf, "identifier" to DEMO_HANDLE, "password" to DEMO_PASS),
            ),
        )
        assertEquals(403, forgedOrigin.status)

        // Valid sign-in -> 200 consent page
        val signInOk = server.handle(
            OAuthHttpRequest(
                method = "POST",
                path = "/oauth/authorize/sign-in",
                headers = OAuthHttpHeaders(
                    listOf(
                        "Content-Type" to "application/x-www-form-urlencoded",
                        "Cookie" to cookiePair,
                        "Origin" to ISSUER,
                    ),
                ),
                body = formBody("csrf" to csrf, "identifier" to DEMO_HANDLE, "password" to DEMO_PASS),
            ),
        )
        assertEquals(200, signInOk.status)
        assertTrue(signInOk.bodyUtf8().contains("""name="decision""""))

        // Approve consent -> 303 redirect with code, state, iss
        val consentOk = server.handle(
            OAuthHttpRequest(
                method = "POST",
                path = "/oauth/authorize/consent",
                headers = OAuthHttpHeaders(
                    listOf(
                        "Content-Type" to "application/x-www-form-urlencoded",
                        "Cookie" to cookiePair,
                        "Origin" to ISSUER,
                    ),
                ),
                body = formBody("csrf" to csrf, "decision" to "approve"),
            ),
        )
        assertEquals(303, consentOk.status)
        val location = consentOk.headers.single("Location")!!
        assertTrue(location.startsWith("$confidentialRedirect?"))
        val redirectQuery = URI(location).rawQuery.split('&').associate {
            val idx = it.indexOf('=')
            java.net.URLDecoder.decode(it.substring(0, idx), StandardCharsets.UTF_8) to
                java.net.URLDecoder.decode(it.substring(idx + 1), StandardCharsets.UTF_8)
        }
        assertEquals("st-123", redirectQuery["state"])
        assertEquals(ISSUER, redirectQuery["iss"])
        val authCode = redirectQuery.getValue("code")

        // 5. Redeem authorization code
        val tokAssertion1 = signClientAssertion(confidentialClientKey, "conf-k1", confidentialClientId, ISSUER, "tok-jti-1", now.get())
        val tokProof1 = DpopProof.create(dpopSigner, "POST", "$ISSUER/oauth/token", now.get(), nonce = serverNonce)
        val tokenResp1 = server.handle(
            OAuthHttpRequest(
                method = "POST",
                path = "/oauth/token",
                headers = OAuthHttpHeaders(
                    listOf("Content-Type" to "application/x-www-form-urlencoded", "DPoP" to tokProof1),
                ),
                body = formBody(
                    "grant_type" to "authorization_code",
                    "client_id" to confidentialClientId,
                    "client_assertion_type" to OAuthClientAssertionValidator.JWT_BEARER_ASSERTION_TYPE,
                    "client_assertion" to tokAssertion1,
                    "code" to authCode,
                    "redirect_uri" to confidentialRedirect,
                    "code_verifier" to verifier,
                ),
            ),
        )
        assertEquals(200, tokenResp1.status)
        val tokJson1 = Json.parseToJsonElement(tokenResp1.bodyUtf8()).jsonObject
        val accessToken1 = tokJson1.getValue("access_token").jsonPrimitive.content
        val refreshToken1 = tokJson1.getValue("refresh_token").jsonPrimitive.content
        assertEquals("DPoP", tokJson1.getValue("token_type").jsonPrimitive.content)
        assertEquals(DEMO_DID, tokJson1.getValue("sub").jsonPrimitive.content)

        // 6. Both Shared and Stateless Resource Verifiers accept signed at+jwt + DPoP + ath + nonce
        val rsNonce = sharedVerifier.currentNonce()
        val rsProof1 = DpopProof.create(
            signer = dpopSigner,
            method = "GET",
            targetUrl = "$ISSUER/xrpc/com.atproto.server.getSession",
            nowEpochSeconds = now.get(),
            accessToken = accessToken1,
            nonce = rsNonce,
        )
        val grantShared = sharedVerifier.authenticate(
            method = "GET",
            targetUrl = "$ISSUER/xrpc/com.atproto.server.getSession",
            headers = OAuthHttpHeaders(listOf("Authorization" to "DPoP $accessToken1", "DPoP" to rsProof1)),
        )
        assertEquals(DEMO_DID, grantShared.subject)
        grantShared.requireRepo("app.bsky.feed.post", "create") // allowed by transition:generic
        assertFailsWith<OAuthResourceAuthFailure.InsufficientScope> {
            grantShared.requireAccount("email", "read") // transition:email not granted!
        }

        val statelessNonce = statelessVerifier.currentNonce()
        val rsProofStateless = DpopProof.create(
            signer = dpopSigner,
            method = "GET",
            targetUrl = "$ISSUER/xrpc/com.atproto.server.getSession",
            nowEpochSeconds = now.get(),
            accessToken = accessToken1,
            nonce = statelessNonce,
        )
        val grantStateless = statelessVerifier.authenticate(
            method = "GET",
            targetUrl = "$ISSUER/xrpc/com.atproto.server.getSession",
            headers = OAuthHttpHeaders(listOf("Authorization" to "DPoP $accessToken1", "DPoP" to rsProofStateless)),
        )
        assertEquals(DEMO_DID, grantStateless.subject)

        // Bearer scheme must be rejected with InvalidToken
        assertFailsWith<OAuthResourceAuthFailure.InvalidToken> {
            sharedVerifier.authenticate(
                method = "GET",
                targetUrl = "$ISSUER/xrpc/com.atproto.server.getSession",
                headers = OAuthHttpHeaders(listOf("Authorization" to "Bearer $accessToken1", "DPoP" to rsProof1)),
            )
        }

        // 7. Refresh token rotation + replay of old refresh token revokes the entire session family!
        val tokAssertion2 = signClientAssertion(confidentialClientKey, "conf-k1", confidentialClientId, ISSUER, "tok-jti-2", now.get())
        val tokProof2 = DpopProof.create(dpopSigner, "POST", "$ISSUER/oauth/token", now.get(), nonce = serverNonce)
        val refreshResp = server.handle(
            OAuthHttpRequest(
                method = "POST",
                path = "/oauth/token",
                headers = OAuthHttpHeaders(
                    listOf("Content-Type" to "application/x-www-form-urlencoded", "DPoP" to tokProof2),
                ),
                body = formBody(
                    "grant_type" to "refresh_token",
                    "client_id" to confidentialClientId,
                    "client_assertion_type" to OAuthClientAssertionValidator.JWT_BEARER_ASSERTION_TYPE,
                    "client_assertion" to tokAssertion2,
                    "refresh_token" to refreshToken1,
                ),
            ),
        )
        assertEquals(200, refreshResp.status)
        val refreshJson = Json.parseToJsonElement(refreshResp.bodyUtf8()).jsonObject
        val accessToken2 = refreshJson.getValue("access_token").jsonPrimitive.content
        val refreshToken2 = refreshJson.getValue("refresh_token").jsonPrimitive.content
        assertNotEquals(accessToken1, accessToken2)
        assertNotEquals(refreshToken1, refreshToken2)

        // Presenting the ALREADY-ROTATED refreshToken1 must fail with invalid_grant AND revoke accessToken2!
        val tokAssertion3 = signClientAssertion(confidentialClientKey, "conf-k1", confidentialClientId, ISSUER, "tok-jti-3", now.get())
        val tokProof3 = DpopProof.create(dpopSigner, "POST", "$ISSUER/oauth/token", now.get(), nonce = serverNonce)
        val replayRefreshResp = server.handle(
            OAuthHttpRequest(
                method = "POST",
                path = "/oauth/token",
                headers = OAuthHttpHeaders(
                    listOf("Content-Type" to "application/x-www-form-urlencoded", "DPoP" to tokProof3),
                ),
                body = formBody(
                    "grant_type" to "refresh_token",
                    "client_id" to confidentialClientId,
                    "client_assertion_type" to OAuthClientAssertionValidator.JWT_BEARER_ASSERTION_TYPE,
                    "client_assertion" to tokAssertion3,
                    "refresh_token" to refreshToken1,
                ),
            ),
        )
        assertEquals(400, replayRefreshResp.status)
        assertEquals(
            "invalid_grant",
            Json.parseToJsonElement(replayRefreshResp.bodyUtf8()).jsonObject.getValue("error").jsonPrimitive.content,
        )

        // And accessToken2 is now dead on the shared resource verifier!
        val deadProof = DpopProof.create(
            signer = dpopSigner,
            method = "GET",
            targetUrl = "$ISSUER/xrpc/com.atproto.server.getSession",
            nowEpochSeconds = now.get(),
            accessToken = accessToken2,
            nonce = sharedVerifier.currentNonce(),
        )
        assertFailsWith<OAuthResourceAuthFailure.InvalidToken> {
            sharedVerifier.authenticate(
                method = "GET",
                targetUrl = "$ISSUER/xrpc/com.atproto.server.getSession",
                headers = OAuthHttpHeaders(listOf("Authorization" to "DPoP $accessToken2", "DPoP" to deadProof)),
            )
        }
    }

    @Test
    fun expandRegisteredPermissionSetsForConsentAndEnforcement() {
        val definition = LexiconPermissionSet.fromJsonObject(Json.parseToJsonElement(
            """{"type":"permission-set","permissions":[{"type":"permission","resource":"repo",
                "collection":["com.example.post"],"action":["create"]}]}"""
        ).jsonObject)
        val server = OAuthAuthorizationServer(
            config = OAuthServerConfig(issuer = ISSUER),
            accounts = JdkOAuthLoopbackServer.demoAccountAuthenticator(),
            permissionSets = mapOf("com.example.writePosts" to definition),
        )
        val grant = ScopeSet.fromRawScopes(server.effectiveGrant(ScopeSet.fromScopeString("atproto include:com.example.writePosts")))
        assertTrue(grant.allowsRepo("com.example.post", "create"))
        assertFalse(grant.allowsRepo("com.example.post", "delete"))
        assertFalse(grant.rawScopes.any { it.startsWith("include:") })
    }

    @Test
    fun registeredRedirectsFollowTheClientApplicationType() {
        val clientId = "https://app.example.com/client.json"
        fun metadata(type: String, redirect: String) = OAuthClientMetadataDocument.decodeValidatedJson(
            """{"client_id":"$clientId","application_type":"$type","dpop_bound_access_tokens":true,
                "redirect_uris":["$redirect"],"grant_types":["authorization_code"],
                "response_types":["code"],"scope":"atproto"}""",
            expectedClientId = clientId,
        )
        assertTrue(metadata("native", "com.example.app:/callback").matchesRedirectUri("com.example.app:/callback"))
        assertTrue(metadata("native", "https://app.example.com/callback").matchesRedirectUri("https://app.example.com/callback"))
        assertTrue(metadata("web", "https://callback.example.com/auth").matchesRedirectUri("https://callback.example.com/auth"))
        assertFailsWith<OAuthClientResolutionException.InvalidClient> { metadata("native", "org.example.other:/callback") }
        assertFailsWith<OAuthClientResolutionException.InvalidClient> { metadata("web", "com.example.app:/callback") }
        assertFailsWith<OAuthClientResolutionException.InvalidClient> { metadata("native", "https://callback.example.com/auth") }
        assertEquals("atproto", OAuthClientMetadataDocument.parseLoopbackClientId("http://localhost").scope)
    }

    @Test
    fun boundedAuthorizationStorePreservesExistingGrantsAndRecoversCapacity() = runTest {
        val store = InMemoryOAuthServerStore(maxEntriesPerIndex = 1)
        val par = OAuthStoredPar(
            requestUriDigest = "one", clientId = "client", redirectUri = "redirect", requestedScope = "atproto",
            effectiveScopes = listOf("atproto"), codeChallenge = "challenge", state = "state", responseMode = OAuthResponseMode.QUERY, dpopJkt = "key",
            clientKey = null, loginHint = null, createdAtEpochSeconds = 10L, expiresAtEpochSeconds = 20L,
        )
        store.storePar(par)
        assertTrue(store.reserveSignInAttempt("one", 11L, 1))
        assertFalse(store.reserveSignInAttempt("one", 11L, 1))
        assertFailsWith<OAuthStoreCapacityException> { store.storePar(par.copy(requestUriDigest = "two")) }
        assertNotNull(store.getPar("one", 11L))
        store.storePar(par.copy(requestUriDigest = "two", createdAtEpochSeconds = 20L, expiresAtEpochSeconds = 30L))
        assertEquals(null, store.getPar("one", 20L))
        assertNotNull(store.getPar("two", 20L))
    }

    @Test
    fun ssrfGuardBlocksPrivateLoopbackMetadataAndReservedDomains() = runTest {
        val resolver = CompositeOAuthClientResolver(enableHttpsDiscovery = true)
        for (ssrfClientId in listOf(
            "https://127.0.0.1/client.json",
            "https://10.0.0.1/client.json",
            "https://172.16.5.4/client.json",
            "https://192.168.1.1/client.json",
            "https://169.254.169.254/latest/meta-data",
            "https://[::1]/client.json",
            "https://app.localhost/client.json",
            "https://app.internal/client.json",
            "https://metadata.google.internal/client.json",
        )) {
            assertFailsWith<OAuthClientResolutionException.SsrfBlocked>("Expected SSRF block for $ssrfClientId") {
                resolver.resolve(ssrfClientId, revalidate = true, nowEpochSeconds = 1_700_000_000L)
            }
        }

        // Direct IP byte range checks including IPv4-mapped IPv6 ::ffff:127.0.0.1 and ::ffff:169.254.169.254
        assertTrue(SsrfIpGuard.isBlockedInetAddress(InetAddress.getByName("127.0.0.1")))
        assertTrue(SsrfIpGuard.isBlockedInetAddress(InetAddress.getByName("169.254.169.254")))
        assertTrue(SsrfIpGuard.isBlockedInetAddress(InetAddress.getByName("100.64.0.1")))
        assertTrue(SsrfIpGuard.isBlockedIpv6(ByteArray(16).apply {
            this[10] = 0xFF.toByte()
            this[11] = 0xFF.toByte()
            this[12] = 169.toByte()
            this[13] = 254.toByte()
            this[14] = 169.toByte()
            this[15] = 254.toByte()
        }))
        assertFalse(SsrfIpGuard.isBlockedInetAddress(InetAddress.getByName("1.1.1.1")))
    }

    @Test
    fun kotlinOAuthClientEndToEndAgainstJdkOAuthLoopbackServer() = runTest {
        val serverKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val confKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val confClientId = "https://kotlin-e2e.example.org/client-metadata.json"
        val confRedirect = "https://kotlin-e2e.example.org/callback"
        val confJwk = ServerJwk.fromPublicKey(confKey.publicKey, kid = "kt-e2e-1")

        val registered = OAuthResolvedClient(
            metadata = OAuthClientMetadataDocument(
                clientId = confClientId,
                redirectUris = listOf(confRedirect),
                grantTypes = setOf("authorization_code", "refresh_token"),
                responseTypes = setOf("code"),
                scope = "atproto transition:generic",
                tokenEndpointAuthMethod = "private_key_jwt",
                tokenEndpointAuthSigningAlg = "ES256",
                dpopBoundAccessTokens = true,
                jwks = ServerJwks(listOf(confJwk)),
            ),
            keySet = ServerJwks(listOf(confJwk)),
        )

        JdkOAuthLoopbackServer.start(
            registeredClients = listOf(registered),
            accessTokenFormat = OAuthAccessTokenFormat.SignedJwt(serverKey, "loopback-jwt-1"),
        ).use { server ->
            val identityResolver = OAuthIdentityResolver { _, _ ->
                OAuthIdentity(did = DEMO_DID, handle = DEMO_HANDLE, pdsUrl = server.origin)
            }
            val cfg = OAuthConfig(
                clientId = confClientId,
                redirectUri = confRedirect,
                scope = "atproto transition:generic",
                authentication = ClientAuth.PrivateKeyJwt(KeyPairAssertionSigner("kt-e2e-1", confKey)),
                allowLoopback = true,
            )
            val atproto = ATProtoClient(server.origin)
            val authService = atproto.configureDirectOAuth(
                config = cfg,
                identityResolver = identityResolver,
            )

            // 1. Start OAuth flow (Protected Resource + AS discovery + PAR with DPoP-Nonce retry)
            val pending = authService.oauthClient.startAuthorizationForIdentifier(DEMO_HANDLE)
            val authUri = URI(pending.authorizeUrl)
            assertEquals("/oauth/authorize", authUri.rawPath)

            // 2. Drive the browser forms directly against server.oauthServer
            val getAuth = server.oauthServer.handle(
                OAuthHttpRequest("GET", authUri.rawPath, query = authUri.rawQuery),
            )
            assertEquals(200, getAuth.status)
            val cookiePair = extractCookiePair(getAuth)
            val csrf = extractCsrf(getAuth.bodyUtf8())

            val postSignIn = server.oauthServer.handle(
                OAuthHttpRequest(
                    method = "POST",
                    path = "/oauth/authorize/sign-in",
                    headers = OAuthHttpHeaders(
                        listOf(
                            "Content-Type" to "application/x-www-form-urlencoded",
                            "Cookie" to cookiePair,
                            "Origin" to server.origin,
                        ),
                    ),
                    body = formBody("csrf" to csrf, "identifier" to DEMO_HANDLE, "password" to DEMO_PASS),
                ),
            )
            assertEquals(200, postSignIn.status)

            val postConsent = server.oauthServer.handle(
                OAuthHttpRequest(
                    method = "POST",
                    path = "/oauth/authorize/consent",
                    headers = OAuthHttpHeaders(
                        listOf(
                            "Content-Type" to "application/x-www-form-urlencoded",
                            "Cookie" to cookiePair,
                            "Origin" to server.origin,
                        ),
                    ),
                    body = formBody("csrf" to csrf, "decision" to "approve"),
                ),
            )
            assertEquals(303, postConsent.status)
            val callbackUrl = postConsent.headers.single("Location")!!

            // 3. Complete OAuth callback (PKCE + DPoP + private_key_jwt + DID/PDS/AS verification)
            val (did, handle, pds) = atproto.handleOAuthCallback(callbackUrl)
            assertEquals(DEMO_DID, did)
            assertEquals(DEMO_HANDLE, handle)
            assertEquals(server.origin, pds)

            // 4. Live DPoP-bound XRPC resource request over TCP loopback
            val (res1, bytes1) = authService.oauthClient.sendResourceRequest(
                did = DEMO_DID,
                method = HttpMethod.Get,
                targetUrl = "${server.origin}/xrpc/com.atproto.server.getSession",
            )
            assertEquals(200, res1.status.value)
            val sessionJson1 = Json.parseToJsonElement(bytes1.decodeToString()).jsonObject
            assertEquals(DEMO_DID, sessionJson1.getValue("did").jsonPrimitive.content)
            assertTrue(sessionJson1.getValue("canPost").jsonPrimitive.boolean)

            // 5. Force refresh -> rotates tokens, resource call still succeeds
            authService.oauthClient.refresh(DEMO_DID, force = true)
            val (res2, _) = authService.oauthClient.sendResourceRequest(
                did = DEMO_DID,
                method = HttpMethod.Get,
                targetUrl = "${server.origin}/xrpc/com.atproto.server.getSession",
            )
            assertEquals(200, res2.status.value)

            // 6. Logout revokes upstream session and clears local credentials
            val snapshotBeforeLogout = authService.oauthClient.getSession(DEMO_DID)!!.accessToken
            authService.logout()
            val activeSessionsAfterRevoke = server.oauthServer.store.getActiveSessionByAccessToken(
                server.oauthServer.keyedDigest.digest(snapshotBeforeLogout, OAuthKeyedDigest.Purpose.ACCESS_TOKEN),
                System.currentTimeMillis() / 1000L,
            )
            assertEquals(null, activeSessionsAfterRevoke, "Revoked access token must be dead on server")
            authService.oauthClient.close()
        }
    }

    @Test
    fun referenceTypeScriptAtprotoOAuthClientNodeLiveInterop() {
        val repoRoot = File(System.getProperty("user.dir")).parentFile
        val repoScriptDir = File(repoRoot, "Server/Scripts/ts-client-interop")
        assertTrue(File(repoScriptDir, "run.mjs").isFile, "Expected Server/Scripts/ts-client-interop/run.mjs")

        val explicitDir = System.getenv("PETREL_TS_INTEROP_DIR")
        val interopRunnerDir = explicitDir?.let(::File) ?: repoScriptDir
        val dependenciesInstalled = File(interopRunnerDir, "node_modules/@atproto/oauth-client-node/package.json").isFile
        if (explicitDir != null || System.getenv("PETREL_TS_INTEROP_TRANSCRIPT") != null) {
            assertTrue(dependenciesInstalled, "Install the reference Node client in $interopRunnerDir")
        } else {
            org.junit.jupiter.api.Assumptions.assumeTrue(dependenciesInstalled, "Reference Node client is optional for unit tests")
        }
        val runMjs = File(interopRunnerDir, "run.mjs")
        val clientPrepDir = Files.createTempDirectory("petrel-kt-ts-client-").toFile()
        val transcriptOutPath = System.getenv("PETREL_TS_INTEROP_TRANSCRIPT")?.takeIf { it.isNotBlank() }?.let(::File)
        val commitId = System.getenv("PETREL_INTEROP_COMMIT") ?: System.getenv("GITHUB_SHA")
        transcriptOutPath?.writeText("")

        try {
            // Step 1: Generate ES256 client key + metadata + discovery fixtures using reference script `--prepare`
            runNode(interopRunnerDir, clientPrepDir, listOf("node", runMjs.absolutePath, "--prepare", clientPrepDir.absolutePath))

            val registeredClientJson = File(clientPrepDir, "client-metadata.json").readText()
            val registeredClient = CompositeOAuthClientResolver.loadRegisteredClientFromJson(registeredClientJson)
            val discoveryDir = File(clientPrepDir, "discovery")

            // Discovery fetcher serving the `--prepare` HTTPS documents at https://ts-interop.example.test/*
            // while enforcing SsrfSafeKtorDocumentFetcher for everything else
            val productionFetcher = SsrfSafeKtorDocumentFetcher()
            val discoveryTestFetcher = OAuthRemoteDocumentFetcher { url ->
                when (url) {
                    "https://ts-interop.example.test/public-client-metadata.json" ->
                        File(discoveryDir, "public-client-metadata.json").readText()
                    "https://ts-interop.example.test/confidential-client-metadata.json" ->
                        File(discoveryDir, "confidential-client-metadata.json").readText()
                    "https://ts-interop.example.test/jwks.json" ->
                        File(discoveryDir, "jwks.json").readText()
                    else -> productionFetcher.fetchJson(url)
                }
            }

            val serverJwtKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)

            // Step 2: Run reference `@atproto/oauth-client-node` in BOTH modes:
            //   Mode A: Public http://localhost client + pre-registered private_key_jwt confidential client
            //   Mode B (`--discovery`): Public http://localhost + discovered public https + discovered private_key_jwt (jwks_uri)
            JdkOAuthLoopbackServer.start(
                registeredClients = listOf(registeredClient),
                remoteFetcher = discoveryTestFetcher,
                accessTokenFormat = OAuthAccessTokenFormat.SignedJwt(serverJwtKey, "kt-interop-jwt-1"),
            ).use { server ->
                for (discoveryFlag in listOf(false, true)) {
                    val cmd = mutableListOf(
                        "node",
                        runMjs.absolutePath,
                        "--origin",
                        server.origin,
                        "--client-dir",
                        clientPrepDir.absolutePath,
                    )
                    if (!commitId.isNullOrBlank()) {
                        cmd.add("--commit")
                        cmd.add(commitId)
                    }
                    if (discoveryFlag) cmd.add("--discovery")

                    val transcript = runNode(interopRunnerDir, clientPrepDir, cmd)
                    assertTrue(transcript.contains("INTEROP PASS"), "Missing INTEROP PASS in transcript:\n$transcript")
                    transcriptOutPath?.appendText("=== discovery=$discoveryFlag ===\n$transcript\n")
                }
            }
        } finally {
            clientPrepDir.deleteRecursively()
        }
    }

    private fun runNode(runnerDir: File, tempDir: File, command: List<String>): String {
        val output = File(tempDir, "node.log")
        val process = ProcessBuilder(command)
            .directory(runnerDir)
            .redirectErrorStream(true)
            .redirectOutput(output)
            .start()
        try {
            assertTrue(process.waitFor(60, TimeUnit.SECONDS), "Node interop timed out")
            val transcript = output.readText()
            assertEquals(0, process.exitValue(), transcript)
            return transcript
        } finally {
            if (process.isAlive) process.destroyForcibly().waitFor()
        }
    }
}
