package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.core.cbor.AtprotoDataValue as Value
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.repo.CommitDiffVerifier.CommitVerificationException
import blue.catbird.petrel.core.repo.CommitDiffVerifier.Reason
import blue.catbird.petrel.core.repo.RepositoryCommit
import blue.catbird.petrel.core.repo.RepositoryWriter
import blue.catbird.petrel.core.types.ATProtocolDate
import blue.catbird.petrel.core.types.Bytes
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.NSID
import blue.catbird.petrel.core.types.RecordKey
import blue.catbird.petrel.core.types.TID
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposCommit
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposRepoOp
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

/** `#commit` events built from the repository writer's own diffs, verified through the adapter. */
class FirehoseCommitVerificationTest {
    private val did = DID.parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz")
    private val collection = NSID.parse("app.bsky.feed.post")

    private fun post(text: String) = Value.Map(
        mapOf("\$type" to Value.Text(collection.value), "text" to Value.Text(text)),
    )

    private fun link(cid: CidV1?): JsonElement? =
        cid?.let { JsonObject(mapOf("\$link" to JsonPrimitive(it.toString()))) }

    private fun event(commit: RepositoryCommit, seq: Long) = ComAtprotoSyncSubscribeReposCommit(
        seq = seq,
        rebase = false,
        tooBig = false,
        repo = did,
        commit = link(commit.commitCid)!!,
        rev = commit.revision.value,
        since = null,
        blocks = Bytes(commit.firehoseCar),
        ops = commit.ops.map {
            ComAtprotoSyncSubscribeReposRepoOp(action = it.action.wire, path = it.path, cid = link(it.cid), prev = link(it.prev))
        },
        blobs = emptyList(),
        prevData = link(commit.prevData),
        time = ATProtocolDate("2026-12-01T00:00:00.000Z"),
    )

    /** A first commit creating two posts, then one that updates, deletes and creates. */
    private fun twoCommits(signer: ATProtoCrypto.KeyPair): Pair<ComAtprotoSyncSubscribeReposCommit, ComAtprotoSyncSubscribeReposCommit> {
        val writer = RepositoryWriter(did)
        writer.put(collection, RecordKey.parse("3mzywjbhlki2a"), post("first"))
        writer.put(collection, RecordKey.parse("3mzywjbhlki2b"), post("second"))
        val genesis = writer.commitWithDiff(TID.parse("3mzywjbhlki2y"), signer)
        writer.put(collection, RecordKey.parse("3mzywjbhlki2a"), post("first, edited"))
        writer.delete(collection, RecordKey.parse("3mzywjbhlki2b"))
        writer.put(collection, RecordKey.parse("3mzywjbhlki2c"), post("third"))
        val next = writer.commitWithDiff(TID.parse("3mzywjbhlki2z"), signer)
        return event(genesis, 1) to event(next, 2)
    }

    private fun assertRejected(reason: Reason, event: ComAtprotoSyncSubscribeReposCommit, key: String) {
        assertEquals(reason, assertFailsWith<CommitVerificationException> { event.verify(key) }.reason)
    }

    @Test
    fun verifiesWriterCommitsOnBothCurves() {
        for (curve in ATProtoCurve.entries) {
            val signer = ATProtoCrypto.generateKeyPair(curve)
            val (genesis, next) = twoCommits(signer)
            assertEquals(2, genesis.verify(signer.toDidKey()).ops.size)
            val verified = next.verify(signer.toDidKey())
            assertEquals(setOf("create", "update", "delete"), verified.ops.map { it.action.wire }.toSet())
            assertEquals(next.rev, verified.commit.rev.value)
        }
    }

    @Test
    fun rejectsEventsThatDisagreeWithTheSignedCommit() {
        val signer = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val key = signer.toDidKey()
        val (genesis, next) = twoCommits(signer)

        assertRejected(Reason.BAD_SIGNATURE, next, ATProtoCrypto.generateKeyPair(ATProtoCurve.P256).toDidKey())
        assertRejected(Reason.DID_MISMATCH, next.copy(repo = DID.parse("did:plc:44ybard66vv44zksje25o7dz")), key)
        assertRejected(Reason.INVALID_COMMIT, next.copy(rev = genesis.rev), key)
        assertRejected(Reason.INVALID_COMMIT, next.copy(commit = genesis.commit), key)
        assertRejected(Reason.PREV_DATA_MISMATCH, next.copy(prevData = null), key)
        // tooBig is advisory: consumers ignore its value, so the event still verifies on its blocks.
        next.copy(tooBig = true).verify(key)
    }

    @Test
    fun rejectsTamperedOps() {
        val signer = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val key = signer.toDidKey()
        val (_, next) = twoCommits(signer)
        val update = next.ops.first { it.action == "update" }
        fun withOp(replacement: ComAtprotoSyncSubscribeReposRepoOp) =
            next.copy(ops = next.ops.map { if (it.path == update.path) replacement else it })

        assertFailsWith<CommitVerificationException> { next.copy(ops = next.ops.drop(1)).verify(key) }
        assertRejected(Reason.INVALID_OPS, withOp(update.copy(action = "rename")), key)
        assertRejected(Reason.INVALID_OPS, withOp(update.copy(cid = JsonPrimitive("not a link"))), key)
        assertRejected(Reason.INVALID_OPS, withOp(update.copy(prev = null)), key)
        assertRejected(Reason.OP_MISMATCH, withOp(update.copy(cid = update.prev, prev = update.cid)), key)
    }
}
