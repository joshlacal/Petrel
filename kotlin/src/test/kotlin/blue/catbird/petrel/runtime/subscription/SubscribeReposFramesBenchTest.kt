package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.core.cbor.DagCbor
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assumptions.assumeTrue
import org.junit.jupiter.api.Test
import java.io.DataInputStream
import java.io.File
import java.util.Base64
import kotlin.random.Random

/**
 * Opt-in checks for the relay frame decoder.
 *
 * - `PETREL_RELAY_FRAMES=<path>`: a capture of binary frames, each preceded by a 4-byte
 *   big-endian length. Every frame must decode to the same value on the direct and JSON paths.
 * - `PETREL_RELAY_BENCH=1`: a plain-loop timing of both paths, interleaved, on synthetic
 *   frames and (if set) the capture. Results go to stdout as `BENCH ...` lines.
 */
class SubscribeReposFramesBenchTest {

    private fun captureFrames(): List<ByteArray>? {
        val path = System.getenv("PETREL_RELAY_FRAMES") ?: return null
        val frames = ArrayList<ByteArray>()
        DataInputStream(File(path).inputStream().buffered()).use { input ->
            while (input.available() > 0) {
                val len = input.readInt()
                frames.add(ByteArray(len).also { input.readFully(it) })
            }
        }
        return frames
    }

    private fun syntheticFrames(count: Int = 300): List<ByteArray> {
        val random = Random(42)
        val header = DagCbor.encodeJson(
            buildJsonObject {
                put("op", 1)
                put("t", "#commit")
            }
        )
        val cid = "bafyreie5737gdxlw5i64vzichcalba3z2v5n6icifvx5xytvske7mr3hpm"
        return (0 until count).map { i ->
            val blocks = random.nextBytes(1_500 + random.nextInt(6_000))
            header + DagCbor.encodeJson(
                buildJsonObject {
                    put("seq", 9_000_000_000L + i)
                    put("rebase", false)
                    put("tooBig", false)
                    put("repo", "did:plc:ewvi7nxzyoun6zhxrhs64oiz")
                    put("commit", buildJsonObject { put("\$link", cid) })
                    put("rev", "3kzyx2abcde2a")
                    put("since", JsonNull)
                    put("blocks", buildJsonObject { put("\$bytes", Base64.getEncoder().withoutPadding().encodeToString(blocks)) })
                    put(
                        "ops",
                        buildJsonArray {
                            repeat(1 + i % 3) { j ->
                                add(
                                    buildJsonObject {
                                        put("action", "create")
                                        put("path", "app.bsky.feed.post/3kzyx2abcd${j}a")
                                        put("cid", buildJsonObject { put("\$link", cid) })
                                    }
                                )
                            }
                        }
                    )
                    put("blobs", buildJsonArray { })
                    put("prevData", buildJsonObject { put("\$link", cid) })
                    put("time", "2024-05-01T12:34:56.789Z")
                }
            )
        }
    }

    @Test
    fun captureDecodesIdenticallyOnBothPaths() {
        val frames = captureFrames()
        assumeTrue(frames != null, "PETREL_RELAY_FRAMES not set")
        var directHits = 0
        for ((index, frame) in frames!!.withIndex()) {
            assertEquals(decodeSubscribeReposFrameViaJson(frame), decodeSubscribeReposFrame(frame), "frame $index")
            if (decodeSubscribeReposDirect(frame, CborBudget()) != null) directHits++
        }
        println("BENCH capture frames=${frames.size} directHits=$directHits")
    }

    @Test
    fun benchmarkDirectVersusJson() {
        assumeTrue(System.getenv("PETREL_RELAY_BENCH") == "1", "PETREL_RELAY_BENCH not set")
        val sets = buildList {
            add("synthetic" to syntheticFrames())
            captureFrames()?.let { add("capture" to it) }
        }
        for ((name, frames) in sets) {
            val bytes = frames.sumOf { it.size.toLong() }
            val viaJson = { for (f in frames) sink = decodeSubscribeReposFrameViaJson(f) }
            val direct = { for (f in frames) sink = decodeSubscribeReposFrame(f) }
            repeat(300) {
                viaJson()
                direct()
            }
            val jsonTimes = ArrayList<Double>()
            val directTimes = ArrayList<Double>()
            for (round in 0 until 40) {
                val order = if (round % 2 == 0) listOf(viaJson to jsonTimes, direct to directTimes)
                else listOf(direct to directTimes, viaJson to jsonTimes)
                for ((body, out) in order) {
                    val reps = 10
                    val start = System.nanoTime()
                    repeat(reps) { body() }
                    out.add((System.nanoTime() - start) / 1e6 / reps)
                }
            }
            println(
                "BENCH $name frames=${frames.size} bytes=$bytes " +
                    "json median=${"%.3f".format(median(jsonTimes))}ms min=${"%.3f".format(jsonTimes.min())}ms " +
                    "direct median=${"%.3f".format(median(directTimes))}ms min=${"%.3f".format(directTimes.min())}ms " +
                    "(per pass of all frames, 40 interleaved rounds x 10 passes)"
            )
        }
    }

    private fun median(values: List<Double>): Double = values.sorted().let { it[it.size / 2] }

    companion object {
        @Volatile
        @JvmStatic
        var sink: Any? = null
    }
}
