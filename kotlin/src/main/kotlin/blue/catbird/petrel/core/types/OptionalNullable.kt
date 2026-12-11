package blue.catbird.petrel.core.types

import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.builtins.nullable
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder

/** Presence of an optional Lexicon field that explicitly allows null. */
@Serializable(with = OptionalNullableSerializer::class)
sealed interface OptionalNullable<out T : Any> {
    data object Absent : OptionalNullable<Nothing>
    data object Null : OptionalNullable<Nothing>
    data class Value<T : Any>(val value: T) : OptionalNullable<T>

    fun valueOrNull(): T? = (this as? Value)?.value
}

@OptIn(ExperimentalSerializationApi::class)
class OptionalNullableSerializer<T : Any>(private val valueSerializer: KSerializer<T>) : KSerializer<OptionalNullable<T>> {
    override val descriptor = valueSerializer.nullable.descriptor

    override fun serialize(encoder: Encoder, value: OptionalNullable<T>) {
        when (value) {
            OptionalNullable.Absent -> throw SerializationException("An absent field must be omitted by its container")
            OptionalNullable.Null -> encoder.encodeNull()
            is OptionalNullable.Value -> encoder.encodeSerializableValue(valueSerializer, value.value)
        }
    }

    override fun deserialize(decoder: Decoder): OptionalNullable<T> =
        decoder.decodeSerializableValue(valueSerializer.nullable)?.let { OptionalNullable.Value(it) } ?: OptionalNullable.Null
}
