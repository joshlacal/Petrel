package blue.catbird.petrel.serialization

import blue.catbird.petrel.generated.AppBskyFeedPost
import blue.catbird.petrel.generated.AppBskyRichtextFacetFeaturesUnion
import blue.catbird.petrel.network.DEFAULT_JSON
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.*
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse

class RecordExtraFieldsTest {
    private val original = DEFAULT_JSON.parseToJsonElement(
        """{
            "${'$'}type":"app.bsky.feed.post","text":"original","createdAt":"2024-01-01T00:00:00.000Z",
            "future":{"nested":[true,null,42]},
            "facets":[
                {"index":{"byteStart":0,"byteEnd":1,"futureRange":"A"},"futureFacet":"first","features":[
                    {"${'$'}type":"app.bsky.richtext.facet#tag","tag":"a","futureTag":null}
                ]},
                {"index":{"byteStart":1,"byteEnd":2},"futureFacet":"second","features":[]}
            ]
        }"""
    ).jsonObject

    @Test
    fun editsRetainFutureFieldsAtEveryRecordBoundary() {
        val record = DEFAULT_JSON.decodeFromJsonElement<AppBskyFeedPost>(original)
        val (first, second) = record.facets!!
        assertEquals(original["future"], record.extraFields["future"])
        assertEquals(JsonPrimitive("A"), first.index.extraFields["futureRange"])
        val feature = first.features.single() as AppBskyRichtextFacetFeaturesUnion.Tag
        assertEquals(JsonNull, feature.value.extraFields["futureTag"])
        val edited = record.copy(text = "edited", facets = listOf(second, first.copy(index = first.index.copy(byteEnd = 3))))
        val wire = DEFAULT_JSON.encodeToJsonElement(edited).jsonObject
        assertEquals(original["future"], wire["future"])
        val facets = wire.getValue("facets").jsonArray
        assertEquals(JsonPrimitive("second"), facets[0].jsonObject["futureFacet"])
        assertEquals(JsonPrimitive("first"), facets[1].jsonObject["futureFacet"])
        val range = facets[1].jsonObject.getValue("index").jsonObject
        assertEquals(JsonPrimitive(3), range["byteEnd"])
        assertEquals(JsonPrimitive("A"), range["futureRange"])
        val tag = facets[1].jsonObject.getValue("features").jsonArray.single().jsonObject
        assertEquals(JsonNull, tag["futureTag"])
        assertEquals(JsonPrimitive("app.bsky.richtext.facet#tag"), tag["\$type"])
    }

    @Test
    fun typedPropertiesAndCanonicalTagWinAndStrictDecodingStillRejectsUnknownKeys() {
        val record = DEFAULT_JSON.decodeFromJsonElement<AppBskyFeedPost>(original)
        val edited = record.copy(facets = null, extraFields = record.extraFields + mapOf(
            "text" to JsonPrimitive("spoofed"), "\$type" to JsonPrimitive("wrong"), "facets" to JsonArray(emptyList()),
        ))
        val wire = DEFAULT_JSON.encodeToJsonElement(edited).jsonObject
        assertEquals(JsonPrimitive("original"), wire["text"])
        assertEquals(JsonPrimitive("app.bsky.feed.post"), wire["\$type"])
        assertFalse("facets" in wire)
        assertFailsWith<SerializationException> { Json.decodeFromJsonElement<AppBskyFeedPost>(original) }
    }
}
