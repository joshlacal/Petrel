package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.AtprotoDataValue as Value
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.repo.CommitDiffVerifier.Reason
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.NSID
import blue.catbird.petrel.core.types.RecordKey
import blue.catbird.petrel.core.types.TID
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** Commits whose firehose archive cannot be derived from "blocks new since the last revision" alone. */
class CommitDiffEdgeCasesTest {
    private val did = DID.parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz")
    private val signer = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
    private val posts = NSID.parse("app.bsky.feed.post")
    private val revisions = listOf("3mzywjbhlki2w", "3mzywjbhlki2x", "3mzywjbhlki2y", "3mzywjbhlki2z").map(TID::parse)

    private fun post(text: String) = Value.Map(mapOf("\$type" to Value.Text(posts.value), "text" to Value.Text(text)))
    private fun key(name: String) = RecordKey.parse(name)

    private fun verify(result: RepositoryCommit, prevData: blue.catbird.petrel.core.cbor.CidV1? = result.prevData) =
        CommitDiffVerifier.verifyCar(result.firehoseCar, result.ops, prevData, did, signer.toDidKey())

    @Test
    fun `a create that reuses existing record content carries its record block`() {
        val writer = RepositoryWriter(did)
        val original = writer.put(posts, key("3mzywjbhlki2a"), post("same words"))
        writer.commitWithDiff(revisions[0], signer)

        val copy = writer.put(posts, key("3mzywjbhlki2b"), post("same words"))
        assertEquals(original, copy)
        val result = writer.commitWithDiff(revisions[1], signer)

        assertEquals(listOf(RepoOp.Action.CREATE), result.ops.map { it.action })
        assertTrue(copy in CarRepo.readCar(result.firehoseCar).blocks, "firehose CAR holds the created record")
        assertFalse(copy in CarRepo.readCar(result.diffCar).blocks, "diff CAR stays limited to new blocks")
        verify(result)
    }

    @Test
    fun `an update to content another record already holds carries its record block`() {
        val writer = RepositoryWriter(did)
        val shared = writer.put(posts, key("3mzywjbhlki2a"), post("shared"))
        writer.put(posts, key("3mzywjbhlki2b"), post("different"))
        writer.commitWithDiff(revisions[0], signer)

        writer.put(posts, key("3mzywjbhlki2b"), post("shared"))
        val result = writer.commitWithDiff(revisions[1], signer)

        assertEquals(listOf(RepoOp.Action.UPDATE), result.ops.map { it.action })
        assertTrue(shared in CarRepo.readCar(result.firehoseCar).blocks)
        verify(result)
    }

    @Test
    fun `a commit without record changes verifies against the unchanged root`() {
        val writer = RepositoryWriter(did)
        writer.put(posts, key("3mzywjbhlki2a"), post("first"))
        val first = writer.commitWithDiff(revisions[0], signer)

        val unchanged = writer.commitWithDiff(revisions[1], signer)
        assertTrue(unchanged.ops.isEmpty())
        assertEquals(first.dataCid, unchanged.prevData)
        assertEquals(first.dataCid, unchanged.dataCid)
        assertEquals(revisions[1], verify(unchanged).commit.rev)

        // No ops means the tree did not change, so any other previous root is a lie.
        val other = RepositoryWriter(did).also { it.put(posts, key("3mzywjbhlki2c"), post("other")) }
            .commitWithDiff(revisions[2], signer).dataCid
        assertEquals(
            Reason.PREV_DATA_MISMATCH,
            assertFailsWith<CommitDiffVerifier.CommitVerificationException> { verify(unchanged, prevData = other) }.reason,
        )
        assertEquals(
            Reason.PREV_DATA_MISMATCH,
            assertFailsWith<CommitDiffVerifier.CommitVerificationException> { verify(unchanged, prevData = null) }.reason,
        )
    }

    @Test
    fun `an empty repository can commit twice without changes`() {
        val writer = RepositoryWriter(did)
        verify(writer.commitWithDiff(revisions[0], signer))
        val again = writer.commitWithDiff(revisions[1], signer)
        assertEquals(Mst.emptyRootCid, again.dataCid)
        verify(again)
    }

    @Test
    fun `rejects commits exceeding 200 ops and deduplicates record hash verification`() {
        val writer = RepositoryWriter(did)
        val sharedRecord = post("shared payload " + "x".repeat(4096))
        for (i in 0 until 201) {
            writer.put(posts, key("rk-$i"), sharedRecord)
        }
        val oversized = writer.commitWithDiff(revisions[0], signer)
        assertEquals(201, oversized.ops.size)
        assertEquals(
            Reason.INVALID_OPS,
            assertFailsWith<CommitDiffVerifier.CommitVerificationException> { verify(oversized) }.reason,
        )

        val boundedWriter = RepositoryWriter(did)
        var sharedCid: blue.catbird.petrel.core.cbor.CidV1? = null
        for (i in 0 until 200) {
            sharedCid = boundedWriter.put(posts, key("rk-$i"), sharedRecord)
        }
        val maxValid = boundedWriter.commitWithDiff(revisions[1], signer)
        assertEquals(200, maxValid.ops.size)
        verify(maxValid)

        val archive = CarRepo.readCar(maxValid.firehoseCar, verifyBlockHashes = true)
        assertEquals(
            200,
            CommitDiffVerifier.verify(
                archive.blocks,
                archive.rootCid,
                maxValid.ops,
                maxValid.prevData,
                did,
                signer.toDidKey(),
            ).ops.size,
        )

        // Direct verify(blocksPreverified = false) still catches a corrupted record block.
        val corruptedBlocks = archive.blocks.toMutableMap()
        val targetCid = sharedCid!!
        val badBytes = corruptedBlocks[targetCid]!!.copyOf().also { it[it.lastIndex] = (it.last().toInt() xor 0xFF).toByte() }
        corruptedBlocks[targetCid] = badBytes
        assertEquals(
            Reason.INVALID_CAR,
            assertFailsWith<CommitDiffVerifier.CommitVerificationException> {
                CommitDiffVerifier.verify(
                    corruptedBlocks,
                    archive.rootCid,
                    maxValid.ops,
                    maxValid.prevData,
                    did,
                    signer.toDidKey(),
                )
            }.reason,
        )
    }
}
