package blue.catbird.petrel.core.crypto

import java.math.BigInteger
import java.security.MessageDigest
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * Test-only differential oracle: the software scalar multiplication and RFC 6979
 * secp256k1 signer that Petrel shipped before private-key operations moved to
 * libsecp256k1 and the JVM provider. It is deliberately simple, slow and
 * variable-time, and must never be reachable from main sources.
 */
internal object SoftwareEcReference {

    /** Affine `k * G` by double-and-add; `null` stands for the point at infinity. */
    fun multiplyGenerator(domain: EcDomain, k: BigInteger): Pair<BigInteger, BigInteger> {
        var acc: Pair<BigInteger, BigInteger>? = null
        var addend: Pair<BigInteger, BigInteger>? = domain.gx to domain.gy
        val scalar = k.mod(domain.n)
        for (bit in 0 until scalar.bitLength()) {
            if (scalar.testBit(bit)) acc = add(domain, acc, addend)
            addend = add(domain, addend, addend)
        }
        return requireNotNull(acc) { "k * G is the point at infinity" }
    }

    private fun add(
        domain: EcDomain,
        p1: Pair<BigInteger, BigInteger>?,
        p2: Pair<BigInteger, BigInteger>?,
    ): Pair<BigInteger, BigInteger>? {
        if (p1 == null) return p2
        if (p2 == null) return p1
        val p = domain.p
        val (x1, y1) = p1
        val (x2, y2) = p2
        val lambda = if (x1 == x2) {
            if (y1.add(y2).mod(p).signum() == 0) return null
            x1.multiply(x1).multiply(BigInteger.valueOf(3)).add(domain.a)
                .multiply(y1.shiftLeft(1).modInverse(p)).mod(p)
        } else {
            y2.subtract(y1).multiply(x2.subtract(x1).modInverse(p)).mod(p)
        }
        val x3 = lambda.multiply(lambda).subtract(x1).subtract(x2).mod(p)
        val y3 = lambda.multiply(x1.subtract(x3)).subtract(y1).mod(p)
        return x3 to y3
    }

    fun compressedPublicKey(domain: EcDomain, d: BigInteger): ByteArray {
        val (x, y) = multiplyGenerator(domain, d)
        return domain.compressAffine(x, y)
    }

    /** The removed RFC 6979 (HMAC-SHA256) deterministic low-S secp256k1 signer. */
    fun signK256(privateKey: ByteArray, message: ByteArray): ByteArray {
        val domain = EcDomain.K256
        val d = BigInteger(1, privateKey)
        val z = BigInteger(1, MessageDigest.getInstance("SHA-256").digest(message)).mod(domain.n)
        val zBytes = ATProtoCrypto.unsignedBigIntTo32Bytes(z)
        val mac = Mac.getInstance("HmacSHA256")
        fun hmac(key: ByteArray, vararg chunks: ByteArray): ByteArray {
            mac.init(SecretKeySpec(key, "HmacSHA256"))
            chunks.forEach(mac::update)
            return mac.doFinal()
        }
        var v = ByteArray(32) { 0x01 }
        var kKey = ByteArray(32)
        kKey = hmac(kKey, v, byteArrayOf(0x00), privateKey, zBytes)
        v = hmac(kKey, v)
        kKey = hmac(kKey, v, byteArrayOf(0x01), privateKey, zBytes)
        v = hmac(kKey, v)
        while (true) {
            v = hmac(kKey, v)
            val k = BigInteger(1, v)
            if (k >= BigInteger.ONE && k < domain.n) {
                val r = multiplyGenerator(domain, k).first.mod(domain.n)
                if (r.signum() != 0) {
                    var s = k.modInverse(domain.n).multiply(z.add(r.multiply(d))).mod(domain.n)
                    if (s.signum() != 0) {
                        if (s > domain.halfN) s = domain.n.subtract(s)
                        return ATProtoCrypto.unsignedBigIntTo32Bytes(r) + ATProtoCrypto.unsignedBigIntTo32Bytes(s)
                    }
                }
            }
            kKey = hmac(kKey, v, byteArrayOf(0x00))
            v = hmac(kKey, v)
        }
    }
}
