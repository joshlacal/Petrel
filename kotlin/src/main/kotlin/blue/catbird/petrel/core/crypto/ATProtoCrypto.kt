package blue.catbird.petrel.core.crypto

import java.math.BigInteger
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.interfaces.ECPrivateKey
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPrivateKeySpec
import java.security.spec.ECPublicKeySpec
import javax.crypto.KeyAgreement

/**
 * Supported AT Protocol elliptic curves (`ES256` / P-256 and `ES256K` / secp256k1).
 */
enum class ATProtoCurve(
    val jwtAlgorithm: String,
    val multicodec0: Byte,
    val multicodec1: Byte,
) {
    P256("ES256", 0x80.toByte(), 0x24.toByte()),
    K256("ES256K", 0xE7.toByte(), 0x01.toByte()),
}

/**
 * AT Protocol cryptography for the JVM and Android:
 * - P-256 (`secp256r1`) and K-256 (`secp256k1`) key generation and import from private bytes
 * - SHA-256 ECDSA signing with unconditional **low-S** normalization (64-byte compact `r || s`)
 * - Strict signature verification (**rejecting high-S and ASN.1 DER signatures**)
 * - `did:key` (`did:key:z...`), multikey (`z...`), and legacy W3C `publicKeyMultibase` codecs
 *
 * No private-key operation runs in Petrel's own arithmetic:
 * - P-256 key generation, signing and public-key derivation from imported private bytes use the
 *   JVM cryptography provider (SunEC on desktop JVMs, Conscrypt on Android). Derivation runs
 *   provider ECDH against the generator for the x-coordinate and selects y with a provider signature.
 * - K-256 signing (RFC 6979 deterministic nonces, low-S), key generation and public-key derivation
 *   use bitcoin-core libsecp256k1 through `fr.acinq.secp256k1:secp256k1-kmp`. Its native library
 *   comes from `secp256k1-kmp-jni-jvm-{linux,darwin,mingw}` (Linux x86_64/aarch64, macOS
 *   x86_64/arm64, Windows x86_64; runtime dependencies of the published artifact) or `secp256k1-kmp-jni-android` on Android.
 *   When neither loads, these operations throw [NativeSecp256k1UnavailableException]; there is no
 *   software fallback.
 *
 * Verification handles only public inputs and stays in pure JVM code on both curves (the K-256
 * Strauss-Shamir verifier in this file is variable-time by design), so verification and
 * application-managed signers work without the native library.
 */
object ATProtoCrypto {

    private const val DID_KEY_PREFIX = "did:key:"
    private val SECURE_RANDOM = SecureRandom()

    private val P256_SPEC: ECParameterSpec by lazy {
        val params = AlgorithmParameters.getInstance("EC")
        params.init(ECGenParameterSpec("secp256r1"))
        params.getParameterSpec(ECParameterSpec::class.java)
    }

    private val EC_KEY_FACTORY_TL = object : ThreadLocal<KeyFactory>() {
        override fun initialValue(): KeyFactory = KeyFactory.getInstance("EC")
    }

    private val ECDSA_SHA256_TL = object : ThreadLocal<Signature>() {
        override fun initialValue(): Signature = Signature.getInstance("SHA256withECDSA")
    }

    private val SHA256_TL = object : ThreadLocal<MessageDigest>() {
        override fun initialValue(): MessageDigest = MessageDigest.getInstance("SHA-256")
    }

    private fun sha256(bytes: ByteArray): ByteArray {
        val md = SHA256_TL.get()
        md.reset()
        return md.digest(bytes)
    }

    class PublicKey internal constructor(
        val curve: ATProtoCurve,
        private val compressedSec1: ByteArray,
        internal val affineX: BigInteger,
        internal val affineY: BigInteger,
        @Volatile private var cachedJcaKey: ECPublicKey? = null,
    ) {
        internal val k256QxLimbs: LongArray? =
            if (curve == ATProtoCurve.K256) K256Fast.fromBigInteger(affineX) else null
        internal val k256QyLimbs: LongArray? =
            if (curve == ATProtoCurve.K256) K256Fast.fromBigInteger(affineY) else null
        val compressedBytes: ByteArray get() = compressedSec1.copyOf()

        fun toMultikey(): String {
            val payload = ByteArray(35)
            payload[0] = curve.multicodec0
            payload[1] = curve.multicodec1
            System.arraycopy(compressedSec1, 0, payload, 2, 33)
            return "z" + Base58Btc.encode(payload)
        }

        fun toDidKey(): String = DID_KEY_PREFIX + toMultikey()

        /**
         * Strictly verifies a 64-byte compact low-S ECDSA SHA-256 signature over [message].
         * Returns `false` for high-S signatures, ASN.1 DER signatures, or invalid signatures.
         */
        fun verify(message: ByteArray, signature: ByteArray): Boolean =
            verifyStrict(this, message, signature)

        internal fun jcaP256Key(): ECPublicKey {
            cachedJcaKey?.let { return it }
            val spec = ECPublicKeySpec(ECPoint(affineX, affineY), P256_SPEC)
            val pub = EC_KEY_FACTORY_TL.get().generatePublic(spec) as ECPublicKey
            cachedJcaKey = pub
            return pub
        }

        override fun equals(other: Any?): Boolean =
            this === other || (other is PublicKey && curve == other.curve && compressedSec1.contentEquals(other.compressedSec1))

        override fun hashCode(): Int = 31 * curve.hashCode() + compressedSec1.contentHashCode()

        override fun toString(): String = toDidKey()
    }

    class KeyPair internal constructor(
        val curve: ATProtoCurve,
        private val scalarD: BigInteger?,
        private val privateBytes32: ByteArray,
        val publicKey: PublicKey,
        @Volatile private var cachedJcaPrivate: ECPrivateKey? = null,
    ) {
        val privateKeyBytes: ByteArray get() = privateBytes32.copyOf()

        fun toDidKey(): String = publicKey.toDidKey()

        fun toMultikey(): String = publicKey.toMultikey()

        /**
         * Signs [message] with SHA-256 ECDSA and returns a canonical 64-byte low-S `r || s` signature.
         */
        fun sign(message: ByteArray): ByteArray = when (curve) {
            ATProtoCurve.P256 -> signP256LowS(jcaP256PrivateKey(), message)
            ATProtoCurve.K256 -> signK256Native(privateBytes32, message)
        }

        fun verify(message: ByteArray, signature: ByteArray): Boolean =
            publicKey.verify(message, signature)

        internal fun jcaP256PrivateKey(): ECPrivateKey {
            cachedJcaPrivate?.let { return it }
            val spec = ECPrivateKeySpec(checkNotNull(scalarD) { "Not a P-256 key pair" }, P256_SPEC)
            val priv = EC_KEY_FACTORY_TL.get().generatePrivate(spec) as ECPrivateKey
            cachedJcaPrivate = priv
            return priv
        }
    }

    fun generateKeyPair(curve: ATProtoCurve): KeyPair {
        if (curve == ATProtoCurve.P256) {
            val kpg = KeyPairGenerator.getInstance("EC")
            kpg.initialize(ECGenParameterSpec("secp256r1"), SECURE_RANDOM)
            val jcaKp = kpg.generateKeyPair()
            val priv = jcaKp.private as ECPrivateKey
            val pub = jcaKp.public as ECPublicKey
            val d = priv.s
            val dBytes = unsignedBigIntTo32Bytes(d)
            val x = pub.w.affineX
            val y = pub.w.affineY
            val comp = EcDomain.P256.compressAffine(x, y)
            val pubKey = PublicKey(ATProtoCurve.P256, comp, x, y, pub)
            return KeyPair(ATProtoCurve.P256, d, dBytes, pubKey, priv)
        }
        val secp256k1 = Secp256k1Native.get()
        val candidate = ByteArray(32)
        while (true) {
            SECURE_RANDOM.nextBytes(candidate)
            if (secp256k1.secKeyVerify(candidate)) {
                return keyPairFromPrivateBytes(ATProtoCurve.K256, candidate)
            }
        }
    }

    /**
     * Imports a 32-byte big-endian private scalar in `[1, n-1]` and derives its public key.
     *
     * P-256 derivation uses the JVM provider; K-256 derivation uses libsecp256k1 and throws
     * [NativeSecp256k1UnavailableException] when the native library is unavailable.
     */
    fun keyPairFromPrivateBytes(curve: ATProtoCurve, privateKeyBytes: ByteArray): KeyPair {
        require(privateKeyBytes.size == 32) { "ECDSA private key must be exactly 32 bytes (got ${privateKeyBytes.size})" }
        val bytes = privateKeyBytes.copyOf()
        return when (curve) {
            ATProtoCurve.K256 -> {
                val secp256k1 = Secp256k1Native.get()
                require(secp256k1.secKeyVerify(bytes)) { "Private key scalar out of range [1, n-1]" }
                val compressed = secp256k1.pubKeyCompress(secp256k1.pubkeyCreate(bytes))
                KeyPair(ATProtoCurve.K256, null, bytes, publicKeyFromSec1(ATProtoCurve.K256, compressed))
            }
            ATProtoCurve.P256 -> {
                require(isScalarInRange(bytes, EcDomain.P256.n)) { "Private key scalar out of range [1, n-1]" }
                val d = BigInteger(1, bytes)
                val privateKey = EC_KEY_FACTORY_TL.get().generatePrivate(ECPrivateKeySpec(d, P256_SPEC)) as ECPrivateKey
                KeyPair(ATProtoCurve.P256, d, bytes, deriveP256PublicKey(privateKey), privateKey)
            }
        }
    }

    /**
     * Branch-free check that a 32-byte big-endian scalar lies in `[1, n-1]`, so the range test
     * does not leak where an imported private key first differs from the group order.
     */
    private fun isScalarInRange(scalar: ByteArray, n: BigInteger): Boolean {
        val order = unsignedBigIntTo32Bytes(n)
        var borrow = 0
        var nonZero = 0
        for (i in 31 downTo 0) {
            val a = scalar[i].toInt() and 0xFF
            val diff = a - (order[i].toInt() and 0xFF) - borrow
            borrow = (diff ushr 31) and 1
            nonZero = nonZero or a
        }
        // scalar - n borrows exactly when scalar < n.
        return (borrow and ((nonZero or -nonZero) ushr 31)) == 1
    }

    private val P256_GENERATOR: ECPublicKey by lazy {
        EC_KEY_FACTORY_TL.get().generatePublic(ECPublicKeySpec(P256_SPEC.generator, P256_SPEC)) as ECPublicKey
    }

    private val P256_DERIVATION_PROBE = "blue.catbird.petrel P-256 public key derivation".toByteArray(Charsets.UTF_8)

    /**
     * Derives `d * G` without Petrel arithmetic on the secret scalar. Provider ECDH against the
     * generator yields the x-coordinate; the two points sharing it differ only in the sign of y,
     * and a provider signature from the private key verifies under exactly one of them.
     */
    private fun deriveP256PublicKey(privateKey: ECPrivateKey): PublicKey {
        val agreement = KeyAgreement.getInstance("ECDH")
        agreement.init(privateKey)
        agreement.doPhase(P256_GENERATOR, true)
        val x = agreement.generateSecret()
        check(x.size == 32) { "P-256 ECDH returned ${x.size} bytes" }
        val signature = signP256LowS(privateKey, P256_DERIVATION_PROBE)
        val candidates = listOf(0x02, 0x03).map { prefix ->
            publicKeyFromSec1(ATProtoCurve.P256, byteArrayOf(prefix.toByte()) + x)
        }
        return candidates.singleOrNull { it.verify(P256_DERIVATION_PROBE, signature) }
            ?: throw IllegalStateException("JVM provider produced an inconsistent P-256 public key")
    }

    fun publicKeyFromSec1(curve: ATProtoCurve, sec1Bytes: ByteArray): PublicKey {
        val domain = EcDomain.forCurve(curve)
        val (x, y) = domain.decodeSec1Point(sec1Bytes)
        val compressed = if (sec1Bytes.size == 33) sec1Bytes.copyOf() else domain.compressAffine(x, y)
        return PublicKey(curve, compressed, x, y)
    }

    /**
     * Decodes a canonical `did:key:z...` for P-256 (`0x80 0x24`) or K-256 (`0xe7 0x01`).
     */
    fun decodeDidKey(didKey: String): PublicKey {
        require(didKey.startsWith("did:key:z") && didKey.length <= 256) {
            "Invalid did:key format: $didKey"
        }
        return decodeMultikeyBody(didKey.substring("did:key:z".length))
    }

    /**
     * Decodes a multikey (`z...`) carrying a P-256 (`0x80 0x24`) or K-256 (`0xe7 0x01`) multicodec header.
     */
    fun decodeMultikey(multikey: String): PublicKey {
        require(multikey.startsWith("z") && multikey.length in 2..256) {
            "Invalid multikey format: $multikey"
        }
        return decodeMultikeyBody(multikey.substring(1))
    }

    /**
     * Decodes either a `did:key:z...` or a multikey `z...`.
     */
    fun decodeDidKeyOrMultikey(identifier: String): PublicKey =
        if (identifier.startsWith(DID_KEY_PREFIX)) decodeDidKey(identifier) else decodeMultikey(identifier)

    /**
     * Decodes legacy W3C `publicKeyMultibase` (`z` + Base58BTC of raw 33- or 65-byte SEC1 point without multicodec).
     */
    fun decodeLegacyMultibase(multibase: String, curve: ATProtoCurve): PublicKey {
        require(multibase.startsWith("z") && multibase.length in 2..256) {
            "Invalid legacy multibase key: $multibase"
        }
        val body = multibase.substring(1)
        val decoded = Base58Btc.decodeCanonical(body)
        require(decoded.size == 33 || decoded.size == 65) {
            "Legacy multibase SEC1 point must be 33 or 65 bytes (got ${decoded.size})"
        }
        return publicKeyFromSec1(curve, decoded)
    }

    private fun decodeMultikeyBody(base58Body: String): PublicKey {
        val decoded = Base58Btc.decodeCanonical(base58Body)
        require(decoded.size == 35) {
            "Decoded multikey must be 35 bytes (2-byte multicodec + 33-byte compressed SEC1), got ${decoded.size}"
        }
        val b0 = decoded[0].toInt() and 0xFF
        val b1 = decoded[1].toInt() and 0xFF
        val curve = when {
            b0 == 0x80 && b1 == 0x24 -> ATProtoCurve.P256
            b0 == 0xE7 && b1 == 0x01 -> ATProtoCurve.K256
            else -> throw IllegalArgumentException("Unsupported did:key multicodec prefix: 0x${b0.toString(16)} 0x${b1.toString(16)}")
        }
        val sec1 = decoded.copyOfRange(2, 35)
        require(sec1[0] == 0x02.toByte() || sec1[0] == 0x03.toByte()) {
            "did:key point must use compressed SEC1 encoding"
        }
        return publicKeyFromSec1(curve, sec1)
    }

    fun isLowS(signature: ByteArray, curve: ATProtoCurve): Boolean {
        if (signature.size != 64) return false
        val domain = EcDomain.forCurve(curve)
        val r = BigInteger(1, signature.copyOfRange(0, 32))
        val s = BigInteger(1, signature.copyOfRange(32, 64))
        return r >= BigInteger.ONE && r < domain.n && s >= BigInteger.ONE && s <= domain.halfN
    }

    fun verify(didKey: String, message: ByteArray, signature: ByteArray): Boolean {
        val pub = try {
            decodeDidKeyOrMultikey(didKey)
        } catch (_: IllegalArgumentException) {
            return false
        }
        return pub.verify(message, signature)
    }

    private fun verifyStrict(publicKey: PublicKey, message: ByteArray, signature: ByteArray): Boolean {
        // Strictly reject DER-encoded or malformed lengths; ATProto requires 64-byte compact r || s
        if (signature.size != 64) return false
        val domain = EcDomain.forCurve(publicKey.curve)
        val r = BigInteger(1, signature.copyOfRange(0, 32))
        val s = BigInteger(1, signature.copyOfRange(32, 64))
        // Strictly reject zero/overflow scalars and malleable high-S (s > floor(n / 2))
        if (r < BigInteger.ONE || r >= domain.n || s < BigInteger.ONE || s > domain.halfN) {
            return false
        }

        return when (publicKey.curve) {
            ATProtoCurve.P256 -> {
                return try {
                    val der = encodeCanonicalDer(r, s)
                    val sig = ECDSA_SHA256_TL.get()
                    sig.initVerify(publicKey.jcaP256Key())
                    sig.update(message)
                    sig.verify(der)
                } catch (_: Exception) {
                    false
                }
            }
            ATProtoCurve.K256 -> {
                val digest = sha256(message)
                val e = BigInteger(1, digest).mod(domain.n)
                val w = s.modInverse(domain.n)
                val u1 = e.multiply(w).mod(domain.n)
                val u2 = r.multiply(w).mod(domain.n)
                K256Fast.shamirVerify(
                    u1 = u1,
                    u2 = u2,
                    r = r,
                    qx = publicKey.k256QxLimbs!!,
                    qy = publicKey.k256QyLimbs!!,
                )
            }
        }
    }

    private fun signP256LowS(privateKey: ECPrivateKey, message: ByteArray): ByteArray {
        val sig = ECDSA_SHA256_TL.get()
        sig.initSign(privateKey, SECURE_RANDOM)
        sig.update(message)
        val der = sig.sign()
        val (r, rawS) = decodeDerScalars(der)
        val domain = EcDomain.P256
        val lowS = if (rawS > domain.halfN) domain.n.subtract(rawS) else rawS
        return packCompact64(r, lowS)
    }

    /** libsecp256k1 `secp256k1_ecdsa_sign`: RFC 6979 nonce, compact `r || s`, always low-S. */
    private fun signK256Native(privateKey: ByteArray, message: ByteArray): ByteArray {
        val signature = Secp256k1Native.get().sign(sha256(message), privateKey)
        check(isLowS(signature, ATProtoCurve.K256)) { "libsecp256k1 returned a non-canonical signature" }
        return signature
    }

    internal fun unsignedBigIntTo32Bytes(value: BigInteger): ByteArray {
        val raw = value.toByteArray()
        if (raw.size == 32) return raw
        val out = ByteArray(32)
        if (raw.size > 32) {
            // Leading 0x00 sign byte
            require(raw.size == 33 && raw[0].toInt() == 0) { "Scalar exceeds 32 bytes" }
            System.arraycopy(raw, 1, out, 0, 32)
        } else {
            System.arraycopy(raw, 0, out, 32 - raw.size, raw.size)
        }
        return out
    }

    private fun packCompact64(r: BigInteger, s: BigInteger): ByteArray {
        val out = ByteArray(64)
        val rb = unsignedBigIntTo32Bytes(r)
        val sb = unsignedBigIntTo32Bytes(s)
        System.arraycopy(rb, 0, out, 0, 32)
        System.arraycopy(sb, 0, out, 32, 32)
        return out
    }

    private fun encodeCanonicalDer(r: BigInteger, s: BigInteger): ByteArray {
        val rb = r.toByteArray() // BigInteger.toByteArray() is already minimal two's-complement!
        val sb = s.toByteArray()
        val seqLen = 2 + rb.size + 2 + sb.size
        val out = ByteArray(2 + seqLen)
        out[0] = 0x30
        out[1] = seqLen.toByte()
        out[2] = 0x02
        out[3] = rb.size.toByte()
        System.arraycopy(rb, 0, out, 4, rb.size)
        val sOff = 4 + rb.size
        out[sOff] = 0x02
        out[sOff + 1] = sb.size.toByte()
        System.arraycopy(sb, 0, out, sOff + 2, sb.size)
        return out
    }

    private fun decodeDerScalars(der: ByteArray): Pair<BigInteger, BigInteger> {
        require(der.size >= 8 && der[0] == 0x30.toByte()) { "Invalid DER ECDSA signature" }
        var pos = 1
        val seqLen = der[pos++].toInt() and 0xFF
        require(pos + seqLen == der.size && der[pos++] == 0x02.toByte()) { "Malformed DER sequence" }
        val rLen = der[pos++].toInt() and 0xFF
        val r = BigInteger(1, der.copyOfRange(pos, pos + rLen))
        pos += rLen
        require(der[pos++] == 0x02.toByte()) { "Malformed DER S integer" }
        val sLen = der[pos++].toInt() and 0xFF
        require(pos + sLen == der.size) { "Trailing DER bytes" }
        val s = BigInteger(1, der.copyOfRange(pos, pos + sLen))
        return r to s
    }
}

// ---------------------------------------------------------------------------
// Base58BTC codec with exact leading-zero preservation
// ---------------------------------------------------------------------------

object Base58Btc {
    private const val ALPHABET_STR = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
    private val ALPHABET = ALPHABET_STR.toCharArray()
    private val INDEXES = IntArray(128) { -1 }.apply {
        for (i in ALPHABET.indices) {
            this[ALPHABET[i].code] = i
        }
    }

    fun encode(input: ByteArray): String {
        if (input.isEmpty()) return ""
        var zeros = 0
        while (zeros < input.size && input[zeros].toInt() == 0) {
            zeros++
        }
        val copy = input.copyOf()
        val encoded = CharArray(copy.size * 2)
        var outPos = encoded.size
        var startAt = zeros
        while (startAt < copy.size) {
            var rem = 0
            for (i in startAt until copy.size) {
                val num = ((rem shl 8) or (copy[i].toInt() and 0xFF))
                copy[i] = (num / 58).toByte()
                rem = num % 58
            }
            if (copy[startAt].toInt() == 0) {
                startAt++
            }
            encoded[--outPos] = ALPHABET[rem]
        }
        repeat(zeros) {
            encoded[--outPos] = '1'
        }
        return String(encoded, outPos, encoded.size - outPos)
    }

    fun decode(input: String): ByteArray {
        if (input.isEmpty()) return ByteArray(0)
        val input58 = ByteArray(input.length)
        for (i in input.indices) {
            val c = input[i]
            val digit = if (c.code < 128) INDEXES[c.code] else -1
            require(digit >= 0) { "Invalid Base58BTC character '$c'" }
            input58[i] = digit.toByte()
        }
        var zeros = 0
        while (zeros < input58.size && input58[zeros].toInt() == 0) {
            zeros++
        }
        val decoded = ByteArray(input.length)
        var outPos = decoded.size
        var startAt = zeros
        while (startAt < input58.size) {
            var rem = 0
            for (i in startAt until input58.size) {
                val num = rem * 58 + (input58[i].toInt() and 0xFF)
                input58[i] = (num ushr 8).toByte()
                rem = num and 0xFF
            }
            if (input58[startAt].toInt() == 0) {
                startAt++
            }
            decoded[--outPos] = rem.toByte()
        }
        while (outPos < decoded.size && decoded[outPos].toInt() == 0) {
            outPos++
        }
        val totalLen = zeros + (decoded.size - outPos)
        val result = ByteArray(totalLen)
        System.arraycopy(decoded, outPos, result, zeros, decoded.size - outPos)
        return result
    }

    fun decodeCanonical(input: String): ByteArray {
        val bytes = decode(input)
        require(encode(bytes) == input) { "Non-canonical Base58BTC encoding" }
        return bytes
    }
}

// ---------------------------------------------------------------------------
// Short Weierstrass curve domain parameters and public-point codecs (P-256 & secp256k1)
// ---------------------------------------------------------------------------

internal class EcDomain(
    val p: BigInteger,
    val a: BigInteger,
    val b: BigInteger,
    val gx: BigInteger,
    val gy: BigInteger,
    val n: BigInteger,
) {
    val halfN: BigInteger = n.shiftRight(1)
    private val sqrtExponent: BigInteger = p.add(BigInteger.ONE).shiftRight(2) // p == 3 (mod 4) for both P-256 and K-256!

    fun compressAffine(x: BigInteger, y: BigInteger): ByteArray {
        val out = ByteArray(33)
        out[0] = if (y.testBit(0)) 0x03 else 0x02
        val xb = ATProtoCrypto.unsignedBigIntTo32Bytes(x)
        System.arraycopy(xb, 0, out, 1, 32)
        return out
    }

    fun decodeSec1Point(bytes: ByteArray): Pair<BigInteger, BigInteger> {
        when (bytes.size) {
            33 -> {
                val prefix = bytes[0].toInt() and 0xFF
                require(prefix == 0x02 || prefix == 0x03) {
                    "Invalid compressed SEC1 prefix: 0x${prefix.toString(16)}"
                }
                val x = BigInteger(1, bytes.copyOfRange(1, 33))
                require(x >= BigInteger.ZERO && x < p) { "Compressed SEC1 X >= field prime p" }
                val rhs = x.multiply(x).mod(p).multiply(x).add(a.multiply(x)).add(b).mod(p)
                var y = rhs.modPow(sqrtExponent, p)
                require(y.multiply(y).mod(p) == rhs) { "SEC1 point X is not on curve" }
                val oddExpected = (prefix == 0x03)
                if (y.testBit(0) != oddExpected) {
                    y = p.subtract(y).mod(p)
                }
                return x to y
            }
            65 -> {
                require((bytes[0].toInt() and 0xFF) == 0x04) { "Invalid uncompressed SEC1 prefix" }
                val x = BigInteger(1, bytes.copyOfRange(1, 33))
                val y = BigInteger(1, bytes.copyOfRange(33, 65))
                require(x >= BigInteger.ZERO && x < p && y >= BigInteger.ZERO && y < p) {
                    "SEC1 coordinates out of field range"
                }
                val lhs = y.multiply(y).mod(p)
                val rhs = x.multiply(x).mod(p).multiply(x).add(a.multiply(x)).add(b).mod(p)
                require(lhs == rhs) { "Uncompressed SEC1 point is not on curve" }
                return x to y
            }
            else -> throw IllegalArgumentException("Invalid SEC1 public key length: ${bytes.size}")
        }
    }

    companion object {
        val P256 = EcDomain(
            p = BigInteger("FFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF", 16),
            a = BigInteger("FFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFC", 16),
            b = BigInteger("5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B", 16),
            gx = BigInteger("6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296", 16),
            gy = BigInteger("4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5", 16),
            n = BigInteger("FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551", 16),
        )

        val K256 = EcDomain(
            p = BigInteger("FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F", 16),
            a = BigInteger.ZERO,
            b = BigInteger.valueOf(7),
            gx = BigInteger("79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798", 16),
            gy = BigInteger("483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8", 16),
            n = BigInteger("FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141", 16),
        )

        fun forCurve(curve: ATProtoCurve): EcDomain = when (curve) {
            ATProtoCurve.P256 -> P256
            ATProtoCurve.K256 -> K256
        }
    }
}

// ---------------------------------------------------------------------------
// Zero-allocation 8x32-bit secp256k1 field & Strauss-Shamir verification engine
// ---------------------------------------------------------------------------

internal object K256Fast {
    private const val M = 0xFFFF_FFFFL
    private const val C0 = 977L // 2^256 == 2^32 + 977 (mod p)

    private val P_MINUS_N: BigInteger = EcDomain.K256.p.subtract(EcDomain.K256.n)

    // Precomputed affine multiples 1*G, 2*G, 3*G in canonical 8x32 limb form
    private val G1_X: LongArray
    private val G1_Y: LongArray
    private val G2_X: LongArray
    private val G2_Y: LongArray
    private val G3_X: LongArray
    private val G3_Y: LongArray

    init {
        val g1x = EcDomain.K256.gx
        val g1y = EcDomain.K256.gy
        // Public constants 2*G and 3*G; secp256k1 verification vectors fail if either is wrong.
        val g2x = BigInteger("C6047F9441ED7D6D3045406E95C07CD85C778E4B8CEF3CA7ABAC09B95C709EE5", 16)
        val g2y = BigInteger("1AE168FEA63DC339A3C58419466CEAEEF7F632653266D0E1236431A950CFE52A", 16)
        val g3x = BigInteger("F9308A019258C31049344F85F89D5229B531C845836F99B08601F113BCE036F9", 16)
        val g3y = BigInteger("388F7B0F632DE8140FE337E62A37F3566500A99934C2231B6CB9FD7584B8E672", 16)
        G1_X = fromBigInteger(g1x)
        G1_Y = fromBigInteger(g1y)
        G2_X = fromBigInteger(g2x)
        G2_Y = fromBigInteger(g2y)
        G3_X = fromBigInteger(g3x)
        G3_Y = fromBigInteger(g3y)
    }

    private class Scratch {
        val mulTmp = LongArray(16)
        val t0 = LongArray(8)
        val t1 = LongArray(8)
        val t2 = LongArray(8)
        val t3 = LongArray(8)
        val t4 = LongArray(8)
        val t5 = LongArray(8)
        val t6 = LongArray(8)
        val t7 = LongArray(8)
        val t8 = LongArray(8)
        val t9 = LongArray(8)
        val t10 = LongArray(8)

        // 16-entry Strauss-Shamir table: index = (i shl 2) or j for i,j in 0..3 -> i*G + j*Q
        val tabX = Array(16) { LongArray(8) }
        val tabY = Array(16) { LongArray(8) }
        val tabZ = Array(16) { LongArray(8) }
        val tabIsAffine = BooleanArray(16)

        val accX = LongArray(8)
        val accY = LongArray(8)
        val accZ = LongArray(8)

        val rLimbs = LongArray(8)
        val u1Bytes = ByteArray(32)
        val u2Bytes = ByteArray(32)
    }

    private val SCRATCH_TL = object : ThreadLocal<Scratch>() {
        override fun initialValue(): Scratch = Scratch()
    }

    fun fromBigInteger(v: BigInteger): LongArray {
        val out = LongArray(8)
        fromBigIntegerInto(out, v.mod(EcDomain.K256.p))
        return out
    }

    private fun fromBigIntegerInto(out: LongArray, vCanonical: BigInteger) {
        val raw = vCanonical.toByteArray()
        // Big-endian two's complement into 8 little-endian 32-bit limbs
        for (i in 0 until 8) out[i] = 0L
        val start = if (raw.size > 32) raw.size - 32 else 0
        val count = raw.size - start
        val pad = 32 - count
        for (byteIdx in 0 until count) {
            val bePos = pad + byteIdx
            val limb = 7 - (bePos ushr 2)
            val shift = (3 - (bePos and 3)) shl 3
            out[limb] = out[limb] or ((raw[start + byteIdx].toLong() and 0xFFL) shl shift)
        }
        normalizeModP(out)
    }

    internal fun toBigInteger(a: LongArray): BigInteger {
        val norm = a.copyOf()
        normalizeModP(norm)
        val bytes = ByteArray(32)
        for (limb in 0 until 8) {
            val beOff = (7 - limb) shl 2
            val v = norm[limb]
            bytes[beOff] = ((v ushr 24) and 0xFFL).toByte()
            bytes[beOff + 1] = ((v ushr 16) and 0xFFL).toByte()
            bytes[beOff + 2] = ((v ushr 8) and 0xFFL).toByte()
            bytes[beOff + 3] = (v and 0xFFL).toByte()
        }
        return BigInteger(1, bytes)
    }

    private fun scalarTo32BytesInto(out: ByteArray, v: BigInteger) {
        for (i in 0 until 32) out[i] = 0
        val raw = v.toByteArray()
        val start = if (raw.size > 32) raw.size - 32 else 0
        val len = raw.size - start
        System.arraycopy(raw, start, out, 32 - len, len)
    }

    @Suppress("NOTHING_TO_INLINE")
    private inline fun feSetZero(a: LongArray) {
        for (i in 0 until 8) a[i] = 0L
    }

    @Suppress("NOTHING_TO_INLINE")
    private inline fun feSetOne(a: LongArray) {
        a[0] = 1L
        for (i in 1 until 8) a[i] = 0L
    }

    @Suppress("NOTHING_TO_INLINE")
    private inline fun feCopy(dst: LongArray, src: LongArray) {
        System.arraycopy(src, 0, dst, 0, 8)
    }

    @Suppress("NOTHING_TO_INLINE")
    internal inline fun feIsZero(a: LongArray): Boolean =
        (a[0] or a[1] or a[2] or a[3] or a[4] or a[5] or a[6] or a[7]) == 0L

    @Suppress("NOTHING_TO_INLINE")
    internal inline fun feEquals(a: LongArray, b: LongArray): Boolean {
        var diff = 0L
        for (i in 0 until 8) {
            diff = diff or (a[i] xor b[i])
        }
        return diff == 0L
    }

    /**
     * Reduces `r` in `[0, 2^256)` into `[0, p)` in-place using `p = 2^256 - (2^32 + 977)`.
     */
    internal fun normalizeModP(r: LongArray) {
        var c = r[0] + C0
        val t0 = c and M; c = c ushr 32
        c += r[1] + 1L
        val t1 = c and M; c = c ushr 32
        c += r[2]; val t2 = c and M; c = c ushr 32
        c += r[3]; val t3 = c and M; c = c ushr 32
        c += r[4]; val t4 = c and M; c = c ushr 32
        c += r[5]; val t5 = c and M; c = c ushr 32
        c += r[6]; val t6 = c and M; c = c ushr 32
        c += r[7]; val t7 = c and M; c = c ushr 32
        if (c != 0L) {
            r[0] = t0; r[1] = t1; r[2] = t2; r[3] = t3
            r[4] = t4; r[5] = t5; r[6] = t6; r[7] = t7
        }
    }

    internal fun feAdd(out: LongArray, a: LongArray, b: LongArray) {
        var c = a[0] + b[0]; out[0] = c and M; c = c ushr 32
        c += a[1] + b[1]; out[1] = c and M; c = c ushr 32
        c += a[2] + b[2]; out[2] = c and M; c = c ushr 32
        c += a[3] + b[3]; out[3] = c and M; c = c ushr 32
        c += a[4] + b[4]; out[4] = c and M; c = c ushr 32
        c += a[5] + b[5]; out[5] = c and M; c = c ushr 32
        c += a[6] + b[6]; out[6] = c and M; c = c ushr 32
        c += a[7] + b[7]; out[7] = c and M; c = c ushr 32
        if (c != 0L) {
            var c2 = out[0] + C0; out[0] = c2 and M; c2 = c2 ushr 32
            c2 += out[1] + 1L; out[1] = c2 and M; c2 = c2 ushr 32
            var i = 2
            while (c2 != 0L && i < 8) {
                c2 += out[i]; out[i] = c2 and M; c2 = c2 ushr 32
                i++
            }
        } else {
            normalizeModP(out)
        }
    }

    internal fun feSub(out: LongArray, a: LongArray, b: LongArray) {
        var d = a[0] - b[0]; out[0] = d and M; d = d shr 32
        d += a[1] - b[1]; out[1] = d and M; d = d shr 32
        d += a[2] - b[2]; out[2] = d and M; d = d shr 32
        d += a[3] - b[3]; out[3] = d and M; d = d shr 32
        d += a[4] - b[4]; out[4] = d and M; d = d shr 32
        d += a[5] - b[5]; out[5] = d and M; d = d shr 32
        d += a[6] - b[6]; out[6] = d and M; d = d shr 32
        d += a[7] - b[7]; out[7] = d and M; d = d shr 32
        if (d != 0L) {
            // out currently holds 2^256 + a - b; add p - 2^256 == -(2^32 + 977)
            var b2 = out[0] - C0; out[0] = b2 and M; b2 = b2 shr 32
            b2 += out[1] - 1L; out[1] = b2 and M; b2 = b2 shr 32
            var i = 2
            while (b2 != 0L && i < 8) {
                b2 += out[i]; out[i] = b2 and M; b2 = b2 shr 32
                i++
            }
        }
    }

    internal fun feMul(out: LongArray, a: LongArray, b: LongArray, tmp16: LongArray) {
        val b0 = b[0]; val b1 = b[1]; val b2 = b[2]; val b3 = b[3]
        val b4 = b[4]; val b5 = b[5]; val b6 = b[6]; val b7 = b[7]

        // Row 0 (no prior accumulator)
        val a0 = a[0]
        var p = a0 * b0; tmp16[0] = p and M; var c = p ushr 32
        p = a0 * b1 + c; tmp16[1] = p and M; c = p ushr 32
        p = a0 * b2 + c; tmp16[2] = p and M; c = p ushr 32
        p = a0 * b3 + c; tmp16[3] = p and M; c = p ushr 32
        p = a0 * b4 + c; tmp16[4] = p and M; c = p ushr 32
        p = a0 * b5 + c; tmp16[5] = p and M; c = p ushr 32
        p = a0 * b6 + c; tmp16[6] = p and M; c = p ushr 32
        p = a0 * b7 + c; tmp16[7] = p and M; tmp16[8] = p ushr 32

        for (i in 1 until 8) {
            val ai = a[i]
            p = tmp16[i] + ai * b0; tmp16[i] = p and M; c = p ushr 32
            p = tmp16[i + 1] + ai * b1 + c; tmp16[i + 1] = p and M; c = p ushr 32
            p = tmp16[i + 2] + ai * b2 + c; tmp16[i + 2] = p and M; c = p ushr 32
            p = tmp16[i + 3] + ai * b3 + c; tmp16[i + 3] = p and M; c = p ushr 32
            p = tmp16[i + 4] + ai * b4 + c; tmp16[i + 4] = p and M; c = p ushr 32
            p = tmp16[i + 5] + ai * b5 + c; tmp16[i + 5] = p and M; c = p ushr 32
            p = tmp16[i + 6] + ai * b6 + c; tmp16[i + 6] = p and M; c = p ushr 32
            p = tmp16[i + 7] + ai * b7 + c; tmp16[i + 7] = p and M; tmp16[i + 8] = p ushr 32
        }

        reduce512ModP(out, tmp16)
    }

    @Suppress("NOTHING_TO_INLINE")
    internal inline fun feSqr(out: LongArray, a: LongArray, tmp16: LongArray) {
        feMul(out, a, a, tmp16)
    }

    private fun reduce512ModP(out: LongArray, t: LongArray) {
        // Fold upper 256 bits t[8..15] via 2^256 == 2^32 + 977 (mod p)
        val h0 = t[8]; val h1 = t[9]; val h2 = t[10]; val h3 = t[11]
        val h4 = t[12]; val h5 = t[13]; val h6 = t[14]; val h7 = t[15]

        var acc = t[0] + C0 * h0
        val r0 = acc and M; var c = acc ushr 32
        acc = t[1] + C0 * h1 + h0 + c
        val r1 = acc and M; c = acc ushr 32
        acc = t[2] + C0 * h2 + h1 + c
        val r2 = acc and M; c = acc ushr 32
        acc = t[3] + C0 * h3 + h2 + c
        val r3 = acc and M; c = acc ushr 32
        acc = t[4] + C0 * h4 + h3 + c
        val r4 = acc and M; c = acc ushr 32
        acc = t[5] + C0 * h5 + h4 + c
        val r5 = acc and M; c = acc ushr 32
        acc = t[6] + C0 * h6 + h5 + c
        val r6 = acc and M; c = acc ushr 32
        acc = t[7] + C0 * h7 + h6 + c
        val r7 = acc and M; c = acc ushr 32

        val top = c + h7 // < 2^33

        acc = r0 + C0 * top
        out[0] = acc and M; c = acc ushr 32
        acc = r1 + (top and M) + c
        out[1] = acc and M; c = acc ushr 32
        acc = r2 + (top ushr 32) + c
        out[2] = acc and M; c = acc ushr 32
        acc = r3 + c; out[3] = acc and M; c = acc ushr 32
        acc = r4 + c; out[4] = acc and M; c = acc ushr 32
        acc = r5 + c; out[5] = acc and M; c = acc ushr 32
        acc = r6 + c; out[6] = acc and M; c = acc ushr 32
        acc = r7 + c; out[7] = acc and M; c = acc ushr 32

        if (c != 0L) {
            var c2 = out[0] + C0 * c; out[0] = c2 and M; c2 = c2 ushr 32
            c2 += out[1] + c; out[1] = c2 and M; c2 = c2 ushr 32
            var idx = 2
            while (c2 != 0L && idx < 8) {
                c2 += out[idx]; out[idx] = c2 and M; c2 = c2 ushr 32
                idx++
            }
        }
        normalizeModP(out)
    }

    /**
     * Jacobian doubling on secp256k1 (`a = 0`, `dbl-2009-l`: 2M + 5S).
     * Safe when `(ox, oy, oz)` aliases `(ix, iy, iz)`.
     */
    private fun doubleInto(
        ox: LongArray, oy: LongArray, oz: LongArray,
        ix: LongArray, iy: LongArray, iz: LongArray,
        s: Scratch,
    ) {
        if (feIsZero(iz) || feIsZero(iy)) {
            feSetZero(ox); feSetOne(oy); feSetZero(oz)
            return
        }
        val m = s.mulTmp
        val a = s.t0
        val b = s.t1
        val c = s.t2
        val d = s.t3
        val e = s.t4
        val f = s.t5

        feSqr(a, ix, m)          // A = X1^2
        feSqr(b, iy, m)          // B = Y1^2
        feSqr(c, b, m)           // C = B^2
        feAdd(d, ix, b)
        feSqr(d, d, m)
        feSub(d, d, a)
        feSub(d, d, c)
        feAdd(d, d, d)           // D = 2 * ((X1 + B)^2 - A - C)
        feAdd(e, a, a)
        feAdd(e, e, a)           // E = 3 * A
        feSqr(f, e, m)           // F = E^2

        feMul(oz, iy, iz, m)
        feAdd(oz, oz, oz)        // Z3 = 2 * Y1 * Z1

        feSub(ox, f, d)
        feSub(ox, ox, d)         // X3 = F - 2 * D

        feAdd(c, c, c)
        feAdd(c, c, c)
        feAdd(c, c, c)           // 8 * C
        feSub(d, d, ox)          // D - X3
        feMul(oy, e, d, m)
        feSub(oy, oy, c)         // Y3 = E * (D - X3) - 8 * C
    }

    /**
     * Mixed Jacobian + Affine (`Z2 = 1`) addition (`x2`, `y2` must not be infinity).
     * Safe when `(ox, oy, oz)` aliases `(x1, y1, z1)`.
     */
    private fun addMixedInto(
        ox: LongArray, oy: LongArray, oz: LongArray,
        x1: LongArray, y1: LongArray, z1: LongArray,
        x2: LongArray, y2: LongArray,
        s: Scratch,
    ) {
        if (feIsZero(z1)) {
            feCopy(ox, x2); feCopy(oy, y2); feSetOne(oz)
            return
        }
        val m = s.mulTmp
        val z1Sq = s.t6
        val u2 = s.t7
        val s2 = s.t8
        val h = s.t9
        val r = s.t10

        feSqr(z1Sq, z1, m)
        feMul(u2, x2, z1Sq, m)
        feMul(s2, y2, z1Sq, m)
        feMul(s2, s2, z1, m)

        feSub(h, u2, x1)
        feSub(r, s2, y1)
        if (feIsZero(h)) {
            if (feIsZero(r)) {
                doubleInto(ox, oy, oz, x1, y1, z1, s)
            } else {
                feSetZero(ox); feSetOne(oy); feSetZero(oz)
            }
            return
        }

        val hSq = s.t6   // reuse z1Sq
        val hCu = s.t7   // reuse u2
        val u1hSq = s.t8 // reuse s2

        feSqr(hSq, h, m)
        feMul(hCu, hSq, h, m)
        feMul(u1hSq, x1, hSq, m)

        feMul(oz, z1, h, m)

        feSqr(ox, r, m)
        feSub(ox, ox, hCu)
        feSub(ox, ox, u1hSq)
        feSub(ox, ox, u1hSq)

        feSub(u1hSq, u1hSq, ox)
        feMul(hCu, y1, hCu, m) // y1 * H^3 before oy overwrites y1
        feMul(oy, r, u1hSq, m)
        feSub(oy, oy, hCu)
    }

    /**
     * Full Jacobian + Jacobian addition (`(x2, y2, z2)` must not alias `(ox, oy, oz)`).
     * Safe when `(ox, oy, oz)` aliases `(x1, y1, z1)`.
     */
    private fun addJacobianInto(
        ox: LongArray, oy: LongArray, oz: LongArray,
        x1: LongArray, y1: LongArray, z1: LongArray,
        x2: LongArray, y2: LongArray, z2: LongArray,
        s: Scratch,
    ) {
        if (feIsZero(z1)) {
            feCopy(ox, x2); feCopy(oy, y2); feCopy(oz, z2)
            return
        }
        if (feIsZero(z2)) {
            if (ox !== x1) {
                feCopy(ox, x1); feCopy(oy, y1); feCopy(oz, z1)
            }
            return
        }

        val m = s.mulTmp
        val z1Sq = s.t0
        val z2Sq = s.t1
        val u1 = s.t2
        val u2 = s.t3
        val s1 = s.t4
        val s2 = s.t5
        val h = s.t6
        val r = s.t7

        feSqr(z1Sq, z1, m)
        feSqr(z2Sq, z2, m)
        feMul(u1, x1, z2Sq, m)
        feMul(u2, x2, z1Sq, m)
        feMul(s1, y1, z2Sq, m)
        feMul(s1, s1, z2, m)
        feMul(s2, y2, z1Sq, m)
        feMul(s2, s2, z1, m)

        feSub(h, u2, u1)
        feSub(r, s2, s1)
        if (feIsZero(h)) {
            if (feIsZero(r)) {
                doubleInto(ox, oy, oz, x1, y1, z1, s)
            } else {
                feSetZero(ox); feSetOne(oy); feSetZero(oz)
            }
            return
        }

        val hSq = s.t8
        val hCu = s.t9
        val u1hSq = s.t10

        feSqr(hSq, h, m)
        feMul(hCu, hSq, h, m)
        feMul(u1hSq, u1, hSq, m)

        feMul(oz, z1, z2, m)
        feMul(oz, oz, h, m)

        feSqr(ox, r, m)
        feSub(ox, ox, hCu)
        feSub(ox, ox, u1hSq)
        feSub(ox, ox, u1hSq)

        feSub(u1hSq, u1hSq, ox)
        feMul(s1, s1, hCu, m)
        feMul(oy, r, u1hSq, m)
        feSub(oy, oy, s1)
    }

    /**
     * Simultaneous 2-bit x 2-bit Strauss-Shamir verification (`R = u1 * G + u2 * Q`)
     * with projective X comparison (`X == r * Z^2 mod p` or `(r + n) * Z^2 mod p`),
     * avoiding both half the curve doublings and the final `modInverse(p)`.
     */
    fun shamirVerify(
        u1: BigInteger,
        u2: BigInteger,
        r: BigInteger,
        qx: LongArray,
        qy: LongArray,
    ): Boolean {
        val s = SCRATCH_TL.get()
        val tx = s.tabX
        val ty = s.tabY
        val tz = s.tabZ
        val isAff = s.tabIsAffine

        // Index (i shl 2) or j => i*G + j*Q
        // (0, 0) = Infinity
        feSetZero(tx[0]); feSetOne(ty[0]); feSetZero(tz[0]); isAff[0] = false

        // (i, 0) = 1*G, 2*G, 3*G (static affine)
        feCopy(tx[4], G1_X); feCopy(ty[4], G1_Y); feSetOne(tz[4]); isAff[4] = true
        feCopy(tx[8], G2_X); feCopy(ty[8], G2_Y); feSetOne(tz[8]); isAff[8] = true
        feCopy(tx[12], G3_X); feCopy(ty[12], G3_Y); feSetOne(tz[12]); isAff[12] = true

        // (0, 1) = Q (affine), (0, 2) = 2Q, (0, 3) = 3Q
        feCopy(tx[1], qx); feCopy(ty[1], qy); feSetOne(tz[1]); isAff[1] = true
        doubleInto(tx[2], ty[2], tz[2], tx[1], ty[1], tz[1], s); isAff[2] = false
        addMixedInto(tx[3], ty[3], tz[3], tx[2], ty[2], tz[2], qx, qy, s); isAff[3] = false

        // Fill (i in 1..3, j in 1..3) via mixed addition of j*Q + affine(i*G)
        for (j in 1..3) {
            addMixedInto(tx[4 or j], ty[4 or j], tz[4 or j], tx[j], ty[j], tz[j], G1_X, G1_Y, s)
            isAff[4 or j] = false
            addMixedInto(tx[8 or j], ty[8 or j], tz[8 or j], tx[j], ty[j], tz[j], G2_X, G2_Y, s)
            isAff[8 or j] = false
            addMixedInto(tx[12 or j], ty[12 or j], tz[12 or j], tx[j], ty[j], tz[j], G3_X, G3_Y, s)
            isAff[12 or j] = false
        }

        scalarTo32BytesInto(s.u1Bytes, u1)
        scalarTo32BytesInto(s.u2Bytes, u2)

        val ax = s.accX
        val ay = s.accY
        val az = s.accZ
        feSetZero(ax); feSetOne(ay); feSetZero(az)
        var started = false

        for (byteIdx in 0 until 32) {
            val b1 = s.u1Bytes[byteIdx].toInt() and 0xFF
            val b2 = s.u2Bytes[byteIdx].toInt() and 0xFF

            for (shift in 6 downTo 0 step 2) {
                val iWin = (b1 ushr shift) and 3
                val jWin = (b2 ushr shift) and 3
                val idx = (iWin shl 2) or jWin
                if (!started) {
                    if (idx != 0) {
                        feCopy(ax, tx[idx])
                        feCopy(ay, ty[idx])
                        feCopy(az, tz[idx])
                        started = true
                    }
                } else {
                    doubleInto(ax, ay, az, ax, ay, az, s)
                    doubleInto(ax, ay, az, ax, ay, az, s)
                    if (idx != 0) {
                        if (isAff[idx]) {
                            addMixedInto(ax, ay, az, ax, ay, az, tx[idx], ty[idx], s)
                        } else {
                            addJacobianInto(ax, ay, az, ax, ay, az, tx[idx], ty[idx], tz[idx], s)
                        }
                    }
                }
            }
        }

        if (feIsZero(az)) return false

        // Projective X comparison: affineX mod n == r  <=>  X == r*Z^2 (mod p) or (r < p-n && X == (r+n)*Z^2 (mod p))
        val zSq = s.t0
        val rhs = s.t1
        feSqr(zSq, az, s.mulTmp)
        fromBigIntegerInto(s.rLimbs, r)
        feMul(rhs, s.rLimbs, zSq, s.mulTmp)
        if (feEquals(ax, rhs)) return true

        if (r < P_MINUS_N) {
            fromBigIntegerInto(s.rLimbs, r.add(EcDomain.K256.n))
            feMul(rhs, s.rLimbs, zSq, s.mulTmp)
            if (feEquals(ax, rhs)) return true
        }
        return false
    }
}
