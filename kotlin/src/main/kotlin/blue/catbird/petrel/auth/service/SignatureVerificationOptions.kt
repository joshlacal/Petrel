package blue.catbird.petrel.auth.service

import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import java.math.BigInteger

/**
 * Controls how strictly an ECDSA signature's encoding is validated before cryptographic verification.
 */
data class SignatureVerificationOptions(
    val allowHighS: Boolean = false,
    val allowDer: Boolean = false,
) {
    companion object {
        /**
         * 64-byte compact `r || s`, low-S only (`0 < s <= floor(n / 2)`).
         * Required for ATProto repository commits, PLC operations, and strict non-malleable verification.
         */
        val STRICT = SignatureVerificationOptions(allowHighS = false, allowDer = false)

        /**
         * 64-byte compact `r || s` per RFC 7518 §3.4 (accepts either low-S or high-S, rejects ASN.1 DER).
         * Standard JWS signature policy for service-auth and OAuth JWTs.
         */
        val JWT = SignatureVerificationOptions(allowHighS = true, allowDer = false)

        /**
         * Accepts either low-S or high-S and either 64-byte compact or canonical ASN.1 DER encoding,
         * matching `@atproto/crypto`'s `allowMalleableSig: true`.
         */
        val ALLOW_MALLEABLE = SignatureVerificationOptions(allowHighS = true, allowDer = true)

        private val P256_ORDER = BigInteger("FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551", 16)
        private val P256_HALF_ORDER = P256_ORDER.shiftRight(1)

        private val K256_ORDER = BigInteger("FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141", 16)
        private val K256_HALF_ORDER = K256_ORDER.shiftRight(1)

        internal fun orderFor(curve: ATProtoCurve): BigInteger = when (curve) {
            ATProtoCurve.P256 -> P256_ORDER
            ATProtoCurve.K256 -> K256_ORDER
        }

        internal fun halfOrderFor(curve: ATProtoCurve): BigInteger = when (curve) {
            ATProtoCurve.P256 -> P256_HALF_ORDER
            ATProtoCurve.K256 -> K256_HALF_ORDER
        }
    }

    /**
     * Verifies [signature] over [message] against [publicKey] under this policy.
     */
    fun verify(
        publicKey: ATProtoCrypto.PublicKey,
        message: ByteArray,
        signature: ByteArray,
    ): Boolean {
        if (!allowHighS && !allowDer) {
            return publicKey.verify(message, signature)
        }

        val candidates = ArrayList<ByteArray>(2)
        if (allowDer && signature.isNotEmpty() && signature[0] == 0x30.toByte()) {
            decodeCanonicalDerToCompact(signature, publicKey.curve)?.let { candidates.add(it) }
        }
        if (signature.size == 64) {
            candidates.add(signature)
        }

        val n = orderFor(publicKey.curve)
        val halfN = halfOrderFor(publicKey.curve)

        for (candidate in candidates) {
            val r = BigInteger(1, candidate.copyOfRange(0, 32))
            var s = BigInteger(1, candidate.copyOfRange(32, 64))
            if (r < BigInteger.ONE || r >= n || s < BigInteger.ONE || s >= n) {
                continue
            }
            if (s > halfN) {
                if (!allowHighS) continue
                s = n.subtract(s)
                val normalized = ByteArray(64)
                System.arraycopy(candidate, 0, normalized, 0, 32)
                writeUnsigned32(s, normalized, 32)
                if (publicKey.verify(message, normalized)) return true
            } else {
                if (publicKey.verify(message, candidate)) return true
            }
        }
        return false
    }

    private fun decodeCanonicalDerToCompact(der: ByteArray, curve: ATProtoCurve): ByteArray? {
        if (der.size < 8 || der.size > 72 || der[0] != 0x30.toByte()) return null
        var pos = 1
        val seqLen = der[pos++].toInt() and 0xFF
        if (seqLen >= 0x80 || pos + seqLen != der.size) return null

        val r = readCanonicalDerPositiveInt(der, pos) ?: return null
        pos = r.second
        val s = readCanonicalDerPositiveInt(der, pos) ?: return null
        pos = s.second
        if (pos != der.size) return null

        val n = orderFor(curve)
        if (r.first < BigInteger.ONE || r.first >= n || s.first < BigInteger.ONE || s.first >= n) {
            return null
        }
        val out = ByteArray(64)
        writeUnsigned32(r.first, out, 0)
        writeUnsigned32(s.first, out, 32)
        return out
    }

    private fun readCanonicalDerPositiveInt(der: ByteArray, start: Int): Pair<BigInteger, Int>? {
        var pos = start
        if (pos + 2 > der.size || der[pos++] != 0x02.toByte()) return null
        val len = der[pos++].toInt() and 0xFF
        if (len == 0 || len > 33 || pos + len > der.size) return null
        val first = der[pos].toInt() and 0xFF
        // DER signed integer: must not be negative (high bit set without leading 0x00)
        if ((first and 0x80) != 0) return null
        // Must be minimally encoded (leading 0x00 only allowed if next byte has high bit set)
        if (first == 0x00 && (len == 1 || (der[pos + 1].toInt() and 0x80) == 0)) return null
        val slice = der.copyOfRange(pos, pos + len)
        return BigInteger(1, slice) to (pos + len)
    }

    private fun writeUnsigned32(value: BigInteger, dest: ByteArray, offset: Int) {
        val raw = value.toByteArray()
        when {
            raw.size == 32 -> System.arraycopy(raw, 0, dest, offset, 32)
            raw.size == 33 && raw[0].toInt() == 0 -> System.arraycopy(raw, 1, dest, offset, 32)
            raw.size < 32 -> System.arraycopy(raw, 0, dest, offset + (32 - raw.size), raw.size)
            else -> throw IllegalArgumentException("Scalar exceeds 32 bytes")
        }
    }
}
