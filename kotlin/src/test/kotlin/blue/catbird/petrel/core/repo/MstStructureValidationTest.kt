package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.AtprotoDataValue as Value
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.cbor.DagCbor
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

/** Hand-built malformed trees; both the full-snapshot walker and the partial reader must refuse each. */
class MstStructureValidationTest {
    // Second character of the example keys is their MST layer (`mst/example_keys.txt`).
    private val leaf = CidV1.forDagCbor(DagCbor.encode(Value.Text("leaf")))

    private class Entry(val key: String, val prefix: Int, val right: CidV1? = null)

    private fun node(blocks: MutableMap<CidV1, ByteArray>, left: CidV1?, vararg entries: Entry): CidV1 {
        val encoded = entries.map { e ->
            val bytes = e.key.toByteArray()
            Value.Map(mapOf(
                "p" to Value.Integer(e.prefix.toLong()),
                "k" to Value.Bytes(bytes.copyOfRange(e.prefix, bytes.size)),
                "v" to Value.Link(leaf),
                "t" to (e.right?.let { Value.Link(it) } ?: Value.Null),
            ))
        }
        val bytes = DagCbor.encode(Value.Map(mapOf("l" to (left?.let { Value.Link(it) } ?: Value.Null), "e" to Value.Array(encoded))))
        return CidV1.forDagCbor(bytes).also { blocks[it] = bytes }
    }

    private fun assertRejected(name: String, build: (MutableMap<CidV1, ByteArray>) -> CidV1) {
        val blocks = HashMap<CidV1, ByteArray>()
        val root = build(blocks)
        assertFailsWith<IllegalArgumentException>("walkMst: $name") { CarRepo.walkMst(root, blocks) }
        assertFailsWith<MstStructureException>("Mst: $name") { Mst.load(root, blocks).entries() }
    }

    @Test
    fun `well-formed hand-built tree is accepted by both readers`() {
        val blocks = HashMap<CidV1, ByteArray>()
        val child = node(blocks, null, Entry("A0/374913", 0))
        val root = node(blocks, child, Entry("B1/986427", 0))
        assertEquals(2, CarRepo.walkMst(root, blocks).size)
        assertEquals(2, Mst.load(root, blocks).entries().size)
    }

    @Test
    fun `non-minimal prefix compression is rejected`() =
        assertRejected("prefix") { node(it, null, Entry("A0/374913", 0), Entry("A0/451630", 0)) }

    @Test
    fun `keys out of order inside a node are rejected`() =
        assertRejected("order") { node(it, null, Entry("E0/670489", 0), Entry("A0/374913", 0)) }

    @Test
    fun `keys on the wrong layer are rejected`() =
        assertRejected("layer") { node(it, null, Entry("A0/374913", 0), Entry("B1/986427", 0)) }

    @Test
    fun `empty non-root node is rejected`() = assertRejected("empty child") { blocks ->
        node(blocks, node(blocks, null), Entry("B1/986427", 0))
    }

    @Test
    fun `subtree under a layer-0 node is rejected`() = assertRejected("layer 0 subtree") { blocks ->
        node(blocks, null, Entry("A0/374913", 0, right = node(blocks, null, Entry("E0/670489", 0))))
    }

    @Test
    fun `root holding only a subtree is non-canonical`() = assertRejected("untrimmed root") { blocks ->
        node(blocks, node(blocks, null, Entry("A0/374913", 0)))
    }

    @Test
    fun `child key outside the parent's range is rejected`() = assertRejected("range") { blocks ->
        node(blocks, node(blocks, null, Entry("E0/670489", 0)), Entry("B1/986427", 0))
    }

    @Test
    fun `cycles and missing nodes are refused`() {
        val blocks = HashMap<CidV1, ByteArray>()
        val missing = CidV1.forDagCbor(DagCbor.encode(Value.Text("nope")))
        val root = node(blocks, missing, Entry("B1/986427", 0))
        assertFailsWith<IllegalArgumentException> { CarRepo.walkMst(root, blocks) }
        assertFailsWith<MstBlockMissingException> { Mst.load(root, blocks).entries() }
        val wrongBytes = mapOf(root to DagCbor.encode(Value.Text("x")))
        assertFailsWith<MstStructureException> { Mst.load(root, wrongBytes) }
    }
}
