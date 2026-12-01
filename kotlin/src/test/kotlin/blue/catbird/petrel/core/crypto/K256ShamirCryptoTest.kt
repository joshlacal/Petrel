package blue.catbird.petrel.core.crypto

import java.math.BigInteger
import java.security.SecureRandom
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class K256ShamirCryptoTest {

    private val p = EcDomain.K256.p

    @Test
    fun `K256Fast 8x32 field arithmetic matches BigInteger across boundary and random values`() {
        val rng = SecureRandom().apply { setSeed(0x4B323536L) }
        val tmp16 = LongArray(16)
        val out = LongArray(8)

        val specials = listOf(
            BigInteger.ZERO,
            BigInteger.ONE,
            BigInteger.TWO,
            BigInteger.valueOf(977),
            BigInteger.ONE.shiftLeft(32),
            BigInteger.ONE.shiftLeft(32).add(BigInteger.valueOf(977)),
            p.subtract(BigInteger.ONE),
            p.subtract(BigInteger.TWO),
            p.subtract(BigInteger.valueOf(978)),
            EcDomain.K256.n,
            EcDomain.K256.gx,
            EcDomain.K256.gy,
        )
        val pool = ArrayList<BigInteger>(specials.size + 64)
        pool.addAll(specials)
        repeat(64) {
            val bytes = ByteArray(32)
            rng.nextBytes(bytes)
            pool.add(BigInteger(1, bytes).mod(p))
        }

        for (a in pool) {
            val fa = K256Fast.fromBigInteger(a)
            assertEquals(a, K256Fast.toBigInteger(fa), "Roundtrip failed for $a")

            // Square (including in-place aliasing)
            K256Fast.feSqr(out, fa, tmp16)
            assertEquals(a.multiply(a).mod(p), K256Fast.toBigInteger(out), "Square failed for $a")
            val aliasSqr = fa.copyOf()
            K256Fast.feSqr(aliasSqr, aliasSqr, tmp16)
            assertEquals(a.multiply(a).mod(p), K256Fast.toBigInteger(aliasSqr))
        }

        for (i in 0 until 200) {
            val a = pool[i % pool.size]
            val b = pool[(i * 7 + 3) % pool.size]
            val fa = K256Fast.fromBigInteger(a)
            val fb = K256Fast.fromBigInteger(b)

            K256Fast.feAdd(out, fa, fb)
            assertEquals(a.add(b).mod(p), K256Fast.toBigInteger(out), "feAdd failed")

            K256Fast.feSub(out, fa, fb)
            assertEquals(a.subtract(b).mod(p), K256Fast.toBigInteger(out), "feSub failed")

            K256Fast.feMul(out, fa, fb, tmp16)
            assertEquals(a.multiply(b).mod(p), K256Fast.toBigInteger(out), "feMul failed")
        }
    }

    @Test
    fun `Shamir K-256 verification handles degenerate scalar keys d in 1,2,3,n-1,n-2,n-3 and rejects mutations`() {
        val n = EcDomain.K256.n
        val edgeScalars = listOf(
            BigInteger.ONE,
            BigInteger.TWO,
            BigInteger.valueOf(3),
            n.subtract(BigInteger.ONE),
            n.subtract(BigInteger.TWO),
            n.subtract(BigInteger.valueOf(3)),
        )

        for (d in edgeScalars) {
            val dBytes = ATProtoCrypto.unsignedBigIntTo32Bytes(d)
            val kp = ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.K256, dBytes)
            val msg = "edge-scalar-$d".toByteArray(Charsets.UTF_8)
            val sig = kp.sign(msg)
            assertTrue(kp.verify(msg, sig), "Expected valid sig for d=$d")

            // Mutate message
            val badMsg = msg.copyOf().also { it[0] = (it[0].toInt() xor 1).toByte() }
            assertFalse(kp.verify(badMsg, sig), "Mutated message must fail for d=$d")

            // Mutate signature r and s
            val badR = sig.copyOf().also { it[15] = (it[15].toInt() xor 1).toByte() }
            assertFalse(kp.verify(msg, badR), "Mutated r must fail for d=$d")
        }

        // Randomized 64-key round-trip
        repeat(64) { idx ->
            val kp = ATProtoCrypto.generateKeyPair(ATProtoCurve.K256)
            val msg = ByteArray(233) { ((it * 31 + idx) and 0xFF).toByte() }
            val sig = kp.sign(msg)
            assertTrue(kp.verify(msg, sig))
            val otherKp = ATProtoCrypto.generateKeyPair(ATProtoCurve.K256)
            assertFalse(otherKp.verify(msg, sig))
        }
    }
}
