package blue.catbird.petrel.auth.dpop

import blue.catbird.petrel.auth.service.JwtBase64Url
import blue.catbird.petrel.auth.service.StrictJson
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.network.SsrfHostPolicy
import java.math.BigInteger
import java.net.URI
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.EncodeDefault
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.Serializable

/**
 * Errors raised while creating or validating RFC 9449 DPoP proofs, JWKs, or nonces.
 */
sealed class DpopException(message: String, cause: Throwable? = null) : Exception(message, cause) {
    class InvalidTarget(detail: String = "invalid HTTP target for DPoP") : DpopException(detail)
    class InvalidNonce(detail: String = "invalid DPoP nonce") : DpopException(detail)
    class InvalidTimestamp : DpopException("timestamp exceeds the range usable for a DPoP proof")
    class InvalidJwk(detail: String = "invalid P-256 EC JWK") : DpopException(detail)
    class CryptoFailure(detail: String, cause: Throwable? = null) : DpopException(detail, cause)
}

/**
 * Public P-256 EC JWK (`kty = "EC"`, `crv = "P-256"`) with RFC 7638 SHA-256 thumbprint (`jkt`)
 * and conversion to/from [ATProtoCrypto.PublicKey].
 */
@OptIn(ExperimentalSerializationApi::class)
@Serializable
data class EcPublicJwk(
    // Required JWK members: written under every Json configuration, even with encodeDefaults off.
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    val kty: String = "EC",
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    val crv: String = "P-256",
    val x: String,
    val y: String,
    val kid: String? = null,
    val use: String? = null,
    val alg: String? = null,
) {
    /**
     * Converts this JWK into a verified P-256 [ATProtoCrypto.PublicKey] (validating curve membership).
     */
    fun toPublicKey(): ATProtoCrypto.PublicKey {
        if (kty != "EC" || crv != "P-256") {
            throw DpopException.InvalidJwk("expected kty=EC, crv=P-256 (got kty=$kty, crv=$crv)")
        }
        val xBytes = try {
            JwtBase64Url.decode(x, 32)
        } catch (e: IllegalArgumentException) {
            throw DpopException.InvalidJwk("invalid JWK x coordinate")
        }
        val yBytes = try {
            JwtBase64Url.decode(y, 32)
        } catch (e: IllegalArgumentException) {
            throw DpopException.InvalidJwk("invalid JWK y coordinate")
        }
        if (xBytes.size != 32 || yBytes.size != 32) {
            throw DpopException.InvalidJwk("P-256 JWK coordinates must be exactly 32 bytes")
        }
        val sec1Uncompressed = ByteArray(65)
        sec1Uncompressed[0] = 0x04
        System.arraycopy(xBytes, 0, sec1Uncompressed, 1, 32)
        System.arraycopy(yBytes, 0, sec1Uncompressed, 33, 32)
        return try {
            ATProtoCrypto.publicKeyFromSec1(ATProtoCurve.P256, sec1Uncompressed)
        } catch (e: IllegalArgumentException) {
            throw DpopException.InvalidJwk("JWK point is not on P-256 curve")
        }
    }

    /**
     * Returns a minimal 4-member public JWK suitable for embedding in a `dpop+jwt` JOSE header.
     */
    fun toMinimalHeaderJwk(): EcPublicJwk {
        // Ensure point is valid before computing header JWK
        toPublicKey()
        return EcPublicJwk(kty = "EC", crv = "P-256", x = x, y = y)
    }

    /**
     * Computes the RFC 7638 JWK SHA-256 thumbprint (`jkt`).
     * Canonical member order for `EC` keys is lexicographical: `crv`, `kty`, `x`, `y`.
     */
    fun thumbprint(): String {
        toPublicKey()
        val canonicalJson = """{"crv":"P-256","kty":"EC","x":"$x","y":"$y"}"""
        val sha = MessageDigest.getInstance("SHA-256").digest(canonicalJson.encodeToByteArray())
        return JwtBase64Url.encode(sha)
    }

    companion object {
        fun fromPublicKey(publicKey: ATProtoCrypto.PublicKey, kid: String? = null): EcPublicJwk {
            require(publicKey.curve == ATProtoCurve.P256) { "DPoP requires a P-256 key" }
            // Recover uncompressed coordinates from compressed SEC1 via JCA / ATProtoCrypto
            val compressed = publicKey.compressedBytes
            // Re-derive affine X and Y cleanly: compressed[1..33] is X; decompress via P-256 equation
            val xBytes = compressed.copyOfRange(1, 33)
            val yBytes = decompressP256Y(compressed[0].toInt() and 0xFF, xBytes)
            return EcPublicJwk(
                kty = "EC",
                crv = "P-256",
                x = JwtBase64Url.encode(xBytes),
                y = JwtBase64Url.encode(yBytes),
                kid = kid,
            )
        }

        private val P256_P = BigInteger("FFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF", 16)
        private val P256_A = BigInteger("FFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFC", 16)
        private val P256_B = BigInteger("5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B", 16)
        private val P256_SQRT_EXP = P256_P.add(BigInteger.ONE).shiftRight(2)

        private fun decompressP256Y(prefix: Int, xBytes: ByteArray): ByteArray {
            val x = BigInteger(1, xBytes)
            val rhs = x.multiply(x).mod(P256_P).multiply(x).add(P256_A.multiply(x)).add(P256_B).mod(P256_P)
            var y = rhs.modPow(P256_SQRT_EXP, P256_P)
            val oddExpected = (prefix == 0x03)
            if (y.testBit(0) != oddExpected) {
                y = P256_P.subtract(y).mod(P256_P)
            }
            val raw = y.toByteArray()
            val out = ByteArray(32)
            when {
                raw.size == 32 -> System.arraycopy(raw, 0, out, 0, 32)
                raw.size == 33 && raw[0].toInt() == 0 -> System.arraycopy(raw, 1, out, 0, 32)
                else -> System.arraycopy(raw, 0, out, 32 - raw.size, raw.size)
            }
            return out
        }
    }
}

/**
 * Abstraction for signing RFC 9449 DPoP proofs (`ES256`).
 */
interface DpopSigner {
    val publicJwk: EcPublicJwk
    fun thumbprint(): String = publicJwk.thumbprint()
    suspend fun sign(signingInput: ByteArray): ByteArray
}

/**
 * Software P-256 [DpopSigner] backed by [ATProtoCrypto].
 */
class SoftwareDpopSigner(
    val keyPair: ATProtoCrypto.KeyPair,
) : DpopSigner {
    init {
        require(keyPair.curve == ATProtoCurve.P256) { "SoftwareDpopSigner requires a P-256 keypair" }
    }

    override val publicJwk: EcPublicJwk = EcPublicJwk.fromPublicKey(keyPair.publicKey)

    override suspend fun sign(signingInput: ByteArray): ByteArray =
        withContext(Dispatchers.Default) { keyPair.sign(signingInput) }

    fun toPrivateKeyBytes(): ByteArray = keyPair.privateKeyBytes

    companion object {
        fun generate(): SoftwareDpopSigner =
            SoftwareDpopSigner(ATProtoCrypto.generateKeyPair(ATProtoCurve.P256))

        fun fromPrivateKeyBytes(bytes: ByteArray): SoftwareDpopSigner =
            SoftwareDpopSigner(ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.P256, bytes))
    }
}

/**
 * Persistent or in-memory store for DPoP keys indexed by opaque key ID.
 */
interface DpopKeyStore {
    suspend fun create(id: String): DpopSigner
    suspend fun get(id: String): DpopSigner?
    suspend fun delete(id: String)

    /**
     * Imports an externally generated P-256 private key under [id] when the store
     * supports software key import (for pre-login [EphemeralDpopKey] redemption).
     * Hardware-backed stores should use `OAuthClient.prepareDeviceDelegationKey()`.
     */
    suspend fun importPrivateKey(id: String, privateKeyBytes: ByteArray): DpopSigner {
        throw DpopException.CryptoFailure("this DpopKeyStore does not support importing external keys")
    }
}

class InMemoryDpopKeyStore : DpopKeyStore {
    private val keys = mutableMapOf<String, ByteArray>()

    override suspend fun create(id: String): DpopSigner {
        val signer = withContext(Dispatchers.Default) { SoftwareDpopSigner.generate() }
        synchronized(keys) { keys.put(id, signer.toPrivateKeyBytes())?.fill(0) }
        return signer
    }

    override suspend fun importPrivateKey(id: String, privateKeyBytes: ByteArray): DpopSigner {
        val copy = privateKeyBytes.copyOf()
        val signer = withContext(Dispatchers.Default) { SoftwareDpopSigner.fromPrivateKeyBytes(copy) }
        synchronized(keys) { keys.put(id, copy)?.fill(0) }
        return signer
    }

    override suspend fun get(id: String): DpopSigner? = withContext(Dispatchers.Default) {
        // Key derivation can outlive the map entry when another coroutine signs out.
        val snapshot = synchronized(keys) { keys[id]?.copyOf() } ?: return@withContext null
        try {
            SoftwareDpopSigner.fromPrivateKeyBytes(snapshot)
        } finally {
            snapshot.fill(0)
        }
    }

    override suspend fun delete(id: String) {
        synchronized(keys) { keys.remove(id)?.fill(0) }
    }
}

/**
 * RFC 9449 DPoP proof creation, canonical `htu` normalization, nonce store, and `WWW-Authenticate` parsing.
 */
object DpopProof {
    private val SECURE_RANDOM = SecureRandom()

    @Serializable
    private data class MinimalHeaderJwk(
        val crv: String,
        val kty: String,
        val x: String,
        val y: String,
    )

    @Serializable
    private data class ProofHeader(
        val typ: String,
        val alg: String,
        val jwk: MinimalHeaderJwk,
    )

    @Serializable
    private data class ProofClaims(
        val jti: String,
        val htm: String,
        val htu: String,
        val iat: Long,
        val exp: Long,
        val ath: String? = null,
        val nonce: String? = null,
    )

    fun isValidNonce(nonce: String): Boolean {
        if (nonce.isEmpty() || nonce.length > 8 * 1024) return false
        val bytes = nonce.encodeToByteArray()
        return bytes.all {
            val u = it.toInt() and 0xFF
            u == 0x21 || (u in 0x23..0x5B) || (u in 0x5D..0x7E)
        }
    }

    /**
     * Computes canonical `scheme://host[:non-default-port]` origin, enforcing HTTPS (or canonical
     * loopback HTTP `localhost`, `127.0.0.1`, `[::1]`) and SSRF host rules.
     */
    fun canonicalOrigin(urlString: String, allowFragment: Boolean = false): String? {
        if (urlString.any { it.code <= 0x20 || it.code == 0x7F || it == '\\' }) return null
        val schemeSep = urlString.indexOf("://")
        if (schemeSep <= 0) return null
        val rest = urlString.substring(schemeSep + 3)
        val authEnd = rest.indexOfFirst { it == '/' || it == '?' || it == '#' }
        val authority = if (authEnd >= 0) rest.substring(0, authEnd) else rest
        if (authority.isEmpty() || authority.contains('@')) return null

        val rawHost = if (authority.startsWith('[')) {
            val close = authority.indexOf(']')
            if (close < 0) return null
            authority.substring(0, close + 1)
        } else {
            authority.substringBefore(':')
        }
        if (isNonCanonicalLocalhost(rawHost)) return null

        val uri = runCatching { URI(urlString) }.getOrNull() ?: return null
        if (uri.rawUserInfo != null || (!allowFragment && uri.rawFragment != null)) return null
        val scheme = uri.scheme?.lowercase() ?: return null
        val hostLower = rawHost.lowercase()
        val isCanonicalLoopback = hostLower == "localhost" || hostLower == "127.0.0.1" || hostLower == "[::1]"

        when (scheme) {
            "https" -> Unit
            "http" -> if (!isCanonicalLoopback) return null
            else -> return null
        }

        val unbracketed = hostLower.removePrefix("[").removeSuffix("]")
        if (SsrfHostPolicy.isLoopbackHost(unbracketed) && !isCanonicalLoopback) {
            return null
        }
        if (SsrfHostPolicy.isBlockedTargetHost(unbracketed, allowLoopback = isCanonicalLoopback)) {
            return null
        }

        val port = uri.port
        val defaultPort = if (scheme == "https") 443 else 80
        val portSuffix = if (port > 0 && port != defaultPort) ":$port" else ""
        return "$scheme://$hostLower$portSuffix"
    }

    internal fun isNonCanonicalLocalhost(rawHost: String): Boolean {
        val lower = rawHost.lowercase()
        if (lower == "localhost") return false
        val stripped = lower.trimEnd('.')
        return stripped == "localhost" || stripped.endsWith(".localhost")
    }

    /**
     * Canonical origin + path (stripping query and fragment) for DPoP's `htu` claim.
     */
    fun dpopTarget(urlString: String): String {
        val origin = canonicalOrigin(urlString, allowFragment = true)
            ?: throw DpopException.InvalidTarget("invalid HTTP target for DPoP: $urlString")
        val uri = runCatching { URI(urlString) }.getOrNull()
            ?: throw DpopException.InvalidTarget("invalid URI: $urlString")
        val rawPath = uri.rawPath?.takeIf { it.isNotEmpty() } ?: "/"
        return "$origin$rawPath"
    }

    /**
     * Signs a single-use RFC 9449 `dpop+jwt` proof.
     */
    suspend fun create(
        signer: DpopSigner,
        method: String,
        targetUrl: String,
        nowEpochSeconds: Long,
        accessToken: String? = null,
        nonce: String? = null,
    ): String {
        if (nonce != null && !isValidNonce(nonce)) {
            throw DpopException.InvalidNonce()
        }
        val exp = try {
            Math.addExact(nowEpochSeconds, 120L)
        } catch (_: ArithmeticException) {
            throw DpopException.InvalidTimestamp()
        }
        val jtiBytes = ByteArray(24)
        SECURE_RANDOM.nextBytes(jtiBytes)

        val ath = accessToken?.let { token ->
            val sha = MessageDigest.getInstance("SHA-256").digest(token.encodeToByteArray())
            JwtBase64Url.encode(sha)
        }

        val validatedJwk = signer.publicJwk.toMinimalHeaderJwk()
        val header = ProofHeader(
            typ = "dpop+jwt",
            alg = "ES256",
            jwk = MinimalHeaderJwk(
                crv = validatedJwk.crv,
                kty = validatedJwk.kty,
                x = validatedJwk.x,
                y = validatedJwk.y,
            ),
        )
        val claims = ProofClaims(
            jti = JwtBase64Url.encode(jtiBytes),
            htm = method.uppercase(),
            htu = dpopTarget(targetUrl),
            iat = nowEpochSeconds,
            exp = exp,
            ath = ath,
            nonce = nonce,
        )

        val hB64 = JwtBase64Url.encode(
            StrictJson.STRICT_JSON.encodeToString(ProofHeader.serializer(), header).encodeToByteArray(),
        )
        val pB64 = JwtBase64Url.encode(
            StrictJson.STRICT_JSON.encodeToString(ProofClaims.serializer(), claims).encodeToByteArray(),
        )
        val signingInput = "$hB64.$pB64"
        val signature = signer.sign(signingInput.encodeToByteArray())
        if (!ATProtoCrypto.isLowS(signature, ATProtoCurve.P256)) {
            throw DpopException.CryptoFailure("DPoP signer did not return a 64-byte low-S P-256 signature")
        }
        return "$signingInput.${JwtBase64Url.encode(signature)}"
    }

    /**
     * Extracts a single valid `DPoP-Nonce` header value, rejecting duplicate or malformed headers.
     */
    fun extractNonceHeader(headerValues: List<String>): String? {
        if (headerValues.isEmpty()) return null
        if (headerValues.size > 1) throw DpopException.InvalidNonce("multiple DPoP-Nonce headers")
        val value = headerValues[0]
        if (!isValidNonce(value)) throw DpopException.InvalidNonce()
        return value
    }

    /**
     * Checks whether `WWW-Authenticate` header values carry `DPoP` or `Bearer` `error="<expected>"`.
     */
    fun wwwAuthenticateHasError(headers: List<String>, expectedError: String): Boolean =
        headers.any { wwwAuthenticateErrorMatches(it, expectedError) }

    internal fun wwwAuthenticateErrorMatches(input: String, expected: String): Boolean {
        var start = 0
        var quoted = false
        var escaped = false
        var activeSchemeMatches = false
        val stateRef = booleanArrayOf(false)

        for (index in input.indices) {
            val ch = input[index]
            if (escaped) {
                escaped = false
            } else if (quoted && ch == '\\') {
                escaped = true
            } else if (ch == '"') {
                quoted = !quoted
            } else if (!quoted && ch == ',') {
                stateRef[0] = activeSchemeMatches
                if (checkChallengeSegment(input.substring(start, index), expected, stateRef)) {
                    return true
                }
                activeSchemeMatches = stateRef[0]
                start = index + 1
            }
        }
        if (quoted) return false
        stateRef[0] = activeSchemeMatches
        return checkChallengeSegment(input.substring(start), expected, stateRef)
    }

    private fun checkChallengeSegment(
        rawSegment: String,
        expected: String,
        activeSchemeMatches: BooleanArray,
    ): Boolean {
        val segment = rawSegment.trim()
        if (segment.isEmpty()) return false
        val eqIdx = segment.indexOf('=')
        if (eqIdx < 0) {
            val wsIdx = segment.indexOfFirst { it == ' ' || it == '\t' }
            val scheme = if (wsIdx >= 0) segment.substring(0, wsIdx) else segment
            activeSchemeMatches[0] = isDpopOrBearer(scheme)
            return false
        }
        val lhs = segment.substring(0, eqIdx).trimEnd()
        val rhs = segment.substring(eqIdx + 1).trim()
        val wsIdx = lhs.indexOfFirst { it == ' ' || it == '\t' }
        val paramName = if (wsIdx >= 0) {
            val scheme = lhs.substring(0, wsIdx)
            activeSchemeMatches[0] = isDpopOrBearer(scheme)
            lhs.substring(wsIdx + 1).trimStart()
        } else {
            lhs
        }
        if (!activeSchemeMatches[0] || !paramName.equals("error", ignoreCase = true)) {
            return false
        }
        val unquoted = if (rhs.startsWith('"')) {
            if (rhs.length < 2 || !rhs.endsWith('"')) return false
            rhs.substring(1, rhs.length - 1)
        } else if (rhs.endsWith('"')) {
            return false
        } else {
            rhs
        }
        return unquoted == expected
    }

    private fun isDpopOrBearer(scheme: String): Boolean =
        scheme.equals("DPoP", ignoreCase = true) || scheme.equals("Bearer", ignoreCase = true)
}

/**
 * Thread-safe DPoP nonce store scoped by `(jkt, canonicalOrigin)`.
 */
class DpopNonceStore {
    private val byKey = ConcurrentHashMap<String, ConcurrentHashMap<String, String>>()

    fun get(jkt: String, urlString: String): String? {
        val origin = DpopProof.canonicalOrigin(urlString, allowFragment = false) ?: return null
        return byKey[jkt]?.get(origin)
    }

    fun put(jkt: String, urlString: String, nonce: String) {
        val origin = DpopProof.canonicalOrigin(urlString, allowFragment = false)
            ?: throw DpopException.InvalidTarget(urlString)
        if (!DpopProof.isValidNonce(nonce)) {
            throw DpopException.InvalidNonce()
        }
        byKey.computeIfAbsent(jkt) { ConcurrentHashMap() }[origin] = nonce
    }

    fun clearKey(jkt: String) {
        byKey.remove(jkt)
    }
}
