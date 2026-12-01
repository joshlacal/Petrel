package blue.catbird.petrel.core.crypto

import java.math.BigInteger
import java.util.HexFormat
import kotlin.random.Random
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

class PrivateKeyOperationVectorsTest {
    private val hex = HexFormat.of()
    private val k256 = EcDomain.K256
    private val p256 = EcDomain.P256

    private fun scalar(value: BigInteger) = ATProtoCrypto.unsignedBigIntTo32Bytes(value)

    // RFC 6979 secp256k1 / SHA-256 deterministic vectors with low-S normalization
    // (bitcoinjs-lib `ecdsa.json` fixtures, also used by python-ecdsa and trezor-crypto).
    private val rfc6979K256Vectors = listOf(
        Triple(
            BigInteger.ONE,
            "Everything should be made as simple as possible, but not simpler.",
            "33a69cd2065432a30f3d1ce4eb0d59b8ab58c74f27c41a7fdb5696ad4e6108c9" +
                "6f807982866f785d3f6418d24163ddae117b7db4d5fdf0071de069fa54342262",
        ),
        Triple(
            EcDomain.K256.n.subtract(BigInteger.ONE),
            "Equations are more important to me, because politics is for the present, " +
                "but an equation is something for eternity.",
            "54c4a33c6423d689378f160a7ff8b61330444abb58fb470f96ea16d99d4a2fed" +
                "07082304410efa6b2943111b6a4e0aaa7b7db55a07e9861d1fb3cb1f421044a5",
        ),
        Triple(
            EcDomain.K256.n.subtract(BigInteger.ONE),
            "Not only is the Universe stranger than we think, it is stranger than we can think.",
            "ff466a9f1b7b273e2f4c3ffe032eb2e814121ed18ef84665d0f515360dab3dd0" +
                "6fc95f5132e5ecfdc8e5e6e616cc77151455d46ed48f5589b7db7771a332b283",
        ),
        Triple(
            BigInteger.ONE,
            "How wonderful that we have met with a paradox. Now we have some hope of making progress.",
            "c0dafec8251f1d5010289d210232220b03202cba34ec11fec58b3e93a85b91d3" +
                "75afdc06b7d6322a590955bf264e7aaa155847f614d80078a90292fe205064d3",
        ),
        Triple(
            BigInteger("69ec59eaa1f4f2e36b639716b7c30ca86d9a5375c7b38d8918bd9c0ebc80ba64", 16),
            "Computer science is no more about computers than astronomy is about telescopes.",
            "7186363571d65e084e7f02b0b77c3ec44fb1b257dee26274c38c928986fea45d" +
                "0de0b38e06807e46bda1f1e293f4f6323e854c86d58abdd00c46c16441085df6",
        ),
        Triple(
            BigInteger("7246174ab1e92e9149c6e446fe194d072637", 16),
            "...if you aren't, at any given time, scandalized by code you wrote five or even three years ago, " +
                "you're not learning anywhere near enough",
            "fbfe5076a15860ba8ed00e75e9bd22e05d230f02a936b653eb55b61c99dda487" +
                "0e68880ebb0050fe4312b1b1eb0899e1b82da89baa5b895f612619edf34cbd37",
        ),
        Triple(
            BigInteger("56916d0f9b31dc9b637f3", 16),
            "The question of whether computers can think is like the question of whether submarines can swim.",
            "cde1302d83f8dd835d89aef803c74a119f561fbaef3eb9129e45f30de86abbf9" +
                "06ce643f5049ee1f27890467b77a6a8e11ec4661cc38cd8badf90115fbd03cef",
        ),
    )

    @Test
    fun `K-256 signing reproduces RFC 6979 known-answer vectors byte for byte`() {
        for ((d, message, expected) in rfc6979K256Vectors) {
            val keyPair = ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.K256, scalar(d))
            val signature = keyPair.sign(message.toByteArray())
            assertEquals(expected, hex.formatHex(signature), "RFC 6979 vector d=${d.toString(16)}")
            assertTrue(ATProtoCrypto.isLowS(signature, ATProtoCurve.K256))
            assertTrue(keyPair.verify(message.toByteArray(), signature))
            // The removed software signer agrees with the published vectors too.
            assertEquals(expected, hex.formatHex(SoftwareEcReference.signK256(scalar(d), message.toByteArray())))
        }
    }

    @Test
    fun `K-256 signing matches the previous software signer on seeded random keys and messages`() {
        val random = Random(0x5EC9256)
        repeat(64) { i ->
            val d = BigInteger(256, java.util.Random(random.nextLong())).mod(k256.n.subtract(BigInteger.ONE)).add(BigInteger.ONE)
            val message = random.nextBytes(i * 7 + 1)
            val keyPair = ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.K256, scalar(d))
            assertContentEquals(SoftwareEcReference.signK256(scalar(d), message), keyPair.sign(message), "iteration $i")
            assertContentEquals(SoftwareEcReference.compressedPublicKey(k256, d), keyPair.publicKey.compressedBytes)
        }
    }

    @Test
    fun `public key derivation matches generator multiples on both curves including edge scalars`() {
        for (curve in ATProtoCurve.entries) {
            val domain = EcDomain.forCurve(curve)
            val generatorEven = !domain.gy.testBit(0)
            val g = (if (generatorEven) "02" else "03") + domain.gx.toString(16).padStart(64, '0')
            val minusG = (if (generatorEven) "03" else "02") + domain.gx.toString(16).padStart(64, '0')
            val one = ATProtoCrypto.keyPairFromPrivateBytes(curve, scalar(BigInteger.ONE))
            assertEquals(g, hex.formatHex(one.publicKey.compressedBytes), "$curve d=1")
            val nMinusOne = ATProtoCrypto.keyPairFromPrivateBytes(curve, scalar(domain.n.subtract(BigInteger.ONE)))
            assertEquals(minusG, hex.formatHex(nMinusOne.publicKey.compressedBytes), "$curve d=n-1")

            val random = java.util.Random(curve.ordinal + 17L)
            val scalars = listOf(BigInteger.TWO, BigInteger.valueOf(3), domain.n.subtract(BigInteger.TWO), domain.halfN) +
                List(24) { BigInteger(256, random).mod(domain.n.subtract(BigInteger.ONE)).add(BigInteger.ONE) }
            for (d in scalars) {
                val keyPair = ATProtoCrypto.keyPairFromPrivateBytes(curve, scalar(d))
                assertContentEquals(SoftwareEcReference.compressedPublicKey(domain, d), keyPair.publicKey.compressedBytes, "$curve d=$d")
                val message = "derived-${d.toString(16)}".toByteArray()
                assertTrue(keyPair.publicKey.verify(message, keyPair.sign(message)), "$curve sign/verify d=$d")
            }
        }
    }

    @Test
    fun `P-256 known public key from RFC 6979 appendix A_2_5 private key`() {
        val d = BigInteger("C9AFA9D845BA75166B5C215767B1D6934E50C3DB36E89B127B8A622B120F6721", 16)
        val keyPair = ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.P256, scalar(d))
        // Ux = 60FED4BA...9FB6, Uy = 7903FE10...2299 (odd) per RFC 6979 A.2.5
        assertEquals(
            "0360fed4ba255a9d31c961eb74c6356d68c049b8923b61fa6ce669622e60f29fb6",
            hex.formatHex(keyPair.publicKey.compressedBytes),
        )
    }

    @Test
    fun `importing out-of-range or malformed private keys is rejected on both curves`() {
        for (curve in ATProtoCurve.entries) {
            val n = EcDomain.forCurve(curve).n
            val invalid = listOf(
                ByteArray(32),
                scalar(n),
                scalar(n.add(BigInteger.ONE)),
                ByteArray(32) { 0xFF.toByte() },
            )
            for (bytes in invalid) {
                assertFailsWith<IllegalArgumentException>("$curve ${hex.formatHex(bytes)}") {
                    ATProtoCrypto.keyPairFromPrivateBytes(curve, bytes)
                }
            }
            for (size in listOf(0, 1, 31, 33, 64)) {
                assertFailsWith<IllegalArgumentException>("$curve size $size") {
                    ATProtoCrypto.keyPairFromPrivateBytes(curve, ByteArray(size) { 1 })
                }
            }
        }
    }

    @Test
    fun `imported private key bytes are defensively copied`() {
        for (curve in ATProtoCurve.entries) {
            val bytes = scalar(BigInteger.valueOf(12345))
            val keyPair = ATProtoCrypto.keyPairFromPrivateBytes(curve, bytes)
            val before = keyPair.publicKey
            bytes.fill(0)
            assertContentEquals(scalar(BigInteger.valueOf(12345)), keyPair.privateKeyBytes)
            val message = "copy".toByteArray()
            assertTrue(before.verify(message, keyPair.sign(message)))
        }
    }

    @Test
    fun `generated key pairs round trip through import on both curves`() {
        for (curve in ATProtoCurve.entries) {
            repeat(8) {
                val generated = ATProtoCrypto.generateKeyPair(curve)
                val imported = ATProtoCrypto.keyPairFromPrivateBytes(curve, generated.privateKeyBytes)
                assertEquals(generated.publicKey, imported.publicKey)
                val message = "round-trip-$it".toByteArray()
                assertTrue(imported.publicKey.verify(message, generated.sign(message)))
            }
        }
    }
}
