package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.AtprotoDataValue as Value
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.cbor.DagCbor
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.util.TreeMap
import kotlin.random.Random
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

class MstVectorsTest {
    private val vectors = File("../Tests/PetrelRepoTests/Vectors")

    private fun canonicalRoot(entries: Map<String, CidV1>): CidV1 =
        RepositoryWriter.buildCanonicalMst(TreeMap(entries), HashMap())

    private fun valueCid(n: Int) = CidV1.forDagCbor(DagCbor.encode(Value.Text("value-$n")))

    @Test
    fun `common_prefix vectors all pass`() {
        val cases = Json.parseToJsonElement(File(vectors, "mst/common_prefix.json").readText()).jsonArray
        assertEquals(13, cases.size)
        for (case in cases) {
            val o = case.jsonObject
            val left = o["left"]!!.jsonPrimitive.content
            val right = o["right"]!!.jsonPrimitive.content
            assertEquals(o["len"]!!.jsonPrimitive.int, MstKeys.commonPrefixLength(left, right), "$left / $right")
        }
    }

    @Test
    fun `commit-proof fixtures 6 of 6 match roots, proof block sets, and invert from the proof alone`() {
        val fixtures = Json.parseToJsonElement(File(vectors, "firehose/commit-proof-fixtures.json").readText()).jsonArray
        assertEquals(6, fixtures.size)
        for (fixture in fixtures) {
            val o = fixture.jsonObject
            val name = o["comment"]!!.jsonPrimitive.content
            fun list(field: String) = o[field]!!.jsonArray.map { it.jsonPrimitive.content }
            val leaf = CidV1.parse(o["leafValue"]!!.jsonPrimitive.content)
            val keys = list("keys")
            val adds = list("adds")
            val dels = list("dels")

            var tree = keys.fold(Mst.empty()) { t, k -> t.add(k, leaf) }
            assertEquals(o["rootBeforeCommit"]!!.jsonPrimitive.content, tree.rootCid.toString(), name)
            assertEquals(tree.rootCid, canonicalRoot(keys.associateWith { leaf }), name)
            val beforeBlocks = tree.nodeBlocks()

            // Edit a lazily loaded copy so newNodeBlocks() is exactly the commit's new MST nodes.
            tree = Mst.load(tree.rootCid, beforeBlocks)
            for (k in adds) tree = tree.add(k, leaf)
            for (k in dels) tree = tree.delete(k)
            val rootAfter = o["rootAfterCommit"]!!.jsonPrimitive.content
            assertEquals(rootAfter, tree.rootCid.toString(), name)
            assertEquals(tree.rootCid, canonicalRoot((keys + adds - dels.toSet()).associateWith { leaf }), name)

            val expected = list("blocksInProof").toSet()
            val proof = LinkedHashMap<CidV1, ByteArray>()
            for (k in adds + dels) proof.putAll(tree.coveringProof(k))
            assertEquals(expected, proof.keys.map { it.toString() }.toSet(), "blocksInProof for $name")
            val newNodes = tree.newNodeBlocks().keys.filter { it !in beforeBlocks }.map { it.toString() }
            assertTrue(expected.containsAll(newNodes), "new nodes ⊆ blocksInProof for $name")

            val inverses: List<(Mst) -> Mst> = adds.map { k -> { t: Mst -> t.delete(k) } } + dels.map { k -> { t: Mst -> t.add(k, leaf) } }
            for (order in permutations(inverses)) {
                val inverted = order.fold(Mst.load(tree.rootCid, proof)) { t, f -> f(t) }
                assertEquals(o["rootBeforeCommit"]!!.jsonPrimitive.content, inverted.rootCid.toString(), "inversion for $name")
            }
        }
    }

    @Test
    fun `example_keys 156 keys build the canonical tree in any order and delete back to empty`() {
        val keys = File(vectors, "mst/example_keys.txt").readLines().filter { it.isNotBlank() }
        assertEquals(156, keys.size)
        val expected = canonicalRoot(keys.withIndex().associate { (i, k) -> k to valueCid(i) })
        val random = Random(7)
        repeat(3) {
            val order = keys.withIndex().shuffled(random)
            val tree = order.fold(Mst.empty()) { t, (i, k) -> t.add(k, valueCid(i)) }
            assertEquals(expected, tree.rootCid)
            assertEquals(keys.sorted(), tree.entries().map { it.key })
            val reloaded = Mst.load(tree.rootCid, tree.nodeBlocks())
            val emptied = order.shuffled(random).fold(reloaded) { t, (_, k) -> t.delete(k) }
            assertEquals(Mst.emptyRootCid, emptied.rootCid)
        }
    }

    @Test
    fun `randomized add, update, delete sequences match a full rebuild at every step`() {
        val random = Random(20261201)
        val collections = listOf("app.bsky.feed.post", "app.bsky.feed.like", "com.example.x")
        repeat(8) { round ->
            val reference = TreeMap<String, CidV1>()
            var tree = Mst.empty()
            repeat(250) { step ->
                val choice = random.nextInt(10)
                if (reference.isEmpty() || choice < 5) {
                    val key = "${collections.random(random)}/r${random.nextLong(0, 1L shl 40).toString(36)}"
                    if (key !in reference) {
                        val cid = valueCid(step)
                        reference[key] = cid
                        tree = tree.add(key, cid)
                    }
                } else if (choice < 7) {
                    val key = reference.keys.elementAt(random.nextInt(reference.size))
                    val cid = valueCid(10_000 + step)
                    reference[key] = cid
                    tree = tree.update(key, cid)
                } else {
                    val key = reference.keys.elementAt(random.nextInt(reference.size))
                    reference.remove(key)
                    tree = tree.delete(key)
                }
                assertEquals(canonicalRoot(reference), tree.rootCid, "round $round step $step")
                if (step % 50 == 49) tree = Mst.load(tree.rootCid, tree.nodeBlocks())
            }
            assertEquals(reference.map { it.key to it.value }, tree.entries().map { it.key to it.cid })
        }
    }

    @Test
    fun `partial trees separate proven absence from missing blocks`() {
        val keys = File(vectors, "mst/example_keys.txt").readLines().filter { it.isNotBlank() }
        val full = keys.fold(Mst.empty()) { t, k -> t.add(k, valueCid(0)) }
        val blocks = full.nodeBlocks()
        val present = keys[40]
        val absent = "A0/000000"
        val proof = full.coveringProof(present) + full.coveringProof(absent)
        val partial = Mst.load(full.rootCid, proof)
        assertEquals(valueCid(0), partial.get(present))
        assertEquals(Mst.Lookup.Absent, partial.lookup(absent))
        val rootOnly = Mst.load(full.rootCid, mapOf(full.rootCid to blocks.getValue(full.rootCid)))
        val missing = keys.first { k -> runCatching { rootOnly.lookup(k) }.exceptionOrNull() is MstBlockMissingException }
        assertFailsWith<MstBlockMissingException> { rootOnly.lookup(missing) }
        assertFailsWith<MstBlockMissingException> { Mst.load(valueCid(1), emptyMap()) }
        assertFailsWith<MstKeyException> { full.add(present, valueCid(1)) }
        assertFailsWith<MstKeyException> { full.delete(absent) }
        assertFailsWith<MstKeyException> { full.update(absent, valueCid(1)) }
        assertFailsWith<MstKeyException> { full.lookup("no-slash") }
    }

    private fun <T> permutations(items: List<T>): List<List<T>> =
        if (items.size <= 1) listOf(items)
        else items.indices.flatMap { i -> permutations(items.filterIndexed { j, _ -> j != i }).map { listOf(items[i]) + it } }
}
