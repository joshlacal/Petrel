package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.CidV1

/**
 * Immutable Merkle Search Tree over a block set that may be incomplete (a record proof, a commit
 * diff). Nodes load on demand and are checked as they load: hash, encoding, canonical prefix
 * compression, key order and range, key layer, and no empty non-root nodes.
 *
 * Reads distinguish "proven absent" (`lookup` returns [Lookup.Absent]) from "not provable with
 * these blocks" ([MstBlockMissingException]). Edits return a new tree and only load the nodes
 * they touch, which is what sync 1.1 inductive commit verification relies on.
 */
class Mst private constructor(internal val root: MstNode) {

    sealed interface Lookup {
        data class Found(val cid: CidV1) : Lookup
        data object Absent : Lookup
    }

    val rootCid: CidV1 get() = root.cid()

    /** [Lookup.Absent] only when the blocks prove absence; throws [MstBlockMissingException] otherwise. */
    fun lookup(key: String): Lookup {
        MstKeys.requireValid(key)
        return root.lookup(key)?.let { Lookup.Found(it) } ?: Lookup.Absent
    }

    fun get(key: String): CidV1? = (lookup(key) as? Lookup.Found)?.cid

    /** Adds [key]; throws [MstKeyException] if it is already present. */
    fun add(key: String, value: CidV1): Mst {
        MstKeys.requireValid(key)
        return Mst(root.add(key, value, CarRepo.keyHeight(key)))
    }

    /** Replaces the value at [key]; throws [MstKeyException] if it is absent. */
    fun update(key: String, value: CidV1): Mst {
        MstKeys.requireValid(key)
        return Mst(root.update(key, value))
    }

    /** Removes [key]; throws [MstKeyException] if it is absent. */
    fun delete(key: String): Mst {
        MstKeys.requireValid(key)
        val trimmed = root.delete(key).trimTop()
        return if (trimmed.entries().isEmpty()) empty() else Mst(trimmed)
    }

    /** Every entry in key order. Throws [MstBlockMissingException] on an incomplete block set. */
    fun entries(): List<CarRepo.MstRecordEntry> = ArrayList<CarRepo.MstRecordEntry>().also { root.walk(it) }

    /** Every node block of the tree (requires a complete block set). */
    fun nodeBlocks(): Map<CidV1, ByteArray> = LinkedHashMap<CidV1, ByteArray>().also { root.collectBlocks(it, false) }

    /** Node blocks created by edits since this tree was loaded (the MST part of a commit diff). */
    fun newNodeBlocks(): Map<CidV1, ByteArray> = LinkedHashMap<CidV1, ByteArray>().also { root.collectBlocks(it, true) }

    /**
     * The node blocks on the path to [key]: enough to prove its presence or absence
     * (reference `cidsForPath`, used by `com.atproto.sync.getRecord`).
     */
    fun pathProof(key: String): Map<CidV1, ByteArray> {
        MstKeys.requireValid(key)
        return LinkedHashMap<CidV1, ByteArray>().also { root.pathProof(key, it) }
    }

    /**
     * The node blocks that prove [key]'s presence or absence and let a verifier re-add or remove it
     * (path to the key plus the paths to its neighbours), as the reference `getCoveringProof`.
     */
    fun coveringProof(key: String): Map<CidV1, ByteArray> {
        MstKeys.requireValid(key)
        val out = LinkedHashMap<CidV1, ByteArray>()
        root.proofForKey(key, out)
        root.proofForLeftSib(key, out)
        root.proofForRightSib(key, out)
        return out
    }

    companion object {
        private val EMPTY_ROOT: CidV1 = MstNode.create(0, emptyList()).cid()

        /** CID of the empty tree's root node. */
        val emptyRootCid: CidV1 get() = EMPTY_ROOT

        fun empty(): Mst = Mst(MstNode.create(0, emptyList()))

        /** Opens the tree rooted at [rootCid]; the root node must be in [blocks]. */
        fun load(rootCid: CidV1, blocks: Map<CidV1, ByteArray>): Mst = Mst(MstNode.root(blocks, rootCid))
    }
}
