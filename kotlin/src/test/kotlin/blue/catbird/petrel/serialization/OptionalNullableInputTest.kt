package blue.catbird.petrel.serialization

import blue.catbird.petrel.generated.ComAtprotoRepoPutRecordInput
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse

class OptionalNullableInputTest {
    @OptIn(ExperimentalSerializationApi::class)
    @Test
    fun `putRecord preserves absent null and concrete compare-and-swap values`() {
        val base = Json.parseToJsonElement(
            """{"repo":"did:plc:alice","collection":"app.bsky.feed.post","rkey":"self","record":{}}"""
        ).jsonObject
        val cid = JsonPrimitive("bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a")
        for (defaults in listOf(false, true)) for (nulls in listOf(false, true)) {
            val json = Json { encodeDefaults = defaults; explicitNulls = nulls }
            val omitted = json.decodeFromJsonElement(ComAtprotoRepoPutRecordInput.serializer(), base)
            assertFalse(omitted.swapRecordIsExplicitNull)
            for (field in listOf(null, JsonNull, cid)) {
                val raw = buildJsonObject {
                    base.forEach { (k, v) -> put(k, v) }
                    if (field != null) put("swapRecord", field)
                }
                val parsed = json.decodeFromJsonElement(ComAtprotoRepoPutRecordInput.serializer(), raw)
                assertEquals(field === JsonNull, parsed.swapRecordIsExplicitNull)
                val encoded = json.encodeToJsonElement(ComAtprotoRepoPutRecordInput.serializer(), parsed.copy(rkey = "next"))
                assertEquals(field, encoded.jsonObject["swapRecord"])
            }
            val conditional = omitted.copy(swapRecordIsExplicitNull = true)
            assertEquals(JsonNull, json.encodeToJsonElement(ComAtprotoRepoPutRecordInput.serializer(), conditional).jsonObject["swapRecord"])
        }
    }
}
