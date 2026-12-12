package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.types.DID

/**
 * Consumer-side check of a sync 1.1 commit (`#commit` event): takes plain values, so a firehose
 * adapter maps its event fields onto [verify] / [verifyCar].
 *
 * Checks, in order: the commit block (hash, v3 shape), DID, signature, that every op agrees with
 * the new tree (creates/updates present with their CID and record block, deletes proven absent),
 * then inverts every op on the partial new tree and requires the result to be [prevData]'s root.
 * The inversion only succeeds if the blocks cover every touched path, and it only lands on
 * prevData if the ops describe the whole change, so unlisted or misreported edits are rejected.
 */
object CommitDiffVerifier {
    const val MAX_COMMIT_OPS = 200

    /** Firehose `#commit` `blocks` cap: 2 MiB (draft-holmgren-at-repository-04). Single record blocks cap at 1 MiB in [CarRepo]. */
    const val MAX_COMMIT_BLOCKS_BYTES = 2 * 1024 * 1024

    enum class Reason { INVALID_CAR, INVALID_COMMIT, DID_MISMATCH, BAD_SIGNATURE, INVALID_OPS, OP_MISMATCH, MISSING_BLOCK, INVALID_MST, PREV_DATA_MISMATCH }

    class CommitVerificationException(val reason: Reason, message: String, cause: Throwable? = null) :
        IllegalArgumentException("$reason: $message", cause)

    data class VerifiedCommit(val commit: CarRepo.RepoCommit, val ops: List<RepoOp>)

    /** [car] is the event's `blocks` CAR; its root must be the commit. */
    fun verifyCar(car: ByteArray, ops: List<RepoOp>, prevData: CidV1?, expectedDid: DID, signingKey: String): VerifiedCommit {
        if (car.size > MAX_COMMIT_BLOCKS_BYTES) {
            fail(Reason.INVALID_CAR, "#commit blocks are ${car.size} bytes, exceeding limit of $MAX_COMMIT_BLOCKS_BYTES")
        }
        val archive = try {
            CarRepo.readCar(car, verifyBlockHashes = true)
        } catch (e: IllegalArgumentException) {
            throw CommitVerificationException(Reason.INVALID_CAR, e.message ?: "unreadable CAR", e)
        }
        return verify(archive.blocks, archive.rootCid, ops, prevData, expectedDid, signingKey, blocksPreverified = true)
    }

    /**
     * [prevData] null means the previous tree was empty (a repository's first commit); a sync 1.0
     * event without `prevData` therefore fails unless it really starts from an empty repository.
     * [blocks] are hash-checked here when they did not come from [CarRepo.readCar] ([blocksPreverified] = false).
     */
    @JvmOverloads
    fun verify(
        blocks: Map<CidV1, ByteArray>,
        commitCid: CidV1,
        ops: List<RepoOp>,
        prevData: CidV1?,
        expectedDid: DID,
        signingKey: String,
        blocksPreverified: Boolean = false,
    ): VerifiedCommit {
        val commitBytes = blocks[commitCid] ?: fail(Reason.MISSING_BLOCK, "commit block $commitCid")
        val commit = try {
            CarRepo.parseCommit(commitCid, commitBytes)
        } catch (e: IllegalArgumentException) {
            throw CommitVerificationException(Reason.INVALID_COMMIT, e.message ?: "invalid commit", e)
        }
        if (commit.did != expectedDid) fail(Reason.DID_MISMATCH, "commit is for ${commit.did}, expected $expectedDid")
        val signed = try {
            commit.verifySignature(signingKey)
        } catch (e: IllegalArgumentException) {
            throw CommitVerificationException(Reason.BAD_SIGNATURE, "unusable signing key: ${e.message}", e)
        }
        if (!signed) fail(Reason.BAD_SIGNATURE, "commit signature does not verify")
        if (ops.size > MAX_COMMIT_OPS) fail(Reason.INVALID_OPS, "commit has ${ops.size} ops, exceeding limit of $MAX_COMMIT_OPS")
        if (ops.map { it.path }.toSet().size != ops.size) fail(Reason.INVALID_OPS, "duplicate op paths")
        if (!ops.all { MstKeys.isValid(it.path) }) fail(Reason.INVALID_OPS, "invalid op path")

        val expectedPrevious = prevData ?: Mst.emptyRootCid
        if (ops.isEmpty()) {
            // A commit may change only its revision and signature. Nothing is inverted, so the
            // signed root must be the previous root, and no tree block is needed to show it.
            if (commit.dataCid != expectedPrevious) {
                fail(Reason.PREV_DATA_MISMATCH, "commit has no ops but its root ${commit.dataCid} differs from prevData $expectedPrevious")
            }
            return VerifiedCommit(commit, ops)
        }

        mstStep {
            val after = Mst.load(commit.dataCid, blocks)
            val verifiedCids = if (blocksPreverified) null else HashSet<CidV1>()
            for (op in ops) {
                val found = after.get(op.path)
                if (found != op.cid) fail(Reason.OP_MISMATCH, "${op.action.wire} ${op.path}: tree holds $found, op says ${op.cid}")
                op.cid?.let { cid ->
                    val record = blocks[cid] ?: fail(Reason.MISSING_BLOCK, "record block $cid for ${op.path}")
                    if (verifiedCids != null && verifiedCids.add(cid) && !cid.matchesContent(record)) {
                        fail(Reason.INVALID_CAR, "record block does not hash to $cid")
                    }
                }
            }
            var before = after
            for (op in ops) {
                before = when (op.action) {
                    RepoOp.Action.CREATE -> before.delete(op.path)
                    RepoOp.Action.UPDATE -> before.update(op.path, op.prev!!)
                    RepoOp.Action.DELETE -> before.add(op.path, op.prev!!)
                }
            }
            if (before.rootCid != expectedPrevious) {
                fail(Reason.PREV_DATA_MISMATCH, "inverting the ops gives ${before.rootCid}, prevData is $expectedPrevious")
            }
        }
        return VerifiedCommit(commit, ops)
    }

    private inline fun mstStep(block: () -> Unit) {
        try {
            block()
        } catch (e: MstBlockMissingException) {
            throw CommitVerificationException(Reason.MISSING_BLOCK, e.message ?: "missing block", e)
        } catch (e: MstKeyException) {
            throw CommitVerificationException(Reason.OP_MISMATCH, e.message ?: "op does not apply", e)
        } catch (e: MstStructureException) {
            throw CommitVerificationException(Reason.INVALID_MST, e.message ?: "invalid MST", e)
        }
    }

    private fun fail(reason: Reason, message: String): Nothing = throw CommitVerificationException(reason, message)
}
