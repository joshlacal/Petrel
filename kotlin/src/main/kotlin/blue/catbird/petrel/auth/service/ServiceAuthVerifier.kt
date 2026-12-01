package blue.catbird.petrel.auth.service

import blue.catbird.petrel.core.crypto.ATProtoCrypto
import java.time.Instant
import kotlin.coroutines.cancellation.CancellationException

/**
 * Configuration for [ServiceAuthVerifier].
 */
data class ServiceAuthVerifierConfig(
    val audience: ServiceAuthAudience,
    val acceptedKeyIds: Set<String> = setOf(ServiceJwt.DEFAULT_KEY_ID),
    val issuerFragmentKeyIds: Map<String, String> = emptyMap(),
    val clockSkewSeconds: Long = ServiceJwt.DEFAULT_CLOCK_SKEW_SECONDS,
    val maximumLifetimeSeconds: Long = ServiceJwt.DEFAULT_MAXIMUM_ACCEPTED_LIFETIME_SECONDS,
    val requiredClaims: ServiceAuthRequiredClaims = ServiceAuthRequiredClaims.REFERENCE,
    val signatureOptions: SignatureVerificationOptions = SignatureVerificationOptions.JWT,
    val allowDevelopmentDids: Boolean = false,
)

/**
 * Authenticates incoming HTTP/XRPC requests carrying an AT Protocol service-auth JWT.
 *
 * Performs strict header `typ`/`alg` checks (rejecting `none`, curve mismatch, and OAuth/DPoP
 * token-confusion types), DID syntax checks, `aud`/`lxm`/`exp`/`iat` bounds, key-rotation retry
 * via [ServiceAuthKeyResolver], and optional bounded fail-closed `jti` replay protection.
 */
class ServiceAuthVerifier(
    val config: ServiceAuthVerifierConfig,
    private val keyResolver: ServiceAuthKeyResolver,
    private val replayStore: ServiceAuthReplayStore? = null,
) {
    constructor(
        audience: ServiceAuthAudience,
        keyResolver: ServiceAuthKeyResolver,
        replayStore: ServiceAuthReplayStore? = null,
    ) : this(
        config = ServiceAuthVerifierConfig(audience = audience),
        keyResolver = keyResolver,
        replayStore = replayStore,
    )

    suspend fun verifyAuthorizationHeader(
        authorizationHeader: String?,
        method: ServiceAuthMethodPolicy,
    ): VerifiedServiceAuth =
        verifyAuthorizationHeaderAt(authorizationHeader, method, Instant.now().epochSecond)

    suspend fun verifyAuthorizationHeaderAt(
        authorizationHeader: String?,
        method: ServiceAuthMethodPolicy,
        nowEpochSeconds: Long,
    ): VerifiedServiceAuth {
        val token = bearerTokenFromAuthorizationHeader(authorizationHeader)
        return verifyTokenAt(token, method, nowEpochSeconds)
    }

    suspend fun verifyToken(
        token: String,
        method: ServiceAuthMethodPolicy,
    ): VerifiedServiceAuth =
        verifyTokenAt(token, method, Instant.now().epochSecond)

    suspend fun verifyTokenAt(
        token: String,
        method: ServiceAuthMethodPolicy,
        nowEpochSeconds: Long,
    ): VerifiedServiceAuth {
        val parsed = ServiceJwt.parse(token, config.signatureOptions.allowDer)
        val header = parsed.header
        val claims = parsed.claims

        if (parsed.hasCriticalOrB64Header) {
            throw ServiceAuthException.MalformedToken("unsupported critical header parameters")
        }
        if (header.typ != null && !ServiceJwt.isAllowedType(header.typ)) {
            throw ServiceAuthException.DisallowedTokenType(header.typ)
        }

        checkTimes(claims, nowEpochSeconds)

        if (!config.audience.accepts(claims.aud)) {
            throw ServiceAuthException.AudienceMismatch(claims.aud)
        }

        method.check(claims.lxm)

        val splitIssuer = ServiceAuthSyntax.splitDidReference(claims.iss, config.allowDevelopmentDids)
            ?: throw ServiceAuthException.InvalidIssuer(claims.iss)
        val (issuerDid, issuerFragment) = splitIssuer

        ServiceJwt.shapeFailure(parsed, config.allowDevelopmentDids)?.let { throw it }

        checkRequiredClaims(header, claims)

        if (!ServiceJwt.isAllowedAlgorithm(header.alg)) {
            throw ServiceAuthException.UnsupportedAlgorithm(header.alg)
        }

        val keyId = selectKeyId(header, issuerFragment)
        val signingKey = verifiedSigningKey(parsed, issuerDid, keyId)

        val expiresAt = ServiceJwt.unixSecondsToInstant(claims.exp)
        val issuedAt = claims.iat?.let(ServiceJwt::unixSecondsToInstant)

        if (replayStore != null && !claims.jti.isNullOrEmpty()) {
            val firstUse = try {
                replayStore.claim(claims.jti, issuerDid, replayRecordExpiryMillis(claims.exp))
            } catch (e: CancellationException) {
                throw e
            } catch (t: Throwable) {
                throw ServiceAuthException.ReplayStoreFailed(t.message ?: t::class.simpleName ?: "replay store error")
            }
            if (!firstUse) {
                throw ServiceAuthException.Replayed()
            }
        }

        return VerifiedServiceAuth(
            issuer = issuerDid,
            issuerFragment = issuerFragment,
            keyId = keyId,
            audience = claims.aud,
            lexiconMethod = claims.lxm,
            nonce = claims.jti?.takeIf { it.isNotEmpty() },
            expiresAt = expiresAt,
            issuedAt = issuedAt,
            algorithm = header.alg,
            signingKey = signingKey,
            claims = claims,
        )
    }

    private fun effectiveClockSkewSeconds(): Long =
        if (config.clockSkewSeconds in 0L..(5L * 60L)) config.clockSkewSeconds else 0L

    private fun replayRecordExpiryMillis(expSeconds: Long): Long {
        val skew = effectiveClockSkewSeconds()
        return try {
            val secs = Math.addExact(Math.addExact(expSeconds, skew), 1L)
            if (secs > Long.MAX_VALUE / 1000L) Long.MAX_VALUE else secs * 1000L
        } catch (_: ArithmeticException) {
            Long.MAX_VALUE
        }
    }

    private fun checkTimes(claims: ServiceJwtClaims, nowEpochSeconds: Long) {
        val skew = effectiveClockSkewSeconds()
        val ceiling = config.maximumLifetimeSeconds
        if (!ServiceJwt.isValidTimePolicy(skew, ceiling)) {
            throw ServiceAuthException.ExcessiveLifetime(0L)
        }
        when (ServiceJwt.timeFailure(claims, nowEpochSeconds, skew, ceiling)) {
            null -> Unit
            TimeFailure.Expired -> throw ServiceAuthException.Expired()
            TimeFailure.ExcessiveLifetime -> throw ServiceAuthException.ExcessiveLifetime(ceiling)
            TimeFailure.ExpiresBeforeIssued -> throw ServiceAuthException.MalformedToken("exp is earlier than iat")
            TimeFailure.IssuedInFuture -> throw ServiceAuthException.MalformedToken("iat is in the future")
            TimeFailure.InvalidClock -> throw ServiceAuthException.MalformedToken("verifier clock is out of range")
        }
    }

    private fun checkRequiredClaims(header: ServiceJwtHeader, claims: ServiceJwtClaims) {
        val req = config.requiredClaims
        if (req.contains(ServiceAuthRequiredClaims.TYPE) && header.typ == null) {
            throw ServiceAuthException.MissingClaim("typ")
        }
        if (req.contains(ServiceAuthRequiredClaims.ISSUED_AT) && claims.iat == null) {
            throw ServiceAuthException.MissingClaim("iat")
        }
        if ((req.contains(ServiceAuthRequiredClaims.NONCE) || replayStore != null) &&
            claims.jti.isNullOrEmpty()
        ) {
            throw ServiceAuthException.MissingClaim("jti")
        }
    }

    private fun selectKeyId(header: ServiceJwtHeader, issuerFragment: String?): String {
        val kid = header.kid
        if (kid != null) {
            if (!ServiceAuthSyntax.isKeyId(kid)) {
                throw ServiceAuthException.MalformedToken("kid is not a DID document fragment starting with #")
            }
            if (kid !in config.acceptedKeyIds) {
                throw ServiceAuthException.KeyNotAccepted(kid)
            }
            return kid
        }
        if (issuerFragment != null) {
            config.issuerFragmentKeyIds[issuerFragment]?.let { return it }
        }
        if (ServiceJwt.DEFAULT_KEY_ID !in config.acceptedKeyIds) {
            throw ServiceAuthException.KeyNotAccepted(ServiceJwt.DEFAULT_KEY_ID)
        }
        return ServiceJwt.DEFAULT_KEY_ID
    }

    private suspend fun verifiedSigningKey(
        parsed: ParsedServiceJwt,
        issuerDid: String,
        keyId: String,
    ): ATProtoCrypto.PublicKey {
        val cached = resolveKey(issuerDid, keyId, forceRefresh = false)
        if (signatureVerifies(parsed, cached)) {
            return cached
        }
        val fresh = resolveKey(issuerDid, keyId, forceRefresh = true)
        if (fresh != cached && signatureVerifies(parsed, fresh)) {
            return fresh
        }
        throw ServiceAuthException.InvalidSignature()
    }

    private fun signatureVerifies(parsed: ParsedServiceJwt, key: ATProtoCrypto.PublicKey): Boolean =
        key.curve.jwtAlgorithm == parsed.header.alg &&
            config.signatureOptions.verify(key, parsed.signingInput, parsed.signature)

    private suspend fun resolveKey(
        did: String,
        keyId: String,
        forceRefresh: Boolean,
    ): ATProtoCrypto.PublicKey =
        try {
            if (keyId == ServiceJwt.DEFAULT_KEY_ID) {
                keyResolver.signingKey(did, forceRefresh)
            } else {
                keyResolver.signingKeyForId(did, keyId, forceRefresh)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: ServiceAuthException) {
            throw e
        } catch (t: Throwable) {
            throw ServiceAuthException.KeyResolutionFailed(
                did = did,
                keyId = keyId,
                reason = t.message ?: t::class.simpleName ?: "key resolution error",
            )
        }

    companion object {
        fun bearerTokenFromAuthorizationHeader(header: String?): String {
            if (header == null) {
                throw ServiceAuthException.MissingAuthorization()
            }
            val trimmed = header.trim(' ', '\t')
            if (trimmed.isEmpty()) {
                throw ServiceAuthException.MissingAuthorization()
            }
            if (trimmed.length < 7 || !trimmed.regionMatches(0, "bearer ", 0, 7, ignoreCase = true)) {
                throw ServiceAuthException.UnsupportedAuthorizationScheme()
            }
            val token = trimmed.substring(7).trim(' ', '\t')
            if (token.isEmpty() || token.any { it.code <= 0x20 || it.code >= 0x7F }) {
                throw ServiceAuthException.UnsupportedAuthorizationScheme()
            }
            return token
        }
    }
}
