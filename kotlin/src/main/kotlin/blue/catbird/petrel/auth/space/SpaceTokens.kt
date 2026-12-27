package blue.catbird.petrel.auth.space

import blue.catbird.petrel.auth.service.HexCodec
import blue.catbird.petrel.auth.service.JwtBase64Url
import blue.catbird.petrel.auth.service.SignatureVerificationOptions
import blue.catbird.petrel.auth.service.StrictJson
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.SpaceRef
import java.net.URI
import java.security.SecureRandom
import java.util.concurrent.ConcurrentHashMap
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

@Serializable
data class SpaceJwtHeader(
    val alg: String,
    val typ: String,
    val kid: String? = null,
)

@Serializable
data class SpaceCnfClaim(
    val kid: String,
)

@Serializable
data class SpaceDelegationClaims(
    val iss: String,
    val aud: String,
    val sub: String,
    val iat: Long,
    val exp: Long,
    val jti: String,
    val cnf: SpaceCnfClaim? = null,
) {
    fun issuerDid(): DID = parseDidStrict(iss)
    fun audienceDid(): DID = parseDidOrDidUrl(aud)
    fun spaceRef(): SpaceRef = parseSpaceRefStrict(sub)
}

@Serializable
data class SpaceCredentialClaims(
    val iss: String,
    val sub: String,
    val iat: Long,
    val exp: Long,
    val jti: String,
    val cnf: SpaceCnfClaim,
) {
    fun issuerDid(): DID = parseDidStrict(iss)
    fun spaceRef(): SpaceRef = parseSpaceRefStrict(sub)
}

@Serializable
data class SpaceClientAttestationClaims(
    val iss: String,
    val sub: String,
    val aud: String,
    val iat: Long,
    val exp: Long,
    val jti: String,
) {
    fun clientIdUrl(): String {
        val url = SpaceTokens.validateClientIdUrl(iss)
        if (iss != sub) {
            throw SpaceException.InvalidSubject("client attestation iss '$iss' and sub '$sub' must match")
        }
        return url
    }

    fun audienceDid(): DID = SpaceTokens.parseSpaceHostAudience(aud)
}

/**
 * Resolves a DID's signing verification key (`#atproto` by default) for verifying Space JWTs.
 */
interface SpaceSigningKeyResolver {
    suspend fun resolveSigningKey(did: DID, kid: String = "#atproto", forceRefresh: Boolean = false): ATProtoCrypto.PublicKey
}

/**
 * Resolves an OAuth confidential client's public signing key from its published JWKS.
 */
interface SpaceClientJwksResolver {
    suspend fun resolveClientJwksKey(
        clientIdUrl: String,
        kid: String? = null,
        forceRefresh: Boolean = false,
    ): ATProtoCrypto.PublicKey
}

data class SpaceClientJwkEntry(
    val kid: String?,
    val alg: String?,
    val key: ATProtoCrypto.PublicKey,
)

/**
 * Public EC signing JWKS (`{"keys":[...]}`) used to verify `atproto-client-attestation+jwt` tokens.
 */
class SpaceClientJwks(
    entries: List<SpaceClientJwkEntry> = emptyList(),
) {
    private val keys = entries.toMutableList()

    fun addKey(kid: String?, alg: String?, key: ATProtoCrypto.PublicKey) {
        keys.add(SpaceClientJwkEntry(kid, alg, key))
    }

    fun addKeyPair(kid: String, keyPair: ATProtoCrypto.KeyPair) {
        keys.add(SpaceClientJwkEntry(kid, keyPair.curve.jwtAlgorithm, keyPair.publicKey))
    }

    fun resolveKey(kid: String?): ATProtoCrypto.PublicKey {
        if (kid != null) {
            val matches = keys.filter { it.kid == kid }
            if (matches.isEmpty()) {
                throw SpaceException.SigningKeyNotFound("client JWKS missing key for kid '$kid'")
            }
            if (matches.size > 1) {
                throw SpaceException.InvalidKeyMaterial("client JWKS contains duplicate keys for kid '$kid'")
            }
            return matches[0].key
        }
        if (keys.size == 1) return keys[0].key
        throw SpaceException.SigningKeyNotFound(
            "client attestation omitted kid and JWKS does not contain a unique key",
        )
    }

    companion object {
        private val PRIVATE_JWK_PARAMS = setOf("d", "p", "q", "dp", "dq", "qi", "oth", "k")

        fun fromJsonBytes(bytes: ByteArray): SpaceClientJwks {
            val (root, _) = try {
                StrictJson.decodeObject(bytes)
            } catch (e: IllegalArgumentException) {
                throw SpaceException.InvalidKeyMaterial("invalid JWKS JSON: ${e.message}")
            }
            val arr = root["keys"] as? JsonArray
                ?: throw SpaceException.InvalidKeyMaterial("JWKS missing 'keys' array")
            val entries = ArrayList<SpaceClientJwkEntry>()
            for (elem in arr) {
                val obj = elem as? JsonObject
                    ?: throw SpaceException.InvalidKeyMaterial("client JWKS entry must be a JSON object")
                for (param in PRIVATE_JWK_PARAMS) {
                    if (obj.containsKey(param)) {
                        throw SpaceException.InvalidKeyMaterial(
                            "public client JWKS must not contain private key parameter '$param'",
                        )
                    }
                }
                obj["use"]?.let { useElem ->
                    val useStr = (useElem as? JsonPrimitive)?.takeIf { it.isString }?.content
                        ?: throw SpaceException.InvalidKeyMaterial("client JWK 'use' must be a string")
                    if (useStr != "sig") return@let
                }
                val useVal = (obj["use"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                if (useVal != null && useVal != "sig") continue

                val kty = (obj["kty"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                    ?: throw SpaceException.InvalidKeyMaterial("client JWK missing string 'kty'")
                if (kty != "EC") continue

                val crv = (obj["crv"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                    ?: throw SpaceException.InvalidKeyMaterial("EC client JWK missing string 'crv'")
                val (curve, expectedAlg) = when (crv) {
                    "P-256" -> ATProtoCurve.P256 to "ES256"
                    "secp256k1" -> ATProtoCurve.K256 to "ES256K"
                    else -> continue
                }
                val alg = obj["alg"]?.let {
                    (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content
                        ?: throw SpaceException.InvalidKeyMaterial("client JWK 'alg' must be a string")
                }
                if (alg != null && alg != expectedAlg) {
                    throw SpaceException.InvalidKeyMaterial("client JWK alg '$alg' does not match curve '$crv'")
                }
                val kid = obj["kid"]?.let {
                    (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.content
                        ?: throw SpaceException.InvalidKeyMaterial("client JWK 'kid' must be a string")
                }
                val pub = decodeEcJwkPoint(obj, curve)
                entries.add(SpaceClientJwkEntry(kid = kid, alg = alg, key = pub))
            }
            return SpaceClientJwks(entries)
        }

        internal fun decodeEcJwkPoint(obj: JsonObject, curve: ATProtoCurve): ATProtoCrypto.PublicKey {
            val xStr = (obj["x"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw SpaceException.InvalidKeyMaterial("EC JWK missing string 'x'")
            val yStr = (obj["y"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw SpaceException.InvalidKeyMaterial("EC JWK missing string 'y'")
            val x = try {
                JwtBase64Url.decode(xStr, 64)
            } catch (e: IllegalArgumentException) {
                throw SpaceException.InvalidKeyMaterial("invalid JWK x: ${e.message}")
            }
            val y = try {
                JwtBase64Url.decode(yStr, 64)
            } catch (e: IllegalArgumentException) {
                throw SpaceException.InvalidKeyMaterial("invalid JWK y: ${e.message}")
            }
            if (x.size != 32 || y.size != 32) {
                throw SpaceException.InvalidKeyMaterial("EC JWK x and y coordinates must be 32 bytes each")
            }
            val uncompressed = ByteArray(65)
            uncompressed[0] = 0x04
            System.arraycopy(x, 0, uncompressed, 1, 32)
            System.arraycopy(y, 0, uncompressed, 33, 32)
            return try {
                ATProtoCrypto.publicKeyFromSec1(curve, uncompressed)
            } catch (e: IllegalArgumentException) {
                throw SpaceException.InvalidKeyMaterial("invalid EC JWK point: ${e.message}")
            }
        }
    }
}

class StaticSpaceClientJwksResolver : SpaceClientJwksResolver {
    private val clients = ConcurrentHashMap<String, SpaceClientJwks>()

    fun putJwks(clientIdUrl: String, jwks: SpaceClientJwks) {
        clients[SpaceTokens.validateClientIdUrl(clientIdUrl)] = jwks
    }

    fun putKeyPair(clientIdUrl: String, kid: String, keyPair: ATProtoCrypto.KeyPair) {
        val url = SpaceTokens.validateClientIdUrl(clientIdUrl)
        clients.computeIfAbsent(url) { SpaceClientJwks() }.addKeyPair(kid, keyPair)
    }

    override suspend fun resolveClientJwksKey(
        clientIdUrl: String,
        kid: String?,
        forceRefresh: Boolean,
    ): ATProtoCrypto.PublicKey {
        val jwks = clients[clientIdUrl]
            ?: throw SpaceException.SigningKeyNotFound("no client JWKS registered for '$clientIdUrl'")
        return jwks.resolveKey(kid)
    }
}

/**
 * ATProto Spaces delegation, credential, and client-attestation JWT minting, inspection, and verification.
 */
object SpaceTokens {
    const val DELEGATION_JWT_TYP = "atproto-space-delegation+jwt"
    const val CREDENTIAL_JWT_TYP = "atproto-space-credential+jwt"
    const val CLIENT_ATTESTATION_JWT_TYP = "atproto-client-attestation+jwt"

    const val MAX_DELEGATION_LIFETIME_SECS: Long = 60L
    const val MAX_CREDENTIAL_LIFETIME_SECS: Long = 3600L
    const val DEFAULT_CLIENT_ATTESTATION_LIFETIME_SECS: Long = 60L
    const val MAX_CLIENT_ATTESTATION_LIFETIME_SECS: Long = 300L
    const val CLOCK_SKEW_SECS: Long = 60L

    private val FORBIDDEN_HEADER_PARAMS = setOf("crit", "jwk", "b64", "x5c", "jku")
    private val TIME_INT_KEYS = setOf("iat", "exp")
    private val SECURE_RANDOM = SecureRandom()

    fun spaceHostAudience(spaceDid: DID): String = "${spaceDid.value}#atproto_pds"

    fun generateJti(): String {
        val bytes = ByteArray(16)
        SECURE_RANDOM.nextBytes(bytes)
        return HexCodec.encode(bytes)
    }

    fun validateClientIdUrl(raw: String): String {
        val uri = try {
            URI(raw)
        } catch (e: Exception) {
            throw SpaceException.InvalidUri("invalid client_id URL '$raw': ${e.message}")
        }
        if (uri.scheme != "https") {
            throw SpaceException.InvalidUri("client_id must be an https:// URL, got '$raw'")
        }
        if (uri.rawUserInfo != null) {
            throw SpaceException.InvalidUri("client_id URL must not contain userinfo: '$raw'")
        }
        if (uri.rawFragment != null) {
            throw SpaceException.InvalidUri("client_id URL must not contain a fragment: '$raw'")
        }
        if (uri.port != -1 && uri.port != 443) {
            throw SpaceException.InvalidUri("client_id URL must not specify a non-default port: '$raw'")
        }
        if (uri.rawQuery != null) {
            throw SpaceException.InvalidUri("client_id URL must not contain a query string: '$raw'")
        }
        val path = uri.rawPath ?: ""
        if (path.isEmpty() || path == "/") {
            throw SpaceException.InvalidUri("client_id URL must have a non-root path: '$raw'")
        }
        val host = uri.host?.lowercase()
        if (host.isNullOrEmpty() || host == "localhost" || host.endsWith(".localhost") ||
            host.all { it in '0'..'9' || it == '.' } || host.contains(':')
        ) {
            throw SpaceException.InvalidUri("client_id URL must have a non-localhost domain host: '$raw'")
        }
        return uri.toASCIIString()
    }

    fun mintDelegationToken(
        signingKey: ATProtoCrypto.KeyPair,
        iss: DID,
        aud: DID,
        sub: SpaceRef,
        iat: Long,
        exp: Long,
        jti: String? = null,
        kid: String? = null,
        cnfKid: String? = null,
    ): String {
        validateLifetime(iat, exp, MAX_DELEGATION_LIFETIME_SECS)
        if (cnfKid != null) validateP256DidKey(cnfKid)
        val resolvedJti = jti ?: generateJti()
        if (resolvedJti.isEmpty()) throw SpaceException.MalformedPayload("empty jti claim")
        val header = SpaceJwtHeader(
            alg = signingKey.curve.jwtAlgorithm,
            typ = DELEGATION_JWT_TYP,
            kid = kid ?: "#atproto",
        )
        val claims = SpaceDelegationClaims(
            iss = iss.value,
            aud = spaceHostAudience(aud),
            sub = sub.value,
            iat = iat,
            exp = exp,
            jti = resolvedJti,
            cnf = cnfKid?.let { SpaceCnfClaim(it) },
        )
        return encodeJwt(header, claims, SpaceDelegationClaims.serializer(), signingKey)
    }

    fun mintCredentialToken(
        signingKey: ATProtoCrypto.KeyPair,
        iss: DID,
        sub: SpaceRef,
        cnfKid: String,
        iat: Long,
        exp: Long,
        jti: String? = null,
        kid: String? = null,
    ): String {
        validateLifetime(iat, exp, MAX_CREDENTIAL_LIFETIME_SECS)
        val resolvedJti = jti ?: generateJti()
        if (resolvedJti.isEmpty()) throw SpaceException.MalformedPayload("empty jti claim")
        validateP256DidKey(cnfKid)
        val header = SpaceJwtHeader(
            alg = signingKey.curve.jwtAlgorithm,
            typ = CREDENTIAL_JWT_TYP,
            kid = kid ?: "#atproto",
        )
        val claims = SpaceCredentialClaims(
            iss = iss.value,
            sub = sub.value,
            iat = iat,
            exp = exp,
            jti = resolvedJti,
            cnf = SpaceCnfClaim(cnfKid),
        )
        return encodeJwt(header, claims, SpaceCredentialClaims.serializer(), signingKey)
    }

    fun mintClientAttestationToken(
        signingKey: ATProtoCrypto.KeyPair,
        clientId: String,
        spaceDid: DID,
        kid: String,
        iat: Long,
        exp: Long? = null,
        jti: String? = null,
    ): String {
        validateClientIdUrl(clientId)
        validateClientAttestationKid(kid)
        val expSecs = exp ?: (iat + DEFAULT_CLIENT_ATTESTATION_LIFETIME_SECS)
        validateLifetime(iat, expSecs, MAX_CLIENT_ATTESTATION_LIFETIME_SECS)
        val resolvedJti = jti ?: generateJti()
        if (resolvedJti.isEmpty()) throw SpaceException.MalformedPayload("empty jti claim")
        val header = SpaceJwtHeader(
            alg = signingKey.curve.jwtAlgorithm,
            typ = CLIENT_ATTESTATION_JWT_TYP,
            kid = kid,
        )
        val claims = SpaceClientAttestationClaims(
            iss = clientId,
            sub = clientId,
            aud = spaceHostAudience(spaceDid),
            iat = iat,
            exp = expSecs,
            jti = resolvedJti,
        )
        return encodeJwt(header, claims, SpaceClientAttestationClaims.serializer(), signingKey)
    }

    fun inspectCredentialTokenUnverified(token: String): Pair<SpaceJwtHeader, SpaceCredentialClaims> {
        val parsed = parseJwtParts(token, SpaceCredentialClaims.serializer())
        if (parsed.header.typ != CREDENTIAL_JWT_TYP) {
            throw SpaceException.UnsupportedTokenType(parsed.header.typ)
        }
        validateAlgorithm(parsed.header.alg)
        val spaceRef = parseSpaceRefStrict(parsed.claims.sub)
        val iss = parseDidStrict(parsed.claims.iss)
        if (iss.value != spaceRef.spaceDID) {
            throw SpaceException.Unauthorized(
                "credential issuer '${iss.value}' does not match space authority '${spaceRef.spaceDID}'",
            )
        }
        validateAtprotoSigningKid(parsed.header.kid, iss, "credential")
        validateP256DidKey(parsed.claims.cnf.kid)
        if (parsed.claims.jti.isEmpty()) throw SpaceException.MalformedPayload("empty jti claim")
        return parsed.header to parsed.claims
    }

    fun inspectDelegationTokenUnverified(token: String): Pair<SpaceJwtHeader, SpaceDelegationClaims> {
        val parsed = parseJwtParts(token, SpaceDelegationClaims.serializer())
        if (parsed.header.typ != DELEGATION_JWT_TYP) {
            throw SpaceException.UnsupportedTokenType(parsed.header.typ)
        }
        validateAlgorithm(parsed.header.alg)
        parseSpaceRefStrict(parsed.claims.sub)
        val iss = parseDidStrict(parsed.claims.iss)
        parseDidOrDidUrl(parsed.claims.aud)
        validateAtprotoSigningKid(parsed.header.kid, iss, "delegation")
        parsed.claims.cnf?.let { validateP256DidKey(it.kid) }
        if (parsed.claims.jti.isEmpty()) throw SpaceException.MalformedPayload("empty jti claim")
        return parsed.header to parsed.claims
    }

    fun inspectClientAttestationUnverified(token: String): Pair<SpaceJwtHeader, SpaceClientAttestationClaims> {
        val parsed = parseAndValidateClientAttestationOffline(token, expectedAudience = null, nowSecs = null)
        return parsed.header to parsed.claims
    }

    suspend fun verifyDelegationToken(
        token: String,
        expectedAudience: String,
        nowSecs: Long,
        resolver: SpaceSigningKeyResolver,
    ): SpaceDelegationClaims {
        val parsed = parseJwtParts(token, SpaceDelegationClaims.serializer())
        if (parsed.header.typ != DELEGATION_JWT_TYP) {
            throw SpaceException.UnsupportedTokenType(parsed.header.typ)
        }
        validateAlgorithm(parsed.header.alg)
        val iss = parsed.claims.issuerDid()
        val audDid = parsed.claims.audienceDid()
        if (!delegationAudienceMatches(parsed.claims.aud, audDid, expectedAudience)) {
            val expected = if ('#' in expectedAudience) expectedAudience else "$expectedAudience#atproto_pds"
            throw SpaceException.InvalidAudience(expected = expected, actual = parsed.claims.aud)
        }
        try {
            parsed.claims.spaceRef()
        } catch (e: SpaceException.LegacySpaceUriRejected) {
            throw e
        } catch (e: SpaceException) {
            throw SpaceException.InvalidSubject(e.message ?: "invalid delegation subject")
        }
        parsed.claims.cnf?.let { validateP256DidKey(it.kid) }
        if (parsed.claims.jti.isEmpty()) throw SpaceException.MalformedPayload("empty jti claim")
        validateTimeBounds(parsed.claims.iat, parsed.claims.exp, nowSecs, MAX_DELEGATION_LIFETIME_SECS)
        val kid = validateAtprotoSigningKid(parsed.header.kid, iss, "delegation")
        verifyWithSingleRefresh(resolver, iss, kid, parsed.header.alg, parsed.signingInput, parsed.signature)
        return parsed.claims
    }

    suspend fun verifyCredentialToken(
        token: String,
        nowSecs: Long,
        resolver: SpaceSigningKeyResolver,
    ): SpaceCredentialClaims {
        val parsed = parseAndValidateCredentialOffline(token, nowSecs)
        verifyParsedCredentialWithResolver(parsed, resolver)
        return parsed.claims
    }

    suspend fun verifyClientAttestationToken(
        token: String,
        expectedAudience: String,
        nowSecs: Long,
        resolver: SpaceClientJwksResolver,
    ): SpaceClientAttestationClaims {
        val parsed = parseAndValidateClientAttestationOffline(token, expectedAudience, nowSecs)
        val clientId = parsed.claims.clientIdUrl()
        val kid = parsed.header.kid
        val firstKey = try {
            resolver.resolveClientJwksKey(clientId, kid, forceRefresh = false)
        } catch (e: SpaceException.SigningKeyNotFound) {
            null
        }
        if (firstKey != null) {
            if (verifyJwtSignature(firstKey, parsed.signature, parsed.signingInput, parsed.header.alg)) {
                return parsed.claims
            }
            if (kid != null) throw SpaceException.InvalidSignature()
        }
        val refreshed = resolver.resolveClientJwksKey(clientId, kid, forceRefresh = true)
        if (verifyJwtSignature(refreshed, parsed.signature, parsed.signingInput, parsed.header.alg)) {
            return parsed.claims
        }
        throw SpaceException.InvalidSignature()
    }

    fun verifyClientAttestationWithJwks(
        token: String,
        expectedAudience: String,
        nowSecs: Long,
        jwks: SpaceClientJwks,
    ): SpaceClientAttestationClaims {
        val parsed = parseAndValidateClientAttestationOffline(token, expectedAudience, nowSecs)
        val key = jwks.resolveKey(parsed.header.kid)
        if (verifyJwtSignature(key, parsed.signature, parsed.signingInput, parsed.header.alg)) {
            return parsed.claims
        }
        throw SpaceException.InvalidSignature()
    }

    internal class ParsedCredentialToken(
        val header: SpaceJwtHeader,
        val claims: SpaceCredentialClaims,
        val iss: DID,
        val kid: String,
        val signingInput: ByteArray,
        val signature: ByteArray,
    )

    internal fun parseAndValidateCredentialOffline(token: String, nowSecs: Long): ParsedCredentialToken {
        val parsed = parseJwtParts(token, SpaceCredentialClaims.serializer())
        if (parsed.header.typ != CREDENTIAL_JWT_TYP) {
            throw SpaceException.UnsupportedTokenType(parsed.header.typ)
        }
        validateAlgorithm(parsed.header.alg)
        val iss = parsed.claims.issuerDid()
        val spaceRef = try {
            parsed.claims.spaceRef()
        } catch (e: SpaceException.LegacySpaceUriRejected) {
            throw e
        } catch (e: SpaceException) {
            throw SpaceException.InvalidSubject(e.message ?: "invalid credential subject")
        }
        if (iss.value != spaceRef.spaceDID) {
            throw SpaceException.Unauthorized(
                "credential issuer '${iss.value}' does not match space authority '${spaceRef.spaceDID}'",
            )
        }
        if (parsed.claims.jti.isEmpty()) throw SpaceException.MalformedPayload("empty jti claim")
        validateP256DidKey(parsed.claims.cnf.kid)
        validateTimeBounds(parsed.claims.iat, parsed.claims.exp, nowSecs, MAX_CREDENTIAL_LIFETIME_SECS)
        val kid = validateAtprotoSigningKid(parsed.header.kid, iss, "credential")
        return ParsedCredentialToken(
            header = parsed.header,
            claims = parsed.claims,
            iss = iss,
            kid = kid,
            signingInput = parsed.signingInput,
            signature = parsed.signature,
        )
    }

    internal suspend fun verifyParsedCredentialWithResolver(
        parsed: ParsedCredentialToken,
        resolver: SpaceSigningKeyResolver,
    ) {
        verifyWithSingleRefresh(
            resolver = resolver,
            iss = parsed.iss,
            kid = parsed.kid,
            alg = parsed.header.alg,
            signingInput = parsed.signingInput,
            sig = parsed.signature,
        )
    }

    private class ParsedClientAttestation(
        val header: SpaceJwtHeader,
        val claims: SpaceClientAttestationClaims,
        val signingInput: ByteArray,
        val signature: ByteArray,
    )

    private fun parseAndValidateClientAttestationOffline(
        token: String,
        expectedAudience: String?,
        nowSecs: Long?,
    ): ParsedClientAttestation {
        val parsed = parseJwtParts(token, JsonObject.serializer())
        if (parsed.header.typ != CLIENT_ATTESTATION_JWT_TYP) {
            throw SpaceException.UnsupportedTokenType(parsed.header.typ)
        }
        validateAlgorithm(parsed.header.alg)
        if (parsed.claims.containsKey("cnf")) {
            throw SpaceException.MalformedPayload("client attestation must not contain a 'cnf' claim")
        }
        val claims = try {
            StrictJson.STRICT_JSON.decodeFromJsonElement(SpaceClientAttestationClaims.serializer(), parsed.claims)
        } catch (e: Exception) {
            throw SpaceException.MalformedPayload("invalid client attestation claims: ${e.message}")
        }
        claims.clientIdUrl()
        parseSpaceHostAudience(claims.aud)
        if (expectedAudience != null && !clientAttestationAudienceMatches(claims.aud, expectedAudience)) {
            val expected = if ('#' in expectedAudience) expectedAudience else "$expectedAudience#atproto_pds"
            throw SpaceException.InvalidAudience(expected = expected, actual = claims.aud)
        }
        if (claims.jti.isEmpty()) throw SpaceException.MalformedPayload("empty jti claim")
        if (nowSecs != null) {
            validateTimeBounds(claims.iat, claims.exp, nowSecs, MAX_CLIENT_ATTESTATION_LIFETIME_SECS)
        } else {
            validateLifetime(claims.iat, claims.exp, MAX_CLIENT_ATTESTATION_LIFETIME_SECS)
        }
        parsed.header.kid?.let { validateClientAttestationKid(it) }
        return ParsedClientAttestation(parsed.header, claims, parsed.signingInput, parsed.signature)
    }

    internal fun parseSpaceHostAudience(raw: String): DID {
        val hashIdx = raw.indexOf('#')
        if (hashIdx <= 0) {
            throw SpaceException.InvalidAudience(expected = "<spaceDid>#atproto_pds", actual = raw)
        }
        val didPart = raw.substring(0, hashIdx)
        val frag = raw.substring(hashIdx + 1)
        if (frag != "atproto_pds") {
            throw SpaceException.InvalidAudience(expected = "$didPart#atproto_pds", actual = raw)
        }
        return parseDidStrict(didPart)
    }

    private fun clientAttestationAudienceMatches(claimsAud: String, expected: String): Boolean =
        if ('#' in expected) claimsAud == expected else claimsAud == "$expected#atproto_pds"

    private fun delegationAudienceMatches(claimsAud: String, claimsDid: DID, expected: String): Boolean {
        if ('#' in expected) return claimsAud == expected
        val hashIdx = claimsAud.indexOf('#')
        if (hashIdx <= 0) return false
        val didPart = claimsAud.substring(0, hashIdx)
        val frag = claimsAud.substring(hashIdx + 1)
        return didPart == expected && claimsDid.value == expected && frag == "atproto_pds"
    }

    private fun validateClientAttestationKid(kid: String) {
        if (kid.isEmpty() || kid.length > 1024 || kid.any { it.code < 0x20 || it.code == 0x7F }) {
            throw SpaceException.MalformedHeader("invalid client attestation JOSE kid")
        }
        if (kid == "#atproto" || kid.endsWith("#atproto") || kid == "#atproto_kem" || kid.endsWith("#atproto_kem")) {
            throw SpaceException.Unauthorized(
                "client attestation kid '$kid' must reference client metadata JWKS, not a DID document fragment",
            )
        }
    }

    private fun validateAtprotoSigningKid(kid: String?, issuerDid: DID, label: String): String {
        if (kid == null) {
            throw SpaceException.MalformedHeader("$label header missing required kid (#atproto)")
        }
        val fullKid = "${issuerDid.value}#atproto"
        if (kid != "#atproto" && kid != fullKid) {
            throw SpaceException.Unauthorized(
                "$label kid '$kid' is not the issuer #atproto signing key ('#atproto' or '$fullKid')",
            )
        }
        return kid
    }

    private fun validateAlgorithm(alg: String) {
        if (alg != "ES256" && alg != "ES256K") {
            throw SpaceException.UnsupportedAlgorithm(alg)
        }
    }

    internal fun validateP256DidKey(didKey: String): ATProtoCrypto.PublicKey {
        val pub = try {
            ATProtoCrypto.decodeDidKey(didKey)
        } catch (e: IllegalArgumentException) {
            throw SpaceException.InvalidKeyMaterial("cnf.kid must be a P-256 did:key ($didKey): ${e.message}")
        }
        if (pub.curve != ATProtoCurve.P256) {
            throw SpaceException.InvalidKeyMaterial("cnf.kid must be a P-256 did:key ($didKey)")
        }
        return pub
    }

    internal fun validateLifetime(iat: Long, exp: Long, maxLifetimeSecs: Long) {
        if (exp <= iat) {
            throw SpaceException.MalformedPayload("token exp must be greater than iat")
        }
        val lifetime = exp - iat
        if (lifetime > maxLifetimeSecs) {
            throw SpaceException.TokenLifetimeTooLong(lifetime, maxLifetimeSecs)
        }
    }

    internal fun validateTimeBounds(iat: Long, exp: Long, nowSecs: Long, maxLifetimeSecs: Long) {
        validateLifetime(iat, exp, maxLifetimeSecs)
        if (iat > nowSecs + CLOCK_SKEW_SECS) {
            throw SpaceException.TokenNotYetValid(now = nowSecs, iat = iat)
        }
        if (exp <= nowSecs - CLOCK_SKEW_SECS) {
            throw SpaceException.TokenExpired(now = nowSecs, exp = exp)
        }
    }

    private suspend fun verifyWithSingleRefresh(
        resolver: SpaceSigningKeyResolver,
        iss: DID,
        kid: String,
        alg: String,
        signingInput: ByteArray,
        sig: ByteArray,
    ) {
        val key = resolver.resolveSigningKey(iss, kid, forceRefresh = false)
        if (verifyJwtSignature(key, sig, signingInput, alg)) return
        val refreshed = resolver.resolveSigningKey(iss, kid, forceRefresh = true)
        if (!verifyJwtSignature(refreshed, sig, signingInput, alg)) {
            throw SpaceException.InvalidSignature()
        }
    }

    internal fun verifyJwtSignature(
        key: ATProtoCrypto.PublicKey,
        sig: ByteArray,
        signingInput: ByteArray,
        alg: String,
    ): Boolean {
        if (key.curve.jwtAlgorithm != alg) return false
        return SignatureVerificationOptions.JWT.verify(key, signingInput, sig)
    }

    private data class ParsedJwt<C>(
        val header: SpaceJwtHeader,
        val claims: C,
        val signingInput: ByteArray,
        val signature: ByteArray,
    )

    private fun <C> encodeJwt(
        header: SpaceJwtHeader,
        claims: C,
        serializer: kotlinx.serialization.SerializationStrategy<C>,
        signingKey: ATProtoCrypto.KeyPair,
    ): String {
        val hBytes = StrictJson.STRICT_JSON.encodeToString(SpaceJwtHeader.serializer(), header).encodeToByteArray()
        val cBytes = StrictJson.STRICT_JSON.encodeToString(serializer, claims).encodeToByteArray()
        val signingInput = "${JwtBase64Url.encode(hBytes)}.${JwtBase64Url.encode(cBytes)}"
        val sig = signingKey.sign(signingInput.encodeToByteArray())
        return "$signingInput.${JwtBase64Url.encode(sig)}"
    }

    private fun <C> parseJwtParts(
        token: String,
        claimsSerializer: kotlinx.serialization.DeserializationStrategy<C>,
    ): ParsedJwt<C> {
        val firstDot = token.indexOf('.')
        if (firstDot <= 0) throw SpaceException.InvalidTokenFormat()
        val secondDot = token.indexOf('.', firstDot + 1)
        if (secondDot <= firstDot + 1 || token.indexOf('.', secondDot + 1) >= 0) {
            throw SpaceException.InvalidTokenFormat()
        }
        val hB64 = token.substring(0, firstDot)
        val cB64 = token.substring(firstDot + 1, secondDot)
        val sB64 = token.substring(secondDot + 1)
        if (hB64.isEmpty() || cB64.isEmpty() || sB64.isEmpty()) throw SpaceException.InvalidTokenFormat()

        val headerBytes = try {
            JwtBase64Url.decode(hB64, JwtBase64Url.DEFAULT_MAX_BYTES)
        } catch (e: IllegalArgumentException) {
            throw SpaceException.MalformedHeader(e.message ?: "invalid base64url header")
        }
        val claimsBytes = try {
            JwtBase64Url.decode(cB64, JwtBase64Url.DEFAULT_MAX_BYTES)
        } catch (e: IllegalArgumentException) {
            throw SpaceException.MalformedPayload(e.message ?: "invalid base64url payload")
        }
        val sig = try {
            JwtBase64Url.decode(sB64, 256)
        } catch (_: IllegalArgumentException) {
            throw SpaceException.InvalidSignature()
        }

        val (header, headerKeys) = try {
            StrictJson.decode(headerBytes, SpaceJwtHeader.serializer())
        } catch (e: IllegalArgumentException) {
            throw SpaceException.MalformedHeader(e.message ?: "invalid JWT header JSON")
        }
        for (forbidden in FORBIDDEN_HEADER_PARAMS) {
            if (forbidden in headerKeys) {
                throw SpaceException.MalformedHeader("unsupported JOSE header parameter '$forbidden'")
            }
        }
        val (claims, _) = try {
            StrictJson.decode(claimsBytes, claimsSerializer, TIME_INT_KEYS)
        } catch (e: IllegalArgumentException) {
            throw SpaceException.MalformedPayload(e.message ?: "invalid JWT claims JSON")
        }

        return ParsedJwt(
            header = header,
            claims = claims,
            signingInput = "$hB64.$cB64".encodeToByteArray(),
            signature = sig,
        )
    }
}

internal fun parseDidStrict(raw: String): DID = try {
    DID.parse(raw)
} catch (e: IllegalArgumentException) {
    throw SpaceException.InvalidDid(e.message ?: "invalid DID '$raw'")
}

internal fun parseDidOrDidUrl(raw: String): DID {
    val hashIdx = raw.indexOf('#')
    return if (hashIdx >= 0) {
        val frag = raw.substring(hashIdx + 1)
        if (frag.isEmpty() || '#' in frag) {
            throw SpaceException.InvalidDid("invalid DID fragment in '$raw'")
        }
        parseDidStrict(raw.substring(0, hashIdx))
    } else {
        parseDidStrict(raw)
    }
}
