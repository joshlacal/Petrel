package blue.catbird.petrel.auth.space

import blue.catbird.petrel.auth.service.SignatureVerificationOptions
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.types.DID
import java.net.URI
import java.util.Base64

/**
 * Signed RFC 9421 HTTP headers required to present an ATProto Space credential.
 * Sensitive header values (`authorization`, `signature`) are redacted in [toString].
 */
data class SpaceRequestHeaders(
    val authorization: String,
    val atprotoSpaceAudience: String,
    val signatureInput: String,
    val signature: String,
) {
    fun toHeaderMap(): Map<String, String> = mapOf(
        "Authorization" to authorization,
        "Atproto-Space-Audience" to atprotoSpaceAudience,
        "Signature-Input" to signatureInput,
        "Signature" to signature,
    )

    override fun toString(): String =
        "SpaceRequestHeaders(authorization=[REDACTED], atprotoSpaceAudience=$atprotoSpaceAudience, signatureInput=$signatureInput, signature=[REDACTED])"
}

data class VerifiedHttpSignature(
    val credentialJwt: String,
    val audience: String,
    val created: Long?,
    val expires: Long?,
    val nonce: String?,
    val signatureParamsLine: String,
) {
    override fun toString(): String =
        "VerifiedHttpSignature(credentialJwt=[REDACTED], audience=$audience, created=$created, expires=$expires, nonce=$nonce)"
}

data class VerifiedSpaceHeaders(
    val credentialJwt: String,
    val claims: SpaceCredentialClaims,
    val audience: String,
    val nonce: String?,
    val created: Long?,
    val expires: Long?,
    val signatureParamsLine: String,
) {
    override fun toString(): String =
        "VerifiedSpaceHeaders(credentialJwt=[REDACTED], claims=$claims, audience=$audience, created=$created, expires=$expires)"
}

/**
 * RFC 9421 HTTP Message Signatures for ATProto Space credential presentation (`atproto-space-credential`).
 */
object SpaceHttpSignature {
    const val SIGNATURE_LABEL = "atproto-space-credential"
    const val SIGNATURE_TAG = "atproto-space-credential"
    const val SIGNATURE_ALG = "ecdsa-p256-sha256"
    const val AUTH_SCHEME = "Atproto-Space-Credential"
    const val AUDIENCE_HEADER = "atproto-space-audience"

    const val MAX_SIGNATURE_AGE_SECS: Long = 300L
    const val MAX_CLOCK_SKEW_SECS: Long = 60L
    const val MAX_NONCE_BYTES: Int = 512

    fun didWebFromUrl(urlString: String): DID {
        val uri = try {
            URI(urlString)
        } catch (e: Exception) {
            throw SpaceException.InvalidUri("invalid URL '$urlString': ${e.message}")
        }
        val host = uri.host?.lowercase()?.takeIf { it.isNotEmpty() }
            ?: throw SpaceException.InvalidUri("URL missing host: $urlString")
        val defaultPort = when (uri.scheme?.lowercase()) {
            "https" -> 443
            "http" -> 80
            else -> -1
        }
        val raw = if (uri.port > 0 && uri.port != defaultPort) {
            "did:web:$host%3A${uri.port}"
        } else {
            "did:web:$host"
        }
        return parseDidStrict(raw)
    }

    fun deriveAudience(requestUrl: String, explicitServerDid: DID? = null): DID =
        explicitServerDid ?: didWebFromUrl(requestUrl)

    fun signCredentialRequest(
        credentialJwt: String,
        proofKey: ATProtoCrypto.KeyPair,
        audienceDid: String,
        created: Long,
        nonce: String? = null,
    ): SpaceRequestHeaders = signCredentialRequestWithParams(
        credentialJwt = credentialJwt,
        proofKey = proofKey,
        audienceDid = audienceDid,
        created = created,
        expires = null,
        nonce = nonce,
    )

    fun signCredentialRequestMinimal(
        credentialJwt: String,
        proofKey: ATProtoCrypto.KeyPair,
        audienceDid: String,
    ): SpaceRequestHeaders = signCredentialRequestWithParams(
        credentialJwt = credentialJwt,
        proofKey = proofKey,
        audienceDid = audienceDid,
        created = null,
        expires = null,
        nonce = null,
    )

    fun signCredentialRequestWithParams(
        credentialJwt: String,
        proofKey: ATProtoCrypto.KeyPair,
        audienceDid: String,
        created: Long? = null,
        expires: Long? = null,
        nonce: String? = null,
    ): SpaceRequestHeaders {
        if (created != null && created < 0L) {
            throw SpaceException.InvalidTimestamp("created timestamp cannot be negative")
        }
        if (expires != null && expires < 0L) {
            throw SpaceException.InvalidTimestamp("expires timestamp cannot be negative")
        }
        if (nonce != null) {
            val nonceBytes = nonce.encodeToByteArray()
            if (nonceBytes.isEmpty() || nonceBytes.size > MAX_NONCE_BYTES || nonceBytes.any { (it.toInt() and 0xFF) !in 0x20..0x7E }) {
                throw SpaceException.InvalidSignatureHeader(
                    "nonce must be 1..=$MAX_NONCE_BYTES printable ASCII bytes",
                )
            }
        }
        if (proofKey.curve != ATProtoCurve.P256) {
            throw SpaceException.InvalidKeyMaterial("credential proof key must be a P-256 key (ecdsa-p256-sha256)")
        }
        parseDidStrict(audienceDid)

        val authorization = "$AUTH_SCHEME $credentialJwt"
        val sigParams = formatSignatureParams(created, expires, nonce)
        val signatureInput = "$SIGNATURE_LABEL=$sigParams"
        val base = buildSignatureBase(authorization, audienceDid, sigParams)
        val rawSig = proofKey.sign(base.encodeToByteArray())
        val signature = "$SIGNATURE_LABEL=:${Base64.getEncoder().encodeToString(rawSig)}:"
        return SpaceRequestHeaders(
            authorization = authorization,
            atprotoSpaceAudience = audienceDid,
            signatureInput = signatureInput,
            signature = signature,
        )
    }

    suspend fun verifyCredentialHeaders(
        authorizationHeader: String,
        audienceHeader: String,
        signatureInputHeaders: List<String>,
        signatureHeaders: List<String>,
        expectedAudience: String,
        nowSecs: Long,
        resolver: SpaceSigningKeyResolver,
        expectedIssuer: DID? = null,
        maxAgeSecs: Long = MAX_SIGNATURE_AGE_SECS,
        maxClockSkewSecs: Long = MAX_CLOCK_SKEW_SECS,
        maxNonceBytes: Int = MAX_NONCE_BYTES,
    ): VerifiedSpaceHeaders {
        val credentialJwt = extractSpaceCredentialJwt(authorizationHeader)
        val parsed = SpaceTokens.parseAndValidateCredentialOffline(credentialJwt, nowSecs)
        if (expectedIssuer != null && parsed.iss != expectedIssuer) {
            throw SpaceException.Unauthorized(
                "credential issuer '${parsed.iss.value}' does not match expected issuer '${expectedIssuer.value}'",
            )
        }
        val sig = verifyHttpSignatureAgainstKey(
            authorizationHeader = authorizationHeader,
            audienceHeader = audienceHeader,
            signatureInputHeaders = signatureInputHeaders,
            signatureHeaders = signatureHeaders,
            expectedAudience = expectedAudience,
            cnfDidKey = parsed.claims.cnf.kid,
            nowSecs = nowSecs,
            maxAgeSecs = maxAgeSecs,
            maxClockSkewSecs = maxClockSkewSecs,
            maxNonceBytes = maxNonceBytes,
        )
        SpaceTokens.verifyParsedCredentialWithResolver(parsed, resolver)
        return VerifiedSpaceHeaders(
            credentialJwt = sig.credentialJwt,
            claims = parsed.claims,
            audience = sig.audience,
            nonce = sig.nonce,
            created = sig.created,
            expires = sig.expires,
            signatureParamsLine = sig.signatureParamsLine,
        )
    }

    fun verifyHttpSignatureAgainstKey(
        authorizationHeader: String,
        audienceHeader: String,
        signatureInputHeaders: List<String>,
        signatureHeaders: List<String>,
        expectedAudience: String,
        cnfDidKey: String,
        nowSecs: Long,
        maxAgeSecs: Long = MAX_SIGNATURE_AGE_SECS,
        maxClockSkewSecs: Long = MAX_CLOCK_SKEW_SECS,
        maxNonceBytes: Int = MAX_NONCE_BYTES,
    ): VerifiedHttpSignature {
        if (signatureInputHeaders.isEmpty()) throw SpaceException.MissingHeader("signature-input")
        if (signatureHeaders.isEmpty()) throw SpaceException.MissingHeader("signature")
        return verifyHttpSignatureAgainstKey(
            authorizationHeader = authorizationHeader,
            audienceHeader = audienceHeader,
            signatureInputHeader = signatureInputHeaders.joinToString(", "),
            signatureHeader = signatureHeaders.joinToString(", "),
            expectedAudience = expectedAudience,
            cnfDidKey = cnfDidKey,
            nowSecs = nowSecs,
            maxAgeSecs = maxAgeSecs,
            maxClockSkewSecs = maxClockSkewSecs,
            maxNonceBytes = maxNonceBytes,
        )
    }

    fun verifyHttpSignatureAgainstKey(
        authorizationHeader: String,
        audienceHeader: String,
        signatureInputHeader: String,
        signatureHeader: String,
        expectedAudience: String,
        cnfDidKey: String,
        nowSecs: Long,
        maxAgeSecs: Long = MAX_SIGNATURE_AGE_SECS,
        maxClockSkewSecs: Long = MAX_CLOCK_SKEW_SECS,
        maxNonceBytes: Int = MAX_NONCE_BYTES,
    ): VerifiedHttpSignature {
        val credentialJwt = extractSpaceCredentialJwt(authorizationHeader)
        val trimmedAudience = audienceHeader.trim()
        if (trimmedAudience != expectedAudience) {
            throw SpaceException.InvalidAudience(expected = expectedAudience, actual = audienceHeader)
        }
        val cnfKey = SpaceTokens.validateP256DidKey(cnfDidKey)

        val sigInputDict = SpaceStructuredField.parseDictionary(
            signatureInputHeader,
            SpaceStructuredField.DuplicatePolicy.OverwriteLast,
        )
        val (label, member) = findCredentialSignatureMember(sigInputDict)
        validateCoveredComponents(member.items)
        val (created, expires, nonce) = validateSignatureParams(
            params = member.params,
            cnfDidKey = cnfDidKey,
            nowSecs = nowSecs,
            maxAgeSecs = maxAgeSecs,
            maxClockSkewSecs = maxClockSkewSecs,
            maxNonceBytes = maxNonceBytes,
        )

        val sigDict = SpaceStructuredField.parseDictionary(
            signatureHeader,
            SpaceStructuredField.DuplicatePolicy.OverwriteLast,
        )
        val sigItem = sigDict[label]?.asItem()
            ?: throw SpaceException.InvalidSignatureHeader("missing '$label' in Signature")
        if (sigItem.params.isNotEmpty()) {
            throw SpaceException.InvalidSignatureHeader("Signature byte sequence must not carry parameters")
        }
        val sigBytes = sigItem.bare.asBytes()
            ?: throw SpaceException.InvalidSignatureHeader("Signature value must be a byte sequence")
        if (sigBytes.size != 64) {
            throw SpaceException.InvalidSignature()
        }

        val sigParamsLine = member.format()
        val base = buildSignatureBase(authorizationHeader.trim(), trimmedAudience, sigParamsLine)
        if (!SignatureVerificationOptions.JWT.verify(cnfKey, base.encodeToByteArray(), sigBytes)) {
            throw SpaceException.InvalidSignature()
        }

        return VerifiedHttpSignature(
            credentialJwt = credentialJwt,
            audience = trimmedAudience,
            created = created,
            expires = expires,
            nonce = nonce,
            signatureParamsLine = sigParamsLine,
        )
    }

    internal fun extractSpaceCredentialJwt(headerValue: String): String {
        val trimmed = headerValue.trim()
        if (trimmed.length <= AUTH_SCHEME.length ||
            !trimmed.regionMatches(0, AUTH_SCHEME, 0, AUTH_SCHEME.length, ignoreCase = true)
        ) {
            throw SpaceException.Unauthorized("expected $AUTH_SCHEME scheme")
        }
        if (trimmed[AUTH_SCHEME.length] != ' ') {
            throw SpaceException.Unauthorized("malformed $AUTH_SCHEME Authorization header")
        }
        val jwt = trimmed.substring(AUTH_SCHEME.length + 1).trim()
        if (jwt.isEmpty() || jwt.any { it.isWhitespace() }) {
            throw SpaceException.InvalidTokenFormat()
        }
        return jwt
    }

    private fun findCredentialSignatureMember(
        dict: SpaceStructuredField.Dictionary,
    ): Pair<String, SpaceStructuredField.Member.InnerList> {
        var matched: Pair<String, SpaceStructuredField.Member.InnerList>? = null
        for ((lbl, mem) in dict.entries) {
            if (mem is SpaceStructuredField.Member.InnerList &&
                mem.params.lastOrNull { it.first == "tag" }?.second?.asStringStrict() == SIGNATURE_TAG
            ) {
                if (matched != null) {
                    throw SpaceException.InvalidSignatureHeader(
                        "multiple Signature-Input members with tag=\"$SIGNATURE_TAG\"",
                    )
                }
                matched = lbl to mem
            }
        }
        return matched ?: throw SpaceException.InvalidSignatureHeader(
            "missing Signature-Input member with tag=\"$SIGNATURE_TAG\"",
        )
    }

    private fun validateCoveredComponents(items: List<SpaceStructuredField.Item>) {
        if (items.size != 2) {
            throw SpaceException.UnsupportedSignatureComponent(
                "expected exactly 2 covered components, got ${items.size}",
            )
        }
        val expected = listOf("authorization", AUDIENCE_HEADER)
        for (idx in expected.indices) {
            val item = items[idx]
            if (item.params.isNotEmpty()) {
                throw SpaceException.UnsupportedSignatureComponent("covered components must not have parameters")
            }
            val name = item.bare.asStringStrict()
                ?: throw SpaceException.InvalidSignatureHeader("covered component identifier must be an RFC 8941 string")
            if (name != expected[idx]) {
                throw SpaceException.UnsupportedSignatureComponent(
                    "unexpected covered component '$name' (expected '${expected[idx]}')",
                )
            }
        }
    }

    private fun validateSignatureParams(
        params: List<Pair<String, SpaceStructuredField.BareItem>>,
        cnfDidKey: String,
        nowSecs: Long,
        maxAgeSecs: Long,
        maxClockSkewSecs: Long,
        maxNonceBytes: Int,
    ): Triple<Long?, Long?, String?> {
        var created: Long? = null
        var expires: Long? = null
        var nonce: String? = null
        var tagOk = false

        for ((k, v) in params) {
            when (k) {
                "created" -> {
                    val ts = v.asInt() ?: throw SpaceException.InvalidSignatureHeader("created parameter must be an integer")
                    if (ts < 0L) throw SpaceException.InvalidSignatureHeader("created parameter must be non-negative")
                    created = ts
                }
                "expires" -> {
                    val ts = v.asInt() ?: throw SpaceException.InvalidSignatureHeader("expires parameter must be an integer")
                    if (ts < 0L) throw SpaceException.InvalidSignatureHeader("expires parameter must be non-negative")
                    expires = ts
                }
                "nonce" -> {
                    val s = v.asStringStrict() ?: throw SpaceException.InvalidSignatureHeader("nonce parameter must be a string")
                    val bytes = s.encodeToByteArray()
                    if (bytes.isEmpty() || bytes.size > maxNonceBytes || bytes.any { (it.toInt() and 0xFF) !in 0x20..0x7E }) {
                        throw SpaceException.InvalidSignatureHeader(
                            "nonce must be 1..=$maxNonceBytes printable ASCII bytes",
                        )
                    }
                    nonce = s
                }
                "alg" -> {
                    val s = v.asStringStrict() ?: throw SpaceException.InvalidSignatureHeader("alg parameter must be a string")
                    if (s != SIGNATURE_ALG) {
                        throw SpaceException.InvalidSignatureHeader("signature algorithm must be $SIGNATURE_ALG, got '$s'")
                    }
                }
                "keyid" -> {
                    val s = v.asStringStrict() ?: throw SpaceException.InvalidSignatureHeader("keyid parameter must be a string")
                    if (s != cnfDidKey) throw SpaceException.KeyMismatch()
                }
                "tag" -> {
                    val s = v.asStringStrict() ?: throw SpaceException.InvalidSignatureHeader("tag parameter must be a string")
                    if (s != SIGNATURE_TAG) {
                        throw SpaceException.InvalidSignatureHeader("unexpected signature tag '$s'")
                    }
                    tagOk = true
                }
                else -> Unit // RFC 9421: ignore unknown parameters while keeping them covered in @signature-params
            }
        }
        if (!tagOk) {
            throw SpaceException.InvalidSignatureHeader("missing required tag=\"$SIGNATURE_TAG\" parameter")
        }

        if (created != null) {
            val minCreated = saturatingSub(nowSecs, maxAgeSecs)
            val maxCreated = saturatingAdd(nowSecs, maxClockSkewSecs)
            if (created < minCreated || created > maxCreated) {
                throw SpaceException.InvalidTimestamp("created=$created outside freshness window around now=$nowSecs")
            }
        }
        if (expires != null) {
            val minExpires = saturatingSub(nowSecs, maxClockSkewSecs)
            if (expires < minExpires) {
                throw SpaceException.InvalidTimestamp("expires=$expires passed relative to now=$nowSecs")
            }
        }
        return Triple(created, expires, nonce)
    }

    private fun saturatingSub(a: Long, b: Long): Long {
        val r = a - b
        return if (((a xor b) and (a xor r)) < 0L) Long.MIN_VALUE else r
    }

    private fun saturatingAdd(a: Long, b: Long): Long {
        val r = a + b
        return if (((a xor r) and (b xor r)) < 0L) Long.MAX_VALUE else r
    }

    private fun formatSignatureParams(created: Long?, expires: Long?, nonce: String?): String = buildString {
        append("(\"authorization\" \"$AUDIENCE_HEADER\")")
        if (created != null) append(";created=").append(created)
        if (expires != null) append(";expires=").append(expires)
        if (nonce != null) append(";nonce=\"").append(SpaceStructuredField.escapeString(nonce)).append('"')
        append(";tag=\"").append(SIGNATURE_TAG).append('"')
    }

    internal fun buildSignatureBase(authorization: String, audience: String, sigParams: String): String =
        "\"authorization\": $authorization\n\"$AUDIENCE_HEADER\": $audience\n\"@signature-params\": $sigParams"
}
