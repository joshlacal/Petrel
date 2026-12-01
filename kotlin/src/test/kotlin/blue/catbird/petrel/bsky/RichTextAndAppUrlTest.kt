package blue.catbird.petrel.bsky

import blue.catbird.petrel.core.types.ATProtocolURI
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.URI
import blue.catbird.petrel.generated.AppBskyFeedPostEntity
import blue.catbird.petrel.generated.AppBskyFeedPostTextSlice
import blue.catbird.petrel.generated.AppBskyRichtextFacet
import blue.catbird.petrel.generated.AppBskyRichtextFacetByteSlice
import blue.catbird.petrel.generated.AppBskyRichtextFacetFeaturesUnion
import blue.catbird.petrel.generated.AppBskyRichtextFacetLink
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

class RichTextAndAppUrlTest {

    private val vectorJson = Json { ignoreUnknownKeys = true }

    @Serializable
    private data class DetectionVectors(
        val segments: List<SegmentCase>,
        val tags: List<TagCase>,
        val cashtags: List<TagCase>,
    )

    @Serializable
    private data class SegmentCase(
        val text: String,
        val segments: List<List<String>>,
    )

    @Serializable
    private data class TagCase(
        val text: String,
        val tags: List<String>,
        val indices: List<TagIndex>,
    )

    @Serializable
    private data class TagIndex(
        val byteStart: Long,
        val byteEnd: Long,
    )

    private fun vectorFile(rel: String): File {
        val candidates = listOf(
            File("../Tests/PetrelTests/Vectors/$rel"),
            File("Tests/PetrelTests/Vectors/$rel"),
        )
        return candidates.firstOrNull { it.isFile }
            ?: error("Missing vector file $rel (cwd=${System.getProperty("user.dir")})")
    }

    private fun emptyFacet(start: Int, end: Int) = AppBskyRichtextFacet(
        index = AppBskyRichtextFacetByteSlice(byteStart = start.toLong(), byteEnd = end.toLong()),
        features = emptyList(),
    )

    @Test
    fun richTextOfficialDetectionVectorsSegmentsTagsAndCashtags() = runBlocking {
        val raw = vectorFile("richtext/detection.json").readText()
        val vectors = vectorJson.decodeFromString<DetectionVectors>(raw)
        assertEquals(40, vectors.segments.size)
        assertEquals(39, vectors.tags.size)
        assertEquals(18, vectors.cashtags.size)

        val fakeResolver: suspend (String) -> DID? = { handle ->
            runCatching { DID.parse("did:fake:$handle") }.getOrNull()
        }

        for (case in vectors.segments) {
            val rt = RichText.fromText(case.text)
            rt.detectFacets(fakeResolver)
            val actual = rt.segments().map { seg ->
                when {
                    seg.facet == null -> listOf(seg.text)
                    seg.mention != null -> listOf(seg.text, seg.mention!!.did.value)
                    seg.link != null -> listOf(seg.text, seg.link!!.uri.value)
                    else -> listOf(seg.text, "")
                }
            }
            assertEquals(case.segments, actual, "segment vector mismatch for input: ${case.text}")
        }

        for (case in vectors.tags) {
            val rt = RichText.fromText(case.text)
            rt.detectFacets(fakeResolver)
            val tags = ArrayList<String>()
            val indices = ArrayList<TagIndex>()
            for (seg in rt.segments()) {
                val f = seg.facet ?: continue
                seg.tag?.let { tags.add(it.tag) }
                indices.add(TagIndex(f.index.byteStart, f.index.byteEnd))
            }
            assertEquals(case.tags, tags, "tag vector mismatch for input: ${case.text}")
            assertEquals(case.indices, indices, "tag indices mismatch for input: ${case.text}")
        }

        for (case in vectors.cashtags) {
            val rt = RichText.fromText(case.text)
            rt.detectFacetsWithoutResolution()
            val tags = ArrayList<String>()
            val indices = ArrayList<TagIndex>()
            for (seg in rt.segments()) {
                val f = seg.facet ?: continue
                val t = seg.tag ?: continue
                if (t.tag.startsWith('$')) {
                    tags.add(t.tag)
                    indices.add(TagIndex(f.index.byteStart, f.index.byteEnd))
                }
            }
            assertEquals(case.tags, tags, "cashtag vector mismatch for input: ${case.text}")
            assertEquals(case.indices, indices, "cashtag indices mismatch for input: ${case.text}")
        }
    }

    @Test
    fun richTextUtf16EntitiesGraphemeLimitsAndUnicodeConjuncts() {
        val family = "👨\u200d👩\u200d👧\u200d👧"
        val rt = RichText(
            text = "test",
            entities = listOf(
                AppBskyFeedPostEntity(AppBskyFeedPostTextSlice(0, 1), "link", "https://example.com"),
                AppBskyFeedPostEntity(AppBskyFeedPostTextSlice(1, 2), "mention", "did:plc:1234"),
                AppBskyFeedPostEntity(AppBskyFeedPostTextSlice(2, 3), "other", "dropped"),
            ),
        )
        assertEquals(2, rt.facets.size)
        assertEquals(0L to 1L, rt.facets[0].index.byteStart to rt.facets[0].index.byteEnd)
        assertEquals(1L to 2L, rt.facets[1].index.byteStart to rt.facets[1].index.byteEnd)

        val fam3 = "$family$family$family"
        val rtUtf16 = RichText(
            text = fam3,
            entities = listOf(
                AppBskyFeedPostEntity(AppBskyFeedPostTextSlice(0, 11), "link", "https://example.com"),
                AppBskyFeedPostEntity(AppBskyFeedPostTextSlice(11, 22), "mention", "did:plc:1234"),
                AppBskyFeedPostEntity(AppBskyFeedPostTextSlice(22, 33), "other", "dropped"),
            ),
        )
        assertEquals(
            listOf(0L to 25L, 25L to 50L),
            rtUtf16.facets.map { it.index.byteStart to it.index.byteEnd },
        )

        assertEquals(6, RichText.fromText("Hello!").utf8Length)
        assertEquals(6, RichText.fromText("Hello!").graphemeLength)
        assertEquals(25, RichText.fromText(family).utf8Length)
        assertEquals(1, RichText.fromText(family).graphemeLength)
        val mixed = "$family🔥 good!✅"
        assertEquals(38, RichText.fromText(mixed).utf8Length)
        assertEquals(9, RichText.fromText(mixed).graphemeLength)

        assertFalse(RichText.fromText("a".repeat(300)).exceedsPostLimits)
        assertTrue(RichText.fromText("a".repeat(301)).exceedsPostLimits)
        assertTrue(RichText.fromText(family.repeat(300)).exceedsPostLimits)
        assertFalse(RichText.fromText(family.repeat(120)).exceedsPostLimits)

        // UAX #29 GB9c Indic conjuncts, GB4/GB5 control breaks, GB11 double-ZWJ resets
        assertEquals(1, RichText.fromText("क्ष").graphemeLength)
        assertEquals(1, RichText.fromText("क्ष्त").graphemeLength)
        assertEquals(151, RichText.fromText("क्ष".repeat(151)).graphemeLength)
        assertFalse(RichText.fromText("क्ष".repeat(300)).exceedsPostLimits)
        assertTrue(RichText.fromText("क्ष".repeat(301)).exceedsPostLimits)
        assertEquals(2, RichText.fromText("\n\u0301").graphemeLength)
        assertEquals(2, RichText.fromText("\r\n\u0301").graphemeLength)
        assertEquals(2, RichText.fromText("👩\u200d\u200d👩").graphemeLength)
        assertEquals(1, RichText.fromText("👩\ufe0f\u200d👩").graphemeLength)
    }

    @Test
    fun malformedFacetOffsetsLeaveDisplayTextIntact() {
        val richText = RichText("😀 cat", listOf(
            emptyFacet(1, 3), // splits an emoji
            emptyFacet(3, 6),
            emptyFacet(5, 8),
            emptyFacet(8, 10), // extends beyond text
            AppBskyRichtextFacet(AppBskyRichtextFacetByteSlice(4_294_967_301L, 4_294_967_304L), emptyList()),
        ))
        val segments = richText.segments()
        assertEquals(listOf("😀 ", "cat"), segments.map { it.text })
        assertNull(segments.first().facet)
        assertNotNull(segments.last().facet)
    }

    @Test
    fun richTextInsertDeleteSanitizeShortenAndSafeLinkUri() {
        val family = "👨\u200d👩\u200d👧\u200d👧"
        val base = RichText("hello world", facets = listOf(emptyFacet(2, 7)))

        val before = base.copy().insert("test", 0)
        assertEquals("testhello world", before.text)
        assertEquals("llo w", before.slice(before.facets[0].index.byteStart, before.facets[0].index.byteEnd))

        val inner = base.copy().insert("test", 4)
        assertEquals("helltesto world", inner.text)
        assertEquals("lltesto w", inner.slice(inner.facets[0].index.byteStart, inner.facets[0].index.byteEnd))

        val fat = base.copy().insert(family, 0)
        assertEquals(27L to 32L, fat.facets[0].index.byteStart to fat.facets[0].index.byteEnd)
        assertEquals("llo w", fat.slice(27, 32))

        val del = base.copy().delete(0, 9)
        assertEquals("ld", del.text)
        assertTrue(del.facets.isEmpty())

        // Mid-UTF-8 insert & delete do not drift downstream facets
        val midIns = RichText.fromText("😀 ").appendLink("hello", "https://example.com")
        midIns.insert("X", 1)
        assertEquals("hello", midIns.slice(midIns.facets[0].index.byteStart, midIns.facets[0].index.byteEnd))

        val midDel = RichText.fromText("😀 ").appendLink("world", "https://example.com")
        midDel.delete(1, 3)
        assertEquals("world", midDel.slice(midDel.facets[0].index.byteStart, midDel.facets[0].index.byteEnd))

        // Sanitize 2,000 newline runs
        val sb = StringBuilder()
        val manyFacets = ArrayList<AppBskyRichtextFacet>(2000)
        var byteOffset = 0
        val exampleLink = AppBskyRichtextFacetFeaturesUnion.Link(AppBskyRichtextFacetLink(URI.parse("https://example.com")))
        for (i in 0 until 2000) {
            val word = "w$i"
            sb.append(word)
            val end = byteOffset + word.length
            manyFacets.add(AppBskyRichtextFacet(AppBskyRichtextFacetByteSlice(byteOffset.toLong(), end.toLong()), listOf(exampleLink)))
            sb.append("\n\n\n\n")
            byteOffset = end + 4
        }
        val sanitized = RichText(sb.toString(), facets = manyFacets).sanitized(true)
        assertFalse(sanitized.text.contains("\n\n\n"))
        assertEquals(2000, sanitized.facets.size)
        for (i in 0 until 2000) {
            val f = sanitized.facets[i]
            assertEquals("w$i", sanitized.slice(f.index.byteStart, f.index.byteEnd))
        }

        // URL shortening & safeLinkUri
        assertEquals("example.com/a/very/long/...", RichText.shortenedUrl("https://example.com/a/very/long/path?query=1#frag"))
        assertEquals("example.com/short", RichText.shortenedUrl("https://example.com/short"))

        val withLink = RichText.fromText("")
            .append("See ")
            .appendLink("https://example.com/a/very/long/path/here", "https://example.com/a/very/long/path/here")
            .append("!")
        val shortened = withLink.shorteningLinks()
        assertEquals("See example.com/a/very/long/...!", shortened.text)
        assertEquals("https://example.com/a/very/long/path/here", shortened.segments()[1].safeLinkUri())

        for (dangerous in listOf(
            "javascript:alert(1)",
            "JAVASCRIPT:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "vbscript:msgbox(1)",
            "file:///etc/passwd",
            "ftp://example.com/file",
            "mailto:alice@example.com",
        )) {
            val seg = RichTextSegment.withFacet(
                "click",
                AppBskyRichtextFacet(
                    AppBskyRichtextFacetByteSlice(0, 5),
                    listOf(AppBskyRichtextFacetFeaturesUnion.Link(AppBskyRichtextFacetLink(URI.parse(dangerous)))),
                ),
            )
            assertNotNull(seg.link)
            assertNull(seg.safeLinkUri(), "Expected safeLinkUri rejection for $dangerous")
        }

        // Domain & TLD table checks
        assertEquals(1436, RichText.allTlds().size)
        val cjk = RichText.fromText("こんにちは @alice.test を見て https://例.example.com/パス #東京 \$btc")
        val slices = RichText.detect(cjk.text).map { cjk.slice(it.byteStart, it.byteEnd) }
        assertEquals(listOf("@alice.test", "https://例.example.com/パス", "#東京", "\$btc"), slices)
    }

    @Test
    fun bskyAppUrlRoundTripsPercentEncodingAndSecurityRejections() {
        val aliceDid = "did:plc:z72i7hdynmk6r22z27h6tvur"
        val cases = listOf(
            "at://$aliceDid" to "https://bsky.app/profile/$aliceDid",
            "at://$aliceDid/app.bsky.feed.post/3kabcdefghi2a" to "https://bsky.app/profile/$aliceDid/post/3kabcdefghi2a",
            "at://$aliceDid/app.bsky.feed.generator/whats-hot" to "https://bsky.app/profile/$aliceDid/feed/whats-hot",
            "at://$aliceDid/app.bsky.graph.list/3klist" to "https://bsky.app/profile/$aliceDid/lists/3klist",
            "at://$aliceDid/app.bsky.graph.starterpack/3kpack" to "https://bsky.app/starter-pack/$aliceDid/3kpack",
            "at://bsky.app/app.bsky.feed.post/3kabc" to "https://bsky.app/profile/bsky.app/post/3kabc",
        )
        for ((atUriStr, webUrl) in cases) {
            val uri = ATProtocolURI.parse(atUriStr)
            assertEquals(webUrl, BskyAppUrl.urlFor(uri))
            assertEquals(uri, BskyAppUrl.atUriFromUrl(webUrl))
        }

        assertEquals(
            "https://bsky.app/profile/alice.example/post/3kabc",
            BskyAppUrl.urlFor("at://$aliceDid/app.bsky.feed.post/3kabc", handle = "alice.example"),
        )
        assertNull(BskyAppUrl.urlFor("at://$aliceDid/app.bsky.feed.post/3kabc", handle = "not a handle"))
        assertEquals(
            "https://staging.example/profile/$aliceDid/post/3kabc",
            BskyAppUrl.urlFor("at://$aliceDid/app.bsky.feed.post/3kabc", host = "staging.example"),
        )
        assertEquals("https://bsky.app/profile/$aliceDid", BskyAppUrl.urlFor("at://$aliceDid/app.bsky.actor.profile/self"))
        assertEquals(
            ATProtocolURI.parse("at://alice.example/app.bsky.graph.starterpack/3kpack"),
            BskyAppUrl.atUriFromUrl("https://bsky.app/start/alice.example/3kpack"),
        )
        assertEquals(
            ATProtocolURI.parse("at://alice.example"),
            BskyAppUrl.atUriFromUrl("https://staging.example/profile/alice.example", setOf("Staging.Example")),
        )

        // did:web percent-encoding round-trip (`%3A` <-> `%253A`)
        val didWeb = "did:web:example.com%3A8443"
        val webPost = BskyAppUrl.urlFor("at://$didWeb/app.bsky.feed.post/3kabcdefghi2a")
        assertEquals("https://bsky.app/profile/did:web:example.com%253A8443/post/3kabcdefghi2a", webPost)
        assertEquals(
            ATProtocolURI.parse("at://$didWeb/app.bsky.feed.post/3kabcdefghi2a"),
            BskyAppUrl.atUriFromUrl(webPost!!),
        )

        for (bad in listOf(
            "http://bsky.app/profile/alice.example",
            "https://evil@bsky.app/profile/alice.example",
            "https://user:pass@bsky.app/profile/alice.example",
            "https://bsky.app:8443/profile/alice.example",
            "https://bsky.app:80/profile/alice.example",
            "https://example.com/profile/alice.example/post/3kabc",
            "https://bsky.app/profile/alice.example%2Fextra/post/3kabc",
            "https://bsky.app/profile/alice.example/post/3k%2Fabc",
            "https://bsky.app/profile/alice.example%2",
            "https://bsky.app/profile/alice.example%ZZ",
        )) {
            assertNull(BskyAppUrl.atUriFromUrl(bad), "Expected BskyAppUrl rejection for $bad")
        }
    }
}
