package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.core.types.Bytes
import blue.catbird.petrel.core.types.BytesSerializer
import kotlinx.serialization.DeserializationStrategy
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.SerializationException
import kotlinx.serialization.descriptors.PolymorphicKind
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.descriptors.StructureKind
import kotlinx.serialization.encoding.AbstractDecoder
import kotlinx.serialization.encoding.CompositeDecoder
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.modules.EmptySerializersModule
import kotlinx.serialization.modules.SerializersModule

/**
 * Decodes one bounded DAG-CBOR item straight into a kotlinx.serialization model,
 * without first building a [JsonObject] tree.
 *
 * Scope is deliberately narrow: definite-length maps (classes), arrays (lists),
 * text, integers, booleans, null and floats. [Bytes] fields take a CBOR byte string
 * directly. [JsonElement] / [JsonObject] fields are read with [CborDirectJsonDecoder],
 * so `$bytes` and Tag-42 `$link` mapping is the same as [parseBinaryFrame]. Map keys
 * that the model does not declare are read and dropped with that same reader, so
 * they are validated and charged to the [CborBudget] exactly as on the JSON path.
 *
 * Anything outside that scope throws. Callers treat any throw as "use the JSON
 * path", so this decoder only needs to be correct where it succeeds.
 *
 * Budget accounting matches [CborDirectJsonDecoder] node for node (depth, node
 * count, decoded bytes), so a payload this decoder accepts is one the JSON path
 * also accepts under the same [CborLimits].
 */
internal class CborModelReader(
    val data: ByteArray,
    var pos: Int,
    val end: Int,
    val budget: CborBudget,
) {
    /** Reads one item at [depth] through the JSON reader (used for JsonElement fields and skipped keys). */
    fun readJsonElement(depth: Int): JsonElement {
        val reader = CborDirectJsonDecoder(data, pos, end, budget)
        val element = reader.readElement(depth)
        pos = reader.pos
        return element
    }

    /** Charges the node at [depth] and returns its initial byte without consuming it. */
    fun beginNode(depth: Int): Int {
        budget.checkDepth(depth)
        budget.chargeNode()
        if (pos >= end) throw SerializationException("Unexpected end of CBOR at $pos")
        return data[pos].toInt() and 0xFF
    }

    fun arg(initial: Int): Pair<Long, Int> {
        val ai = initial and 0x1F
        if (ai == 31) throw SerializationException("Indefinite-length CBOR at $pos")
        val (value, headerSize) = CborDirectJsonDecoder.readArg(data, pos, ai)
        if (headerSize < 0 || pos + headerSize > end) throw SerializationException("Malformed CBOR header at $pos")
        return value to headerSize
    }

    /** Reads a definite-length text string body; charges decoded bytes like the JSON reader. */
    fun readTextAfterHeader(initial: Int): String {
        if ((initial ushr 5) != 3) throw SerializationException("Expected CBOR text at $pos")
        val (len, headerSize) = arg(initial)
        if (len < 0) throw CborLimitExceeded(CborLimitExceeded.Reason.DECODED_BYTES)
        budget.chargeDecodedBytes(len)
        if (len > (end - pos - headerSize)) throw SerializationException("Truncated CBOR text at $pos")
        val start = pos + headerSize
        pos = start + len.toInt()
        return CborDirectJsonDecoder.decodeUtf8Fast(data, start, len.toInt())
    }
}

@OptIn(ExperimentalSerializationApi::class)
internal class CborModelDecoder(
    private val reader: CborModelReader,
    /** Depth at which this decoder's next value sits. */
    private val depth: Int,
    private val kind: Kind = Kind.VALUE,
    private val remaining: Int = 0,
) : AbstractDecoder() {
    internal enum class Kind { VALUE, CLASS, LIST }

    override val serializersModule: SerializersModule = EmptySerializersModule()

    private var left = remaining
    private var listIndex = 0
    private var seenLow = 0L
    private var seenHigh: HashSet<Int>? = null

    // ---- structures -------------------------------------------------------

    override fun beginStructure(descriptor: SerialDescriptor): CompositeDecoder {
        val initial = reader.beginNode(depth)
        val major = initial ushr 5
        val (count, headerSize) = reader.arg(initial)
        return when (descriptor.kind) {
            StructureKind.CLASS -> {
                if (major != 5) throw SerializationException("Expected CBOR map for ${descriptor.serialName}")
                if (count < 0 || count > reader.budget.limits.maxNodes / 2) {
                    throw CborLimitExceeded(CborLimitExceeded.Reason.NODES)
                }
                reader.budget.checkNodes(count.toInt() * 2)
                reader.pos += headerSize
                CborModelDecoder(reader, depth + 1, Kind.CLASS, count.toInt())
            }
            StructureKind.LIST -> {
                if (major != 4) throw SerializationException("Expected CBOR array for ${descriptor.serialName}")
                if (count < 0 || count > reader.budget.limits.maxNodes) {
                    throw CborLimitExceeded(CborLimitExceeded.Reason.NODES)
                }
                reader.budget.checkNodes(count.toInt())
                reader.pos += headerSize
                CborModelDecoder(reader, depth + 1, Kind.LIST, count.toInt())
            }
            is PolymorphicKind, StructureKind.MAP, StructureKind.OBJECT ->
                throw SerializationException("Unsupported structure kind ${descriptor.kind} for direct CBOR decode")
            else -> throw SerializationException("Unsupported structure kind ${descriptor.kind} for direct CBOR decode")
        }
    }

    override fun endStructure(descriptor: SerialDescriptor) {
        if (left != 0) throw SerializationException("Unconsumed CBOR container entries")
    }

    override fun decodeSequentially(): Boolean = false

    override fun decodeCollectionSize(descriptor: SerialDescriptor): Int =
        if (kind == Kind.LIST) remaining else -1

    override fun decodeElementIndex(descriptor: SerialDescriptor): Int {
        when (kind) {
            Kind.LIST -> {
                if (left == 0) return CompositeDecoder.DECODE_DONE
                left--
                return listIndex++
            }
            Kind.CLASS -> {
                while (left > 0) {
                    left--
                    val key = readMapKey()
                    val index = descriptor.getElementIndex(key)
                    if (index == CompositeDecoder.UNKNOWN_NAME) {
                        // Same validation and budget charge as the JSON path; value dropped
                        // (DEFAULT_JSON ignores unknown keys).
                        reader.readJsonElement(depth)
                        continue
                    }
                    markSeen(index)
                    return index
                }
                return CompositeDecoder.DECODE_DONE
            }
            Kind.VALUE -> throw SerializationException("decodeElementIndex outside a structure")
        }
    }

    private fun markSeen(index: Int) {
        // A repeated key resolves to "last wins" in the JSON tree; refuse it here so the
        // caller falls back to that path instead of reasoning about partial overwrites.
        if (index < 64) {
            val mask = 1L shl index
            if (seenLow and mask != 0L) throw SerializationException("Duplicate CBOR map key")
            seenLow = seenLow or mask
        } else {
            val set = seenHigh ?: HashSet<Int>().also { seenHigh = it }
            if (!set.add(index)) throw SerializationException("Duplicate CBOR map key")
        }
    }

    private fun readMapKey(): String {
        val initial = reader.beginNode(depth)
        return reader.readTextAfterHeader(initial)
    }

    // ---- values -----------------------------------------------------------

    override fun <T> decodeSerializableValue(deserializer: DeserializationStrategy<T>): T {
        @Suppress("UNCHECKED_CAST")
        return when {
            deserializer === BytesSerializer -> readBytes() as T
            deserializer === JsonElement.serializer() -> reader.readJsonElement(depth) as T
            deserializer === JsonObject.serializer() ->
                (reader.readJsonElement(depth) as? JsonObject ?: throw SerializationException("Expected CBOR map")) as T
            else -> deserializer.deserialize(this)
        }
    }

    private fun readBytes(): Bytes {
        val initial = reader.beginNode(depth)
        if ((initial ushr 5) != 2) throw SerializationException("Expected CBOR byte string")
        val (len, headerSize) = reader.arg(initial)
        if (len < 0 || len > (reader.end - reader.pos - headerSize)) {
            throw takeIfExceedsByteBudget(len, reader.budget)
                ?: SerializationException("Truncated CBOR byte string")
        }
        reader.budget.chargeDecodedBytes((len * 4L + 2L) / 3L)
        val start = reader.pos + headerSize
        reader.pos = start + len.toInt()
        return Bytes(reader.data.copyOfRange(start, reader.pos))
    }

    override fun decodeNotNullMark(): Boolean {
        if (reader.pos >= reader.end) throw SerializationException("Unexpected end of CBOR")
        return (reader.data[reader.pos].toInt() and 0xFF) != 0xF6
    }

    override fun decodeNull(): Nothing? {
        val initial = reader.beginNode(depth)
        if (initial != 0xF6) throw SerializationException("Expected CBOR null")
        reader.pos += 1
        return null
    }

    override fun decodeBoolean(): Boolean {
        val initial = reader.beginNode(depth)
        val value = when (initial) {
            0xF4 -> false
            0xF5 -> true
            else -> throw SerializationException("Expected CBOR boolean")
        }
        reader.pos += 1
        return value
    }

    override fun decodeLong(): Long {
        val initial = reader.beginNode(depth)
        val (arg, headerSize) = reader.arg(initial)
        val value = when (initial ushr 5) {
            // Values past Long.MAX_VALUE wrap negative in readArg; the JSON path turns those
            // into strings, so refuse them here.
            0 -> if (arg >= 0) arg else throw SerializationException("CBOR integer out of Long range")
            1 -> if (arg >= 0) -1L - arg else throw SerializationException("CBOR integer out of Long range")
            else -> throw SerializationException("Expected CBOR integer")
        }
        reader.pos += headerSize
        return value
    }

    override fun decodeInt(): Int {
        val value = decodeLong()
        if (value < Int.MIN_VALUE || value > Int.MAX_VALUE) throw SerializationException("CBOR integer out of Int range")
        return value.toInt()
    }

    override fun decodeShort(): Short {
        val value = decodeLong()
        if (value < Short.MIN_VALUE || value > Short.MAX_VALUE) throw SerializationException("CBOR integer out of Short range")
        return value.toInt().toShort()
    }

    override fun decodeByte(): Byte {
        val value = decodeLong()
        if (value < Byte.MIN_VALUE || value > Byte.MAX_VALUE) throw SerializationException("CBOR integer out of Byte range")
        return value.toInt().toByte()
    }

    override fun decodeDouble(): Double {
        val initial = reader.beginNode(depth)
        val d = reader.data
        val p = reader.pos
        val value = when (initial) {
            0xFA -> {
                if (p + 5 > reader.end) throw SerializationException("Truncated float32")
                val bits = ((d[p + 1].toInt() and 0xFF) shl 24) or ((d[p + 2].toInt() and 0xFF) shl 16) or
                    ((d[p + 3].toInt() and 0xFF) shl 8) or (d[p + 4].toInt() and 0xFF)
                reader.pos += 5
                Float.fromBits(bits).toDouble()
            }
            0xFB -> {
                if (p + 9 > reader.end) throw SerializationException("Truncated float64")
                var bits = 0L
                for (i in 1..8) bits = (bits shl 8) or (d[p + i].toLong() and 0xFFL)
                reader.pos += 9
                Double.fromBits(bits)
            }
            // float16 and integer-valued doubles are left to the JSON path.
            else -> throw SerializationException("Expected CBOR float32/float64")
        }
        if (!value.isFinite()) throw SerializationException("Non-finite CBOR float")
        return value
    }

    override fun decodeFloat(): Float = decodeDouble().toFloat()

    override fun decodeString(): String = reader.readTextAfterHeader(reader.beginNode(depth))

    override fun decodeChar(): Char = throw SerializationException("Char is not decoded directly from CBOR")

    override fun decodeEnum(enumDescriptor: SerialDescriptor): Int {
        val name = decodeString()
        val index = enumDescriptor.getElementIndex(name)
        if (index == CompositeDecoder.UNKNOWN_NAME) throw SerializationException("Unknown enum value $name")
        return index
    }
}

/**
 * Decodes the CBOR item spanning exactly `[start, end)` of [data] into [deserializer]'s
 * model. Throws on anything the direct decoder does not handle or on trailing bytes.
 */
internal fun <T> decodeCborSliceToModel(
    deserializer: DeserializationStrategy<T>,
    data: ByteArray,
    start: Int,
    end: Int,
    budget: CborBudget,
): T {
    if (start >= end) throw SerializationException("Empty CBOR payload")
    val reader = CborModelReader(data, start, end, budget)
    val value = CborModelDecoder(reader, depth = 1).decodeSerializableValue(deserializer)
    if (reader.pos != end) throw SerializationException("Trailing bytes after CBOR payload")
    return value
}

/**
 * The CBOR payload of one subscription frame, handed to generated code so it can decode the
 * payload straight into a model. Only [decode] is available; the frame bytes stay private.
 */
class CborPayload internal constructor(
    private val data: ByteArray,
    private val start: Int,
    private val budget: CborBudget,
) {
    /**
     * Decodes the whole payload into [deserializer]'s model, charging the frame's [CborLimits].
     * Throws on anything the direct decoder does not handle; callers then use [parseBinaryFrame].
     */
    fun <T> decode(deserializer: DeserializationStrategy<T>): T =
        decodeCborSliceToModel(deserializer, data, start, data.size, budget)
}

/**
 * Runs [decodeDirect] on a message frame (`op = 1`, non-blank `t`, in-place header). Returns
 * `null` for anything else, for a `null` from [decodeDirect], and when anything throws, so the
 * caller can answer with the [parseBinaryFrame] route.
 */
internal fun <T : Any> decodeFrameDirect(
    data: ByteArray,
    limits: CborLimits,
    decodeDirect: (type: String, payload: CborPayload) -> T?,
): T? {
    if (data.isEmpty() || data.size > limits.maxFrameBytes) return null
    return try {
        val budget = CborBudget(limits)
        val (header, headerLength) = tryParseHeaderInPlace(data, budget) ?: return null
        if (header.op != 1 || header.t.isBlank()) return null
        decodeDirect(header.t, CborPayload(data, headerLength, budget))
    } catch (e: Exception) {
        null
    }
}
