package blue.catbird.petrel.core.types

import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.KSerializer
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonDecoder
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonEncoder
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject

/** Keeps future fields on a record or embedded value through typed Kotlin reads, copies and writes. */
@OptIn(ExperimentalSerializationApi::class)
abstract class ExtensibleLexiconSerializer<T>(
    typeIdentifier: String,
    generated: KSerializer<T>,
    private val extraFields: (T) -> Map<String, JsonElement>,
    private val withFields: (T, Map<String, JsonElement>) -> T,
) : RecordTaggedSerializer<T>(typeIdentifier, generated) {
    private val wireNames = (0 until descriptor.elementsCount).mapTo(mutableSetOf(), descriptor::getElementName)

    private fun fieldNames(json: Json): Set<String> {
        val strategy = json.configuration.namingStrategy ?: return wireNames
        return (0 until descriptor.elementsCount).mapTo(mutableSetOf()) { index ->
            strategy.serialNameForJson(descriptor, index, descriptor.getElementName(index))
        }
    }

    override fun deserialize(decoder: Decoder): T {
        if (decoder !is JsonDecoder || !decoder.json.configuration.ignoreUnknownKeys) {
            return if (typeIdentifier.isEmpty()) generated.deserialize(decoder) else super.deserialize(decoder)
        }
        val element = decoder.decodeJsonElement()
        val value = decoder.json.decodeFromJsonElement(generated, element)
        if (element !is JsonObject) return value
        val known = fieldNames(decoder.json)
        var extras: MutableMap<String, JsonElement>? = null
        for ((key, property) in element) {
            if (key != "\$type" && key !in known) {
                if (extras == null) extras = LinkedHashMap()
                extras[key] = property
            }
        }
        return if (extras == null) value else withFields(value, extras)
    }

    override fun serialize(encoder: Encoder, value: T) {
        if (encoder is JsonEncoder) serializeJson(encoder, value, typeIdentifier)
        else generated.serialize(encoder, value)
    }

    internal fun serializeJson(encoder: JsonEncoder, value: T, discriminator: String) {
        val extras = extraFields(value)
        if (extras.isEmpty()) {
            if (discriminator.isEmpty()) generated.serialize(encoder, value)
            else encodeTypedUnionVariant(encoder, discriminator, generated, value)
            return
        }
        val known = fieldNames(encoder.json)
        val encoded = encoder.json.encodeToJsonElement(generated, value).jsonObject
        val fields = LinkedHashMap<String, JsonElement>(encoded.size + extras.size + 1)
        if (discriminator.isNotEmpty()) fields["\$type"] = JsonPrimitive(discriminator)
        fields.putAll(encoded)
        for ((key, property) in extras) {
            if (key != "\$type" && key !in known) fields[key] = property
        }
        encoder.encodeJsonElement(JsonObject(fields))
    }
}
