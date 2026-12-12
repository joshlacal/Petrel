package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.core.cbor.DagCbor
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnion
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnionError
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnionUnexpected
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertInstanceOf
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.ByteArrayOutputStream
import java.util.Base64

/**
 * Differential tests: [decodeSubscribeReposFrame] (direct CBOR → model) must give the same
 * result as [decodeSubscribeReposFrameViaJson] (parseBinaryFrame → JsonObject → DEFAULT_JSON),
 * including nulls, Unexpected wrapping and limit exceptions.
 */
class SubscribeReposFramesTest {

    // ---- fixtures -----------------------------------------------------------

    private fun header(t: String, op: Int = 1): ByteArray = DagCbor.encodeJson(
        buildJsonObject {
            put("op", op)
            put("t", t)
        }
    )

    private fun frame(t: String, payload: JsonObject, op: Int = 1): ByteArray =
        header(t, op) + DagCbor.encodeJson(payload)

    private fun link(cid: String) = buildJsonObject { put("\$link", cid) }

    private fun bytes(raw: ByteArray) = buildJsonObject {
        put("\$bytes", Base64.getEncoder().withoutPadding().encodeToString(raw))
    }

    private val did = "did:plc:ewvi7nxzyoun6zhxrhs64oiz"
    private val time = "2024-05-01T12:34:56.789Z"

    private fun commitPayload(
        opsCount: Int = 2,
        blocks: ByteArray = ByteArray(300) { (it * 7).toByte() },
        extra: Map<String, JsonElement> = emptyMap(),
        omit: Set<String> = emptySet(),
    ): JsonObject {
        val fields = linkedMapOf<String, JsonElement>(
            "seq" to JsonPrimitive(1234567890123L),
            "rebase" to JsonPrimitive(false),
            "tooBig" to JsonPrimitive(false),
            "repo" to JsonPrimitive(did),
            "commit" to link(CID_A),
            "rev" to JsonPrimitive("3kzyx2abcde2a"),
            "since" to JsonNull,
            "blocks" to bytes(blocks),
            "ops" to buildJsonArray {
                for (i in 0 until opsCount) {
                    add(
                        buildJsonObject {
                            put("action", if (i % 3 == 2) "delete" else "create")
                            put("path", "app.bsky.feed.post/3kzyx2abcd${i}a")
                            if (i % 3 == 2) put("cid", JsonNull) else put("cid", link(CID_B))
                            if (i % 2 == 1) put("prev", link(CID_A))
                        }
                    )
                }
            },
            "blobs" to buildJsonArray { add(link(CID_B)) },
            "prevData" to link(CID_B),
            "time" to JsonPrimitive(time),
        )
        omit.forEach { fields.remove(it) }
        fields.putAll(extra)
        return JsonObject(fields)
    }

    private fun assertSame(data: ByteArray, limits: CborLimits = CborLimits()): ComAtprotoSyncSubscribeReposMessageUnion? {
        val viaJson = runCatching { decodeSubscribeReposFrameViaJson(data, limits) }
        val direct = runCatching { decodeSubscribeReposFrame(data, limits) }
        val jsonError = viaJson.exceptionOrNull()
        val directError = direct.exceptionOrNull()
        if (jsonError != null || directError != null) {
            assertInstanceOf(CborLimitExceeded::class.java, jsonError, "JSON path: $jsonError")
            assertInstanceOf(CborLimitExceeded::class.java, directError, "direct path: $directError")
            assertEquals((jsonError as CborLimitExceeded).reason, (directError as CborLimitExceeded).reason)
            return null
        }
        assertEquals(viaJson.getOrNull(), direct.getOrNull())
        return direct.getOrNull()
    }

    /** The fast path really ran (not the fallback) and agreed with the JSON path. */
    private fun assertDirectHit(data: ByteArray) {
        val direct = decodeSubscribeReposDirect(data)
        assertNotNull(direct, "direct decoder fell back")
        assertEquals(decodeSubscribeReposFrameViaJson(data), direct)
    }

    // ---- known event types ----------------------------------------------------

    @Test
    fun commitDecodesDirectlyAndMatchesJsonPath() {
        val data = frame("#commit", commitPayload(opsCount = 3))
        assertDirectHit(data)
        val event = assertSame(data)
        assertInstanceOf(ComAtprotoSyncSubscribeReposMessageUnion.Commit::class.java, event)
        val commit = (event as ComAtprotoSyncSubscribeReposMessageUnion.Commit).value
        assertEquals(1234567890123L, commit.seq)
        assertEquals(link(CID_A), commit.commit)
        assertEquals(JsonNull, commit.ops[2].cid.let { it ?: JsonNull })
        assertEquals(300, commit.blocks.data.size)
    }

    @Test
    fun commitWithManyOpsAndEmptyBlocksMatches() {
        assertDirectHit(frame("#commit", commitPayload(opsCount = 200, blocks = ByteArray(0))))
        assertDirectHit(frame("#commit", commitPayload(opsCount = 0, extra = mapOf("since" to JsonPrimitive("3kzyx2abcdd2a")))))
        assertDirectHit(frame("#commit", commitPayload(omit = setOf("prevData"))))
    }

    @Test
    fun syncIdentityAccountInfoMatch() {
        val sync = frame(
            "#sync",
            buildJsonObject {
                put("seq", 9)
                put("did", did)
                put("blocks", bytes(byteArrayOf(1, 2, 3)))
                put("rev", "3kzyx2abcde2a")
                put("time", time)
            }
        )
        val identity = frame(
            "#identity",
            buildJsonObject {
                put("seq", 10)
                put("did", did)
                put("time", time)
                put("handle", "alice.example.com")
            }
        )
        val identityNoHandle = frame(
            "#identity",
            buildJsonObject {
                put("seq", 11)
                put("did", did)
                put("time", time)
            }
        )
        val account = frame(
            "#account",
            buildJsonObject {
                put("seq", 12)
                put("did", did)
                put("time", time)
                put("active", false)
                put("status", "takendown")
            }
        )
        val info = frame(
            "#info",
            buildJsonObject {
                put("name", "OutdatedCursor")
                put("message", "cursor too old")
            }
        )
        for (data in listOf(sync, identity, identityNoHandle, account, info)) {
            assertDirectHit(data)
            assertSame(data)
        }
    }

    @Test
    fun unknownKeysAreIgnoredLikeJsonPath() {
        val data = frame(
            "#identity",
            buildJsonObject {
                put("seq", 10)
                put("did", did)
                put("zzz", buildJsonObject { put("nested", buildJsonArray { add(link(CID_A)); add(bytes(byteArrayOf(9))) }) })
                put("time", time)
            }
        )
        assertDirectHit(data)
        assertSame(data)
    }

    // ---- fallback cases --------------------------------------------------------

    @Test
    fun unknownTypeAndErrorFramesMatch() {
        val unknown = assertSame(frame("#brandNew", buildJsonObject { put("seq", 1) }))
        assertInstanceOf(ComAtprotoSyncSubscribeReposMessageUnionUnexpected::class.java, unknown)

        val errorFrame = DagCbor.encodeJson(buildJsonObject { put("op", -1) }) + DagCbor.encodeJson(
            buildJsonObject {
                put("error", "FutureCursor")
                put("message", "cursor in the future")
            }
        )
        val error = assertSame(errorFrame)
        assertInstanceOf(ComAtprotoSyncSubscribeReposMessageUnionError::class.java, error)
    }

    @Test
    fun schemaMismatchesBecomeUnexpectedOnBothPaths() {
        val cases = listOf(
            commitPayload(omit = setOf("seq")),
            commitPayload(extra = mapOf("repo" to JsonPrimitive("not-a-did"))),
            commitPayload(extra = mapOf("time" to JsonPrimitive("yesterday"))),
            commitPayload(extra = mapOf("rebase" to JsonNull)),
            commitPayload(extra = mapOf("ops" to JsonArray(listOf(JsonPrimitive(1))))),
        )
        for (payload in cases) {
            val result = assertSame(frame("#commit", payload))
            assertInstanceOf(ComAtprotoSyncSubscribeReposMessageUnionUnexpected::class.java, result, "payload $payload")
        }
        // DEFAULT_JSON is lenient: a quoted integer still decodes. The direct path refuses it and
        // falls back, so the outcome is the Commit the JSON path produces.
        val quoted = assertSame(frame("#commit", commitPayload(extra = mapOf("seq" to JsonPrimitive("12")))))
        assertInstanceOf(ComAtprotoSyncSubscribeReposMessageUnion.Commit::class.java, quoted)
        // BytesSerializer also takes a bare base64 string on the JSON path.
        val bareBase64 = assertSame(frame("#commit", commitPayload(extra = mapOf("blocks" to JsonPrimitive("AAEC")))))
        assertInstanceOf(ComAtprotoSyncSubscribeReposMessageUnion.Commit::class.java, bareBase64)
    }

    @Test
    fun malformedFramesMatch() {
        val good = frame("#commit", commitPayload())
        assertNull(assertSame(ByteArray(0)))
        assertNull(assertSame(good + byteArrayOf(0x00)))
        for (cut in listOf(1, 5, header("#commit").size, good.size / 2, good.size - 1)) {
            assertSame(good.copyOfRange(0, cut))
        }
        assertNull(assertSame(frame("", commitPayload())))
        assertNull(assertSame(frame("#commit", commitPayload(), op = 2)))
        // Payload that is not a map.
        assertNull(assertSame(header("#commit") + DagCbor.encodeJson(JsonPrimitive(5))))
        // Indefinite-length map payload.
        assertSame(header("#info") + byteArrayOf(0xBF.toByte(), 0x64) + "name".toByteArray() + byteArrayOf(0x61, 0x78, 0xFF.toByte()))
        // Tag 42 without the 0x00 prefix inside a JsonElement field.
        val badTag = rawMap(
            "name" to text("x"),
            "message" to byteArrayOf(0xD8.toByte(), 0x2A, 0x42, 0x01, 0x71),
        )
        assertSame(header("#info") + badTag)
    }

    @Test
    fun duplicateKeysMatchJsonPathLastWins() {
        val payload = rawMap(
            "name" to text("first"),
            "name" to text("second"),
        )
        val result = assertSame(header("#info") + payload)
        assertInstanceOf(ComAtprotoSyncSubscribeReposMessageUnion.Info::class.java, result)
        assertEquals("second", (result as ComAtprotoSyncSubscribeReposMessageUnion.Info).value.name)
    }

    @Test
    fun nonTextMapKeysMatch() {
        // {1: 2, "name": "n"}: the JSON path stringifies the integer key; both paths must agree.
        val payload = byteArrayOf(0xA2.toByte(), 0x01, 0x02) + text("name") + text("n")
        assertSame(header("#info") + payload)
    }

    @Test
    fun bigUnsignedIntegerMatches() {
        val payload = byteArrayOf(0xA1.toByte()) + text("seq") +
            byteArrayOf(0x1B, 0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte(), 0xFF.toByte())
        assertSame(header("#identity") + payload)
        // seq as float64 1.5 and as float64 2.0 (DAG-CBOR forbids floats; both paths must agree anyway).
        for (bits in listOf(1.5, 2.0).map { java.lang.Double.doubleToLongBits(it) }) {
            val f = ByteArray(9).also { b ->
                b[0] = 0xFB.toByte()
                for (i in 0 until 8) b[1 + i] = (bits ushr (56 - 8 * i)).toByte()
            }
            assertSame(header("#identity") + byteArrayOf(0xA1.toByte()) + text("seq") + f)
        }
    }

    @Test
    fun floatsAnywhereInAFrameAreRejected() {
        // draft-holmgren-at-repository-04 Appendix A.2: floats are not used. float16/32/64 all fail.
        val floats = listOf(
            byteArrayOf(0xF9.toByte(), 0x3C, 0x00),
            byteArrayOf(0xFA.toByte(), 0x3F, 0x80.toByte(), 0, 0),
            byteArrayOf(0xFB.toByte(), 0x3F, 0xF8.toByte(), 0, 0, 0, 0, 0, 0),
        )
        for (f in floats) {
            val payload = byteArrayOf(0xA1.toByte()) + text("seq") + f
            val data = header("#identity") + payload
            assertNull(parseBinaryFrame(data), "float payload must not parse")
            // A float hidden in an unknown key is rejected too.
            val hidden = header("#identity") + byteArrayOf(0xA1.toByte()) + text("zzz") + f
            assertNull(parseBinaryFrame(hidden))
            // A float in the header (kotlinx fallback path) is rejected.
            val badHeader = byteArrayOf(0xA3.toByte()) + text("op") + byteArrayOf(0x01) + text("t") + text("#identity") +
                text("x") + f
            assertNull(parseBinaryFrame(badHeader + payload))
        }
    }

    /** Documents current behaviour: the generated Commit still requires `rebase` (draft 04 dropped it). */
    @Test
    fun commitWithoutRebaseCurrentBehaviour() {
        val result = assertSame(frame("#commit", commitPayload(omit = setOf("rebase"))))
        println("commit lacking rebase decodes as: " + result?.let { it::class.java.simpleName })
    }

    // ---- limits ----------------------------------------------------------------

    @Test
    fun limitsMatchJsonPath() {
        val big = frame("#commit", commitPayload(opsCount = 50, blocks = ByteArray(40_000)))
        // Frame size.
        assertSame(big, CborLimits(maxFrameBytes = big.size - 1))
        assertSame(big, CborLimits(maxFrameBytes = big.size))
        // Decoded bytes: find the boundary of the JSON path, and check both sides.
        for (limit in listOf(1_000, 53_000, 54_000, 60_000)) assertSame(big, CborLimits(maxDecodedBytes = limit))
        // Nodes.
        for (limit in listOf(10, 400, 461, 462, 463, 600)) assertSame(big, CborLimits(maxNodes = limit))
        // Depth: ops entries sit at depth 4, links inside them at depth 5/6.
        for (limit in 1..7) assertSame(big, CborLimits(maxDepth = limit))
        // Deep nesting hidden in an unknown key.
        val deep = ByteArray(80) { 0x81.toByte() } + byteArrayOf(0x01)
        val identity = DagCbor.encodeJson(
            buildJsonObject {
                put("seq", 10)
                put("did", did)
                put("time", time)
            }
        )
        // Append an unknown key "zzz" holding 80 nested arrays: map(3) -> map(4).
        val withDeep = byteArrayOf(0xA4.toByte()) + identity.copyOfRange(1, identity.size) + text("zzz") + deep
        assertSame(header("#identity") + withDeep)
        assertSame(header("#identity") + withDeep, CborLimits(maxDepth = 100))
    }

    @Test
    fun limitBoundariesAgreeExactly() {
        val data = frame("#commit", commitPayload(opsCount = 7))
        // Sweep: whichever side of each boundary the JSON path lands on, the direct path agrees.
        for (n in 1..120) assertSame(data, CborLimits(maxNodes = n))
        for (b in 0..1_200 step 7) assertSame(data, CborLimits(maxDecodedBytes = b))
    }

    // ---- raw CBOR helpers ------------------------------------------------------

    private fun text(s: String): ByteArray {
        val b = s.toByteArray(Charsets.UTF_8)
        require(b.size < 24)
        return byteArrayOf((0x60 or b.size).toByte()) + b
    }

    private fun rawMap(vararg entries: Pair<String, ByteArray>): ByteArray {
        require(entries.size < 24)
        val out = ByteArrayOutputStream()
        out.write(0xA0 or entries.size)
        for ((k, v) in entries) {
            out.write(text(k))
            out.write(v)
        }
        return out.toByteArray()
    }

    companion object {
        const val CID_A = "bafyreie5737gdxlw5i64vzichcalba3z2v5n6icifvx5xytvske7mr3hpm"
        const val CID_B = "bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"
    }
}
