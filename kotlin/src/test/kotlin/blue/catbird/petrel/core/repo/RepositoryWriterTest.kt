package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.AtprotoDataValue as Value
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.NSID
import blue.catbird.petrel.core.types.RecordKey
import blue.catbird.petrel.core.types.TID
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

class RepositoryWriterTest {
    private val did = DID.parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz")
    private val signer = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
    private val collection = NSID.parse("app.bsky.feed.post")
    private val rkey = RecordKey.parse("example")
    private fun record(text: String) = Value.Map(mapOf(
        "\$type" to Value.Text(collection.value), "text" to Value.Text(text),
    ))

    @Test
    fun editSignAndReopen() {
        val writer = RepositoryWriter(did)
        val revision = TID.parse("3mzywjbhlki2y")
        val empty = writer.commit(revision, signer)
        val loadedEmpty = CarRepo.loadRepository(empty, signer.toDidKey())
        assertEquals("bafyreie5737gdxlw5i64vzichcalba3z2v5n6icifvx5xytvske7mr3hpm", loadedEmpty.commit.dataCid.toString())
        val editor = RepositoryWriter.open(empty, did, signer.toDidKey())
        editor.put(collection, rkey, record("first"))
        val updated = editor.put(collection, rkey, record("second"))
        assertFailsWith<IllegalArgumentException> { editor.commit(revision, signer) }
        val nextRevision = TID.parse("3mzywjbhlki2z")
        assertFailsWith<IllegalArgumentException> {
            editor.commit(nextRevision, signer.publicKey) { ByteArray(64) }
        }
        val next = editor.commit(nextRevision, signer.publicKey, signer::sign)
        val loaded = CarRepo.loadRepository(next, signer.toDidKey())
        assertEquals(updated, loaded.records.single().cid)
        assertTrue(editor.delete(collection, rkey))
        val afterDelete = editor.commit(TID.parse("3mzywjbhlki32"), signer)
        assertEquals(loadedEmpty.commit.dataCid, CarRepo.loadRepository(afterDelete).commit.dataCid)
        assertFailsWith<IllegalArgumentException> { editor.put(collection, rkey, Value.Map(emptyMap())) }
    }

    @Test
    fun rebuildIndependentlyProducedRepository() {
        val fixture = File("../Tests/PetrelRepoTests/Vectors/real-repo/repo.car")
        val editor = RepositoryWriter.open(fixture.readBytes(), did, "zQ3shunBKsXixLxKtC5qeSG9E4J5RkGN57im31pcTzbNQnm5w")
        val car = editor.commit(TID.parse("3mzywjbhlki2z"), signer)
        val loaded = CarRepo.loadRepository(car, signer.toDidKey())
        assertEquals(1868, loaded.records.size)
        assertEquals("bafyreickgfrimmg4v2kszv35rm4ghabgpjyhqyfdgax4sobgh5pxje4e3q", loaded.commit.dataCid.toString())
    }
}
