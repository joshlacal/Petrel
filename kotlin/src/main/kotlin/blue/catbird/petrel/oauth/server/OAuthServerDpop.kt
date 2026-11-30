package blue.catbird.petrel.oauth.server

import blue.catbird.petrel.auth.dpop.DpopProof
import blue.catbird.petrel.auth.service.JwtBase64Url
import blue.catbird.petrel.auth.service.SignatureVerificationOptions
import blue.catbird.petrel.auth.service.StrictJson
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.oauth.scopes.ScopeDeniedException
import blue.catbird.petrel.oauth.scopes.ScopeSet
import java.nio.ByteBuffer
import java.security.MessageDigest
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.longOrNull

/**
 * Stateless HMAC-SHA256 rotating `DPoP-Nonce` issuer and validator.
 */
class OAuthDpopNonceService(
    secret: ByteArray,
    private val rotationSeconds: Long = 60L,
    private val acceptedPreviousBuckets: Int = 2,
) {
    private val hmacKey: ByteArray

    init {
        require(secret.size >= 32) { "nonce secret must be at least 32 bytes" }
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(secret, "HmacSHA256"))
        hmacKey = mac.doFinal("petrel-oauth-dpop-nonce-v1".encodeToByteArray())
    }

    fun currentNonce(nowEpochSeconds: Long): String =
        nonceForBucket(Math.floorDiv(nowEpochSeconds, rotationSeconds))

    fun isValidNonce(candidate: String, nowEpochSeconds: Long): Boolean {
        if (!DpopProof.isValidNonce(candidate) || candidate.length > 128) return false
        val currentBucket = Math.floorDiv(nowEpochSeconds, rotationSeconds)
        for (offset in 0..acceptedPreviousBuckets) {
            val expected = nonceForBucket(currentBucket - offset)
            if (OAuthKeyedDigest.constantTimeEquals(candidate, expected)) {
                return true
            }
        }
        return false
    }

    private fun nonceForBucket(bucket: Long): String {
        val buf = ByteBuffer.allocate(8).putLong(bucket).array()
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(hmacKey, "HmacSHA256"))
        val tag = mac.doFinal(buf).copyOfRange(0, 24)
        return JwtBase64Url.encode(tag)
    }
}

sealed class OAuthServerDpopError(message: String) : Exception(message) {
    class UseDpopNonce(val nextNonce: String) : OAuthServerDpopError("Authorization server requires DPoP nonce")
    class InvalidDpopProof(val reason: String) : OAuthServerDpopError(reason)
}

data class OAuthValidatedDpopProof(
    val jkt: String,
    val jti: String,
    val iat: Long,
    val publicJwk: ServerJwk,
)

/**
 * Server-side RFC 9449 `dpop+jwt` proof validator enforcing header/claim hygiene, `htm`/`htu`,
 * `ath` access-token hash binding, rotating `DPoP-Nonce` challenges, and `jti` replay protection.
 */
class OAuthServerDpopValidator(
    private val nonceService: OAuthDpopNonceService,
    private val keyedDigest: OAuthKeyedDigest,
    private val store: OAuthServerStore,
    private val maxProofAgeSeconds: Long = 120L,
    private val clockSkewSeconds: Long = 30L,
) {
    suspend fun validate(
        headers: OAuthHttpHeaders,
        method: String,
        targetUrl: String,
        nowEpochSeconds: Long,
        expectedAccessToken: String? = null,
        expectedJkt: String? = null,
        requireNonce: Boolean = true,
    ): OAuthValidatedDpopProof {
        val dpopHeaders = headers.values("DPoP")
        if (dpopHeaders.isEmpty()) {
            throw OAuthServerDpopError.InvalidDpopProof("missing DPoP header")
        }
        if (dpopHeaders.size > 1) {
            throw OAuthServerDpopError.InvalidDpopProof("multiple DPoP headers are not allowed")
        }
        val rawJwt = dpopHeaders[0].trim()
        if (rawJwt.isEmpty() || rawJwt.length > 8 * 1024) {
            throw OAuthServerDpopError.InvalidDpopProof("invalid DPoP proof length")
        }

        val parts = rawJwt.split('.')
        if (parts.size != 3 || parts.any { it.isEmpty() }) {
            throw OAuthServerDpopError.InvalidDpopProof("DPoP proof must have 3 JWS segments")
        }
        val headerBytes = runCatching { JwtBase64Url.decode(parts[0], 4 * 1024) }.getOrNull()
            ?: throw OAuthServerDpopError.InvalidDpopProof("malformed DPoP header base64url")
        val payloadBytes = runCatching { JwtBase64Url.decode(parts[1], 4 * 1024) }.getOrNull()
            ?: throw OAuthServerDpopError.InvalidDpopProof("malformed DPoP payload base64url")
        val sigBytes = runCatching { JwtBase64Url.decode(parts[2], 64) }.getOrNull()
            ?: throw OAuthServerDpopError.InvalidDpopProof("malformed DPoP signature")

        val (hdr, hdrKeys) = runCatching { StrictJson.decodeObject(headerBytes) }.getOrNull()
            ?: throw OAuthServerDpopError.InvalidDpopProof("malformed DPoP header JSON")
        if ("crit" in hdrKeys || "b64" in hdrKeys) {
            throw OAuthServerDpopError.InvalidDpopProof("critical headers are not supported in DPoP")
        }
        val typ = (hdr["typ"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        if (typ == null || !typ.equals("dpop+jwt", ignoreCase = true)) {
            throw OAuthServerDpopError.InvalidDpopProof("DPoP header typ must be dpop+jwt")
        }
        val alg = (hdr["alg"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        if (alg != "ES256" && alg != "ES256K") {
            throw OAuthServerDpopError.InvalidDpopProof("DPoP header alg must be ES256 or ES256K")
        }
        val jwkElement = hdr["jwk"]
            ?: throw OAuthServerDpopError.InvalidDpopProof("DPoP header missing public jwk")
        val jwkObj = jwkElement as? kotlinx.serialization.json.JsonObject
            ?: throw OAuthServerDpopError.InvalidDpopProof("DPoP header jwk must be an object")
        if ("d" in jwkObj) {
            throw OAuthServerDpopError.InvalidDpopProof("DPoP header jwk must not contain private key material")
        }
        val jwk = try {
            StrictJson.STRICT_JSON.decodeFromJsonElement(ServerJwk.serializer(), jwkObj)
        } catch (e: Exception) {
            throw OAuthServerDpopError.InvalidDpopProof("invalid DPoP header jwk")
        }
        val publicKey = try {
            jwk.toPublicKey()
        } catch (e: Exception) {
            throw OAuthServerDpopError.InvalidDpopProof("invalid DPoP curve point")
        }
        val expectedCurve = if (alg == "ES256") ATProtoCurve.P256 else ATProtoCurve.K256
        if (publicKey.curve != expectedCurve) {
            throw OAuthServerDpopError.InvalidDpopProof("DPoP jwk curve does not match header alg")
        }

        val (claims, _) = runCatching {
            StrictJson.decodeObject(payloadBytes, setOf("iat", "exp"))
        }.getOrNull() ?: throw OAuthServerDpopError.InvalidDpopProof("malformed DPoP claims JSON")
        val jti = (claims["jti"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        if (jti.isNullOrEmpty() || jti.length > 256 || jti.any { it.code !in 0x21..0x7E }) {
            throw OAuthServerDpopError.InvalidDpopProof("DPoP proof missing valid jti")
        }
        val htm = (claims["htm"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        if (htm != method.uppercase()) {
            throw OAuthServerDpopError.InvalidDpopProof("DPoP htm does not match HTTP method")
        }
        val htu = (claims["htu"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
            ?: throw OAuthServerDpopError.InvalidDpopProof("DPoP proof missing htu")
        val expectedHtu = try {
            DpopProof.dpopTarget(targetUrl)
        } catch (e: Exception) {
            throw OAuthServerDpopError.InvalidDpopProof("invalid target URL for DPoP")
        }
        val normalizedPresentedHtu = runCatching { DpopProof.dpopTarget(htu) }.getOrNull()
        // Reject query/fragment in presented htu per RFC 9449 §4.2 while matching canonical origin+path
        if (htu.contains('?') || htu.contains('#') || normalizedPresentedHtu != expectedHtu) {
            throw OAuthServerDpopError.InvalidDpopProof("DPoP htu does not match target URL")
        }

        val iat = (claims["iat"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
            ?: throw OAuthServerDpopError.InvalidDpopProof("DPoP proof requires integer iat")
        if (iat > nowEpochSeconds + clockSkewSeconds || iat < nowEpochSeconds - maxProofAgeSeconds - clockSkewSeconds) {
            throw OAuthServerDpopError.InvalidDpopProof("DPoP proof iat is outside acceptable window")
        }
        val exp = (claims["exp"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
        if (exp != null && exp <= nowEpochSeconds - clockSkewSeconds) {
            throw OAuthServerDpopError.InvalidDpopProof("DPoP proof has expired")
        }

        val ath = (claims["ath"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        if (expectedAccessToken != null) {
            val expectedAth = JwtBase64Url.encode(
                MessageDigest.getInstance("SHA-256").digest(expectedAccessToken.encodeToByteArray()),
            )
            if (ath == null || !OAuthKeyedDigest.constantTimeEquals(ath, expectedAth)) {
                throw OAuthServerDpopError.InvalidDpopProof("DPoP ath does not match access token")
            }
        } else if (ath != null) {
            throw OAuthServerDpopError.InvalidDpopProof("unexpected ath claim on authorization server endpoint")
        }

        val jkt = jwk.thumbprint()
        if (expectedJkt != null && !OAuthKeyedDigest.constantTimeEquals(jkt, expectedJkt)) {
            throw OAuthServerDpopError.InvalidDpopProof("DPoP key does not match bound jkt")
        }

        // Verify cryptographic signature BEFORE issuing nonce challenge or mutating replay store
        val signingInput = "${parts[0]}.${parts[1]}".encodeToByteArray()
        if (!SignatureVerificationOptions.JWT.verify(publicKey, signingInput, sigBytes)) {
            throw OAuthServerDpopError.InvalidDpopProof("DPoP proof signature verification failed")
        }

        val nonce = (claims["nonce"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        if (requireNonce) {
            if (nonce == null || !nonceService.isValidNonce(nonce, nowEpochSeconds)) {
                throw OAuthServerDpopError.UseDpopNonce(nonceService.currentNonce(nowEpochSeconds))
            }
        } else if (nonce != null && !nonceService.isValidNonce(nonce, nowEpochSeconds)) {
            throw OAuthServerDpopError.UseDpopNonce(nonceService.currentNonce(nowEpochSeconds))
        }

        val replayDigest = keyedDigest.digest("$jkt\u0000$jti", OAuthKeyedDigest.Purpose.REPLAY_JTI)
        val fresh = store.reserveReplay(
            namespace = "dpop_proof",
            jtiDigest = replayDigest,
            nowEpochSeconds = nowEpochSeconds,
            expiresAtEpochSeconds = nowEpochSeconds + maxProofAgeSeconds + clockSkewSeconds,
        )
        if (!fresh) {
            throw OAuthServerDpopError.InvalidDpopProof("DPoP proof jti was replayed")
        }

        return OAuthValidatedDpopProof(
            jkt = jkt,
            jti = jti,
            iat = iat,
            publicJwk = jwk,
        )
    }
}

/**
 * Signed `at+jwt` access token header and claims structures (RFC 9068 + RFC 9449 `cnf.jkt`).
 */
@Serializable
internal data class SignedAccessTokenHeader(
    val typ: String,
    val alg: String,
    val kid: String,
)

@Serializable
data class OAuthTokenConfirmationClaim(
    val jkt: String,
)

@Serializable
data class OAuthSignedAccessTokenClaims(
    val iss: String,
    val aud: String,
    val sub: String,
    val client_id: String,
    val scope: String,
    val cnf: OAuthTokenConfirmationClaim,
    val iat: Long,
    val exp: Long,
    val jti: String,
)

/**
 * Verified resource-server access grant returned by [OAuthResourceServerVerifier.authenticate].
 */
data class OAuthAccessGrant(
    val subject: String,
    val handle: String?,
    val clientId: String,
    val scopeSet: ScopeSet,
    val rawScope: String,
    val dpopJkt: String,
    val expiresAtEpochSeconds: Long,
    val sessionId: String? = null,
) {
    fun requireRepo(collection: String, action: String) {
        try {
            scopeSet.requireRepo(collection, action)
        } catch (e: ScopeDeniedException) {
            throw OAuthResourceAuthFailure.InsufficientScope(e.needed)
        }
    }

    fun requireRpc(lxm: String, aud: String) {
        try {
            scopeSet.requireRpc(lxm, aud)
        } catch (e: ScopeDeniedException) {
            throw OAuthResourceAuthFailure.InsufficientScope(e.needed)
        }
    }

    fun requireBlob(mime: String) {
        try {
            scopeSet.requireBlob(mime)
        } catch (e: ScopeDeniedException) {
            throw OAuthResourceAuthFailure.InsufficientScope(e.needed)
        }
    }

    fun requireAccount(attr: String, action: String) {
        try {
            scopeSet.requireAccount(attr, action)
        } catch (e: ScopeDeniedException) {
            throw OAuthResourceAuthFailure.InsufficientScope(e.needed)
        }
    }

    fun requireIdentity(attr: String) {
        try {
            scopeSet.requireIdentity(attr)
        } catch (e: ScopeDeniedException) {
            throw OAuthResourceAuthFailure.InsufficientScope(e.needed)
        }
    }
}

/**
 * Structured RFC 6750 / RFC 9449 failure returned when a protected XRPC request cannot be authorized.
 */
sealed class OAuthResourceAuthFailure(message: String) : Exception(message) {
    class MissingToken : OAuthResourceAuthFailure("authentication required")
    class UseDpopNonce : OAuthResourceAuthFailure("retry with the nonce from the DPoP-Nonce header")
    class InvalidDpopProof(val reason: String) : OAuthResourceAuthFailure(reason)
    class InvalidToken(val reason: String) : OAuthResourceAuthFailure(reason)
    class InsufficientScope(val neededScope: String) : OAuthResourceAuthFailure("missing scope: $neededScope")
}

/**
 * Authenticates DPoP-bound OAuth 2.1 access tokens on a Resource Server (PDS), supporting both:
 * 1. **Shared-store mode** (`OAuthAuthorizationServer.resourceVerifier()`): sees session revocation immediately and verifies `at+jwt` signatures when enabled.
 * 2. **Stateless JWKS mode** (`OAuthResourceServerVerifier.stateless(...)`): verifies `at+jwt` tokens using published public keys alone.
 */
class OAuthResourceServerVerifier internal constructor(
    private val issuer: String,
    private val resource: String,
    private val sharedStore: OAuthServerStore?,
    private val keyedDigest: OAuthKeyedDigest,
    private val verificationKeys: List<ServerJwk>,
    private val nonceService: OAuthDpopNonceService,
    private val dpopValidator: OAuthServerDpopValidator,
    private val clock: OAuthServerClock,
) {
    @Serializable
    private data class ErrorBody(
        val error: String,
        val message: String,
    )

    fun currentNonce(): String = nonceService.currentNonce(clock.nowEpochSeconds())

    /**
     * Verifies `Authorization: DPoP <token>`, `DPoP` proof (`htm`, `htu`, `ath`, rotating `DPoP-Nonce`, `jti`),
     * `cnf.jkt` key binding, revocation state, and base `atproto` scope.
     */
    suspend fun authenticate(
        method: String,
        targetUrl: String,
        headers: OAuthHttpHeaders,
    ): OAuthAccessGrant {
        val now = clock.nowEpochSeconds()
        val authValues = headers.values("Authorization")
        if (authValues.isEmpty()) throw OAuthResourceAuthFailure.MissingToken()
        if (authValues.size > 1) throw OAuthResourceAuthFailure.InvalidToken("multiple Authorization headers")
        val rawAuth = authValues[0].trim()
        val spaceIdx = rawAuth.indexOf(' ')
        if (spaceIdx <= 0) throw OAuthResourceAuthFailure.MissingToken()
        val scheme = rawAuth.substring(0, spaceIdx)
        val token = rawAuth.substring(spaceIdx + 1).trim()
        if (!scheme.equals("DPoP", ignoreCase = true)) {
            if (scheme.equals("Bearer", ignoreCase = true)) {
                throw OAuthResourceAuthFailure.InvalidToken("access tokens must use the DPoP scheme")
            }
            throw OAuthResourceAuthFailure.MissingToken()
        }
        if (!isToken68(token)) {
            throw OAuthResourceAuthFailure.InvalidToken("malformed access token")
        }

        val proof = try {
            dpopValidator.validate(
                headers = headers,
                method = method,
                targetUrl = targetUrl,
                nowEpochSeconds = now,
                expectedAccessToken = token,
                requireNonce = true,
            )
        } catch (_: OAuthServerDpopError.UseDpopNonce) {
            throw OAuthResourceAuthFailure.UseDpopNonce()
        } catch (e: OAuthServerDpopError.InvalidDpopProof) {
            throw OAuthResourceAuthFailure.InvalidDpopProof(e.reason)
        }

        val grant = if (sharedStore != null) {
            val digest = keyedDigest.digest(token, OAuthKeyedDigest.Purpose.ACCESS_TOKEN)
            val session = sharedStore.getActiveSessionByAccessToken(digest, now)
                ?: throw OAuthResourceAuthFailure.InvalidToken("access token is invalid, expired, or revoked")
            if (verificationKeys.isNotEmpty() && token.contains('.')) {
                verifySignedAccessToken(token, now)
            }
            val scopeSet = ScopeSet.fromScopeString(session.grantedScopes.joinToString(" "))
            OAuthAccessGrant(
                subject = session.subject,
                handle = session.handle,
                clientId = session.clientId,
                scopeSet = scopeSet,
                rawScope = scopeSet.scopeString(),
                dpopJkt = session.dpopJkt,
                expiresAtEpochSeconds = session.accessExpiresAtEpochSeconds,
                sessionId = session.sessionId,
            )
        } else {
            val claims = verifySignedAccessToken(token, now)
            val scopeSet = ScopeSet.fromScopeString(claims.scope)
            OAuthAccessGrant(
                subject = claims.sub,
                handle = null,
                clientId = claims.client_id,
                scopeSet = scopeSet,
                rawScope = scopeSet.scopeString(),
                dpopJkt = claims.cnf.jkt,
                expiresAtEpochSeconds = claims.exp,
                sessionId = null,
            )
        }

        if (!OAuthKeyedDigest.constantTimeEquals(grant.dpopJkt, proof.jkt)) {
            throw OAuthResourceAuthFailure.InvalidToken("access token is bound to a different DPoP key")
        }
        if (!grant.scopeSet.includesAtproto()) {
            throw OAuthResourceAuthFailure.InsufficientScope("atproto")
        }
        return grant
    }

    /**
     * Formats an RFC 9449 `401` / `403` HTTP challenge carrying `WWW-Authenticate: DPoP ...` and `DPoP-Nonce`.
     */
    fun challengeResponse(failure: OAuthResourceAuthFailure): OAuthHttpResponse {
        val (status, code, description) = when (failure) {
            is OAuthResourceAuthFailure.MissingToken -> Triple(401, null, "authentication required")
            is OAuthResourceAuthFailure.UseDpopNonce -> Triple(401, "use_dpop_nonce", "retry with the nonce from the DPoP-Nonce header")
            is OAuthResourceAuthFailure.InvalidDpopProof -> Triple(401, "invalid_dpop_proof", failure.reason)
            is OAuthResourceAuthFailure.InvalidToken -> Triple(401, "invalid_token", failure.reason)
            is OAuthResourceAuthFailure.InsufficientScope -> Triple(403, "insufficient_scope", "missing scope: ${failure.neededScope}")
        }
        val nonce = currentNonce()
        val challenge = buildString {
            append("DPoP algs=\"ES256 ES256K\"")
            if (code != null) {
                append(", error=\"").append(code).append("\"")
                append(", error_description=\"").append(sanitizeHeaderValue(description)).append("\"")
            }
        }
        val headers = OAuthHttpHeaders(
            listOf(
                "Content-Type" to "application/json",
                "Cache-Control" to "no-store",
                "DPoP-Nonce" to nonce,
                "WWW-Authenticate" to challenge,
                "Access-Control-Expose-Headers" to "DPoP-Nonce, WWW-Authenticate",
            ),
        )
        val body = StrictJson.STRICT_JSON.encodeToString(
            ErrorBody.serializer(),
            ErrorBody(error = code ?: "AuthenticationRequired", message = description),
        ).encodeToByteArray()
        return OAuthHttpResponse(status = status, headers = headers, body = body)
    }

    private fun verifySignedAccessToken(token: String, nowEpochSeconds: Long): OAuthSignedAccessTokenClaims {
        val parts = token.split('.')
        if (parts.size != 3 || parts.any { it.isEmpty() }) {
            throw OAuthResourceAuthFailure.InvalidToken("malformed signed access token")
        }
        val headerBytes = runCatching { JwtBase64Url.decode(parts[0], 4 * 1024) }.getOrNull()
            ?: throw OAuthResourceAuthFailure.InvalidToken("malformed token header")
        val payloadBytes = runCatching { JwtBase64Url.decode(parts[1], 8 * 1024) }.getOrNull()
            ?: throw OAuthResourceAuthFailure.InvalidToken("malformed token claims")
        val sigBytes = runCatching { JwtBase64Url.decode(parts[2], 64) }.getOrNull()
            ?: throw OAuthResourceAuthFailure.InvalidToken("malformed token signature")

        val (headerObj, headerKeys) = runCatching { StrictJson.decodeObject(headerBytes) }.getOrNull()
            ?: throw OAuthResourceAuthFailure.InvalidToken("invalid token header JSON")
        if ("crit" in headerKeys || "b64" in headerKeys) {
            throw OAuthResourceAuthFailure.InvalidToken("unsupported critical header")
        }
        val typ = (headerObj["typ"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        if (typ == null || !typ.equals("at+jwt", ignoreCase = true)) {
            throw OAuthResourceAuthFailure.InvalidToken("expected at+jwt token type")
        }
        val alg = (headerObj["alg"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
            ?: throw OAuthResourceAuthFailure.InvalidToken("missing token alg")
        val kid = (headerObj["kid"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        val candidates = verificationKeys.filter { k -> (kid == null || k.kid == kid) }
        if (candidates.size != 1) {
            throw OAuthResourceAuthFailure.InvalidToken("unknown access token signing key")
        }
        val pubKey = runCatching { candidates[0].toPublicKey() }.getOrNull()
            ?: throw OAuthResourceAuthFailure.InvalidToken("invalid verification key")
        if (pubKey.curve.jwtAlgorithm != alg) {
            throw OAuthResourceAuthFailure.InvalidToken("token alg mismatches verification key")
        }
        val signingInput = "${parts[0]}.${parts[1]}".encodeToByteArray()
        // Server signs access tokens with canonical low-S
        if (!SignatureVerificationOptions.STRICT.verify(pubKey, signingInput, sigBytes)) {
            throw OAuthResourceAuthFailure.InvalidToken("access token signature invalid")
        }

        val claims = try {
            StrictJson.decode(
                payloadBytes,
                OAuthSignedAccessTokenClaims.serializer(),
                setOf("iat", "exp"),
            ).first
        } catch (_: Exception) {
            throw OAuthResourceAuthFailure.InvalidToken("malformed access token claims")
        }
        if (claims.iss != issuer || claims.aud != resource.trimEnd('/')) {
            throw OAuthResourceAuthFailure.InvalidToken("access token issuer or audience mismatch")
        }
        if (!claims.sub.startsWith("did:") || claims.cnf.jkt.isEmpty()) {
            throw OAuthResourceAuthFailure.InvalidToken("invalid access token subject or confirmation claim")
        }
        val skew = 30L
        if (claims.iat < nowEpochSeconds - 900L - skew || claims.iat > nowEpochSeconds + skew ||
            claims.exp <= maxOf(claims.iat, nowEpochSeconds - skew) || claims.exp > claims.iat + 900L) {
            throw OAuthResourceAuthFailure.InvalidToken("access token is expired or exceeds max lifetime")
        }
        return claims
    }

    private fun isToken68(token: String): Boolean =
        token.isNotEmpty() && token.length <= 8 * 1024 && token.all { ch ->
            ch in '0'..'9' || ch in 'A'..'Z' || ch in 'a'..'z' ||
                ch == '-' || ch == '.' || ch == '_' || ch == '~' || ch == '+' || ch == '/' || ch == '='
        }

    private fun sanitizeHeaderValue(text: String): String =
        text.filter { it.code in 0x20..0x7E && it != '"' && it != '\\' }

    companion object {
        fun stateless(
            issuer: String,
            resource: String = issuer,
            jwks: ServerJwks,
            serverSecret: ByteArray = OAuthServerConfig.generateRandomSecret(),
            store: OAuthServerStore = InMemoryOAuthServerStore(),
            clock: OAuthServerClock = SystemOAuthServerClock,
        ): OAuthResourceServerVerifier {
            val digest = OAuthKeyedDigest(serverSecret)
            val nonces = OAuthDpopNonceService(serverSecret)
            val dpop = OAuthServerDpopValidator(nonces, digest, store)
            return OAuthResourceServerVerifier(
                issuer = issuer.trimEnd('/'),
                resource = resource.trimEnd('/'),
                sharedStore = null,
                keyedDigest = digest,
                verificationKeys = jwks.keys,
                nonceService = nonces,
                dpopValidator = dpop,
                clock = clock,
            )
        }
    }
}
