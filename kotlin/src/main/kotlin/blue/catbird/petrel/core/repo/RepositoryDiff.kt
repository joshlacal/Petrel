package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.AtprotoDataValue as Value
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.cbor.DagCbor
import blue.catbird.petrel.core.types.TID
import java.io.ByteArrayOutputStream

/** One record change in a commit, as carried by a sync 1.1 `#commit` event (`repoOp`). */
data class RepoOp(
    val action: Action,
    /** `collection/rkey`. */
    val path: String,
    /** New record CID; null for deletes. */
    val cid: CidV1?,
    /** Record CID before the commit; null for creates. */
    val prev: CidV1?,
) {
    enum class Action(val wire: String) { CREATE("create"), UPDATE("update"), DELETE("delete") }

    init {
        when (action) {
            Action.CREATE -> require(cid != null && prev == null) { "create needs cid and no prev" }
            Action.UPDATE -> require(cid != null && prev != null && cid != prev) { "update needs distinct cid and prev" }
            Action.DELETE -> require(cid == null && prev != null) { "delete needs prev and no cid" }
        }
    }
}

/**
 * Result of [RepositoryWriter.commitWithDiff].
 *
 * - [car]: complete snapshot (`com.atproto.sync.getRepo` shape), byte-identical to [RepositoryWriter.commit].
 * - [diffCar]: only blocks new since the previous revision: commit, new MST nodes, new record blocks.
 * - [proofBlocks]: covering-proof MST nodes for every op path in the new tree; with [prevData] they let
 *   a consumer invert the ops (sync 1.1 inductive verification).
 * - [firehoseCar]: the `blocks` field of a sync 1.1 `#commit` event: [diffCar], [proofBlocks], and the
 *   record block of every create and update, including one whose content an earlier revision stored.
 * - [prevData]: MST root of the previous revision; null for the writer's first commit of a new repository.
 */
class RepositoryCommit(
    val commitCid: CidV1,
    val revision: TID,
    val dataCid: CidV1,
    val prevData: CidV1?,
    val ops: List<RepoOp>,
    val car: ByteArray,
    val diffCar: ByteArray,
    val proofBlocks: Map<CidV1, ByteArray>,
    val firehoseCar: ByteArray,
)

internal object RepositoryDiff {
    /** Ops turning [before] into [after], in path order. */
    fun ops(before: Map<String, CidV1>, after: Map<String, CidV1>): List<RepoOp> {
        val paths = java.util.TreeSet<String>().apply { addAll(before.keys); addAll(after.keys) }
        return paths.mapNotNull { path ->
            val old = before[path]
            val new = after[path]
            when {
                old == null -> RepoOp(RepoOp.Action.CREATE, path, new, null)
                new == null -> RepoOp(RepoOp.Action.DELETE, path, null, old)
                old != new -> RepoOp(RepoOp.Action.UPDATE, path, new, old)
                else -> null
            }
        }
    }
}

/** Writes CARv1 archives with a single root. */
internal object CarWriter {
    fun write(root: CidV1, blocks: Map<CidV1, ByteArray>): ByteArray {
        val header = DagCbor.encode(Value.Map(mapOf(
            "roots" to Value.Array(listOf(Value.Link(root))),
            "version" to Value.Integer(1),
        )))
        val out = ByteArrayOutputStream()
        out.writeVarint(header.size)
        out.write(header)
        for ((id, bytes) in blocks) {
            val prefix = id.internalBytes()
            out.writeVarint(prefix.size + bytes.size)
            out.write(prefix)
            out.write(bytes)
        }
        return out.toByteArray()
    }

    private fun ByteArrayOutputStream.writeVarint(length: Int) {
        var remaining = length
        while (remaining >= 128) {
            write((remaining and 127) or 128)
            remaining = remaining ushr 7
        }
        write(remaining)
    }
}
