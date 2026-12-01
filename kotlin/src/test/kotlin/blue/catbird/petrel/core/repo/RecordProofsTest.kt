package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.types.DID
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

class RecordProofsTest {
    private val dir = File("../Tests/PetrelRepoTests/Vectors/real-repo")
    private val did = DID.parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz")
    private val key = "zQ3shunBKsXixLxKtC5qeSG9E4J5RkGN57im31pcTzbNQnm5w"
    private val repo by lazy { CarRepo.loadRepository(File(dir, "repo.car").readBytes(), key) }
    private val profile = "app.bsky.actor.profile/self"
    private val absentPath = "app.bsky.actor.profile/doesnotexist"

    private fun blockSet(car: ByteArray) = CarRepo.readCar(car).blocks.keys

    @Test
    fun `real getRecord CARs verify, and Petrel rebuilds the same block sets`() {
        val presentCar = File(dir, "record-proof-present.car").readBytes()
        val absentCar = File(dir, "record-proof-absent.car").readBytes()
        val expectedCid = repo.records.single { it.key == profile }.cid
        val present = RecordProofs.verifyInclusion(presentCar, did, profile, key, expectedCid)
        assertEquals(repo.commit.cid, present.commit.cid)
        assertTrue(expectedCid.matchesContent(present.record))
        RecordProofs.verifyExclusion(absentCar, did, absentPath, key)

        assertEquals(blockSet(presentCar), blockSet(RecordProofs.build(repo, profile)))
        assertEquals(blockSet(absentCar), blockSet(RecordProofs.build(repo, absentPath)))
    }

    @Test
    fun `proofs for all 1868 records and for absent neighbours verify`() {
        assertEquals(1868, repo.records.size)
        for (record in repo.records) {
            val car = RecordProofs.build(repo, record.key)
            RecordProofs.verifyInclusion(car, did, record.key, key, record.cid)
            assertFailsWith<RecordProofs.ProofException> { RecordProofs.verifyExclusion(car, did, record.key, key) }
        }
        val present = repo.records.map { it.key }.toSet()
        val absent = repo.records.flatMap { listOf(it.key + "0", it.key.dropLast(1)) }.filter { it !in present && MstKeys.isValid(it) }
        assertTrue(absent.size > 3000)
        for (path in absent) RecordProofs.verifyExclusion(RecordProofs.build(repo, path), did, path, key)
    }

    @Test
    fun `tampered or incomplete proofs are refused`() {
        val car = RecordProofs.build(repo, profile)
        val record = repo.records.single { it.key == profile }
        val archive = CarRepo.readCar(car)
        fun without(cid: CidV1) = CarWriter.write(archive.rootCid, archive.blocks - cid)
        val other = ATProtoCrypto.generateKeyPair(ATProtoCurve.K256).toDidKey()

        assertFailsWith<RecordProofs.ProofException> { RecordProofs.verify(car, DID.parse("did:plc:aaaaaaaaaaaaaaaaaaaaaaaa"), profile, key) }
        assertFailsWith<RecordProofs.ProofException> { RecordProofs.verify(car, did, profile, other) }
        assertFailsWith<RecordProofs.ProofException> { RecordProofs.verify(car, did, profile, "not-a-key") }
        assertFailsWith<RecordProofs.ProofException> { RecordProofs.verify(without(record.cid), did, profile, key) }
        assertFailsWith<RecordProofs.ProofException> { RecordProofs.verify(without(repo.commit.dataCid), did, profile, key) }
        assertFailsWith<RecordProofs.ProofException> { RecordProofs.verify(without(repo.commit.cid), did, profile, key) }
        assertFailsWith<RecordProofs.ProofException> { RecordProofs.verifyInclusion(car, did, profile, key, repo.commit.dataCid) }
        // A proof for one path does not prove an unrelated path either way.
        val far = repo.records.last().key
        assertFailsWith<RecordProofs.ProofException> { RecordProofs.verify(car, did, far, key) }
        // A flipped byte breaks the block hash.
        val flipped = car.copyOf().also { it[it.size - 1] = (it[it.size - 1].toInt() xor 1).toByte() }
        assertFailsWith<RecordProofs.ProofException> { RecordProofs.verify(flipped, did, profile, key) }
    }
}
