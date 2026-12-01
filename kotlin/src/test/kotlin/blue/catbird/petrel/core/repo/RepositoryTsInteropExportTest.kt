package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.AtprotoDataValue as Value
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.NSID
import blue.catbird.petrel.core.types.RecordKey
import blue.catbird.petrel.core.types.TID
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.addJsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import java.io.File
import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * Writes `build/repo-ts-interop/kotlin-repos.json`, the input of
 * `Tests/PetrelRepoTests/Vectors/repo-ts-interop/verify-petrel-repos.mjs` (the `@atproto/repo`
 * cross-check), after checking the same artifacts with the Kotlin verifiers. Run the script by hand:
 * `cd <dir with @atproto/repo installed> && node <script> <json> <out.json>` (see kotlin/README.md).
 */
class RepositoryTsInteropExportTest {
    private val did = DID.parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz")
    private val b64 = Base64.getEncoder()

    @Test
    fun `writes reference-checkable repositories, diffs, and proofs for both curves`() {
        val out = buildJsonObject {
            putJsonArray("cases") {
                for (curve in listOf(ATProtoCurve.K256, ATProtoCurve.P256)) addJsonObject { case(this, curve) }
            }
        }
        val file = File("build/repo-ts-interop/kotlin-repos.json")
        file.parentFile.mkdirs()
        file.writeText(out.toString())
    }

    private fun case(json: kotlinx.serialization.json.JsonObjectBuilder, curve: ATProtoCurve) = with(json) {
        val signer = ATProtoCrypto.generateKeyPair(curve)
        val writer = RepositoryWriter(did)
        val post = NSID.parse("app.bsky.feed.post")
        val like = NSID.parse("app.bsky.feed.like")
        fun record(c: NSID, text: String) = Value.Map(mapOf("\$type" to Value.Text(c.value), "text" to Value.Text(text)))
        val keys = (0 until 50).map { i -> (if (i % 2 == 0) post else like) to RecordKey.parse("3kabc${(1000000 + i * 7919).toString(36).padStart(8, '2')}") }
        for ((c, k) in keys) writer.put(c, k, record(c, "${c.value}/${k.value}"))
        val first = writer.commitWithDiff(TID.parse("3mzywjbhlki2y"), signer)
        writer.put(keys[0].first, keys[0].second, record(keys[0].first, "updated"))
        writer.delete(keys[1].first, keys[1].second)
        writer.delete(keys[2].first, keys[2].second)
        writer.put(post, RecordKey.parse("self"), record(post, "created"))
        val last = writer.commitWithDiff(TID.parse("3mzywjbhlki2z"), signer)
        CommitDiffVerifier.verifyCar(last.firehoseCar, last.ops, last.prevData, did, signer.toDidKey())
        assertEquals(4, last.ops.size)
        val loaded = CarRepo.loadRepository(last.car, signer.toDidKey())

        put("label", "kotlin-${curve.name}")
        put("did", did.value)
        put("didKey", signer.toDidKey())
        put("commitCID", last.commitCid.toString())
        put("revision", last.revision.value)
        put("dataCID", last.dataCid.toString())
        put("repositoryCAR", b64.encodeToString(last.car))
        put("previousRepositoryCAR", b64.encodeToString(first.car))
        put("diffCAR", b64.encodeToString(last.diffCar))
        putJsonArray("operations") {
            for (op in last.ops) addJsonObject {
                put("action", op.action.wire)
                put("path", op.path)
                put("cid", op.cid?.let { JsonPrimitive(it.toString()) } ?: JsonNull)
                put("prev", op.prev?.let { JsonPrimitive(it.toString()) } ?: JsonNull)
            }
        }
        putJsonArray("records") {
            for (r in loaded.records) addJsonObject { put("path", r.key); put("cid", r.cid.toString()) }
        }
        val proofPaths = listOf(loaded.records[3].key, "${post.value}/self", "${post.value}/doesnotexist")
        putJsonArray("proofs") {
            for (path in proofPaths) addJsonObject {
                val car = RecordProofs.build(loaded, path)
                val cid = RecordProofs.verify(car, did, path, signer.toDidKey()).let { (it as? RecordProofs.Result.Present)?.cid }
                put("path", path)
                put("cid", cid?.let { JsonPrimitive(it.toString()) } ?: JsonNull)
                put("car", b64.encodeToString(car))
            }
        }
    }
}
