package blue.catbird.petrel.core.crypto

import java.math.BigInteger
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertContains
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

/**
 * Private secp256k1 operations must run in libsecp256k1. When the native library cannot
 * load, they fail with a typed error naming the missing artifact instead of falling back
 * to software arithmetic, while public-key verification keeps working in pure JVM code.
 */
class NativeSecp256k1RequirementTest {
    private val message = "native-only".toByteArray()

    @AfterTest
    fun restoreNativeLoader() {
        Secp256k1Native.resetLoaderForTesting()
    }

    private fun simulateMissingNatives(failure: Throwable) {
        Secp256k1Native.replaceLoaderForTesting { throw failure }
    }

    private fun assertNamesArtifacts(error: NativeSecp256k1UnavailableException) {
        val text = error.message.orEmpty()
        assertContains(text, "fr.acinq.secp256k1:secp256k1-kmp-jni-jvm-{linux,darwin,mingw}")
        assertContains(text, "fr.acinq.secp256k1:secp256k1-kmp-jni-android")
    }

    @Test
    fun `K-256 private operations fail with a typed error and never fall back to software`() {
        val keyPair = ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.K256, ATProtoCrypto.unsignedBigIntTo32Bytes(BigInteger.TEN))
        val signature = keyPair.sign(message)

        for (failure in listOf(IllegalStateException("Could not load native Secp256k1 JNI library"), UnsatisfiedLinkError("no secp256k1-jni"))) {
            simulateMissingNatives(failure)
            assertNamesArtifacts(assertFailsWith<NativeSecp256k1UnavailableException> { keyPair.sign(message) })
            assertNamesArtifacts(
                assertFailsWith<NativeSecp256k1UnavailableException> {
                    ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.K256, ATProtoCrypto.unsignedBigIntTo32Bytes(BigInteger.TWO))
                },
            )
            assertNamesArtifacts(assertFailsWith<NativeSecp256k1UnavailableException> { ATProtoCrypto.generateKeyPair(ATProtoCurve.K256) })

            // Verification and key decoding use only public inputs and stay pure JVM.
            assertTrue(keyPair.publicKey.verify(message, signature))
            assertTrue(ATProtoCrypto.verify(keyPair.toDidKey(), message, signature))
            assertTrue(ATProtoCrypto.decodeDidKey(keyPair.toDidKey()) == keyPair.publicKey)

            // P-256 private operations go through the JVM provider and are unaffected.
            val p256 = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
            val imported = ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.P256, p256.privateKeyBytes)
            assertTrue(imported.publicKey == p256.publicKey)
            assertTrue(p256.publicKey.verify(message, imported.sign(message)))
        }

        Secp256k1Native.resetLoaderForTesting()
        assertTrue(keyPair.publicKey.verify(message, keyPair.sign(message)))
    }
}
