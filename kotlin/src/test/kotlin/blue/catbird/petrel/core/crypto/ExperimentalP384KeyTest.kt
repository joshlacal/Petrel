package blue.catbird.petrel.core.crypto

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

@OptIn(ExperimentalPetrelPqc::class)
class ExperimentalP384KeyTest {
    @Test
    fun didKeyAndStrictLowSRoundTrip() {
        val (sk, pk) = ExperimentalP384Key.generateKeyPair()
        val didKey = ExperimentalP384Key.toDidKey(pk)
        assertTrue(didKey.startsWith("did:key:z"))

        val decoded = ExperimentalP384Key.fromDidKey(didKey)
        assertEquals(didKey, ExperimentalP384Key.toDidKey(decoded))

        val msg = "p384-kotlin-test".toByteArray(Charsets.UTF_8)
        val sig = ExperimentalP384Key.signLowS(sk, msg)
        assertEquals(96, sig.size)
        assertTrue(ExperimentalP384Key.verifyStrict(decoded, msg, sig))
        assertFalse(ExperimentalP384Key.verifyStrict(decoded, "wrong".toByteArray(Charsets.UTF_8), sig))
    }
}
