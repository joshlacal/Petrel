package blue.catbird.petrel.core.crypto

import java.math.BigInteger
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.interfaces.ECPrivateKey
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import java.util.Arrays

@RequiresOptIn(
    message = "Experimental P-384 (0x1201 / ES384) multikey readiness; not yet enabled by ATProto.",
    level = RequiresOptIn.Level.WARNING,
)
@Retention(AnnotationRetention.BINARY)
@Target(AnnotationTarget.CLASS, AnnotationTarget.FUNCTION, AnnotationTarget.PROPERTY)
annotation class ExperimentalPetrelPqc

/**
 * Experimental P-384 (`0x1201` / `ES384`) multikey and `did:key` helper using JDK 17 / Android
 * Conscrypt JCA (`secp384r1` / `SHA384withECDSA`) with zero additional dependencies.
 */
@ExperimentalPetrelPqc
object ExperimentalP384Key {
    const val MULTICODEC_0: Byte = 0x81.toByte()
    const val MULTICODEC_1: Byte = 0x24.toByte()
    const val COMPRESSED_KEY_BYTES: Int = 49
    const val COMPACT_SIG_BYTES: Int = 96
    const val COORD_BYTES: Int = 48

    private val P384_SPEC: ECParameterSpec by lazy {
        val params = AlgorithmParameters.getInstance("EC")
        params.init(ECGenParameterSpec("secp384r1"))
        params.getParameterSpec(ECParameterSpec::class.java)
    }

    private val P384_P: BigInteger =
        BigInteger("fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffeffffffff0000000000000000ffffffff", 16)
    private val P384_A: BigInteger = P384_P.subtract(BigInteger.valueOf(3))
    private val P384_B: BigInteger =
        BigInteger("b3312fa7e23ee7e4988e056be3f82d19181d9c6efe8141120314088f5013875ac656398d8a2ed19d2a85c8edd3ec2aef", 16)
    private val P384_N: BigInteger = P384_SPEC.order
    private val P384_HALF_N: BigInteger = P384_N.shiftRight(1)

    fun generateKeyPair(): Pair<ECPrivateKey, ECPublicKey> {
        val kpg = KeyPairGenerator.getInstance("EC")
        kpg.initialize(ECGenParameterSpec("secp384r1"))
        val kp = kpg.generateKeyPair()
        return (kp.private as ECPrivateKey) to (kp.public as ECPublicKey)
    }

    fun compress(publicKey: ECPublicKey): ByteArray {
        val w = publicKey.w
        val x = bigIntToFixed(w.affineX, COORD_BYTES)
        val out = ByteArray(COMPRESSED_KEY_BYTES)
        out[0] = if (w.affineY.testBit(0)) 0x03 else 0x02
        System.arraycopy(x, 0, out, 1, COORD_BYTES)
        return out
    }

    fun decompress(compressed: ByteArray): ECPublicKey {
        require(compressed.size == COMPRESSED_KEY_BYTES) { "P-384 compressed key must be 49 bytes" }
        val prefix = compressed[0].toInt() and 0xFF
        require(prefix == 0x02 || prefix == 0x03) { "invalid compressed point prefix" }
        val x = BigInteger(1, Arrays.copyOfRange(compressed, 1, compressed.size))
        require(x < P384_P) { "x coordinate out of field" }
        // rhs = x^3 + a*x + b mod p; P-384 has p ≡ 3 (mod 4) so sqrt(rhs) = rhs^((p+1)/4) mod p
        val rhs = x.modPow(BigInteger.valueOf(3), P384_P)
            .add(P384_A.multiply(x))
            .add(P384_B)
            .mod(P384_P)
        val exp = P384_P.add(BigInteger.ONE).shiftRight(2)
        var y = rhs.modPow(exp, P384_P)
        require(y.modPow(BigInteger.TWO, P384_P) == rhs) { "point is not on secp384r1" }
        val wantOdd = prefix == 0x03
        if (y.testBit(0) != wantOdd) {
            y = P384_P.subtract(y)
        }
        val kf = KeyFactory.getInstance("EC")
        return kf.generatePublic(ECPublicKeySpec(ECPoint(x, y), P384_SPEC)) as ECPublicKey
    }

    fun toMultikey(publicKey: ECPublicKey): String {
        val raw = ByteArray(2 + COMPRESSED_KEY_BYTES)
        raw[0] = MULTICODEC_0
        raw[1] = MULTICODEC_1
        System.arraycopy(compress(publicKey), 0, raw, 2, COMPRESSED_KEY_BYTES)
        return "z" + Base58Btc.encode(raw)
    }

    fun toDidKey(publicKey: ECPublicKey): String = "did:key:${toMultikey(publicKey)}"

    fun fromMultikey(multikey: String): ECPublicKey {
        require(multikey.startsWith("z")) { "expected base58btc 'z' prefix" }
        val raw = Base58Btc.decodeCanonical(multikey.substring(1))
        require(raw.size == 2 + COMPRESSED_KEY_BYTES) { "P-384 multikey must be 51 bytes" }
        require(raw[0] == MULTICODEC_0 && raw[1] == MULTICODEC_1) { "unsupported multicodec prefix" }
        return decompress(Arrays.copyOfRange(raw, 2, raw.size))
    }

    fun fromDidKey(didKey: String): ECPublicKey {
        require(didKey.startsWith("did:key:")) { "expected did:key: prefix" }
        return fromMultikey(didKey.substring("did:key:".length))
    }

    fun signLowS(privateKey: ECPrivateKey, message: ByteArray): ByteArray {
        val signer = Signature.getInstance("SHA384withECDSA")
        signer.initSign(privateKey)
        signer.update(message)
        val (r, rawS) = decodeDerRs(signer.sign())
        val s = if (rawS > P384_HALF_N) P384_N.subtract(rawS) else rawS
        return bigIntToFixed(r, COORD_BYTES) + bigIntToFixed(s, COORD_BYTES)
    }

    fun verifyStrict(publicKey: ECPublicKey, message: ByteArray, compactSig: ByteArray): Boolean {
        if (compactSig.size != COMPACT_SIG_BYTES) return false
        val r = BigInteger(1, Arrays.copyOfRange(compactSig, 0, COORD_BYTES))
        val s = BigInteger(1, Arrays.copyOfRange(compactSig, COORD_BYTES, COMPACT_SIG_BYTES))
        if (r <= BigInteger.ZERO || r >= P384_N) return false
        if (s <= BigInteger.ZERO || s > P384_HALF_N) return false
        val verifier = Signature.getInstance("SHA384withECDSA")
        verifier.initVerify(publicKey)
        verifier.update(message)
        return verifier.verify(encodeDerRs(r, s))
    }

    private fun bigIntToFixed(v: BigInteger, len: Int): ByteArray {
        val bytes = v.toByteArray()
        val out = ByteArray(len)
        val srcStart = if (bytes.size > len && bytes[0] == 0.toByte()) bytes.size - len else 0
        val copyLen = bytes.size - srcStart
        require(copyLen <= len) { "integer overflows fixed width" }
        System.arraycopy(bytes, srcStart, out, len - copyLen, copyLen)
        return out
    }

    private fun encodeDerInt(v: BigInteger): ByteArray {
        val b = v.toByteArray()
        return byteArrayOf(0x02, b.size.toByte()) + b
    }

    private fun encodeDerRs(r: BigInteger, s: BigInteger): ByteArray {
        val body = encodeDerInt(r) + encodeDerInt(s)
        val lenBytes = if (body.size < 128) byteArrayOf(body.size.toByte()) else byteArrayOf(0x81.toByte(), body.size.toByte())
        return byteArrayOf(0x30) + lenBytes + body
    }

    private fun decodeDerRs(der: ByteArray): Pair<BigInteger, BigInteger> {
        var i = 0
        require(der[i++] == 0x30.toByte()) { "expected DER sequence" }
        var len = der[i++].toInt() and 0xFF
        if (len == 0x81) len = der[i++].toInt() and 0xFF
        require(i + len == der.size) { "DER sequence length mismatch" }
        require(der[i++] == 0x02.toByte()) { "expected DER integer r" }
        val rLen = der[i++].toInt() and 0xFF
        val r = BigInteger(1, Arrays.copyOfRange(der, i, i + rLen))
        i += rLen
        require(der[i++] == 0x02.toByte()) { "expected DER integer s" }
        val sLen = der[i++].toInt() and 0xFF
        val s = BigInteger(1, Arrays.copyOfRange(der, i, i + sLen))
        return r to s
    }
}
