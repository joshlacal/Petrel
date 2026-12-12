package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.AtprotoDataValue as Value
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.cbor.DagCbor
import blue.catbird.petrel.core.cbor.DagCborException
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.types.DID
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

class BlobAndCommitLimitsTest {
    private fun blob(size: Long, extra: Map<String, Value> = emptyMap()) = mapOf<String, Value>(
        "\$type" to Value.Text("blob"),
        "ref" to Value.Link(CidV1.forRaw(byteArrayOf(1, 2, 3))),
        "mimeType" to Value.Text("image/png"),
        "size" to Value.Integer(size),
    ) + extra

    @Test
    fun blobSizeMustBePositiveAndNoExtraFields() {
        DagCbor.validateTypedObjectMap(blob(1))
        assertFailsWith<DagCborException> { DagCbor.validateTypedObjectMap(blob(0)) }
        assertFailsWith<DagCborException> { DagCbor.validateTypedObjectMap(blob(1, mapOf("cid" to Value.Text("x")))) }
        assertFailsWith<DagCborException> { DagCbor.validateTypedObjectMap(blob(1, mapOf("extra" to Value.Integer(1)))) }
    }

    @Test
    fun commitBlocksOverTwoMiBAreRejected() {
        val key = ATProtoCrypto.generateKeyPair(blue.catbird.petrel.core.crypto.ATProtoCurve.P256)
        val ex = assertFailsWith<CommitDiffVerifier.CommitVerificationException> {
            CommitDiffVerifier.verifyCar(ByteArray(2 * 1024 * 1024 + 1), emptyList(), null, DID.parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz"), key.toDidKey())
        }
        assertEquals(CommitDiffVerifier.Reason.INVALID_CAR, ex.reason)
    }
}
