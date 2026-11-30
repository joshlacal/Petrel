package blue.catbird.petrel.auth.service

import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import java.io.File
import java.math.BigInteger
import java.time.Instant
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

class ServiceAuthTest {

    private val repoRoot: File by lazy {
        var dir: File? = File(System.getProperty("user.dir")).absoluteFile
        while (dir != null) {
            if (File(dir, "Tests/PetrelTests/Vectors").exists()) return@lazy dir
            dir = dir.parentFile
        }
        error("Could not locate Petrel repository root from ${System.getProperty("user.dir")}")
    }

    private val serviceAuthVectorsDir: File
        get() = File(repoRoot, "Tests/PetrelTests/Vectors/service-auth")

    private val lenientJson = Json { ignoreUnknownKeys = true }

    companion object {
        private const val ISSUER = "did:plc:abcdefghijklmnopqrstuvwx"
        private const val SERVICE_DID = "did:web:feed.example.com"
        private const val AUDIENCE = "did:web:feed.example.com#bsky_fg"
        private const val METHOD = "app.bsky.feed.getFeedSkeleton"
        private const val NOW_PINNED = 1_700_000_000L
    }

    private data class Lookup(val did: String, val keyId: String, val forceRefresh: Boolean)

    private class RecordingKeyResolver(
        private val cached: Map<String, ATProtoCrypto.PublicKey>,
        private val refreshed: Map<String, ATProtoCrypto.PublicKey> = cached,
        private val failureReason: String? = null,
    ) : ServiceAuthKeyResolver {
        val lookups = CopyOnWriteArrayList<Lookup>()

        fun takeLookups(): List<Lookup> {
            val copy = lookups.toList()
            lookups.clear()
            return copy
        }

        override suspend fun signingKey(did: String, forceRefresh: Boolean): ATProtoCrypto.PublicKey =
            signingKeyForId(did, "#atproto", forceRefresh)

        override suspend fun signingKeyForId(
            did: String,
            keyId: String,
            forceRefresh: Boolean,
        ): ATProtoCrypto.PublicKey {
            lookups.add(Lookup(did, keyId, forceRefresh))
            if (failureReason != null) {
                throw ServiceAuthException.KeyResolutionFailed(did, keyId, failureReason)
            }
            val slot = "$did$keyId"
            val map = if (forceRefresh) refreshed else cached
            return map[slot] ?: throw ServiceAuthException.KeyResolutionFailed(did, keyId, "not in DID document")
        }
    }

    @Serializable
    private data class TsVectorFile(
        val now: Long,
        val keys: Map<String, TsKeyEntry>,
        val vectors: List<TsVector>,
    )

    @Serializable
    private data class TsKeyEntry(val didKey: String)

    @Serializable
    private data class TsVector(
        val name: String,
        val token: String,
        val verifier: TsVerifierInput,
        val ts: TsExpected,
        val petrel: PetrelOverride? = null,
    )

    @Serializable
    private data class TsVerifierInput(
        val audience: String,
        val lxm: String? = null,
        val key: String,
        val refreshedKey: String,
    )

    @Serializable
    private data class TsExpected(
        val ok: Boolean,
        val error: String? = null,
        val keyLookups: List<TsKeyLookup> = emptyList(),
    )

    @Serializable
    private data class TsKeyLookup(
        val iss: String,
        val forceRefresh: Boolean,
    )

    @Serializable
    private data class PetrelOverride(
        val ok: Boolean,
        val error: String? = null,
        val okWith: String? = null,
    )

    @Serializable
    private data class PetrelMintedFile(
        val now: Long,
        val tokens: List<PetrelMintedToken>,
    )

    @Serializable
    private data class PetrelMintedToken(
        val name: String,
        val didKey: String,
        val audience: String,
        val lxm: String? = null,
        val token: String,
    )

    private fun rewriteToHighS(token: String, curve: ATProtoCurve): String {
        val parts = token.split('.')
        val sig = JwtBase64Url.decode(parts[2], 64)
        val n = SignatureVerificationOptions.orderFor(curve)
        val s = BigInteger(1, sig.copyOfRange(32, 64))
        val highS = n.subtract(s)
        val raw = highS.toByteArray()
        val out = ByteArray(64)
        System.arraycopy(sig, 0, out, 0, 32)
        when {
            raw.size == 32 -> System.arraycopy(raw, 0, out, 32, 32)
            raw.size == 33 && raw[0].toInt() == 0 -> System.arraycopy(raw, 1, out, 32, 32)
            else -> System.arraycopy(raw, 0, out, 32 + (32 - raw.size), raw.size)
        }
        return "${parts[0]}.${parts[1]}.${JwtBase64Url.encode(out)}"
    }

    @Test
    fun all63TypeScriptServiceJwtVectorsMatchPetrelSemantics() = runTest {
        val fileJson = File(serviceAuthVectorsDir, "service-jwt-vectors.json").readText(Charsets.UTF_8)
        val file = lenientJson.decodeFromString(TsVectorFile.serializer(), fileJson)
        assertEquals(63, file.vectors.size)

        for (vec in file.vectors) {
            val cachedKey = ATProtoCrypto.decodeDidKey(file.keys.getValue(vec.verifier.key).didKey)
            val refreshedKey = ATProtoCrypto.decodeDidKey(file.keys.getValue(vec.verifier.refreshedKey).didKey)

            val cachedMap = HashMap<String, ATProtoCrypto.PublicKey>()
            val refreshedMap = HashMap<String, ATProtoCrypto.PublicKey>()
            for (did in listOf("did:plc:abcdefghijklmnopqrstuvwx", "did:web:labeler.example.com")) {
                for (kid in listOf("#atproto", "#atproto_label")) {
                    cachedMap["$did$kid"] = cachedKey
                    refreshedMap["$did$kid"] = refreshedKey
                }
            }

            val resolver = RecordingKeyResolver(cachedMap, refreshedMap)
            val cfg = ServiceAuthVerifierConfig(
                audience = ServiceAuthAudience.exactly(vec.verifier.audience),
                clockSkewSeconds = 0L,
            )
            val verifier = ServiceAuthVerifier(cfg, resolver)
            val method = vec.verifier.lxm?.let { ServiceAuthMethodPolicy.Exactly(it) }
                ?: ServiceAuthMethodPolicy.Optional

            val result = runCatching { verifier.verifyTokenAt(vec.token, method, file.now) }
            val expectedOk = vec.petrel?.ok ?: vec.ts.ok
            val expectedErr = vec.petrel?.error ?: vec.ts.error

            if (expectedOk) {
                assertTrue(result.isSuccess, "Vector ${vec.name} failed unexpectedly: ${result.exceptionOrNull()}")
                val expectedRefreshes = vec.ts.keyLookups.map { it.forceRefresh }
                val actualRefreshes = resolver.takeLookups().map { it.forceRefresh }
                assertEquals(expectedRefreshes, actualRefreshes, "Key lookup refreshes mismatch on ${vec.name}")
            } else {
                val err = result.exceptionOrNull() as? ServiceAuthException
                    ?: error("Vector ${vec.name} should have failed with ServiceAuthException, got: $result")
                assertEquals(expectedErr, err.xrpcErrorName, "Vector ${vec.name} error mismatch: ${err.message}")
            }

            val okWith = vec.petrel?.okWith
            if (okWith != null) {
                val relaxed = when (okWith) {
                    "allowMalleable" -> cfg.copy(signatureOptions = SignatureVerificationOptions.ALLOW_MALLEABLE)
                    "maximumLifetime=3h" -> cfg.copy(maximumLifetimeSeconds = 3L * 60L * 60L)
                    "acceptedKeyIDs=#atproto_label" -> cfg.copy(acceptedKeyIds = setOf("#atproto", "#atproto_label"))
                    else -> error("Unexpected okWith: $okWith")
                }
                val rv = ServiceAuthVerifier(relaxed, resolver)
                val relaxedRes = runCatching { rv.verifyTokenAt(vec.token, method, file.now) }
                assertTrue(relaxedRes.isSuccess, "Vector ${vec.name} should pass with $okWith: ${relaxedRes.exceptionOrNull()}")
            }
        }
    }

    @Test
    fun swiftPetrelMintedTokensVerifyInKotlinAndStrictLowSIsEnforced() = runTest {
        val fileJson = File(serviceAuthVectorsDir, "petrel-minted-tokens.json").readText(Charsets.UTF_8)
        val file = lenientJson.decodeFromString(PetrelMintedFile.serializer(), fileJson)
        assertTrue(file.tokens.isNotEmpty())

        for (entry in file.tokens) {
            val key = ATProtoCrypto.decodeDidKey(entry.didKey)
            val inspection = ServiceJwt.inspect(entry.token)
            val resolver = StaticServiceAuthKeyResolver.fromKeysById(
                mapOf(inspection.issuerDid to mapOf("#atproto" to key))
            )
            val verifier = ServiceAuthVerifier(ServiceAuthAudience.exactly(entry.audience), resolver)
            val method = entry.lxm?.let { ServiceAuthMethodPolicy.Exactly(it) } ?: ServiceAuthMethodPolicy.Optional
            val verified = verifier.verifyTokenAt(entry.token, method, file.now)
            assertEquals(entry.audience, verified.audience)
            assertEquals(entry.lxm, verified.lexiconMethod)
        }

        // Mint on both P-256 and K-256, verify canonical low-S output and STRICT rejection of high-S
        for (curve in ATProtoCurve.entries) {
            val kp = ATProtoCrypto.generateKeyPair(curve)
            val token = ServiceJwt.mint(
                issuer = ISSUER,
                audience = AUDIENCE,
                lexiconMethod = METHOD,
                keyPair = kp,
                nonce = "nonce-${curve.name}",
                nowEpochSeconds = NOW_PINNED,
            )
            val sigBytes = JwtBase64Url.decode(token.split('.')[2], 64)
            assertTrue(ATProtoCrypto.isLowS(sigBytes, curve), "Minted signature must be low-S on $curve")

            val claims = ServiceJwt.verifyForService(token, kp.publicKey, AUDIENCE, METHOD, NOW_PINNED)
            assertEquals(ISSUER, claims.iss)
            assertEquals(AUDIENCE, claims.aud)
            assertEquals(METHOD, claims.lxm)

            val highSToken = rewriteToHighS(token, curve)
            // JWT policy accepts 64-byte high-S JWS
            assertEquals(
                claims,
                ServiceJwt.verifyWithPublicKey(
                    highSToken,
                    kp.publicKey,
                    ServiceJwtVerifyOptions(
                        signatureOptions = SignatureVerificationOptions.JWT,
                        expectedAudience = AUDIENCE,
                        expectedMethod = METHOD,
                        nowEpochSeconds = NOW_PINNED,
                    ),
                ),
            )
            // STRICT policy rejects high-S!
            assertFailsWith<ServiceAuthException.InvalidSignature> {
                ServiceJwt.verifyWithPublicKey(
                    highSToken,
                    kp.publicKey,
                    ServiceJwtVerifyOptions(
                        signatureOptions = SignatureVerificationOptions.STRICT,
                        expectedAudience = AUDIENCE,
                        expectedMethod = METHOD,
                        nowEpochSeconds = NOW_PINNED,
                    ),
                )
            }
        }
    }

    @Test
    fun serviceAuthSyntaxVectorsMatchReference() {
        val syntaxDir = File(serviceAuthVectorsDir, "syntax")
        for (line in File(syntaxDir, "nsid_syntax_valid.txt").readLines(Charsets.UTF_8)) {
            val s = line.trimEnd('\r')
            if (s.isEmpty() || s.startsWith('#')) continue
            assertTrue(ServiceJwt.isNsid(s), "Expected valid NSID: $s")
        }
        for (line in File(syntaxDir, "nsid_syntax_invalid.txt").readLines(Charsets.UTF_8)) {
            val s = line.trimEnd('\r')
            if (s.isEmpty() || s.startsWith('#')) continue
            assertFalse(ServiceJwt.isNsid(s), "Expected invalid NSID: $s")
        }

        for (line in File(syntaxDir, "did_syntax_valid.txt").readLines(Charsets.UTF_8)) {
            val s = line.trimEnd('\r')
            if (s.isEmpty() || s.startsWith('#')) continue
            assertTrue(ServiceJwt.isGenericDid(s), "Expected valid generic DID: $s")
            if (s.startsWith("did:plc:") || s.startsWith("did:key:") || s == "did:web:example.com") {
                assertTrue(ServiceJwt.isDid(s), "Expected valid strict DID: $s")
            } else if (s.startsWith("did:web:localhost")) {
                assertFalse(ServiceJwt.isDid(s), "localhost must be rejected by strict isDid: $s")
                assertTrue(ServiceJwt.isDidWithDevelopmentHosts(s, true), "localhost accepted with dev opt-in: $s")
            } else {
                assertFalse(ServiceJwt.isDid(s), "Unknown DID method must be rejected by strict isDid: $s")
            }
        }
        for (line in File(syntaxDir, "did_syntax_invalid.txt").readLines(Charsets.UTF_8)) {
            val s = line.trimEnd('\r')
            if (s.isEmpty() || s.startsWith('#')) continue
            assertFalse(ServiceJwt.isGenericDid(s), "Expected invalid generic DID: $s")
            assertFalse(ServiceJwt.isDid(s), "Expected invalid strict DID: $s")
        }
    }

    @Test
    fun rfc8725TypAllowlistCriticalHeadersAndBearerHeaderParsing() = runTest {
        assertFailsWith<ServiceAuthException.MissingAuthorization> {
            ServiceAuthVerifier.bearerTokenFromAuthorizationHeader(null)
        }
        assertFailsWith<ServiceAuthException.MissingAuthorization> {
            ServiceAuthVerifier.bearerTokenFromAuthorizationHeader("   ")
        }
        for (bad in listOf("Basic YWRtaW4=", "Bearer", "Bearer ", "DPoP abc", "abc.def.ghi", "Bearer a b", "éBearer tok")) {
            assertFailsWith<ServiceAuthException.UnsupportedAuthorizationScheme>(bad) {
                ServiceAuthVerifier.bearerTokenFromAuthorizationHeader(bad)
            }
        }
        for (ok in listOf("Bearer abc.def.ghi", "bearer abc.def.ghi", "  bEaReR   abc.def.ghi  ")) {
            assertEquals("abc.def.ghi", ServiceAuthVerifier.bearerTokenFromAuthorizationHeader(ok))
        }

        val key = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val resolver = RecordingKeyResolver(mapOf("$ISSUER#atproto" to key.publicKey))
        val verifier = ServiceAuthVerifier(ServiceAuthAudience.exactly(AUDIENCE), resolver)

        fun signCustom(headerJson: String): String {
            val claimsObj = buildJsonObject {
                put("iss", ISSUER)
                put("aud", AUDIENCE)
                put("iat", NOW_PINNED)
                put("exp", NOW_PINNED + 60)
                put("lxm", METHOD)
                put("jti", "tok-1")
            }
            val h = JwtBase64Url.encode(headerJson.encodeToByteArray())
            val p = JwtBase64Url.encode(claimsObj.toString().encodeToByteArray())
            val input = "$h.$p"
            val sig = key.sign(input.encodeToByteArray())
            return "$input.${JwtBase64Url.encode(sig)}"
        }

        for (allowed in listOf(null, "JWT", "jwt", "application/jwt", "APPLICATION/JWT", "application/jwt; charset=utf-8")) {
            val hdr = buildJsonObject {
                put("alg", "ES256")
                if (allowed != null) put("typ", allowed)
            }.toString()
            val tok = signCustom(hdr)
            val caller = verifier.verifyTokenAt(tok, ServiceAuthMethodPolicy.Exactly(METHOD), NOW_PINNED)
            assertEquals(ISSUER, caller.issuer)
        }

        resolver.takeLookups()
        for (disallowed in listOf(
            "at+jwt",
            "refresh+jwt",
            "dpop+jwt",
            "application/at+jwt",
            "application/dpop+jwt",
            "atproto-space-delegation+jwt",
            "atproto-client-attestation+jwt",
            "",
            " jwt",
            "jwt ",
        )) {
            val hdr = buildJsonObject {
                put("alg", "ES256")
                put("typ", disallowed)
            }.toString()
            val tok = signCustom(hdr)
            val err = assertFailsWith<ServiceAuthException.DisallowedTokenType> {
                verifier.verifyTokenAt(tok, ServiceAuthMethodPolicy.Optional, NOW_PINNED)
            }
            assertEquals("BadJwtType", err.xrpcErrorName)
        }
        assertEquals(0, resolver.takeLookups().size, "Disallowed typ must fail before key resolution")

        // Reject crit and b64 even when null
        for (badHdr in listOf(
            buildJsonObject { put("alg", "ES256"); put("typ", "JWT"); put("crit", JsonNull) }.toString(),
            buildJsonObject { put("alg", "ES256"); put("typ", "JWT"); put("b64", JsonNull) }.toString(),
            buildJsonObject { put("alg", "ES256"); put("typ", "JWT"); put("b64", JsonPrimitive(false)) }.toString(),
        )) {
            val tok = signCustom(badHdr)
            assertFailsWith<ServiceAuthException.MalformedToken> {
                verifier.verifyTokenAt(tok, ServiceAuthMethodPolicy.Exactly(METHOD), NOW_PINNED)
            }
        }
    }

    @Test
    fun replayStoreAndCachingResolverEnforceBoundsRotationAndFailClosed() = runTest {
        val clockMillis = AtomicLong(NOW_PINNED * 1000L)
        val store = InMemoryServiceAuthReplayStore(
            capacity = 2,
            perIssuerCapacity = 2,
            perParentZoneCapacity = 2,
            clockMillis = { clockMillis.get() },
        )

        val exp1 = (NOW_PINNED + 10) * 1000L
        assertTrue(store.claim("jti-1", "did:plc:issuer1", exp1))
        assertFalse(store.claim("jti-1", "did:plc:issuer1", exp1))
        assertTrue(store.claim("jti-1", "did:plc:issuer2", exp1))

        // Full of unexpired nonces -> fail-closed CapacityExceeded
        assertFailsWith<ReplayStoreCapacityExceededException> {
            store.claim("jti-2", "did:plc:issuer3", exp1)
        }

        // Advance past expiry -> min-heap evicts immediately
        clockMillis.set((NOW_PINNED + 11) * 1000L)
        assertTrue(store.claim("jti-fresh", "did:plc:issuer3", (NOW_PINNED + 30) * 1000L))
        assertEquals(1, store.count())

        // Already-expired claims fail closed without consuming capacity
        assertFalse(store.claim("jti-stale", "did:plc:issuer4", (NOW_PINNED + 5) * 1000L))
        assertEquals(1, store.count())

        // Parent zone Sybil isolation
        assertEquals("evil.example", InMemoryServiceAuthReplayStore.didWebParentZone("did:web:a.evil.example"))
        assertEquals("a.github.io", InMemoryServiceAuthReplayStore.didWebParentZone("did:web:a.github.io"))
        assertEquals("bbc.co.uk", InMemoryServiceAuthReplayStore.didWebParentZone("did:web:a.bbc.co.uk"))
        assertNull(InMemoryServiceAuthReplayStore.didWebParentZone("did:plc:abc"))

        // CachingServiceAuthKeyResolver coalescing + rate limiting + rotation
        val oldKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.K256).publicKey
        val newKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256).publicKey
        val upstream = RecordingKeyResolver(
            cached = mapOf("$ISSUER#atproto" to oldKey),
            refreshed = mapOf("$ISSUER#atproto" to newKey),
        )
        val cache = CachingServiceAuthKeyResolver(
            upstream = upstream,
            timeToLiveMillis = 600_000L,
            minimumRefreshIntervalMillis = 30_000L,
            capacity = 2,
            clockMillis = { clockMillis.get() },
        )

        val concurrent = (1..10).map { async { cache.signingKey(ISSUER, forceRefresh = false) } }.awaitAll()
        assertTrue(concurrent.all { it == oldKey })
        assertEquals(listOf(false), upstream.takeLookups().map { it.forceRefresh })

        // First forced refresh bypasses ordinary cache entry
        assertEquals(newKey, cache.signingKey(ISSUER, forceRefresh = true))
        assertEquals(listOf(true), upstream.takeLookups().map { it.forceRefresh })

        // Immediate second forced refresh is rate-limited
        assertEquals(newKey, cache.signingKey(ISSUER, forceRefresh = true))
        assertEquals(emptyList(), upstream.takeLookups())

        // End-to-end verifier replay check
        val kp = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val tok = ServiceJwt.mint(
            issuer = ISSUER,
            audience = AUDIENCE,
            lexiconMethod = METHOD,
            keyPair = kp,
            nonce = "e2e-jti",
            nowEpochSeconds = NOW_PINNED,
        )
        clockMillis.set(NOW_PINNED * 1000L)
        val replayVerifier = ServiceAuthVerifier(
            audience = ServiceAuthAudience.exactly(AUDIENCE),
            keyResolver = StaticServiceAuthKeyResolver(mapOf(ISSUER to kp.publicKey)),
            replayStore = InMemoryServiceAuthReplayStore(clockMillis = { clockMillis.get() }),
        )
        val verified = replayVerifier.verifyAuthorizationHeaderAt("Bearer $tok", ServiceAuthMethodPolicy.Exactly(METHOD), NOW_PINNED)
        assertEquals(Instant.ofEpochSecond(NOW_PINNED + 60), verified.expiresAt)
        assertFailsWith<ServiceAuthException.Replayed> {
            replayVerifier.verifyAuthorizationHeaderAt("Bearer $tok", ServiceAuthMethodPolicy.Exactly(METHOD), NOW_PINNED)
        }
    }
}
