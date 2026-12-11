package blue.catbird.petrel.core.types

import blue.catbird.petrel.auth.dpop.EcPublicJwk
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.cbor.DagCbor
import blue.catbird.petrel.generated.AppBskyActorProfile
import blue.catbird.petrel.generated.AppBskyFeedPost
import blue.catbird.petrel.network.DEFAULT_JSON
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlinx.serialization.KSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/**
 * Fields whose value is a fixed wire constant (the blob `$type` discriminator, a JWK's `kty` and
 * `crv`) must be written even when the Json configuration leaves `encodeDefaults` off, which is
 * the kotlinx.serialization default and the setting of [DEFAULT_JSON].
 */
class WireConstantEncodingTest {

    private val blobCid = CidV1.forRaw("petrel wire-constant test image".encodeToByteArray()).toString()

    private fun blobJson(size: Int) =
        """{"${'$'}type":"blob","ref":{"${'$'}link":"$blobCid"},"mimeType":"image/jpeg","size":$size}"""

    private val postJson =
        """{"${'$'}type":"app.bsky.feed.post","createdAt":"2026-12-01T00:00:00.000Z",""" +
            """"embed":{"${'$'}type":"app.bsky.embed.images","images":[{"alt":"a",""" +
            """"aspectRatio":{"height":2,"width":1},"image":${blobJson(1234)}}]},"text":"hi"}"""

    private val profileJson =
        """{"${'$'}type":"app.bsky.actor.profile","avatar":${blobJson(100)},""" +
            """"banner":${blobJson(200)},"displayName":"Petrel"}"""

    private fun <T> assertJsonRoundTrip(json: Json, serializer: KSerializer<T>, source: String) {
        val model = json.decodeFromString(serializer, source)
        val encoded = json.encodeToJsonElement(serializer, model)
        assertEquals(Json.parseToJsonElement(source), encoded)
    }

    private fun <T> assertTypedDagCborRoundTrip(json: Json, serializer: KSerializer<T>, source: String) {
        val original = DagCbor.encode(DagCbor.fromJsonRecord(source))
        val model = json.decodeFromJsonElement(serializer, DagCbor.decodeToJson(original))
        val reencoded = DagCbor.encodeJson(json.encodeToJsonElement(serializer, model))
        assertContentEquals(original, reencoded)
        assertEquals(CidV1.forDagCbor(original), CidV1.forDagCbor(reencoded))
    }

    @Test
    fun `Blob encodes its type discriminator without encodeDefaults`() {
        val blob = Blob(ref = ATProtoLink(blobCid), mimeType = "image/png", size = 7)
        for (json in listOf(Json, DEFAULT_JSON, Json { explicitNulls = false })) {
            val encoded = json.encodeToJsonElement(Blob.serializer(), blob).jsonObject
            assertEquals("blob", encoded["\$type"]?.jsonPrimitive?.content)
        }
    }

    @Test
    fun `post with image round-trips through DEFAULT_JSON`() =
        assertJsonRoundTrip(DEFAULT_JSON, AppBskyFeedPost.serializer(), postJson)

    @Test
    fun `profile with avatar and banner round-trips through DEFAULT_JSON`() =
        assertJsonRoundTrip(DEFAULT_JSON, AppBskyActorProfile.serializer(), profileJson)

    @Test
    fun `post with image keeps bytes and CID through the typed DAG-CBOR path`() {
        assertTypedDagCborRoundTrip(DEFAULT_JSON, AppBskyFeedPost.serializer(), postJson)
        assertTypedDagCborRoundTrip(Json(DEFAULT_JSON) { encodeDefaults = true; explicitNulls = false }, AppBskyFeedPost.serializer(), postJson)
    }

    @Test
    fun `profile with avatar and banner keeps bytes and CID through the typed DAG-CBOR path`() {
        assertTypedDagCborRoundTrip(DEFAULT_JSON, AppBskyActorProfile.serializer(), profileJson)
        assertTypedDagCborRoundTrip(Json(DEFAULT_JSON) { encodeDefaults = true; explicitNulls = false }, AppBskyActorProfile.serializer(), profileJson)
    }

    @Test
    fun `EcPublicJwk encodes kty and crv without encodeDefaults`() {
        val jwk = EcPublicJwk(x = "x-coordinate", y = "y-coordinate")
        for (json in listOf(Json, DEFAULT_JSON)) {
            val encoded: JsonObject = json.encodeToJsonElement(EcPublicJwk.serializer(), jwk).jsonObject
            assertEquals("EC", encoded["kty"]?.jsonPrimitive?.content)
            assertEquals("P-256", encoded["crv"]?.jsonPrimitive?.content)
        }
    }
}
