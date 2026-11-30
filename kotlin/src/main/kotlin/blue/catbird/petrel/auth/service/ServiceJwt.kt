package blue.catbird.petrel.auth.service

import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import java.security.SecureRandom
import java.time.Instant
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/**
 * Claims of an AT Protocol inter-service authentication JWT.
 */
@Serializable
data class ServiceJwtClaims(
    val aud: String,
    val exp: Long,
    val iat: Long? = null,
    val iss: String,
    val jti: String? = null,
    val lxm: String? = null,
    @SerialName("req")
    val requestBodyDigest: String? = null,
)

/**
 * Unverified contents of a decoded compact service JWT.
 */
data class ServiceJwtInspection(
    val issuer: String,
    val algorithm: String,
    val claims: ServiceJwtClaims,
    val tokenType: String?,
    val keyId: String?,
) {
    val issuerDid: String
        get() = ServiceAuthSyntax.splitDidReference(issuer, allowDevelopmentHosts = true)?.first ?: issuer

    val issuerFragment: String?
        get() = ServiceAuthSyntax.splitDidReference(issuer, allowDevelopmentHosts = true)?.second

    val effectiveKeyId: String
        get() = keyId ?: ServiceJwt.DEFAULT_KEY_ID

    val lexiconMethod: String?
        get() = claims.lxm

    val expiresAt: Instant
        get() = ServiceJwt.unixSecondsToInstant(claims.exp)
}

/**
 * Pluggable signer abstraction for asynchronous or hardware-backed service-JWT signing.
 */
interface ServiceJwtSigner {
    val curve: ATProtoCurve
    val jwtAlgorithm: String get() = curve.jwtAlgorithm
    suspend fun sign(message: ByteArray): ByteArray
}

/**
 * Wraps an [ATProtoCrypto.KeyPair] as a [ServiceJwtSigner].
 */
class KeyPairServiceJwtSigner(
    val keyPair: ATProtoCrypto.KeyPair,
) : ServiceJwtSigner {
    override val curve: ATProtoCurve get() = keyPair.curve
    override suspend fun sign(message: ByteArray): ByteArray = keyPair.sign(message)
}

/**
 * Options for minting an AT Protocol service JWT.
 */
data class ServiceJwtMintOptions(
    val issuer: String,
    val audience: String,
    val lexiconMethod: String? = null,
    val keyId: String? = null,
    val nonce: String? = null,
    val requestBodyDigest: String? = null,
    val nowEpochSeconds: Long = Instant.now().epochSecond,
    val lifetimeSeconds: Long = ServiceJwt.DEFAULT_LIFETIME_SECONDS,
)

/**
 * Options for verifying a service JWT directly against a known public key.
 */
data class ServiceJwtVerifyOptions(
    val signatureOptions: SignatureVerificationOptions = SignatureVerificationOptions.JWT,
    val expectedAudience: String? = null,
    val expectedMethod: String? = null,
    val expectedRequestBodyDigest: String? = null,
    val nowEpochSeconds: Long = Instant.now().epochSecond,
    val clockSkewSeconds: Long = ServiceJwt.DEFAULT_CLOCK_SKEW_SECONDS,
    val maximumLifetimeSeconds: Long = ServiceJwt.DEFAULT_MAXIMUM_ACCEPTED_LIFETIME_SECONDS,
) {
    companion object {
        fun forService(
            expectedAudience: String,
            expectedMethod: String,
            nowEpochSeconds: Long = Instant.now().epochSecond,
        ): ServiceJwtVerifyOptions = ServiceJwtVerifyOptions(
            expectedAudience = expectedAudience,
            expectedMethod = expectedMethod,
            nowEpochSeconds = nowEpochSeconds,
        )

        fun forAudience(
            expectedAudience: String,
            nowEpochSeconds: Long = Instant.now().epochSecond,
        ): ServiceJwtVerifyOptions = ServiceJwtVerifyOptions(
            expectedAudience = expectedAudience,
            nowEpochSeconds = nowEpochSeconds,
        )
    }
}

@Serializable
internal data class ServiceJwtHeader(
    val alg: String,
    val kid: String? = null,
    val typ: String? = null,
)

internal class ParsedServiceJwt(
    val header: ServiceJwtHeader,
    val hasCriticalOrB64Header: Boolean,
    val claims: ServiceJwtClaims,
    val signingInput: ByteArray,
    val signature: ByteArray,
)

internal enum class TimeFailure {
    InvalidClock,
    Expired,
    ExcessiveLifetime,
    ExpiresBeforeIssued,
    IssuedInFuture,
}

/**
 * AT Protocol inter-service authentication JWTs: minting, inspection, and verification.
 */
object ServiceJwt {
    const val MAXIMUM_COMPACT_BYTES: Int = 32 * 1024
    const val DEFAULT_LIFETIME_SECONDS: Long = 60L
    const val MAXIMUM_LIFETIME_SECONDS: Long = 60L * 60L
    const val DEFAULT_MAXIMUM_ACCEPTED_LIFETIME_SECONDS: Long = 60L * 60L
    const val DEFAULT_CLOCK_SKEW_SECONDS: Long = 5L
    const val DEFAULT_KEY_ID: String = "#atproto"
    const val MAXIMUM_CONFIGURABLE_LIFETIME_SECONDS: Long = 365L * 24L * 60L * 60L

    private const val MAX_INSTANT_SECONDS: Long = 253_402_300_799L
    private const val MIN_INSTANT_SECONDS: Long = -62_135_596_800L
    private val SECURE_RANDOM = SecureRandom()
    private val CLAIM_INT_KEYS = setOf("exp", "iat")

    suspend fun mint(
        options: ServiceJwtMintOptions,
        signer: ServiceJwtSigner,
    ): String {
        val nonce = options.nonce ?: generateRandomHexNonce()
        val signingInput = buildUnsignedToken(
            issuer = options.issuer,
            audience = options.audience,
            method = options.lexiconMethod,
            nonce = nonce,
            requestBodyDigest = options.requestBodyDigest,
            keyId = options.keyId,
            algorithm = signer.jwtAlgorithm,
            nowEpochSeconds = options.nowEpochSeconds,
            lifetimeSeconds = options.lifetimeSeconds,
        )
        val signature = signer.sign(signingInput.encodeToByteArray())
        require(ATProtoCrypto.isLowS(signature, signer.curve)) {
            "signer did not return a 64-byte compact low-S signature"
        }
        return "$signingInput.${JwtBase64Url.encode(signature)}"
    }

    fun mintSync(
        options: ServiceJwtMintOptions,
        keyPair: ATProtoCrypto.KeyPair,
    ): String {
        val nonce = options.nonce ?: generateRandomHexNonce()
        val signingInput = buildUnsignedToken(
            issuer = options.issuer,
            audience = options.audience,
            method = options.lexiconMethod,
            nonce = nonce,
            requestBodyDigest = options.requestBodyDigest,
            keyId = options.keyId,
            algorithm = keyPair.curve.jwtAlgorithm,
            nowEpochSeconds = options.nowEpochSeconds,
            lifetimeSeconds = options.lifetimeSeconds,
        )
        val signature = keyPair.sign(signingInput.encodeToByteArray())
        return "$signingInput.${JwtBase64Url.encode(signature)}"
    }

    fun mint(
        issuer: String,
        audience: String,
        lexiconMethod: String? = null,
        keyPair: ATProtoCrypto.KeyPair,
        keyId: String? = null,
        nonce: String? = null,
        requestBodyDigest: String? = null,
        nowEpochSeconds: Long = Instant.now().epochSecond,
        lifetimeSeconds: Long = DEFAULT_LIFETIME_SECONDS,
    ): String = mintSync(
        ServiceJwtMintOptions(
            issuer = issuer,
            audience = audience,
            lexiconMethod = lexiconMethod,
            keyId = keyId,
            nonce = nonce,
            requestBodyDigest = requestBodyDigest,
            nowEpochSeconds = nowEpochSeconds,
            lifetimeSeconds = lifetimeSeconds,
        ),
        keyPair,
    )

    fun bearerAuthorization(token: String): String = "Bearer $token"

    fun isNsid(value: String): Boolean = ServiceAuthSyntax.isNsid(value)

    fun isDid(value: String): Boolean = ServiceAuthSyntax.isDid(value, allowDevelopmentHosts = false)

    fun isDidWithDevelopmentHosts(value: String, allowDevelopmentHosts: Boolean): Boolean =
        ServiceAuthSyntax.isDid(value, allowDevelopmentHosts)

    fun isGenericDid(value: String): Boolean = ServiceAuthSyntax.isGenericDid(value)

    fun inspect(compact: String): ServiceJwtInspection {
        val parsed = parse(compact, allowDerSignature = false)
        validateShape(parsed)
        return ServiceJwtInspection(
            issuer = parsed.claims.iss,
            algorithm = parsed.header.alg,
            claims = parsed.claims,
            tokenType = parsed.header.typ,
            keyId = parsed.header.kid,
        )
    }

    fun verifyForService(
        compact: String,
        publicKey: ATProtoCrypto.PublicKey,
        expectedAudience: String,
        expectedMethod: String,
        nowEpochSeconds: Long = Instant.now().epochSecond,
    ): ServiceJwtClaims = verifyWithPublicKey(
        compact = compact,
        publicKey = publicKey,
        options = ServiceJwtVerifyOptions.forService(expectedAudience, expectedMethod, nowEpochSeconds),
    )

    fun verifyWithPublicKey(
        compact: String,
        publicKey: ATProtoCrypto.PublicKey,
        options: ServiceJwtVerifyOptions = ServiceJwtVerifyOptions(),
    ): ServiceJwtClaims {
        require(isValidTimePolicy(options.clockSkewSeconds, options.maximumLifetimeSeconds)) {
            "service authentication time policy is invalid"
        }
        val parsed = parse(compact, options.signatureOptions.allowDer)
        validateShape(parsed)

        if (options.expectedAudience != null && parsed.claims.aud != options.expectedAudience) {
            throw ServiceAuthException.AudienceMismatch(parsed.claims.aud)
        }
        if (options.expectedMethod != null && parsed.claims.lxm != options.expectedMethod) {
            throw ServiceAuthException.LexiconMethodMismatch(options.expectedMethod, parsed.claims.lxm)
        }
        if (options.expectedRequestBodyDigest != null &&
            parsed.claims.requestBodyDigest != options.expectedRequestBodyDigest
        ) {
            throw ServiceAuthException.MalformedToken("service authentication request body digest mismatch")
        }

        if (publicKey.curve.jwtAlgorithm != parsed.header.alg ||
            !options.signatureOptions.verify(publicKey, parsed.signingInput, parsed.signature)
        ) {
            throw ServiceAuthException.InvalidSignature()
        }

        return when (
            timeFailure(
                parsed.claims,
                options.nowEpochSeconds,
                options.clockSkewSeconds,
                options.maximumLifetimeSeconds,
            )
        ) {
            null -> parsed.claims
            TimeFailure.InvalidClock -> throw IllegalArgumentException("service authentication current time is invalid")
            TimeFailure.Expired -> throw ServiceAuthException.Expired()
            TimeFailure.ExcessiveLifetime -> throw ServiceAuthException.ExcessiveLifetime(options.maximumLifetimeSeconds)
            TimeFailure.ExpiresBeforeIssued -> throw ServiceAuthException.MalformedToken("exp is earlier than iat")
            TimeFailure.IssuedInFuture -> throw ServiceAuthException.MalformedToken("iat is in the future")
        }
    }

    fun verifyWithDidKey(
        compact: String,
        didKey: String,
        options: ServiceJwtVerifyOptions = ServiceJwtVerifyOptions(),
    ): ServiceJwtClaims {
        val pub = ATProtoCrypto.decodeDidKey(didKey)
        return verifyWithPublicKey(compact, pub, options)
    }

    internal fun buildUnsignedToken(
        issuer: String,
        audience: String,
        method: String?,
        nonce: String,
        requestBodyDigest: String?,
        keyId: String?,
        algorithm: String,
        nowEpochSeconds: Long,
        lifetimeSeconds: Long,
    ): String {
        require(ServiceAuthSyntax.splitDidReference(issuer) != null) {
            "service authentication issuer is not a DID"
        }
        require(ServiceAuthSyntax.splitDidReference(audience) != null) {
            "service authentication audience is not a DID with an optional #service fragment"
        }
        if (method != null) {
            require(ServiceAuthSyntax.isNsid(method)) {
                "service authentication lexicon method is not an NSID"
            }
        }
        require(ServiceAuthSyntax.isPrintableAscii(nonce, 256)) {
            "service authentication nonce must be 1-256 printable ASCII characters"
        }
        require(isValidRequestBodyDigest(requestBodyDigest)) {
            "service authentication request body digest is invalid"
        }
        if (keyId != null) {
            require(ServiceAuthSyntax.isKeyId(keyId)) {
                "service authentication key id must be a DID document fragment starting with #"
            }
        }
        require(lifetimeSeconds in 1L..MAXIMUM_LIFETIME_SECONDS) {
            "service authentication lifetime must be a whole number of seconds from 1 to $MAXIMUM_LIFETIME_SECONDS"
        }
        val exp = try {
            Math.addExact(nowEpochSeconds, lifetimeSeconds)
        } catch (_: ArithmeticException) {
            throw IllegalArgumentException("service authentication expiry is invalid")
        }

        val header = ServiceJwtHeader(
            alg = algorithm,
            kid = keyId,
            typ = "JWT",
        )
        val claims = ServiceJwtClaims(
            aud = audience,
            exp = exp,
            iat = nowEpochSeconds,
            iss = issuer,
            jti = nonce,
            lxm = method,
            requestBodyDigest = requestBodyDigest,
        )
        val headerBytes = StrictJson.STRICT_JSON.encodeToString(ServiceJwtHeader.serializer(), header)
            .encodeToByteArray()
        val claimsBytes = StrictJson.STRICT_JSON.encodeToString(ServiceJwtClaims.serializer(), claims)
            .encodeToByteArray()

        return "${JwtBase64Url.encode(headerBytes)}.${JwtBase64Url.encode(claimsBytes)}"
    }

    internal fun parse(compact: String, allowDerSignature: Boolean): ParsedServiceJwt {
        if (compact.isEmpty() || compact.length > MAXIMUM_COMPACT_BYTES) {
            throw ServiceAuthException.MalformedToken("service authentication token is invalid")
        }
        val firstDot = compact.indexOf('.')
        if (firstDot <= 0) {
            throw ServiceAuthException.MalformedToken("service authentication token is invalid")
        }
        val secondDot = compact.indexOf('.', firstDot + 1)
        if (secondDot <= firstDot + 1 || compact.indexOf('.', secondDot + 1) >= 0) {
            throw ServiceAuthException.MalformedToken("service authentication token is invalid")
        }
        val hB64 = compact.substring(0, firstDot)
        val pB64 = compact.substring(firstDot + 1, secondDot)
        val sB64 = compact.substring(secondDot + 1)
        if (hB64.isEmpty() || hB64.length > 16 * 1024 ||
            pB64.isEmpty() || pB64.length > 16 * 1024 ||
            sB64.isEmpty() || sB64.length > 16 * 1024
        ) {
            throw ServiceAuthException.MalformedToken("service authentication token is invalid")
        }

        val headerData = try {
            JwtBase64Url.decode(hB64, 4 * 1024)
        } catch (_: IllegalArgumentException) {
            throw ServiceAuthException.MalformedToken("service authentication token is invalid")
        }
        val payloadData = try {
            JwtBase64Url.decode(pB64, 16 * 1024)
        } catch (_: IllegalArgumentException) {
            throw ServiceAuthException.MalformedToken("service authentication token is invalid")
        }
        val signature = try {
            JwtBase64Url.decode(sB64, if (allowDerSignature) 72 else 64)
        } catch (_: IllegalArgumentException) {
            throw ServiceAuthException.MalformedToken("service authentication token is invalid")
        }
        if (!(signature.size == 64 || allowDerSignature)) {
            throw ServiceAuthException.MalformedToken("service authentication token is invalid")
        }

        val (header, headerKeys) = try {
            StrictJson.decode(headerData, ServiceJwtHeader.serializer())
        } catch (_: IllegalArgumentException) {
            throw ServiceAuthException.MalformedToken("invalid JWT header JSON")
        }
        val (claims, claimKeys) = try {
            StrictJson.decode(payloadData, ServiceJwtClaims.serializer(), CLAIM_INT_KEYS)
        } catch (_: IllegalArgumentException) {
            throw ServiceAuthException.MalformedToken("invalid JWT claims JSON")
        }
        // Reject explicit null on optional claims where string/int is required when present
        if ("exp" !in claimKeys || "iss" !in claimKeys || "aud" !in claimKeys) {
            throw ServiceAuthException.MalformedToken("missing required JWT claims")
        }

        val hasCriticalOrB64 = ("crit" in headerKeys) || ("b64" in headerKeys)
        val signingInput = "$hB64.$pB64".encodeToByteArray()

        return ParsedServiceJwt(
            header = header,
            hasCriticalOrB64Header = hasCriticalOrB64,
            claims = claims,
            signingInput = signingInput,
            signature = signature,
        )
    }

    internal fun isAllowedType(typ: String): Boolean {
        for (c in typ) {
            if (c.code < 0x20 || c.code >= 0x7F) return false
        }
        val semiIdx = typ.indexOf(';')
        val mediaType = if (semiIdx >= 0) {
            typ.substring(0, semiIdx).trimEnd(' ', '\t')
        } else {
            typ
        }
        return mediaType.equals("jwt", ignoreCase = true) ||
            mediaType.equals("application/jwt", ignoreCase = true)
    }

    internal fun isAllowedAlgorithm(alg: String): Boolean =
        alg == "ES256" || alg == "ES256K"

    internal fun shapeFailure(
        parsed: ParsedServiceJwt,
        allowDevelopmentDids: Boolean = false,
    ): ServiceAuthException? {
        if (parsed.hasCriticalOrB64Header) {
            return ServiceAuthException.MalformedToken("unsupported critical header parameters")
        }
        val kid = parsed.header.kid
        if (kid != null && !ServiceAuthSyntax.isKeyId(kid)) {
            return ServiceAuthException.MalformedToken("kid is not a DID document fragment starting with #")
        }
        val typ = parsed.header.typ
        if (typ != null && !isAllowedType(typ)) {
            return ServiceAuthException.DisallowedTokenType(typ)
        }
        if (ServiceAuthSyntax.splitDidReference(parsed.claims.iss, allowDevelopmentDids) == null) {
            return ServiceAuthException.InvalidIssuer(parsed.claims.iss)
        }
        if (!ServiceAuthSyntax.isPrintableAscii(parsed.claims.aud, 4096)) {
            return ServiceAuthException.MalformedToken("aud is not a service identifier")
        }
        val lxm = parsed.claims.lxm
        if (lxm != null && !ServiceAuthSyntax.isNsid(lxm)) {
            return ServiceAuthException.MalformedToken("lxm is not an NSID")
        }
        val jti = parsed.claims.jti
        if (jti != null && jti.isNotEmpty() && !ServiceAuthSyntax.isPrintableAscii(jti, 256)) {
            return ServiceAuthException.MalformedToken("jti is not a printable nonce")
        }
        if (!isValidRequestBodyDigest(parsed.claims.requestBodyDigest)) {
            return ServiceAuthException.MalformedToken("req is not a printable digest")
        }
        return null
    }

    private fun validateShape(parsed: ParsedServiceJwt) {
        if (!isAllowedAlgorithm(parsed.header.alg)) {
            throw ServiceAuthException.UnsupportedAlgorithm(parsed.header.alg)
        }
        shapeFailure(parsed, allowDevelopmentDids = false)?.let { throw it }
    }

    private fun isValidRequestBodyDigest(value: String?): Boolean =
        value == null || ServiceAuthSyntax.isPrintableAscii(value, 4096)

    internal fun isValidTimePolicy(clockSkewSeconds: Long, maximumLifetimeSeconds: Long): Boolean =
        clockSkewSeconds in 0L..(5L * 60L) &&
            maximumLifetimeSeconds in 1L..MAXIMUM_CONFIGURABLE_LIFETIME_SECONDS

    internal fun timeFailure(
        claims: ServiceJwtClaims,
        nowSecs: Long,
        skewSecs: Long,
        ceilingSecs: Long,
    ): TimeFailure? {
        if (skewSecs < 0L || ceilingSecs <= 0L) return TimeFailure.InvalidClock
        val expirationCutoff = try {
            Math.subtractExact(nowSecs, skewSecs)
        } catch (_: ArithmeticException) {
            return TimeFailure.InvalidClock
        }
        if (claims.exp < expirationCutoff) {
            return TimeFailure.Expired
        }
        val latestExpiration = try {
            Math.addExact(Math.addExact(nowSecs, skewSecs), ceilingSecs)
        } catch (_: ArithmeticException) {
            return TimeFailure.InvalidClock
        }
        if (claims.exp > latestExpiration) {
            return TimeFailure.ExcessiveLifetime
        }
        val issuedAt = claims.iat
        if (issuedAt != null) {
            val futureLimit = try {
                Math.addExact(nowSecs, skewSecs)
            } catch (_: ArithmeticException) {
                return TimeFailure.IssuedInFuture
            }
            if (issuedAt > futureLimit) {
                return TimeFailure.IssuedInFuture
            }
            if (claims.exp < issuedAt) {
                return TimeFailure.ExpiresBeforeIssued
            }
            val lifetime = try {
                Math.subtractExact(claims.exp, issuedAt)
            } catch (_: ArithmeticException) {
                return TimeFailure.ExcessiveLifetime
            }
            if (lifetime > ceilingSecs) {
                return TimeFailure.ExcessiveLifetime
            }
        }
        return null
    }

    internal fun unixSecondsToInstant(secs: Long): Instant {
        val clamped = secs.coerceIn(MIN_INSTANT_SECONDS, MAX_INSTANT_SECONDS)
        return Instant.ofEpochSecond(clamped)
    }

    private fun generateRandomHexNonce(): String {
        val bytes = ByteArray(16)
        SECURE_RANDOM.nextBytes(bytes)
        return HexCodec.encode(bytes)
    }
}

/**
 * Convenience helper for P-256 proxy service JWTs with a strict 60-second maximum lifetime.
 */
object ProxyServiceJwt {
    const val MAXIMUM_LIFETIME_SECONDS: Long = 60L

    fun create(options: ServiceJwtMintOptions, keyPair: ATProtoCrypto.KeyPair): String {
        require(keyPair.curve == ATProtoCurve.P256) { "ProxyServiceJwt requires a P-256 keypair" }
        require(options.lifetimeSeconds in 1L..MAXIMUM_LIFETIME_SECONDS) {
            "proxy service authentication lifetime must be 1 to $MAXIMUM_LIFETIME_SECONDS seconds"
        }
        return ServiceJwt.mintSync(options, keyPair)
    }

    fun isNsid(value: String): Boolean = ServiceJwt.isNsid(value)
}

typealias ServiceJWT = ServiceJwt
