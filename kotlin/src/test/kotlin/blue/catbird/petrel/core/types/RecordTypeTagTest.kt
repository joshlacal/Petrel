package blue.catbird.petrel.core.types

import blue.catbird.petrel.generated.AppBskyActorProfile
import blue.catbird.petrel.generated.AppBskyFeedLike
import blue.catbird.petrel.generated.AppBskyFeedPost
import blue.catbird.petrel.generated.AppBskyFeedRepost
import blue.catbird.petrel.generated.AppBskyRichtextFacetByteSlice
import blue.catbird.petrel.generated.AppBskyGraphBlock
import blue.catbird.petrel.generated.AppBskyGraphFollow
import blue.catbird.petrel.generated.ComAtprotoRepoStrongRef
import blue.catbird.petrel.network.DEFAULT_JSON
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import kotlinx.serialization.SerializationException
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class RecordTypeTagTest {

    @Test
    fun `standalone record classes expose exact Lexicon TYPE_IDENTIFIER`() {
        assertEquals("app.bsky.feed.post", AppBskyFeedPost.TYPE_IDENTIFIER)
        assertEquals("app.bsky.richtext.facet#byteSlice", AppBskyRichtextFacetByteSlice.TYPE_IDENTIFIER)
        assertEquals("app.bsky.feed.like", AppBskyFeedLike.TYPE_IDENTIFIER)
        assertEquals("app.bsky.feed.repost", AppBskyFeedRepost.TYPE_IDENTIFIER)
        assertEquals("app.bsky.graph.follow", AppBskyGraphFollow.TYPE_IDENTIFIER)
        assertEquals("app.bsky.graph.block", AppBskyGraphBlock.TYPE_IDENTIFIER)
        assertEquals("app.bsky.actor.profile", AppBskyActorProfile.TYPE_IDENTIFIER)
    }

    @Test
    fun `standalone record JSON encoding emits $type first and round-trips cleanly`() {
        val post = AppBskyFeedPost(
            text = "Hello from Petrel Kotlin!",
            createdAt = ATProtocolDate("2026-11-30T18:00:00.000Z"),
        )
        val encoded = DEFAULT_JSON.encodeToString(post)
        assertTrue(encoded.startsWith("{\"\$type\":\"app.bsky.feed.post\","))

        val parsedObj = DEFAULT_JSON.parseToJsonElement(encoded).jsonObject
        assertEquals("\$type", parsedObj.keys.first())
        assertEquals("app.bsky.feed.post", parsedObj["\$type"]?.jsonPrimitive?.content)

        // Round-trip under DEFAULT_JSON (ignoreUnknownKeys = true)
        val decoded = DEFAULT_JSON.decodeFromString<AppBskyFeedPost>(encoded)
        assertEquals(post, decoded)

        // Round-trip when $type is omitted from wire JSON
        val untagged = """{"text":"Hello from Petrel Kotlin!","createdAt":"2026-11-30T18:00:00.000Z"}"""
        assertEquals(post, DEFAULT_JSON.decodeFromString<AppBskyFeedPost>(untagged))

        // Round-trip under strict Json (ignoreUnknownKeys = false)
        val strictJson = Json { ignoreUnknownKeys = false }
        assertEquals(post, strictJson.decodeFromString<AppBskyFeedPost>(encoded))
        assertEquals(post, strictJson.decodeFromString<AppBskyFeedPost>(untagged))

        // Strict Json rejects mismatched $type
        val wrongType = """{"${'$'}type":"app.bsky.feed.like","text":"hi","createdAt":"2026-11-30T18:00:00.000Z"}"""
        assertFailsWith<SerializationException> {
            strictJson.decodeFromString<AppBskyFeedPost>(wrongType)
        }
    }

    @Test
    fun strictJsonKeepsNestedUnionDiscriminatorsAndRejectsUnknownMemberFields() {
        val wire = """{"text":"#xyz","createdAt":"2026-11-30T18:00:00.000Z","facets":[{"index":{"byteStart":0,"byteEnd":4},"features":[{"${'$'}type":"app.bsky.richtext.facet#tag","tag":"xyz"}]}]}"""
        val original = DEFAULT_JSON.decodeFromString<AppBskyFeedPost>(wire)
        val encoded = Json.encodeToString(original)
        assertEquals(original, Json.decodeFromString<AppBskyFeedPost>(encoded))
        val extra = wire.replace(""""tag":"xyz"""", """"tag":"xyz","other":1""")
        assertFailsWith<SerializationException> { Json.decodeFromString<AppBskyFeedPost>(extra) }
    }

    @Test
    fun `positional and default-argument record constructors remain source-compatible`() {
        val ref = ComAtprotoRepoStrongRef(
            uri = ATProtocolURI("at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3k2yihcrp6f2c"),
            cid = CID("bafyreihffx5a2e7k5uwf6r2b5n6b2y2f6u3b4v5c6x7z8a9b2c3d4e5f6a"),
        )
        // Positional constructor call
        val like = AppBskyFeedLike(ref, ATProtocolDate("2026-11-30T18:00:00.000Z"))
        val likeJson = DEFAULT_JSON.encodeToJsonElement(AppBskyFeedLike.serializer(), like).jsonObject
        assertEquals("app.bsky.feed.like", likeJson["\$type"]?.jsonPrimitive?.content)

        // Zero-arg constructor call (all fields optional)
        val emptyProfile = AppBskyActorProfile()
        val profileStr = DEFAULT_JSON.encodeToString(emptyProfile)
        assertEquals("""{"${'$'}type":"app.bsky.actor.profile"}""", profileStr)
    }
}
