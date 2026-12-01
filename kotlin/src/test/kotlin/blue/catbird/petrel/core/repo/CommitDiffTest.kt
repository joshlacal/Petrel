package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.AtprotoDataValue as Value
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.repo.CommitDiffVerifier.Reason
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.NSID
import blue.catbird.petrel.core.types.RecordKey
import blue.catbird.petrel.core.types.TID
import java.io.File
import java.util.TreeMap
import kotlin.random.Random
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

class CommitDiffTest {
    private val did = DID.parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz")
    private val signer = ATProtoCrypto.generateKeyPair(ATProtoCurve.K256)
    private val collections = listOf("app.bsky.feed.post", "app.bsky.feed.like", "app.bsky.graph.follow").map(NSID::parse)
    private var clock = 1L shl 62

    private fun nextRev(): TID = TID.parse(tidString(clock++))
    private fun record(collection: NSID, text: String) = Value.Map(mapOf("\$type" to Value.Text(collection.value), "text" to Value.Text(text)))

    private fun verify(result: RepositoryCommit, ops: List<RepoOp> = result.ops, prevData: CidV1? = result.prevData, car: ByteArray = result.firehoseCar) =
        CommitDiffVerifier.verifyCar(car, ops, prevData, did, signer.toDidKey())

    private fun expectReason(reason: Reason, block: () -> Unit) {
        val e = assertFailsWith<CommitDiffVerifier.CommitVerificationException> { block() }
        assertEquals(reason, e.reason, e.message)
    }

    /** Applies a diff CAR onto the previous snapshot and checks it yields the new snapshot. */
    private fun assertDiffApplies(previous: ByteArray, result: RepositoryCommit) {
        val merged = CarRepo.readCar(previous).blocks + CarRepo.readCar(result.diffCar).blocks
        val full = CarRepo.loadRepository(result.car)
        assertEquals(full.records, CarRepo.walkMst(result.dataCid, merged))
        assertTrue(full.records.all { it.cid in merged })
        val diffOnly = CarRepo.readCar(result.diffCar).blocks.keys
        val previousBlocks = CarRepo.readCar(previous).blocks.keys
        assertTrue(diffOnly.none { it in previousBlocks }, "diff CAR carries only new blocks")
    }

    @Test
    fun `random edit sequences produce diffs that apply and verify inductively`() {
        val random = Random(118)
        val writer = RepositoryWriter(did)
        val live = TreeMap<String, Pair<NSID, RecordKey>>()
        var first = writer.commitWithDiff(nextRev(), signer)
        assertEquals(null, first.prevData)
        verify(first)
        var previous = first.car
        repeat(25) { round ->
            repeat(random.nextInt(1, 40)) { i ->
                val choice = random.nextInt(10)
                if (live.isEmpty() || choice < 6) {
                    val collection = collections.random(random)
                    val rkey = RecordKey.parse(tidString(random.nextLong(1L shl 50, 1L shl 52)))
                    writer.put(collection, rkey, record(collection, "r$round-$i"))
                    live["${collection.value}/${rkey.value}"] = collection to rkey
                } else if (choice < 8) {
                    val (collection, rkey) = live.values.elementAt(random.nextInt(live.size))
                    writer.put(collection, rkey, record(collection, "u$round-$i-${random.nextInt()}"))
                } else {
                    val path = live.keys.elementAt(random.nextInt(live.size))
                    val (collection, rkey) = live.remove(path)!!
                    assertTrue(writer.delete(collection, rkey))
                }
            }
            val result = writer.commitWithDiff(nextRev(), signer)
            assertEquals(CarRepo.loadRepository(previous).commit.dataCid, result.prevData)
            assertDiffApplies(previous, result)
            verify(result)
            verify(result, ops = result.ops.shuffled(random))
            if (result.ops.isNotEmpty()) expectReason(Reason.PREV_DATA_MISMATCH) { verify(result, ops = result.ops.drop(1)) }
            previous = result.car
            first = result
        }
        assertEquals(live.keys.toList(), CarRepo.loadRepository(previous).records.map { it.key })
    }

    @Test
    fun `real repository edits across layers verify and every tamper is refused`() {
        val car = File("../Tests/PetrelRepoTests/Vectors/real-repo/repo.car").readBytes()
        val writer = RepositoryWriter.open(car, did, "zQ3shunBKsXixLxKtC5qeSG9E4J5RkGN57im31pcTzbNQnm5w")
        val loaded = CarRepo.loadRepository(car)
        val post = collections[0]
        // Keys with layer >= 2 add levels or split high nodes.
        val tall = generateSequence(1L) { it + 1 }.map { tidString((1L shl 51) + it * 7919) }
            .filter { CarRepo.keyHeight("${post.value}/$it") >= 2 }.take(3).toList()
        for (rkey in tall) writer.put(post, RecordKey.parse(rkey), record(post, rkey))
        val existing = loaded.records.filter { it.collection == post.value }
        writer.put(post, RecordKey.parse(existing[0].rkey), record(post, "edited"))
        val tallExisting = loaded.records.filter { CarRepo.keyHeight(it.key) >= 1 && it !in existing.take(6) }.take(3)
        for (entry in existing.subList(1, 6) + tallExisting) {
            writer.delete(NSID.parse(entry.collection), RecordKey.parse(entry.rkey))
        }
        val result = writer.commitWithDiff(nextRev(), signer)
        assertEquals(loaded.commit.dataCid, result.prevData)
        assertEquals(3, result.ops.count { it.action == RepoOp.Action.CREATE })
        assertEquals(1, result.ops.count { it.action == RepoOp.Action.UPDATE })
        assertEquals(8, result.ops.count { it.action == RepoOp.Action.DELETE })
        assertDiffApplies(car, result)
        verify(result)
        assertTrue(CarRepo.readCar(result.firehoseCar).blocks.size < 200)

        val ops = result.ops
        val update = ops.single { it.action == RepoOp.Action.UPDATE }
        val delete = ops.first { it.action == RepoOp.Action.DELETE }
        val archive = CarRepo.readCar(result.firehoseCar)
        fun without(cid: CidV1) = CarWriter.write(archive.rootCid, archive.blocks - cid)

        expectReason(Reason.PREV_DATA_MISMATCH) { verify(result, prevData = result.dataCid) }
        expectReason(Reason.PREV_DATA_MISMATCH) { verify(result, ops = ops - update + update.copy(prev = delete.prev)) }
        expectReason(Reason.OP_MISMATCH) { verify(result, ops = ops - update + update.copy(cid = delete.prev)) }
        expectReason(Reason.OP_MISMATCH) { verify(result, ops = ops - update - delete + delete.copy(prev = update.cid, path = update.path)) }
        expectReason(Reason.INVALID_OPS) { verify(result, ops = ops + ops.first()) }
        expectReason(Reason.MISSING_BLOCK) { verify(result, car = without(result.dataCid)) }
        expectReason(Reason.MISSING_BLOCK) { verify(result, car = without(update.cid!!)) }
        expectReason(Reason.BAD_SIGNATURE) {
            CommitDiffVerifier.verifyCar(result.firehoseCar, ops, result.prevData, did, ATProtoCrypto.generateKeyPair(ATProtoCurve.K256).toDidKey())
        }
        expectReason(Reason.DID_MISMATCH) {
            CommitDiffVerifier.verifyCar(result.firehoseCar, ops, result.prevData, DID.parse("did:plc:aaaaaaaaaaaaaaaaaaaaaaaa"), signer.toDidKey())
        }
        val flipped = result.firehoseCar.copyOf().also { it[it.size - 1] = (it[it.size - 1].toInt() xor 1).toByte() }
        expectReason(Reason.INVALID_CAR) { verify(result, car = flipped) }
        // A block map that skipped readCar still has its record blocks hash-checked.
        val forged = archive.blocks + (update.cid!! to byteArrayOf(1, 2, 3))
        val e = assertFailsWith<CommitDiffVerifier.CommitVerificationException> {
            CommitDiffVerifier.verify(forged, archive.rootCid, ops, result.prevData, did, signer.toDidKey())
        }
        assertEquals(Reason.INVALID_CAR, e.reason)
    }

    private fun tidString(value: Long): String {
        val alphabet = "234567abcdefghijklmnopqrstuvwxyz"
        val out = CharArray(13)
        var v = value
        for (i in 12 downTo 0) {
            out[i] = alphabet[(v and 31).toInt()]
            v = v ushr 5
        }
        return String(out)
    }
}
