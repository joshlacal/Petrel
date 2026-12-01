package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.AtprotoDataValue as Value
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.cbor.DagCbor

internal sealed interface MstEntry

internal data class MstLeaf(val key: String, val value: CidV1) : MstEntry

internal class MstSubtree(val node: MstNode) : MstEntry

/**
 * One copy-on-write MST node. A node read from a block set loads lazily, so an edit touches only
 * the nodes on its path; a node made by an edit is "fresh" and serialized on demand.
 * Entries alternate: an optional subtree, then leaf, optional subtree, leaf, ... (reference layout).
 */
internal class MstNode private constructor(
    private val source: Map<CidV1, ByteArray>?,
    layer: Int,
    private var loaded: List<MstEntry>?,
    private var pointer: CidV1?,
    private var serialized: ByteArray?,
    private val isRoot: Boolean,
    private val lowerBound: String?,
    private val upperBound: String?,
) {
    var layer: Int = layer
        private set

    val isFresh: Boolean get() = source == null

    fun entries(): List<MstEntry> = loaded ?: load().also { loaded = it }

    fun cid(): CidV1 = pointer ?: CidV1.forDagCbor(bytes()).also { pointer = it }

    fun bytes(): ByteArray {
        serialized?.let { return it }
        val bytes = if (source != null) {
            source[pointer!!] ?: throw MstBlockMissingException(pointer!!)
        } else {
            encode(entries())
        }
        serialized = bytes
        return bytes
    }

    private fun load(): List<MstEntry> {
        val cid = pointer!!
        val bytes = source!![cid] ?: throw MstBlockMissingException(cid)
        if (!cid.matchesContent(bytes)) throw MstStructureException("MST node bytes do not hash to $cid")
        val (left, raw) = try {
            CarRepo.decodeMstNode(bytes)
        } catch (e: MstException) {
            throw e
        } catch (e: IllegalArgumentException) {
            throw MstStructureException("Invalid MST node $cid: ${e.message}")
        }
        if (layer == UNKNOWN_LAYER) {
            layer = when {
                raw.isNotEmpty() -> CarRepo.keyHeight(raw[0].fullKeyBytes)
                left == null -> 0
                else -> throw MstStructureException("Non-canonical MST root $cid: no leaves above a single subtree")
            }
        }
        if (layer > MAX_LAYER) throw MstStructureException("MST layer $layer exceeds $MAX_LAYER")
        if (!isRoot && raw.isEmpty() && left == null) throw MstStructureException("Empty non-root MST node $cid")
        val entries = ArrayList<MstEntry>(raw.size * 2 + 1)
        var lower = lowerBound
        fun child(childCid: CidV1, upper: String?): MstSubtree {
            if (layer == 0) throw MstStructureException("MST node $cid at layer 0 has a subtree")
            return MstSubtree(MstNode(source, layer - 1, null, childCid, null, false, lower, upper))
        }
        if (left != null) entries.add(child(left, raw.firstOrNull()?.keyString ?: upperBound))
        for ((index, entry) in raw.withIndex()) {
            val key = entry.keyString
            MstKeys.requireValid(key)
            if (CarRepo.keyHeight(entry.fullKeyBytes) != layer) {
                throw MstStructureException("MST key $key does not belong on layer $layer")
            }
            if ((lowerBound != null && key <= lowerBound) || (upperBound != null && key >= upperBound)) {
                throw MstStructureException("MST key $key is outside its subtree's key range")
            }
            entries.add(MstLeaf(key, entry.valueCid))
            lower = key
            entry.rightSubtree?.let { entries.add(child(it, raw.getOrNull(index + 1)?.keyString ?: upperBound)) }
        }
        return entries
    }

    private fun fresh(entries: List<MstEntry>, layer: Int = this.layer) = create(layer, entries)

    fun findGteLeafIndex(key: String): Int {
        val e = entries()
        for (i in e.indices) {
            val entry = e[i]
            if (entry is MstLeaf && entry.key >= key) return i
        }
        return e.size
    }

    fun lookup(key: String): CidV1? {
        val e = entries()
        val index = findGteLeafIndex(key)
        val found = e.getOrNull(index)
        if (found is MstLeaf && found.key == key) return found.value
        val prev = e.getOrNull(index - 1)
        return if (prev is MstSubtree) prev.node.lookup(key) else null
    }

    fun add(key: String, value: CidV1, keyLayer: Int): MstNode {
        val e = entries()
        val leaf = MstLeaf(key, value)
        when {
            keyLayer == layer -> {
                val index = findGteLeafIndex(key)
                val found = e.getOrNull(index)
                if (found is MstLeaf && found.key == key) throw MstKeyException("MST key already present: $key")
                val prev = e.getOrNull(index - 1)
                if (prev !is MstSubtree) return fresh(e.splice(index, 0, listOf(leaf)))
                val (left, right) = prev.node.splitAround(key)
                return fresh(e.splice(index - 1, 1, listOfNotNull(left?.let(::MstSubtree), leaf, right?.let(::MstSubtree))))
            }
            keyLayer < layer -> {
                val index = findGteLeafIndex(key)
                val prev = e.getOrNull(index - 1)
                if (prev is MstSubtree) {
                    return fresh(e.splice(index - 1, 1, listOf(MstSubtree(prev.node.add(key, value, keyLayer)))))
                }
                val child = create(layer - 1, emptyList()).add(key, value, keyLayer)
                return fresh(e.splice(index, 0, listOf(MstSubtree(child))))
            }
            else -> {
                var (left, right) = splitAround(key)
                for (i in 1 until keyLayer - layer) {
                    left = left?.let { create(it.layer + 1, listOf(MstSubtree(it))) }
                    right = right?.let { create(it.layer + 1, listOf(MstSubtree(it))) }
                }
                return create(keyLayer, listOfNotNull(left?.let(::MstSubtree), leaf, right?.let(::MstSubtree)))
            }
        }
    }

    fun update(key: String, value: CidV1): MstNode {
        val e = entries()
        val index = findGteLeafIndex(key)
        val found = e.getOrNull(index)
        if (found is MstLeaf && found.key == key) return fresh(e.splice(index, 1, listOf(MstLeaf(key, value))))
        val prev = e.getOrNull(index - 1) as? MstSubtree ?: throw MstKeyException("MST key not present: $key")
        return fresh(e.splice(index - 1, 1, listOf(MstSubtree(prev.node.update(key, value)))))
    }

    fun splitAround(key: String): Pair<MstNode?, MstNode?> {
        val e = entries()
        val index = findGteLeafIndex(key)
        val left = e.subList(0, index).toMutableList()
        val right = e.subList(index, e.size).toMutableList()
        val last = left.lastOrNull()
        if (last is MstSubtree) {
            left.removeAt(left.size - 1)
            val (splitLeft, splitRight) = last.node.splitAround(key)
            splitLeft?.let { left.add(MstSubtree(it)) }
            splitRight?.let { right.add(0, MstSubtree(it)) }
        }
        return left.takeIf { it.isNotEmpty() }?.let { fresh(it) } to right.takeIf { it.isNotEmpty() }?.let { fresh(it) }
    }

    fun delete(key: String): MstNode {
        val e = entries()
        val index = findGteLeafIndex(key)
        val found = e.getOrNull(index)
        if (found is MstLeaf && found.key == key) {
            val prev = e.getOrNull(index - 1)
            val next = e.getOrNull(index + 1)
            if (prev is MstSubtree && next is MstSubtree) {
                return fresh(e.splice(index - 1, 3, listOf(MstSubtree(prev.node.appendMerge(next.node)))))
            }
            return fresh(e.splice(index, 1, emptyList()))
        }
        val prev = e.getOrNull(index - 1) as? MstSubtree ?: throw MstKeyException("MST key not present: $key")
        val sub = prev.node.delete(key)
        return if (sub.entries().isEmpty()) fresh(e.splice(index - 1, 1, emptyList()))
        else fresh(e.splice(index - 1, 1, listOf(MstSubtree(sub))))
    }

    private fun appendMerge(other: MstNode): MstNode {
        val mine = entries()
        val theirs = other.entries()
        val last = mine.lastOrNull()
        val first = theirs.firstOrNull()
        if (last is MstSubtree && first is MstSubtree) {
            return fresh(mine.dropLast(1) + MstSubtree(last.node.appendMerge(first.node)) + theirs.drop(1))
        }
        return fresh(mine + theirs)
    }

    fun trimTop(): MstNode {
        val e = entries()
        val only = e.singleOrNull()
        return if (only is MstSubtree) only.node.trimTop() else this
    }

    fun walk(out: MutableList<CarRepo.MstRecordEntry>) {
        for (entry in entries()) when (entry) {
            is MstLeaf -> out.add(CarRepo.MstRecordEntry(entry.key, entry.value))
            is MstSubtree -> entry.node.walk(out)
        }
    }

    fun collectBlocks(out: MutableMap<CidV1, ByteArray>, freshOnly: Boolean) {
        if (freshOnly && !isFresh) return
        out[cid()] = bytes()
        for (entry in entries()) if (entry is MstSubtree) entry.node.collectBlocks(out, freshOnly)
    }

    /** Nodes from here down to where [key] is or would be (reference `cidsForPath`). */
    fun pathProof(key: String, out: MutableMap<CidV1, ByteArray>) {
        out[cid()] = bytes()
        val e = entries()
        val index = findGteLeafIndex(key)
        val found = e.getOrNull(index)
        if (found is MstLeaf && found.key == key) return
        (e.getOrNull(index - 1) as? MstSubtree)?.node?.pathProof(key, out)
    }

    // Covering proof, mirroring the reference `getCoveringProof` (proofForKey / LeftSib / RightSib).

    fun proofForKey(key: String, out: MutableMap<CidV1, ByteArray>) {
        val e = entries()
        val index = findGteLeafIndex(key)
        val found = e.getOrNull(index)
        if (!(found is MstLeaf && found.key == key)) {
            val prev = e.getOrNull(index - 1) as? MstSubtree ?: return
            prev.node.proofForKey(key, out)
        }
        out[cid()] = bytes()
    }

    fun proofForLeftSib(key: String, out: MutableMap<CidV1, ByteArray>) {
        val e = entries()
        val prev = e.getOrNull(findGteLeafIndex(key) - 1)
        if (prev is MstSubtree) prev.node.proofForLeftSib(key, out)
        out[cid()] = bytes()
    }

    fun proofForRightSib(key: String, out: MutableMap<CidV1, ByteArray>) {
        val e = entries()
        val index = findGteLeafIndex(key)
        when (val found = e.getOrNull(index) ?: e.getOrNull(index - 1)) {
            null -> Unit
            is MstSubtree -> found.node.proofForRightSib(key, out)
            is MstLeaf -> {
                val node = if (found.key == key) e.getOrNull(index + 1) else e.getOrNull(index - 1)
                if (node is MstSubtree) node.node.proofForRightSib(key, out)
            }
        }
        out[cid()] = bytes()
    }

    companion object {
        const val UNKNOWN_LAYER = -1
        const val MAX_LAYER = 128

        fun create(layer: Int, entries: List<MstEntry>) =
            MstNode(null, layer, entries, null, null, false, null, null)

        fun root(source: Map<CidV1, ByteArray>, cid: CidV1) =
            MstNode(source, UNKNOWN_LAYER, null, cid, null, true, null, null).also { it.entries() }

        fun encode(entries: List<MstEntry>): ByteArray {
            var i = 0
            val left = (entries.firstOrNull() as? MstSubtree)?.let { i = 1; Value.Link(it.node.cid()) } ?: Value.Null
            val encoded = ArrayList<Value>()
            var previous = ""
            while (i < entries.size) {
                val leaf = entries[i++] as? MstLeaf ?: throw MstStructureException("Adjacent MST subtrees")
                val right = (entries.getOrNull(i) as? MstSubtree)?.let { i++; Value.Link(it.node.cid()) } ?: Value.Null
                val keyBytes = leaf.key.toByteArray(Charsets.UTF_8)
                val prefix = MstKeys.commonPrefixLength(previous, leaf.key)
                encoded.add(Value.Map(mapOf(
                    "p" to Value.Integer(prefix.toLong()),
                    "k" to Value.Bytes(keyBytes.copyOfRange(prefix, keyBytes.size)),
                    "v" to Value.Link(leaf.value),
                    "t" to right,
                )))
                previous = leaf.key
            }
            return DagCbor.encode(Value.Map(mapOf("l" to left, "e" to Value.Array(encoded))))
        }
    }
}

private fun <T> List<T>.splice(start: Int, deleteCount: Int, insert: List<T>): List<T> =
    subList(0, start) + insert + subList(start + deleteCount, size)
