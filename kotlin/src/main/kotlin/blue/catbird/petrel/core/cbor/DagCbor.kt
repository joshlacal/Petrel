package blue.catbird.petrel.core.cbor

import blue.catbird.petrel.core.types.decodeAtprotoBase64
import blue.catbird.petrel.core.types.encodeAtprotoBase64Unpadded
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import java.io.ByteArrayOutputStream
import java.math.BigDecimal
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction

/**
 * Resource bounds enforced prior to container allocation when decoding DAG-CBOR.
 */
data class DagCborLimits(
    val maxDepth: Int = 64,
    val maxNodes: Int = 10_000,
    val maxContainerElements: Int = 65_536,
) {
    companion object {
        val STANDARD = DagCborLimits(
            maxDepth = 64,
            maxNodes = 10_000,
            maxContainerElements = 65_536,
        )
        val REPOSITORY_BLOCK = DagCborLimits(
            maxDepth = 64,
            maxNodes = 1_000_000,
            maxContainerElements = 1_000_000,
        )
    }
}

open class DagCborException(message: String, cause: Throwable? = null) :
    IllegalArgumentException(message, cause)

/**
 * Value in the strict AT Protocol IPLD / DAG-CBOR data model.
 */
sealed class AtprotoDataValue {
    data object Null : AtprotoDataValue()
    data class Bool(val value: Boolean) : AtprotoDataValue()
    data class Integer(val value: Long) : AtprotoDataValue()
    data class Text(val value: String) : AtprotoDataValue()
    data class Bytes(val value: ByteArray) : AtprotoDataValue() {
        override fun equals(other: Any?): Boolean =
            this === other || (other is Bytes && value.contentEquals(other.value))

        override fun hashCode(): Int = value.contentHashCode()
    }
    data class Link(val cid: CidV1) : AtprotoDataValue()
    data class Array(val items: List<AtprotoDataValue>) : AtprotoDataValue()
    data class Map(val entries: kotlin.collections.Map<String, AtprotoDataValue>) : AtprotoDataValue()

    fun cid(): CidV1 = CidV1.forDagCbor(DagCbor.encode(this))

    fun toJsonElement(): JsonElement = DagCbor.toJsonElement(this)
}

/**
 * Strict canonical DAG-CBOR codec and AT Protocol data-model JSON converter.
 *
 * Enforces:
 * - RFC 8949 §4.2.1 canonical map key sorting (UTF-8 byte length first, then unsigned bytewise)
 * - No duplicate map keys, map keys must be text strings
 * - Shortest-form integer & length heads (rejects non-minimal encodings & indefinite lengths)
 * - Signed 64-bit `Long` integers only (rejects floats, `undefined`, and out-of-range uint64/nint)
 * - CBOR Tag 42 (`0x00 || binary CIDv1`) as the sole permitted tag
 * - Strict UTF-8 validation on text strings and map keys
 * - Pre-allocation DoS bounds (`maxDepth`, `maxNodes`, `maxContainerElements`, `reservedBytes`)
 * - Single top-level item with no trailing bytes
 */
object DagCbor {

    private const val MAX_CONTAINER_PREALLOC = 64
    private const val MAX_JSON_DEPTH = 64
    private val BIG_LONG_MIN = BigDecimal.valueOf(Long.MIN_VALUE)
    private val BIG_LONG_MAX = BigDecimal.valueOf(Long.MAX_VALUE)

    /**
     * Compares UTF-8 byte arrays in canonical DAG-CBOR key order: shorter byte length first,
     * then unsigned lexicographical byte order.
     */
    fun compareCanonicalKeyBytes(a: ByteArray, b: ByteArray): Int {
        if (a.size != b.size) return a.size - b.size
        for (i in a.indices) {
            val av = a[i].toInt() and 0xFF
            val bv = b[i].toInt() and 0xFF
            if (av != bv) return av - bv
        }
        return 0
    }

    fun encode(value: AtprotoDataValue): ByteArray {
        val out = ByteArrayOutputStream(128)
        encodeInto(value, out)
        return out.toByteArray()
    }

    fun encodeJson(element: JsonElement): ByteArray =
        encode(fromJsonDataModel(element))

    fun encodeJsonRecord(json: String): ByteArray =
        encode(fromJsonRecord(json))

    fun cidForValue(value: AtprotoDataValue): CidV1 =
        CidV1.forDagCbor(encode(value))

    fun cidForJson(element: JsonElement): CidV1 =
        CidV1.forDagCbor(encodeJson(element))

    private fun writeHead(major: Int, argUnsigned: Long, out: ByteArrayOutputStream) {
        val m = major shl 5
        val u = argUnsigned.toULong()
        when {
            u < 24UL -> out.write(m or u.toInt())
            u <= 0xFFUL -> {
                out.write(m or 24)
                out.write(u.toInt())
            }
            u <= 0xFFFFUL -> {
                out.write(m or 25)
                val v = u.toInt()
                out.write((v ushr 8) and 0xFF)
                out.write(v and 0xFF)
            }
            u <= 0xFFFF_FFFFUL -> {
                out.write(m or 26)
                val v = u.toLong()
                out.write(((v ushr 24) and 0xFFL).toInt())
                out.write(((v ushr 16) and 0xFFL).toInt())
                out.write(((v ushr 8) and 0xFFL).toInt())
                out.write((v and 0xFFL).toInt())
            }
            else -> {
                out.write(m or 27)
                val v = argUnsigned
                for (shift in 56 downTo 0 step 8) {
                    out.write(((v ushr shift) and 0xFFL).toInt())
                }
            }
        }
    }

    private fun encodeInto(value: AtprotoDataValue, out: ByteArrayOutputStream) {
        when (value) {
            is AtprotoDataValue.Null -> out.write(0xF6)
            is AtprotoDataValue.Bool -> out.write(if (value.value) 0xF5 else 0xF4)
            is AtprotoDataValue.Integer -> {
                val n = value.value
                if (n >= 0L) {
                    writeHead(0, n, out)
                } else {
                    // -1L - n works without overflow even for Long.MIN_VALUE (-1L - Long.MIN_VALUE == Long.MAX_VALUE)
                    writeHead(1, -1L - n, out)
                }
            }
            is AtprotoDataValue.Text -> {
                val utf8 = encodeStrictUtf8(value.value)
                writeHead(3, utf8.size.toLong(), out)
                out.write(utf8)
            }
            is AtprotoDataValue.Bytes -> {
                val b = value.value
                writeHead(2, b.size.toLong(), out)
                out.write(b)
            }
            is AtprotoDataValue.Link -> {
                val cidBytes = value.cid.internalBytes()
                writeHead(6, 42L, out)
                writeHead(2, (cidBytes.size + 1).toLong(), out)
                out.write(0x00)
                out.write(cidBytes)
            }
            is AtprotoDataValue.Array -> {
                val items = value.items
                writeHead(4, items.size.toLong(), out)
                for (item in items) {
                    encodeInto(item, out)
                }
            }
            is AtprotoDataValue.Map -> {
                val entries = value.entries
                writeHead(5, entries.size.toLong(), out)
                if (entries.isEmpty()) return
                val keyed = java.util.ArrayList<Pair<ByteArray, AtprotoDataValue>>(entries.size)
                for ((k, v) in entries) {
                    keyed.add(encodeStrictUtf8(k) to v)
                }
                keyed.sortWith { a, b -> compareCanonicalKeyBytes(a.first, b.first) }
                for ((keyBytes, itemVal) in keyed) {
                    writeHead(3, keyBytes.size.toLong(), out)
                    out.write(keyBytes)
                    encodeInto(itemVal, out)
                }
            }
        }
    }

    fun decode(
        bytes: ByteArray,
        limits: DagCborLimits = DagCborLimits.STANDARD,
        offset: Int = 0,
        length: Int = bytes.size - offset,
    ): AtprotoDataValue {
        val (value, nextPos) = decodePrefix(bytes, offset, offset + length, limits)
        if (nextPos != offset + length) {
            throw DagCborException("Trailing bytes after top-level DAG-CBOR item at offset $nextPos")
        }
        return value
    }

    fun decodePrefix(
        bytes: ByteArray,
        startOffset: Int = 0,
        endOffset: Int = bytes.size,
        limits: DagCborLimits = DagCborLimits.STANDARD,
    ): Pair<AtprotoDataValue, Int> {
        require(startOffset in 0..endOffset && endOffset <= bytes.size) {
            "Invalid DAG-CBOR slice bounds"
        }
        if (limits.maxNodes < 1) {
            throw DagCborException("Node limit exceeded (${limits.maxNodes})")
        }
        val reader = Reader(
            bytes = bytes,
            pos = startOffset,
            endLimit = endOffset,
            limits = limits,
            remainingNodes = limits.maxNodes - 1,
        )
        val value = reader.readItem(depth = 0)
        return value to reader.pos
    }

    fun decodeToJson(
        bytes: ByteArray,
        limits: DagCborLimits = DagCborLimits.STANDARD,
    ): JsonElement = toJsonElement(decode(bytes, limits))

    fun toJsonElement(value: AtprotoDataValue): JsonElement = when (value) {
        is AtprotoDataValue.Null -> JsonNull
        is AtprotoDataValue.Bool -> JsonPrimitive(value.value)
        is AtprotoDataValue.Integer -> JsonPrimitive(value.value)
        is AtprotoDataValue.Text -> JsonPrimitive(value.value)
        is AtprotoDataValue.Bytes -> buildJsonObject {
            put("\$bytes", JsonPrimitive(encodeAtprotoBase64Unpadded(value.value)))
        }
        is AtprotoDataValue.Link -> buildJsonObject {
            put("\$link", JsonPrimitive(value.cid.toBase32()))
        }
        is AtprotoDataValue.Array -> buildJsonArray {
            for (item in value.items) add(toJsonElement(item))
        }
        is AtprotoDataValue.Map -> {
            val map = java.util.LinkedHashMap<String, JsonElement>(value.entries.size)
            for ((k, v) in value.entries) {
                map[k] = toJsonElement(v)
            }
            JsonObject(map)
        }
    }

    /**
     * Parses strict AT Protocol data-model JSON text (rejects duplicate keys, lone surrogates,
     * floats with fractional parts, malformed `$bytes` / `$link` / `$type` / `blob`, depth > 64).
     */
    fun fromJsonDataModel(jsonText: String): AtprotoDataValue =
        StrictJsonDataModelParser(jsonText).parseRoot()

    /**
     * Parses strict AT Protocol top-level JSON object (used by `data-model-valid.json` / `data-model-invalid.json`).
     */
    fun fromJsonObjectDataModel(jsonText: String): AtprotoDataValue.Map {
        val v = fromJsonDataModel(jsonText)
        return v as? AtprotoDataValue.Map
            ?: throw DagCborException("Top-level data-model value must be a JSON object")
    }

    /**
     * Parses strict AT Protocol JSON record (top-level object with non-empty `$type` string).
     */
    fun fromJsonRecord(jsonText: String): AtprotoDataValue.Map {
        val map = fromJsonObjectDataModel(jsonText)
        val typeVal = map.entries["\$type"] as? AtprotoDataValue.Text
        if (typeVal == null || typeVal.value.isEmpty()) {
            throw DagCborException("AT Protocol record must have a non-empty string \$type")
        }
        return map
    }

    /**
     * Converts a parsed [JsonElement] into a strict [AtprotoDataValue].
     */
    fun fromJsonDataModel(element: JsonElement, depth: Int = 0): AtprotoDataValue {
        if (depth > MAX_JSON_DEPTH) {
            throw DagCborException("JSON depth exceeded limit of $MAX_JSON_DEPTH")
        }
        return when (element) {
            is JsonNull -> AtprotoDataValue.Null
            is JsonPrimitive -> {
                if (element.isString) {
                    AtprotoDataValue.Text(element.content)
                } else {
                    val content = element.content
                    if (content == "true") AtprotoDataValue.Bool(true)
                    else if (content == "false") AtprotoDataValue.Bool(false)
                    else AtprotoDataValue.Integer(parseExactSigned64Integer(content))
                }
            }
            is JsonArray -> {
                if (depth + 1 > MAX_JSON_DEPTH) {
                    throw DagCborException("JSON depth exceeded limit of $MAX_JSON_DEPTH")
                }
                val list = ArrayList<AtprotoDataValue>(element.size)
                for (item in element) {
                    list.add(fromJsonDataModel(item, depth + 1))
                }
                AtprotoDataValue.Array(list)
            }
            is JsonObject -> {
                if (depth + 1 > MAX_JSON_DEPTH) {
                    throw DagCborException("JSON depth exceeded limit of $MAX_JSON_DEPTH")
                }
                convertValidatedJsonMap(element, depth + 1)
            }
        }
    }

    private fun convertValidatedJsonMap(obj: JsonObject, childDepth: Int): AtprotoDataValue {
        if (obj.containsKey("\$link")) {
            if (obj.size != 1) {
                throw DagCborException("\$link object must not contain extra fields")
            }
            val prim = obj["\$link"] as? JsonPrimitive
            if (prim == null || !prim.isString) {
                throw DagCborException("\$link field must be a string")
            }
            val cid = try {
                CidV1.parse(prim.content)
            } catch (e: IllegalArgumentException) {
                throw DagCborException("Invalid CID in \$link: ${e.message}", e)
            }
            return AtprotoDataValue.Link(cid)
        }
        if (obj.containsKey("\$bytes")) {
            if (obj.size != 1) {
                throw DagCborException("\$bytes object must not contain extra fields")
            }
            val prim = obj["\$bytes"] as? JsonPrimitive
            if (prim == null || !prim.isString) {
                throw DagCborException("\$bytes field must be a string")
            }
            val raw = try {
                decodeAtprotoBase64(prim.content)
            } catch (e: IllegalArgumentException) {
                throw DagCborException("Invalid base64 in \$bytes: ${e.message}", e)
            }
            return AtprotoDataValue.Bytes(raw)
        }

        val out = java.util.LinkedHashMap<String, AtprotoDataValue>(obj.size)
        for ((k, v) in obj) {
            out[k] = fromJsonDataModel(v, childDepth)
        }
        validateTypedObjectMap(out)
        return AtprotoDataValue.Map(out)
    }

    internal fun validateTypedObjectMap(fields: kotlin.collections.Map<String, AtprotoDataValue>) {
        val typeField = fields["\$type"] ?: return
        val typeText = (typeField as? AtprotoDataValue.Text)?.value
        if (typeText.isNullOrEmpty()) {
            throw DagCborException("Object \$type must be a non-empty string")
        }
        if (typeText == "blob") {
            validateBlobFields(fields)
        }
    }

    private fun validateBlobFields(fields: kotlin.collections.Map<String, AtprotoDataValue>) {
        val mime = (fields["mimeType"] as? AtprotoDataValue.Text)?.value
        if (mime.isNullOrEmpty()) {
            throw DagCborException("Blob mimeType must be a non-empty string")
        }
        if (fields.containsKey("ref") || fields.containsKey("size")) {
            val refLink = fields["ref"] as? AtprotoDataValue.Link
                ?: throw DagCborException("Modern blob requires a valid \$link 'ref'")
            if (refLink.cid.blessedKind != CidV1.BlessedKind.RAW) {
                throw DagCborException("Blob ref CID must use raw codec + sha2-256")
            }
            val sizeInt = fields["size"] as? AtprotoDataValue.Integer
                ?: throw DagCborException("Modern blob requires an integer 'size'")
            if (sizeInt.value <= 0L) {
                throw DagCborException("Blob size must be positive")
            }
            // Exactly $type, ref, mimeType, size: any additional field (including `cid`) is rejected.
            if (fields.size != 4) {
                throw DagCborException("Blob contains unexpected fields")
            }
        } else {
            // Legacy blob shape: {"$type": "blob", "cid": "<string>", "mimeType": "<string>"}
            val cidText = (fields["cid"] as? AtprotoDataValue.Text)?.value
            if (cidText.isNullOrEmpty() || fields.size != 3) {
                throw DagCborException("Malformed blob object (missing ref/size or cid)")
            }
        }
    }

    internal fun parseExactSigned64Integer(text: String): Long {
        // Fast path for standard decimal integers
        text.toLongOrNull()?.let { return it }
        val bd = try {
            BigDecimal(text)
        } catch (e: NumberFormatException) {
            throw DagCborException("Invalid JSON number: $text", e)
        }
        val stripped = bd.stripTrailingZeros()
        if (stripped.scale() > 0) {
            throw DagCborException("Floating-point numbers are not allowed in AT Protocol data model: $text")
        }
        if (stripped < BIG_LONG_MIN || stripped > BIG_LONG_MAX) {
            throw DagCborException("Integer out of signed 64-bit range: $text")
        }
        return try {
            stripped.longValueExact()
        } catch (e: ArithmeticException) {
            throw DagCborException("Non-integer or overflowing 64-bit number: $text", e)
        }
    }

    private fun encodeStrictUtf8(s: String): ByteArray {
        for (i in s.indices) {
            val c = s[i]
            if (c.isHighSurrogate()) {
                if (i + 1 >= s.length || !s[i + 1].isLowSurrogate()) {
                    throw DagCborException("Unpaired high UTF-16 surrogate in string")
                }
            } else if (c.isLowSurrogate()) {
                if (i == 0 || !s[i - 1].isHighSurrogate()) {
                    throw DagCborException("Unpaired low UTF-16 surrogate in string")
                }
            }
        }
        return s.toByteArray(Charsets.UTF_8)
    }

    internal fun decodeStrictUtf8(bytes: ByteArray, offset: Int, length: Int): String {
        if (length == 0) return ""
        // Fast ASCII check (covers >95% of map keys and strings with zero CharsetDecoder overhead)
        var allAscii = true
        val end = offset + length
        for (i in offset until end) {
            if (bytes[i].toInt() < 0) {
                allAscii = false
                break
            }
        }
        if (allAscii) {
            return String(bytes, offset, length, Charsets.ISO_8859_1)
        }
        val decoder = Charsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
        return try {
            decoder.decode(ByteBuffer.wrap(bytes, offset, length)).toString()
        } catch (e: CharacterCodingException) {
            throw DagCborException("Invalid UTF-8 in DAG-CBOR text string", e)
        }
    }

    private class Reader(
        val bytes: ByteArray,
        var pos: Int,
        val endLimit: Int,
        val limits: DagCborLimits,
        var remainingNodes: Int,
    ) {
        var reservedBytes: Int = 0

        private fun unreservedRemainingBytes(): Int =
            (endLimit - pos - reservedBytes).coerceAtLeast(0)

        private fun takePos(len: Int): Int {
            val availableLimit = endLimit - reservedBytes
            if (len < 0 || pos > availableLimit - len) {
                throw DagCborException("Unexpected EOF in DAG-CBOR at offset $pos (needed $len bytes)")
            }
            val start = pos
            pos += len
            return start
        }

        private fun readHead(): Pair<Int, Long> {
            val idx = takePos(1)
            val first = bytes[idx].toInt() and 0xFF
            val major = first ushr 5
            val info = first and 0x1F
            if (major == 7) {
                return major to info.toLong()
            }
            val argUnsigned: ULong = when (info) {
                in 0..23 -> info.toULong()
                24 -> {
                    val p = takePos(1)
                    val v = (bytes[p].toInt() and 0xFF).toULong()
                    if (v < 24UL) throw DagCborException("Non-minimal 1-byte CBOR head")
                    v
                }
                25 -> {
                    val p = takePos(2)
                    val v = (((bytes[p].toInt() and 0xFF) shl 8) or (bytes[p + 1].toInt() and 0xFF)).toULong()
                    if (v < 0x100UL) throw DagCborException("Non-minimal 2-byte CBOR head")
                    v
                }
                26 -> {
                    val p = takePos(4)
                    val v = ((bytes[p].toLong() and 0xFFL) shl 24) or
                        ((bytes[p + 1].toLong() and 0xFFL) shl 16) or
                        ((bytes[p + 2].toLong() and 0xFFL) shl 8) or
                        (bytes[p + 3].toLong() and 0xFFL)
                    val u = v.toULong()
                    if (u < 0x1_0000UL) throw DagCborException("Non-minimal 4-byte CBOR head")
                    u
                }
                27 -> {
                    val p = takePos(8)
                    var v = 0L
                    for (i in 0 until 8) {
                        v = (v shl 8) or (bytes[p + i].toLong() and 0xFFL)
                    }
                    val u = v.toULong()
                    if (u < 0x1_0000_0000UL) throw DagCborException("Non-minimal 8-byte CBOR head")
                    u
                }
                31 -> throw DagCborException("Indefinite-length CBOR items are forbidden in DAG-CBOR")
                else -> throw DagCborException("Unsupported CBOR additional info $info")
            }
            return major to argUnsigned.toLong()
        }

        private fun checkedLength(argBits: Long): Int {
            val u = argBits.toULong()
            if (u > unreservedRemainingBytes().toULong()) {
                throw DagCborException("Declared CBOR length $u exceeds remaining input")
            }
            return u.toInt()
        }

        private fun reserveContainer(argBits: Long, bytesPerElem: Int, nodesPerElem: Int): Int {
            val u = argBits.toULong()
            if (u > limits.maxContainerElements.toULong()) {
                throw DagCborException("Container element count $u exceeds maxContainerElements (${limits.maxContainerElements})")
            }
            val len = u.toInt()
            val neededBytes = len.toLong() * bytesPerElem.toLong()
            if (neededBytes > unreservedRemainingBytes().toLong()) {
                throw DagCborException("Declared container size ($len) exceeds remaining input bytes")
            }
            val neededNodes = len.toLong() * nodesPerElem.toLong()
            if (neededNodes > remainingNodes.toLong()) {
                throw DagCborException("DAG-CBOR node limit (${limits.maxNodes}) exceeded")
            }
            reservedBytes += neededBytes.toInt()
            remainingNodes -= neededNodes.toInt()
            return len
        }

        private fun descend(depth: Int): Int {
            if (depth >= limits.maxDepth) {
                throw DagCborException("DAG-CBOR maxDepth (${limits.maxDepth}) exceeded")
            }
            return depth + 1
        }

        fun readItem(depth: Int): AtprotoDataValue {
            val (major, argBits) = readHead()
            return when (major) {
                0 -> {
                    // Unsigned integer: must fit in 0..Long.MAX_VALUE
                    if (argBits < 0L) {
                        throw DagCborException("Unsigned CBOR integer exceeds signed 64-bit Long.MAX_VALUE")
                    }
                    AtprotoDataValue.Integer(argBits)
                }
                1 -> {
                    // Negative integer: value is -1 - arg; arg must be in 0..Long.MAX_VALUE
                    if (argBits < 0L) {
                        throw DagCborException("Negative CBOR integer below signed 64-bit Long.MIN_VALUE")
                    }
                    AtprotoDataValue.Integer(-1L - argBits)
                }
                2 -> {
                    val len = checkedLength(argBits)
                    val start = takePos(len)
                    AtprotoDataValue.Bytes(bytes.copyOfRange(start, start + len))
                }
                3 -> {
                    val len = checkedLength(argBits)
                    val start = takePos(len)
                    AtprotoDataValue.Text(decodeStrictUtf8(bytes, start, len))
                }
                4 -> {
                    val nextDepth = descend(depth)
                    val len = reserveContainer(argBits, bytesPerElem = 1, nodesPerElem = 1)
                    val items = ArrayList<AtprotoDataValue>(minOf(len, MAX_CONTAINER_PREALLOC))
                    for (i in 0 until len) {
                        reservedBytes -= 1
                        items.add(readItem(nextDepth))
                    }
                    AtprotoDataValue.Array(items)
                }
                5 -> readMap(argBits, depth)
                6 -> readLink(argBits)
                7 -> when (argBits.toInt()) {
                    20 -> AtprotoDataValue.Bool(false)
                    21 -> AtprotoDataValue.Bool(true)
                    22 -> AtprotoDataValue.Null
                    25, 26, 27 -> throw DagCborException("CBOR floats are forbidden in DAG-CBOR")
                    31 -> throw DagCborException("CBOR break / indefinite length forbidden in DAG-CBOR")
                    else -> throw DagCborException("Unsupported CBOR simple value: $argBits")
                }
                else -> throw DagCborException("Invalid CBOR major type: $major")
            }
        }

        private fun readMap(argBits: Long, depth: Int): AtprotoDataValue.Map {
            val nextDepth = descend(depth)
            val len = reserveContainer(argBits, bytesPerElem = 2, nodesPerElem = 2)
            val map = java.util.LinkedHashMap<String, AtprotoDataValue>(minOf(len, MAX_CONTAINER_PREALLOC))
            var prevKeyStart = -1
            var prevKeyLen = -1

            for (i in 0 until len) {
                reservedBytes -= 1
                val (kMajor, kArg) = readHead()
                if (kMajor != 3) {
                    throw DagCborException("DAG-CBOR map keys must be text strings (got major type $kMajor)")
                }
                val kLen = checkedLength(kArg)
                val kStart = takePos(kLen)
                if (prevKeyLen >= 0) {
                    val cmp = compareSlicesCanonical(bytes, prevKeyStart, prevKeyLen, bytes, kStart, kLen)
                    if (cmp >= 0) {
                        throw DagCborException("Non-canonical or duplicate DAG-CBOR map key order")
                    }
                }
                prevKeyStart = kStart
                prevKeyLen = kLen
                val keyStr = decodeStrictUtf8(bytes, kStart, kLen)

                reservedBytes -= 1
                val itemVal = readItem(nextDepth)
                map[keyStr] = itemVal
            }
            return AtprotoDataValue.Map(map)
        }

        private fun readLink(tagBits: Long): AtprotoDataValue.Link {
            if (tagBits != 42L) {
                throw DagCborException("Unsupported CBOR tag $tagBits (only tag 42 is permitted in DAG-CBOR)")
            }
            val (major, argBits) = readHead()
            if (major != 2) {
                throw DagCborException("CBOR tag 42 must wrap a byte string")
            }
            val len = checkedLength(argBits)
            val start = takePos(len)
            if (len < 2 || bytes[start].toInt() != 0x00) {
                throw DagCborException("CBOR tag 42 payload must start with 0x00 multibase identity prefix")
            }
            val cid = try {
                CidV1.fromBytes(bytes, start + 1, len - 1)
            } catch (e: IllegalArgumentException) {
                throw DagCborException("Invalid CIDv1 inside CBOR tag 42: ${e.message}", e)
            }
            return AtprotoDataValue.Link(cid)
        }
    }

    private fun compareSlicesCanonical(
        a: ByteArray, aOff: Int, aLen: Int,
        b: ByteArray, bOff: Int, bLen: Int,
    ): Int {
        if (aLen != bLen) return aLen - bLen
        for (i in 0 until aLen) {
            val av = a[aOff + i].toInt() and 0xFF
            val bv = b[bOff + i].toInt() and 0xFF
            if (av != bv) return av - bv
        }
        return 0
    }
}

/**
 * Strict RFC 8259 + AT Protocol data-model JSON parser used by [DagCbor.fromJsonDataModel].
 */
private class StrictJsonDataModelParser(private val src: String) {
    private var pos: Int = 0
    private val len: Int = src.length

    fun parseRoot(): AtprotoDataValue {
        skipWs()
        if (pos >= len) throw DagCborException("Empty JSON input")
        val value = parseValue(depth = 0)
        skipWs()
        if (pos != len) throw DagCborException("Trailing characters after JSON value at $pos")
        return value
    }

    private fun skipWs() {
        while (pos < len) {
            when (src[pos]) {
                ' ', '\t', '\r', '\n' -> pos++
                else -> return
            }
        }
    }

    private fun parseValue(depth: Int): AtprotoDataValue {
        skipWs()
        if (pos >= len) throw DagCborException("Unexpected end of JSON at $pos")
        return when (val ch = src[pos]) {
            '{' -> parseObject(depth + 1)
            '[' -> parseArray(depth + 1)
            '"' -> AtprotoDataValue.Text(parseString())
            't' -> {
                expectLiteral("true")
                AtprotoDataValue.Bool(true)
            }
            'f' -> {
                expectLiteral("false")
                AtprotoDataValue.Bool(false)
            }
            'n' -> {
                expectLiteral("null")
                AtprotoDataValue.Null
            }
            '-', in '0'..'9' -> parseNumber()
            else -> throw DagCborException("Unexpected JSON token '$ch' at $pos")
        }
    }

    private fun expectLiteral(lit: String) {
        if (!src.startsWith(lit, pos)) {
            throw DagCborException("Invalid JSON literal at $pos")
        }
        pos += lit.length
    }

    private fun parseArray(depth: Int): AtprotoDataValue.Array {
        if (depth > 64) throw DagCborException("JSON depth exceeded limit of 64")
        pos++ // '['
        skipWs()
        val items = ArrayList<AtprotoDataValue>()
        if (pos < len && src[pos] == ']') {
            pos++
            return AtprotoDataValue.Array(items)
        }
        while (true) {
            items.add(parseValue(depth))
            skipWs()
            if (pos >= len) throw DagCborException("Unterminated JSON array")
            when (src[pos]) {
                ',' -> {
                    pos++
                    skipWs()
                    if (pos < len && src[pos] == ']') {
                        throw DagCborException("Trailing comma in JSON array")
                    }
                }
                ']' -> {
                    pos++
                    return AtprotoDataValue.Array(items)
                }
                else -> throw DagCborException("Expected ',' or ']' in JSON array at $pos")
            }
        }
    }

    private fun parseObject(depth: Int): AtprotoDataValue {
        if (depth > 64) throw DagCborException("JSON depth exceeded limit of 64")
        pos++ // '{'
        skipWs()
        val map = java.util.LinkedHashMap<String, AtprotoDataValue>()
        if (pos < len && src[pos] == '}') {
            pos++
            return AtprotoDataValue.Map(map)
        }
        while (true) {
            skipWs()
            if (pos >= len || src[pos] != '"') {
                throw DagCborException("Expected JSON object key string at $pos")
            }
            val key = parseString()
            if (map.containsKey(key)) {
                throw DagCborException("Duplicate JSON object key: $key")
            }
            skipWs()
            if (pos >= len || src[pos] != ':') {
                throw DagCborException("Expected ':' after JSON key at $pos")
            }
            pos++
            val value = parseValue(depth)
            map[key] = value
            skipWs()
            if (pos >= len) throw DagCborException("Unterminated JSON object")
            when (src[pos]) {
                ',' -> {
                    pos++
                    skipWs()
                    if (pos < len && src[pos] == '}') {
                        throw DagCborException("Trailing comma in JSON object")
                    }
                }
                '}' -> {
                    pos++
                    break
                }
                else -> throw DagCborException("Expected ',' or '}' in JSON object at $pos")
            }
        }

        if (map.containsKey("\$link")) {
            if (map.size != 1) throw DagCborException("\$link object must not have extra fields")
            val text = (map["\$link"] as? AtprotoDataValue.Text)?.value
                ?: throw DagCborException("\$link value must be a string")
            val cid = try {
                CidV1.parse(text)
            } catch (e: IllegalArgumentException) {
                throw DagCborException("Invalid CID in \$link: ${e.message}", e)
            }
            return AtprotoDataValue.Link(cid)
        }
        if (map.containsKey("\$bytes")) {
            if (map.size != 1) throw DagCborException("\$bytes object must not have extra fields")
            val text = (map["\$bytes"] as? AtprotoDataValue.Text)?.value
                ?: throw DagCborException("\$bytes value must be a string")
            val raw = try {
                decodeAtprotoBase64(text)
            } catch (e: IllegalArgumentException) {
                throw DagCborException("Invalid base64 in \$bytes: ${e.message}", e)
            }
            return AtprotoDataValue.Bytes(raw)
        }
        DagCbor.validateTypedObjectMap(map)
        return AtprotoDataValue.Map(map)
    }

    private fun parseString(): String {
        pos++ // '"'
        val start = pos
        while (pos < len) {
            val ch = src[pos]
            if (ch == '"') {
                val simple = src.substring(start, pos)
                pos++
                return simple
            }
            if (ch == '\\') break
            if (ch.code < 0x20) throw DagCborException("Unescaped control character in JSON string")
            pos++
        }
        // Slow path with escapes
        pos = start
        val sb = StringBuilder()
        while (pos < len) {
            val ch = src[pos++]
            when {
                ch == '"' -> return sb.toString()
                ch.code < 0x20 -> throw DagCborException("Unescaped control character in JSON string")
                ch == '\\' -> {
                    if (pos >= len) throw DagCborException("Unterminated escape in JSON string")
                    when (val esc = src[pos++]) {
                        '"' -> sb.append('"')
                        '\\' -> sb.append('\\')
                        '/' -> sb.append('/')
                        'b' -> sb.append('\b')
                        'f' -> sb.append('\u000C')
                        'n' -> sb.append('\n')
                        'r' -> sb.append('\r')
                        't' -> sb.append('\t')
                        'u' -> {
                            val u1 = readHex4()
                            if (u1 in 0xD800..0xDBFF) {
                                if (pos + 2 > len || src[pos] != '\\' || src[pos + 1] != 'u') {
                                    throw DagCborException("Lone high surrogate in JSON string")
                                }
                                pos += 2
                                val u2 = readHex4()
                                if (u2 !in 0xDC00..0xDFFF) {
                                    throw DagCborException("Invalid low surrogate in JSON string")
                                }
                                sb.append(u1.toChar()).append(u2.toChar())
                            } else if (u1 in 0xDC00..0xDFFF) {
                                throw DagCborException("Lone low surrogate in JSON string")
                            } else {
                                sb.append(u1.toChar())
                            }
                        }
                        else -> throw DagCborException("Invalid JSON string escape '\\$esc'")
                    }
                }
                else -> sb.append(ch)
            }
        }
        throw DagCborException("Unterminated JSON string")
    }

    private fun readHex4(): Int {
        if (pos + 4 > len) throw DagCborException("Truncated \\uXXXX escape")
        var v = 0
        for (i in 0 until 4) {
            val c = src[pos++]
            val d = when (c) {
                in '0'..'9' -> c - '0'
                in 'a'..'f' -> c - 'a' + 10
                in 'A'..'F' -> c - 'A' + 10
                else -> throw DagCborException("Invalid hex digit '$c' in \\u escape")
            }
            v = (v shl 4) or d
        }
        return v
    }

    private fun parseNumber(): AtprotoDataValue.Integer {
        val start = pos
        if (src[pos] == '-') pos++
        if (pos >= len || src[pos] !in '0'..'9') {
            throw DagCborException("Invalid JSON number at $start")
        }
        if (src[pos] == '0') {
            pos++
            if (pos < len && src[pos] in '0'..'9') {
                throw DagCborException("Leading zeros are forbidden in JSON numbers")
            }
        } else {
            while (pos < len && src[pos] in '0'..'9') pos++
        }
        if (pos < len && src[pos] == '.') {
            pos++
            if (pos >= len || src[pos] !in '0'..'9') {
                throw DagCborException("Malformed fractional part in JSON number")
            }
            while (pos < len && src[pos] in '0'..'9') pos++
        }
        if (pos < len && (src[pos] == 'e' || src[pos] == 'E')) {
            pos++
            if (pos < len && (src[pos] == '+' || src[pos] == '-')) pos++
            if (pos >= len || src[pos] !in '0'..'9') {
                throw DagCborException("Malformed exponent in JSON number")
            }
            val expStart = pos
            while (pos < len && src[pos] in '0'..'9') pos++
            // Guard against huge exponents like 1e99999999999999999999 that overflow BigDecimal's 32-bit scale
            val expDigits = src.substring(expStart, pos).trimStart('0')
            if (expDigits.length > 6) {
                // Only valid if mantissa is identically zero (e.g. 0.000e99999999999999999999)
                val mantissa = src.substring(start, expStart - 1)
                val isZeroMantissa = mantissa.all { it == '0' || it == '-' || it == '.' || it == 'e' || it == 'E' || it == '+' }
                if (isZeroMantissa) return AtprotoDataValue.Integer(0L)
                throw DagCborException("Non-integer or out-of-range exponent in JSON number")
            }
        }
        val numStr = src.substring(start, pos)
        return AtprotoDataValue.Integer(DagCbor.parseExactSigned64Integer(numStr))
    }
}
