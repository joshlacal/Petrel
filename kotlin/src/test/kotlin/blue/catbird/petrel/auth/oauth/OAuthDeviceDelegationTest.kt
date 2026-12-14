package blue.catbird.petrel.auth.oauth

import blue.catbird.petrel.auth.OAuthConfig
import blue.catbird.petrel.auth.dpop.DpopProof
import blue.catbird.petrel.auth.dpop.InMemoryDpopKeyStore
import blue.catbird.petrel.auth.service.JwtBase64Url
import blue.catbird.petrel.oauth.server.OAuthAuthorizationServer
import blue.catbird.petrel.oauth.server.OAuthServerConfig
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.engine.mock.toByteArray
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import java.net.URLDecoder
import java.security.MessageDigest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class OAuthDeviceDelegationTest {

    companion object {
        private const val ISSUER = "https://auth.deleg.example.com"
        private const val PDS = "https://pds.deleg.example.com"
        private const val USER_DID = "did:plc:delegationtestaaaaaaaaaa"
        private const val USER_HANDLE = "alice.deleg.example.com"
        private const val CLIENT_ID = "https://app.deleg.example.com/client-metadata.json"
        private const val REDIRECT_URI = "https://app.deleg.example.com/callback"
        private const val NOW = 1_700_000_000L
    }

    private data class DelegatedCodeEntry(
        val sub: String,
        val scope: String,
        val jkt: String,
        val clientId: String,
        var consumed: Boolean = false,
    )

    private data class TokenEntry(
        val did: String,
        val jkt: String,
        val scope: String,
        val clientId: String,
    )

    private class FakeDelegationServer(
        var supportsDelegation: Boolean = true,
    ) {
        var asNonce: String = "kt-as-nonce-1"
        var delegationRequests: Int = 0
        var tokenRequests: Int = 0
        var forcedDelegationError: Triple<Int, String, String?>? = null
        var overrideTokenSub: String? = null
        val revocations = mutableListOf<String>()
        val accessTokens = mutableMapOf<String, TokenEntry>()
        val refreshTokens = mutableMapOf<String, TokenEntry>()
        val delegatedCodes = mutableMapOf<String, DelegatedCodeEntry>()
        private var counter = 0

        fun buildHttpClient(): HttpClient = HttpClient(MockEngine { request ->
            val url = request.url.toString()
            when (url) {
                "$PDS/.well-known/oauth-protected-resource" -> respond(
                    """{"resource":"$PDS","authorization_servers":["$ISSUER"]}""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                "$ISSUER/.well-known/oauth-authorization-server" -> {
                    val grants = if (supportsDelegation) {
                        """["authorization_code","refresh_token","${OAuthDeviceDelegation.GRANT_TYPE}"]"""
                    } else {
                        """["authorization_code","refresh_token"]"""
                    }
                    val delegField = if (supportsDelegation) {
                        """"atproto_device_delegation_endpoint":"$ISSUER/oauth/device-delegation","""
                    } else {
                        ""
                    }
                    respond(
                        """{
                          "issuer":"$ISSUER",
                          "authorization_endpoint":"$ISSUER/oauth/authorize",
                          "token_endpoint":"$ISSUER/oauth/token",
                          "pushed_authorization_request_endpoint":"$ISSUER/oauth/par",
                          "revocation_endpoint":"$ISSUER/oauth/revoke",
                          $delegField
                          "response_types_supported":["code"],
                          "grant_types_supported":$grants,
                          "code_challenge_methods_supported":["S256"],
                          "token_endpoint_auth_methods_supported":["none","private_key_jwt"],
                          "token_endpoint_auth_signing_alg_values_supported":["ES256"],
                          "scopes_supported":["atproto","transition:generic"],
                          "dpop_signing_alg_values_supported":["ES256"],
                          "authorization_response_iss_parameter_supported":true,
                          "require_pushed_authorization_requests":true,
                          "client_id_metadata_document_supported":true,
                          "protected_resources":["$PDS"]
                        }""",
                        HttpStatusCode.OK,
                        headersOf(HttpHeaders.ContentType, "application/json"),
                    )
                }
                "$ISSUER/oauth/device-delegation" -> {
                    delegationRequests++
                    val auth = request.headers[HttpHeaders.Authorization]?.removePrefix("DPoP ") ?: ""
                    val proof = request.headers["DPoP"]
                    val decoded = proof?.let { decodeDpop(it) }
                    if (decoded == null || decoded.second["nonce"]?.jsonPrimitive?.content != asNonce) {
                        return@MockEngine respond(
                            """{"error":"use_dpop_nonce"}""",
                            HttpStatusCode.Unauthorized,
                            headersOf(
                                HttpHeaders.ContentType to listOf("application/json"),
                                "DPoP-Nonce" to listOf(asNonce),
                                HttpHeaders.WWWAuthenticate to listOf("""DPoP error="use_dpop_nonce""""),
                            ),
                        )
                    }
                    val expectedAth = JwtBase64Url.encode(
                        MessageDigest.getInstance("SHA-256").digest(auth.encodeToByteArray()),
                    )
                    if (decoded.second["ath"]?.jsonPrimitive?.content != expectedAth) {
                        return@MockEngine respond(
                            """{"error":"invalid_dpop_proof"}""",
                            HttpStatusCode.Unauthorized,
                            headersOf(
                                HttpHeaders.ContentType to listOf("application/json"),
                                "DPoP-Nonce" to listOf(asNonce),
                                HttpHeaders.WWWAuthenticate to listOf("""DPoP error="invalid_dpop_proof""""),
                            ),
                        )
                    }
                    val entry = accessTokens[auth]
                    if (entry == null || entry.jkt != decoded.first) {
                        return@MockEngine respond(
                            """{"error":"invalid_token"}""",
                            HttpStatusCode.Unauthorized,
                            headersOf(
                                HttpHeaders.ContentType to listOf("application/json"),
                                "DPoP-Nonce" to listOf(asNonce),
                                HttpHeaders.WWWAuthenticate to listOf("""DPoP error="invalid_token""""),
                            ),
                        )
                    }
                    forcedDelegationError?.let { (status, err, retryAfter) ->
                        val hdrs = mutableListOf(
                            HttpHeaders.ContentType to listOf("application/json"),
                            "DPoP-Nonce" to listOf(asNonce),
                        )
                        if (retryAfter != null) hdrs.add(HttpHeaders.RetryAfter to listOf(retryAfter))
                        return@MockEngine respond(
                            """{"error":"$err"}""",
                            HttpStatusCode.fromValue(status),
                            headersOf(*hdrs.toTypedArray()),
                        )
                    }
                    val obj = Json.parseToJsonElement(request.body.toByteArray().decodeToString()).jsonObject
                    val allowed = setOf("jkt", "scope", "client_id", "device_label")
                    if (!obj.keys.all { it in allowed }) {
                        return@MockEngine respond(
                            """{"error":"invalid_request"}""",
                            HttpStatusCode.BadRequest,
                            headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf(asNonce)),
                        )
                    }
                    val newJkt = obj["jkt"]?.jsonPrimitive?.content ?: ""
                    val reqScope = obj["scope"]?.jsonPrimitive?.content ?: ""
                    val reqClientId = obj["client_id"]?.jsonPrimitive?.content
                    if (reqClientId != null && reqClientId != entry.clientId) {
                        return@MockEngine respond(
                            """{"error":"unauthorized_client"}""",
                            HttpStatusCode.Forbidden,
                            headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf(asNonce)),
                        )
                    }
                    val granted = entry.scope.split(' ').filter { it.isNotEmpty() }.toSet()
                    val requested = reqScope.split(' ').filter { it.isNotEmpty() }.toSet()
                    if ("atproto" !in requested || !granted.containsAll(requested)) {
                        return@MockEngine respond(
                            """{"error":"invalid_scope"}""",
                            HttpStatusCode.BadRequest,
                            headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf(asNonce)),
                        )
                    }
                    counter++
                    val code = "kt-deleg-code-$counter"
                    delegatedCodes[code] = DelegatedCodeEntry(
                        sub = entry.did,
                        scope = reqScope,
                        jkt = newJkt,
                        clientId = entry.clientId,
                    )
                    respond(
                        """{"code":"$code","expires_in":60,"scope":"$reqScope","jkt":"$newJkt","issuer":"$ISSUER","token_endpoint":"$ISSUER/oauth/token"}""",
                        HttpStatusCode.Created,
                        headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf(asNonce)),
                    )
                }
                "$ISSUER/oauth/token" -> {
                    tokenRequests++
                    val decoded = request.headers["DPoP"]?.let { decodeDpop(it) }
                    if (decoded == null || decoded.second["nonce"]?.jsonPrimitive?.content != asNonce) {
                        return@MockEngine respond(
                            """{"error":"use_dpop_nonce"}""",
                            HttpStatusCode.BadRequest,
                            headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf(asNonce)),
                        )
                    }
                    val form = parseForm(request.body.toByteArray().decodeToString())
                    when (form["grant_type"]) {
                        OAuthDeviceDelegation.GRANT_TYPE -> {
                            val code = form["code"] ?: ""
                            val cid = form["client_id"] ?: ""
                            val entry = delegatedCodes[code]
                            if (entry == null || entry.consumed) {
                                return@MockEngine respond(
                                    """{"error":"invalid_grant"}""",
                                    HttpStatusCode.BadRequest,
                                    headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf(asNonce)),
                                )
                            }
                            entry.consumed = true
                            if (entry.jkt != decoded.first || entry.clientId != cid) {
                                return@MockEngine respond(
                                    """{"error":"invalid_grant"}""",
                                    HttpStatusCode.BadRequest,
                                    headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf(asNonce)),
                                )
                            }
                            counter++
                            val sub = overrideTokenSub ?: entry.sub
                            val access = "kt-deleg-access-$counter"
                            val refresh = "kt-deleg-refresh-$counter"
                            accessTokens[access] = TokenEntry(sub, decoded.first, entry.scope, entry.clientId)
                            refreshTokens[refresh] = TokenEntry(sub, decoded.first, entry.scope, entry.clientId)
                            respond(
                                """{"access_token":"$access","refresh_token":"$refresh","token_type":"DPoP","expires_in":3600,"sub":"$sub","scope":"${entry.scope}","dpop_jkt":"${decoded.first}"}""",
                                HttpStatusCode.OK,
                                headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf(asNonce)),
                            )
                        }
                        "refresh_token" -> {
                            val rt = form["refresh_token"] ?: ""
                            val entry = refreshTokens.remove(rt)
                            if (entry == null || entry.jkt != decoded.first) {
                                return@MockEngine respond(
                                    """{"error":"invalid_grant"}""",
                                    HttpStatusCode.BadRequest,
                                    headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf(asNonce)),
                                )
                            }
                            counter++
                            val access = "kt-refreshed-access-$counter"
                            val refresh = "kt-refreshed-refresh-$counter"
                            accessTokens[access] = entry
                            refreshTokens[refresh] = entry
                            respond(
                                """{"access_token":"$access","refresh_token":"$refresh","token_type":"DPoP","expires_in":3600,"sub":"${entry.did}","scope":"${entry.scope}","dpop_jkt":"${decoded.first}"}""",
                                HttpStatusCode.OK,
                                headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf(asNonce)),
                            )
                        }
                        else -> respond(
                            """{"error":"unsupported_grant_type"}""",
                            HttpStatusCode.BadRequest,
                            headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf(asNonce)),
                        )
                    }
                }
                "$ISSUER/oauth/revoke" -> {
                    val form = parseForm(request.body.toByteArray().decodeToString())
                    form["token"]?.let { tok ->
                        revocations.add(tok)
                        accessTokens.remove(tok)
                        refreshTokens.remove(tok)
                    }
                    respond(
                        """{}""",
                        HttpStatusCode.OK,
                        headersOf(HttpHeaders.ContentType to listOf("application/json"), "DPoP-Nonce" to listOf(asNonce)),
                    )
                }
                else -> respond("""{"error":"not_found"}""", HttpStatusCode.NotFound)
            }
        })

        private fun decodeDpop(jwt: String): Pair<String, kotlinx.serialization.json.JsonObject>? {
            val parts = jwt.split('.')
            if (parts.size != 3) return null
            val hdr = Json.parseToJsonElement(JwtBase64Url.decode(parts[0], 4096).decodeToString()).jsonObject
            val payload = Json.parseToJsonElement(JwtBase64Url.decode(parts[1], 4096).decodeToString()).jsonObject
            val jwkObj = hdr["jwk"]?.jsonObject ?: return null
            val x = jwkObj["x"]?.jsonPrimitive?.content ?: return null
            val y = jwkObj["y"]?.jsonPrimitive?.content ?: return null
            val jkt = blue.catbird.petrel.auth.dpop.EcPublicJwk(x = x, y = y).thumbprint()
            return jkt to payload
        }

        private fun parseForm(body: String): Map<String, String> =
            body.split('&').filter { it.isNotEmpty() }.associate { pair ->
                val eq = pair.indexOf('=')
                val k = URLDecoder.decode(if (eq >= 0) pair.substring(0, eq) else pair, Charsets.UTF_8)
                val v = if (eq >= 0) URLDecoder.decode(pair.substring(eq + 1), Charsets.UTF_8) else ""
                k to v
            }
    }

    private fun makeClient(server: FakeDelegationServer): Pair<OAuthClient, InMemoryDpopKeyStore> {
        val keyStore = InMemoryDpopKeyStore()
        val storage = InMemoryOAuthSessionStorage()
        val config = OAuthConfig.validated(
            clientId = CLIENT_ID,
            redirectUri = REDIRECT_URI,
            scope = "atproto transition:generic",
        )
        val client = OAuthClient(
            config = config,
            storage = storage,
            keyStore = keyStore,
            identityResolver = OAuthIdentityResolver { id, _ ->
                OAuthIdentity(did = if (id.startsWith("did:")) id else USER_DID, handle = USER_HANDLE, pdsUrl = PDS)
            },
            httpClient = server.buildHttpClient(),
            clockEpochSeconds = { NOW },
        )
        return client to keyStore
    }

    private suspend fun makeSeededDeviceA(server: FakeDelegationServer): OAuthClient {
        val keyStore = InMemoryDpopKeyStore()
        val storage = InMemoryOAuthSessionStorage()
        val keyId = "device-a-key"
        val signer = keyStore.create(keyId)
        val jkt = signer.thumbprint()
        val access = "device-a-access-1"
        val refresh = "device-a-refresh-1"
        val scope = "atproto transition:generic"
        server.accessTokens[access] = TokenEntry(USER_DID, jkt, scope, CLIENT_ID)
        server.refreshTokens[refresh] = TokenEntry(USER_DID, jkt, scope, CLIENT_ID)

        storage.saveSession(
            OAuthSessionRecord(
                account = OAuthAccount(
                    did = USER_DID,
                    handle = USER_HANDLE,
                    pds = PDS,
                    authorizationServer = null,
                    expectedIssuer = ISSUER,
                ),
                session = OAuthSession(
                    did = USER_DID,
                    accessToken = access,
                    refreshToken = refresh,
                    createdAtEpochSeconds = NOW,
                    expiresInSeconds = 3600L,
                    scope = scope,
                ),
                dpopKeyId = keyId,
                dpopJkt = jkt,
            ),
        )
        storage.saveCurrentDid(USER_DID)
        return OAuthClient(
            config = OAuthConfig.validated(
                clientId = CLIENT_ID,
                redirectUri = REDIRECT_URI,
                scope = scope,
            ),
            storage = storage,
            keyStore = keyStore,
            identityResolver = OAuthIdentityResolver { id, _ ->
                OAuthIdentity(did = if (id.startsWith("did:")) id else USER_DID, handle = USER_HANDLE, pdsUrl = PDS)
            },
            httpClient = server.buildHttpClient(),
            clockEpochSeconds = { NOW },
        )
    }

    @Test
    fun `metadata parses optional device delegation and rejects query parameters`() {
        val standard = AuthorizationServerMetadata(
            issuer = ISSUER,
            authorization_endpoint = "$ISSUER/oauth/authorize",
            token_endpoint = "$ISSUER/oauth/token",
            pushed_authorization_request_endpoint = "$ISSUER/oauth/par",
            response_types_supported = listOf("code"),
            grant_types_supported = listOf("authorization_code", "refresh_token"),
            code_challenge_methods_supported = listOf("S256"),
            token_endpoint_auth_methods_supported = listOf("none"),
            scopes_supported = listOf("atproto"),
            dpop_signing_alg_values_supported = listOf("ES256"),
            authorization_response_iss_parameter_supported = true,
            require_pushed_authorization_requests = true,
            client_id_metadata_document_supported = true,
        ).validate(ISSUER, ClientAuthenticationMethod.Public)
        assertFalse(standard.supportsDeviceDelegation)
        assertNull(standard.validatedDeviceDelegationEndpoint)

        val enabled = standard.metadata.copy(
            atproto_device_delegation_endpoint = "$ISSUER/oauth/device-delegation",
            grant_types_supported = listOf("authorization_code", "refresh_token", OAuthDeviceDelegation.GRANT_TYPE),
        ).validate(ISSUER, ClientAuthenticationMethod.Public)
        assertTrue(enabled.supportsDeviceDelegation)
        assertEquals("$ISSUER/oauth/device-delegation", enabled.validatedDeviceDelegationEndpoint)

        assertFailsWith<OAuthMetadataException.InvalidEndpoint> {
            standard.metadata.copy(
                atproto_device_delegation_endpoint = "$ISSUER/oauth/device-delegation?bad=1",
            ).validate(ISSUER, ClientAuthenticationMethod.Public)
        }

        val demoAccounts = blue.catbird.petrel.oauth.server.JdkOAuthLoopbackServer.demoAccountAuthenticator()
        val defaultSrv = OAuthAuthorizationServer(
            config = OAuthServerConfig(issuer = ISSUER),
            accounts = demoAccounts,
        ).authorizationServerMetadata()
        assertNull(defaultSrv.atproto_device_delegation_endpoint)
        assertFalse(OAuthDeviceDelegation.GRANT_TYPE in defaultSrv.grant_types_supported)

        val optInSrv = OAuthAuthorizationServer(
            config = OAuthServerConfig(issuer = ISSUER, deviceDelegationEnabled = true),
            accounts = demoAccounts,
        ).authorizationServerMetadata()
        assertEquals("$ISSUER/oauth/device-delegation", optInSrv.atproto_device_delegation_endpoint)
        assertTrue(OAuthDeviceDelegation.GRANT_TYPE in optInSrv.grant_types_supported)
    }

    @Test
    fun `ephemeral DPoP key generates 43-char base64url jkt and roundtrips`() {
        val key = EphemeralDpopKey.generate()
        assertEquals(43, key.jkt.length)
        assertTrue(OAuthDeviceDelegation.isValidJkt(key.jkt))
        val restored = EphemeralDpopKey.fromPrivateKeyBytes(key.privateKeyBytes())
        assertEquals(key.jkt, restored.jkt)
        assertFalse(OAuthDeviceDelegation.isValidJkt("not-a-jkt"))
    }

    @Test
    fun `end-to-end device delegation handles nonce retry and isolates sessions`() = runTest {
        val server = FakeDelegationServer(supportsDelegation = true)
        val deviceA = makeSeededDeviceA(server)
        val (deviceB, _) = makeClient(server)
        try {
            assertTrue(deviceA.supportsDeviceDelegation(USER_DID))
            val keyB = EphemeralDpopKey.generate()

            val delegation = deviceA.requestDeviceDelegation(
                did = USER_DID,
                request = DeviceDelegationRequest(
                    jkt = keyB.jkt,
                    scope = "atproto",
                    clientId = CLIENT_ID,
                    deviceLabel = "Pixel 9",
                ),
            )
            assertEquals(60L, delegation.expires_in)
            assertEquals(keyB.jkt, delegation.jkt)
            // First attempt hit 401 use_dpop_nonce and retried once.
            assertEquals(2, server.delegationRequests)

            val outcomeB = deviceB.redeemDeviceDelegation(
                code = delegation.code,
                issuer = delegation.issuer,
                key = keyB,
                options = RedeemDeviceDelegationOptions(
                    tokenEndpoint = delegation.token_endpoint,
                    clientId = CLIENT_ID,
                    expectedDid = USER_DID,
                ),
            )
            assertEquals(USER_DID, outcomeB.session.did)
            assertEquals("atproto", outcomeB.session.scope)

            // Revoking Device A does NOT affect Device B's independent session.
            deviceA.logout(USER_DID)
            val refreshedB = deviceB.refresh(USER_DID, force = true)
            assertNotEquals(outcomeB.session.accessToken, refreshedB.accessToken)
        } finally {
            deviceA.close()
            deviceB.close()
        }
    }

    @Test
    fun `unsupported AS falls back gracefully without posting`() = runTest {
        val server = FakeDelegationServer(supportsDelegation = false)
        val deviceA = makeSeededDeviceA(server)
        val (deviceB, _) = makeClient(server)
        try {
            assertFalse(deviceA.supportsDeviceDelegation(USER_DID))
            val keyB = EphemeralDpopKey.generate()
            assertFailsWith<OAuthException.DeviceDelegationUnsupported> {
                deviceA.requestDeviceDelegation(USER_DID, DeviceDelegationRequest(jkt = keyB.jkt, scope = "atproto"))
            }
            assertEquals(0, server.delegationRequests)

            assertFailsWith<OAuthException.DeviceDelegationUnsupported> {
                deviceB.redeemDeviceDelegation(code = "unused", issuer = ISSUER, key = keyB)
            }
            assertEquals(0, server.tokenRequests)
        } finally {
            deviceA.close()
            deviceB.close()
        }
    }

    @Test
    fun `wrong jkt burns code and expired delegator refreshes once`() = runTest {
        val server = FakeDelegationServer(supportsDelegation = true)
        val deviceA = makeSeededDeviceA(server)
        val (deviceB, _) = makeClient(server)
        val (attacker, _) = makeClient(server)
        try {
            // Expire Device A's access token -> triggers single refresh + retry.
            server.accessTokens.clear()
            val preparedB = deviceB.prepareDeviceDelegationKey()
            val delegation = deviceA.requestDeviceDelegation(
                USER_DID,
                DeviceDelegationRequest(jkt = preparedB.jkt, scope = "atproto"),
            )

            // Attacker presents wrong DPoP key -> InvalidGrant + code burned.
            val attackerKey = attacker.prepareDeviceDelegationKey()
            assertFailsWith<OAuthException.InvalidGrant> {
                attacker.redeemDeviceDelegation(delegation.code, delegation.issuer, attackerKey)
            }
            assertNull(attacker.getSession(USER_DID))

            // Even Device B cannot redeem the burned code.
            assertFailsWith<OAuthException.InvalidGrant> {
                deviceB.redeemDeviceDelegation(delegation.code, delegation.issuer, preparedB)
            }
        } finally {
            deviceA.close()
            deviceB.close()
            attacker.close()
        }
    }

    @Test
    fun `validates parameters maps slow_down and revokes on subject mismatch`() = runTest {
        val server = FakeDelegationServer(supportsDelegation = true)
        val deviceA = makeSeededDeviceA(server)
        val (deviceB, _) = makeClient(server)
        try {
            val keyB = EphemeralDpopKey.generate()
            assertFailsWith<OAuthException.InvalidRequest> {
                deviceA.requestDeviceDelegation(USER_DID, DeviceDelegationRequest(jkt = "bad", scope = "atproto"))
            }
            assertFailsWith<OAuthException.InvalidScope> {
                deviceA.requestDeviceDelegation(USER_DID, DeviceDelegationRequest(jkt = keyB.jkt, scope = "transition:generic"))
            }

            server.forcedDelegationError = Triple(429, "slow_down", "25")
            val rateErr = assertFailsWith<OAuthException.DeviceDelegationRateLimited> {
                deviceA.requestDeviceDelegation(USER_DID, DeviceDelegationRequest(jkt = keyB.jkt, scope = "atproto"))
            }
            assertEquals(25L, rateErr.retryAfterSeconds)

            server.forcedDelegationError = null
            server.overrideTokenSub = "did:plc:otheraccountbbbbbbbbbbbb"
            val delegation = deviceA.requestDeviceDelegation(
                USER_DID,
                DeviceDelegationRequest(jkt = keyB.jkt, scope = "atproto"),
            )
            assertFailsWith<OAuthException.IdentityChanged> {
                deviceB.redeemDeviceDelegation(
                    code = delegation.code,
                    issuer = delegation.issuer,
                    key = keyB,
                    options = RedeemDeviceDelegationOptions(
                        tokenEndpoint = delegation.token_endpoint,
                        clientId = CLIENT_ID,
                        expectedDid = USER_DID,
                    ),
                )
            }
            assertTrue(server.revocations.isNotEmpty())
        } finally {
            deviceA.close()
            deviceB.close()
        }
    }
}
