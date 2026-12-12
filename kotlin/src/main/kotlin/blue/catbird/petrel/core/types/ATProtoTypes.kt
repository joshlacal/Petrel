package blue.catbird.petrel.core.types

import blue.catbird.petrel.core.cbor.CidV1
import kotlinx.serialization.*
import kotlinx.serialization.descriptors.*
import kotlinx.serialization.encoding.*
import kotlinx.serialization.json.*
import kotlin.io.encoding.Base64
import kotlin.io.encoding.ExperimentalEncodingApi

// ---------------------------------------------------------------------------
// Fast ASCII character helpers (zero regex, zero UTF-8 byte array allocation)
// ---------------------------------------------------------------------------

@Suppress("NOTHING_TO_INLINE")
private inline fun isAsciiLower(c: Char): Boolean = c in 'a'..'z'

@Suppress("NOTHING_TO_INLINE")
private inline fun isAsciiUpper(c: Char): Boolean = c in 'A'..'Z'

@Suppress("NOTHING_TO_INLINE")
private inline fun isAsciiAlpha(c: Char): Boolean = isAsciiLower(c) || isAsciiUpper(c)

@Suppress("NOTHING_TO_INLINE")
private inline fun isAsciiDigit(c: Char): Boolean = c in '0'..'9'

@Suppress("NOTHING_TO_INLINE")
private inline fun isAsciiAlnum(c: Char): Boolean = isAsciiAlpha(c) || isAsciiDigit(c)

private inline fun <T> deserializeWrapping(block: () -> T): T {
    return try {
        block()
    } catch (e: SerializationException) {
        throw e
    } catch (e: IllegalArgumentException) {
        throw SerializationException(e.message, e)
    }
}

/**
 * Validates `s[start until end]` as an AT Protocol DID (`did:method:val`),
 * returning the index of the second `:` (`methodEnd`), or `-1` if invalid.
 */
internal fun validateDidRange(s: CharSequence, start: Int = 0, end: Int = s.length): Int {
    val len = end - start
    if (len < 7 || len > 2048) return -1
    if (s[start] != 'd' || s[start + 1] != 'i' || s[start + 2] != 'd' || s[start + 3] != ':') {
        return -1
    }
    var i = start + 4
    while (i < end && isAsciiLower(s[i])) {
        i++
    }
    if (i == start + 4 || i >= end || s[i] != ':') return -1
    val methodEnd = i
    val idStart = methodEnd + 1
    if (idStart >= end) return -1
    val last = s[end - 1]
    if (last == ':' || last == '%') return -1
    var j = idStart
    while (j < end) {
        val c = s[j]
        if (!(isAsciiAlnum(c) || c == '.' || c == '_' || c == ':' || c == '%' || c == '-')) {
            return -1
        }
        j++
    }
    return methodEnd
}

/**
 * Validates `s[start until end]` as an AT Protocol Handle, returning the start index
 * of the final TLD label, or `-1` if invalid.
 */
internal fun validateHandleRange(s: CharSequence, start: Int = 0, end: Int = s.length): Int {
    val len = end - start
    if (len < 3 || len > 253) return -1
    var labelCount = 0
    var labelStart = start
    var lastLabelStart = start
    var i = start
    while (i <= end) {
        if (i == end || s[i] == '.') {
            val labelLen = i - labelStart
            if (labelLen < 1 || labelLen > 63) return -1
            if (s[labelStart] == '-' || s[i - 1] == '-') return -1
            labelCount++
            lastLabelStart = labelStart
            labelStart = i + 1
        } else {
            val c = s[i]
            if (!(isAsciiAlnum(c) || c == '-')) return -1
        }
        i++
    }
    if (labelCount < 2) return -1
    if (!isAsciiAlpha(s[lastLabelStart])) return -1
    return lastLabelStart
}

/**
 * Validates `s[start until end]` as an AT Protocol NSID, returning the index of the
 * last `.` before the name segment, or `-1` if invalid.
 */
internal fun validateNsidRange(s: CharSequence, start: Int = 0, end: Int = s.length): Int {
    val len = end - start
    if (len < 5 || len > 317) return -1
    if (!isAsciiAlpha(s[start])) return -1

    var segCount = 0
    var segStart = start
    var lastSegStart = start
    var i = start
    while (i <= end) {
        if (i == end || s[i] == '.') {
            val segLen = i - segStart
            if (segLen < 1 || segLen > 63) return -1
            if (s[segStart] == '-' || s[i - 1] == '-') return -1
            segCount++
            lastSegStart = segStart
            segStart = i + 1
        } else {
            val c = s[i]
            if (!(isAsciiAlnum(c) || c == '-')) return -1
        }
        i++
    }
    if (segCount < 3) return -1
    if (!isAsciiAlpha(s[lastSegStart])) return -1
    var j = lastSegStart + 1
    while (j < end) {
        if (!isAsciiAlnum(s[j])) return -1
        j++
    }
    return lastSegStart - 1
}

/**
 * Validates `s[start until end]` as an AT Protocol RecordKey (`1..512` bytes, not `.` or `..`).
 */
internal fun validateRecordKeyRange(s: CharSequence, start: Int = 0, end: Int = s.length): Boolean {
    val len = end - start
    if (len < 1 || len > 512) return false
    if (len == 1 && s[start] == '.') return false
    if (len == 2 && s[start] == '.' && s[start + 1] == '.') return false
    var i = start
    while (i < end) {
        val c = s[i]
        if (!(isAsciiAlnum(c) || c == '.' || c == '_' || c == ':' || c == '~' || c == '-')) {
            return false
        }
        i++
    }
    return true
}

internal fun validateAuthorityRange(s: CharSequence, start: Int, end: Int): Boolean {
    val len = end - start
    if (len < 3) return false
    return if (len >= 4 && s[start] == 'd' && s[start + 1] == 'i' && s[start + 2] == 'd' && s[start + 3] == ':') {
        validateDidRange(s, start, end) >= 0
    } else {
        validateHandleRange(s, start, end) >= 0
    }
}

// MARK: - Zero-tree-allocation union variant encoder helper

@PublishedApi
internal val UNION_TYPE_HEADER_DESCRIPTOR: SerialDescriptor =
    buildClassSerialDescriptor("blue.catbird.petrel.UnionTypeHeader") {
        element<String>("\$type")
    }

private class NoCloseCompositeEncoder(
    private val delegate: CompositeEncoder,
) : CompositeEncoder by delegate {
    override fun endStructure(descriptor: SerialDescriptor) {
        // Outer encodeTypedUnionVariant closes the structure once after inner fields finish.
    }
}

private class PreOpenedUnionObjectEncoder(
    private val parent: Encoder,
    private val openComposite: CompositeEncoder,
) : Encoder by parent {
    override fun beginStructure(descriptor: SerialDescriptor): CompositeEncoder =
        NoCloseCompositeEncoder(openComposite)
}

/** Encodes a generated Lexicon union variant with its wire type across SDK and extension modules. */
@OptIn(InternalSerializationApi::class)
fun <T> encodeTypedUnionVariant(
    jsonEncoder: JsonEncoder,
    typeDiscriminator: String,
    serializer: KSerializer<T>,
    value: T,
) {
    if (serializer is ExtensibleLexiconSerializer<T>) {
        serializer.serializeJson(jsonEncoder, value, typeDiscriminator)
        return
    }
    val effective = if (serializer is RecordTaggedSerializer<T>) serializer.generated else serializer
    val kind = effective.descriptor.kind
    if (
        (kind == StructureKind.CLASS || kind == StructureKind.OBJECT) &&
        effective is kotlinx.serialization.internal.GeneratedSerializer<*>
    ) {
        val composite = jsonEncoder.beginStructure(UNION_TYPE_HEADER_DESCRIPTOR)
        composite.encodeStringElement(UNION_TYPE_HEADER_DESCRIPTOR, 0, typeDiscriminator)
        effective.serialize(PreOpenedUnionObjectEncoder(jsonEncoder, composite), value)
        composite.endStructure(UNION_TYPE_HEADER_DESCRIPTOR)
    } else {
        val obj = (jsonEncoder.json.encodeToJsonElement(effective, value) as? JsonObject)?.let { original ->
            val map = java.util.LinkedHashMap<String, JsonElement>(original.size + 1)
            map["\$type"] = JsonPrimitive(typeDiscriminator)
            for ((k, v) in original) {
                if (k != "\$type") map[k] = v
            }
            JsonObject(map)
        } ?: buildJsonObject {
            put("\$type", JsonPrimitive(typeDiscriminator))
        }
        jsonEncoder.encodeJsonElement(obj)
    }
}

/**
 * Streaming serializer for standalone Lexicon `record` classes: emits `"$type": "<lexicon_id>"`
 * as the first JSON key on encode without altering `data class` constructors or allocating an
 * intermediate [JsonObject], while accepting JSON with or without `"$type"` on decode.
 */
@OptIn(ExperimentalSerializationApi::class)
abstract class RecordTaggedSerializer<T>(
    val typeIdentifier: String,
    @PublishedApi internal val generated: KSerializer<T>,
) : KSerializer<T> {
    override val descriptor: SerialDescriptor = generated.descriptor

    override fun serialize(encoder: Encoder, value: T) {
        if (encoder is JsonEncoder && typeIdentifier.isNotEmpty()) {
            encodeTypedUnionVariant(encoder, typeIdentifier, generated, value)
        } else {
            generated.serialize(encoder, value)
        }
    }

    override fun deserialize(decoder: Decoder): T {
        if (decoder is JsonDecoder && !decoder.json.configuration.ignoreUnknownKeys) {
            val element = decoder.decodeJsonElement()
            if (element is JsonObject && element.containsKey("\$type")) {
                val disc = element["\$type"]
                val actual = (disc as? JsonPrimitive)?.takeIf { it.isString }?.content
                    ?: throw SerializationException("Record \$type must be a string")
                if (typeIdentifier.isNotEmpty() && actual != typeIdentifier) {
                    throw SerializationException(
                        "Record \$type mismatch: expected '$typeIdentifier', got '$actual'"
                    )
                }
                val stripped = JsonObject(element.filterKeys { it != "\$type" })
                return decoder.json.decodeFromJsonElement(generated, stripped)
            }
            return decoder.json.decodeFromJsonElement(generated, element)
        }
        return generated.deserialize(decoder)
    }
}

// MARK: - URI

/**
 * Lexicon `uri` string format: RFC 3986 scheme + non-empty remainder (`<= 8192` UTF-8 bytes),
 * no whitespace or control characters, preserving the exact wire string on round-trip.
 */
@Serializable(with = URISerializer::class)
class URI private constructor(
    val value: String,
    private val colonIndex: Int,
) {
    constructor(
        scheme: String,
        authority: String,
        path: String? = null,
        query: String? = null,
        fragment: String? = null,
    ) : this(
        rawString = buildFromParts(scheme, authority, path, query, fragment),
    )

    private constructor(rawString: String) : this(
        value = rawString,
        colonIndex = validateUriSyntax(rawString).also {
            require(it > 0) { "Invalid URI syntax: $rawString" }
        },
    )

    val scheme: String
        get() = value.substring(0, colonIndex)

    val authority: String
        get() {
            if (value.startsWith("did:")) {
                val nextColon = value.indexOf(':', 4)
                return if (nextColon == -1) value.substring(4) else value.substring(4, nextColon)
            }
            val afterColon = colonIndex + 1
            if (afterColon + 1 < value.length && value[afterColon] == '/' && value[afterColon + 1] == '/') {
                val authStart = afterColon + 2
                val authEnd = findFirstDelimiter(value, authStart)
                return value.substring(authStart, authEnd)
            }
            return ""
        }

    val path: String?
        get() {
            if (value.startsWith("did:")) {
                val nextColon = value.indexOf(':', 4)
                if (nextColon == -1 || nextColon + 1 >= value.length) return null
                return value.substring(nextColon + 1)
            }
            val afterColon = colonIndex + 1
            val start = if (afterColon + 1 < value.length && value[afterColon] == '/' && value[afterColon + 1] == '/') {
                findFirstDelimiter(value, afterColon + 2)
            } else {
                afterColon
            }
            if (start >= value.length) return null
            val hashIdx = value.indexOf('#', start)
            val qIdx = value.indexOf('?', start)
            val pathEnd = when {
                qIdx != -1 && (hashIdx == -1 || qIdx < hashIdx) -> qIdx
                hashIdx != -1 -> hashIdx
                else -> value.length
            }
            return if (pathEnd > start) value.substring(start, pathEnd) else ""
        }

    val query: String?
        get() {
            if (value.startsWith("did:")) return null
            val afterColon = colonIndex + 1
            val hashIdx = value.indexOf('#', afterColon)
            val qIdx = value.indexOf('?', afterColon)
            // A '?' appearing AFTER '#' is part of the fragment, NOT a query!
            if (qIdx == -1 || (hashIdx != -1 && hashIdx < qIdx)) return null
            val qEnd = if (hashIdx != -1) hashIdx else value.length
            return value.substring(qIdx + 1, qEnd)
        }

    val fragment: String?
        get() {
            if (value.startsWith("did:")) return null
            val hashIdx = value.indexOf('#', colonIndex + 1)
            if (hashIdx == -1) return null
            return value.substring(hashIdx + 1)
        }

    override fun toString(): String = value

    override fun equals(other: Any?): Boolean =
        this === other || (other is URI && value == other.value)

    override fun hashCode(): Int = value.hashCode()

    companion object {
        fun isValid(uriString: String): Boolean = validateUriSyntax(uriString) > 0

        fun parse(uriString: String): URI {
            val colonIdx = validateUriSyntax(uriString)
            require(colonIdx > 0) { "Invalid URI format: $uriString" }
            return URI(uriString, colonIdx)
        }

        private fun findFirstDelimiter(s: String, start: Int): Int {
            var i = start
            while (i < s.length) {
                val c = s[i]
                if (c == '/' || c == '?' || c == '#') return i
                i++
            }
            return s.length
        }

        private fun buildFromParts(
            scheme: String,
            authority: String,
            path: String?,
            query: String?,
            fragment: String?,
        ): String {
            val sb = StringBuilder(scheme.length + authority.length + 16)
            sb.append(scheme)
            if (scheme == "did") {
                sb.append(':').append(authority)
                if (!path.isNullOrEmpty()) sb.append(':').append(path)
            } else {
                sb.append("://").append(authority)
                if (path != null) sb.append(path)
                if (query != null) sb.append('?').append(query)
                if (fragment != null) sb.append('#').append(fragment)
            }
            return sb.toString()
        }

        /**
         * Returns index of the scheme `:` if [s] satisfies the Lexicon `uri` grammar, else `-1`.
         */
        internal fun validateUriSyntax(s: String): Int {
            val len = s.length
            if (len < 3) return -1
            if (!isAsciiAlpha(s[0])) return -1

            var i = 1
            while (i < len && s[i] != ':') {
                val c = s[i]
                if (!(isAsciiAlnum(c) || c == '+' || c == '-' || c == '.')) return -1
                i++
            }
            if (i >= len) return -1
            val colonIdx = i
            val remStart = colonIdx + 1
            val contentStart = if (remStart + 1 < len && s[remStart] == '/' && s[remStart + 1] == '/') {
                remStart + 2
            } else {
                remStart
            }
            if (contentStart >= len) return -1

            // Validate remainder: UTF-8 byte count <= 8192, no whitespace, control chars, or U+FEFF
            var utf8Bytes = remStart // scheme + ':' are pure ASCII
            var j = remStart
            while (j < len) {
                val ch = s[j]
                val code = ch.code
                if (code < 0x80) {
                    // Reject ASCII control chars (0x00..0x1F, 0x7F) and space (0x20)
                    if (code <= 0x20 || code == 0x7F) return -1
                    utf8Bytes += 1
                    j++
                } else if (ch.isHighSurrogate()) {
                    if (j + 1 >= len || !s[j + 1].isLowSurrogate()) return -1
                    val cp = Character.toCodePoint(ch, s[j + 1])
                    if (Character.isWhitespace(cp) || Character.isISOControl(cp)) return -1
                    utf8Bytes += 4
                    j += 2
                } else if (ch.isLowSurrogate()) {
                    return -1
                } else {
                    if (code == 0xFEFF || code in 0x80..0x9F || Character.isWhitespace(ch) || ch.isWhitespace()) {
                        return -1
                    }
                    utf8Bytes += if (code < 0x800) 2 else 3
                    j++
                }
                if (utf8Bytes > 8192) return -1
            }
            return colonIdx
        }
    }
}

object URISerializer : KSerializer<URI> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("URI", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: URI) {
        encoder.encodeString(value.value)
    }

    override fun deserialize(decoder: Decoder): URI =
        deserializeWrapping { URI.parse(decoder.decodeString()) }
}

// MARK: - DID

@Serializable(with = DIDSerializer::class)
class DID private constructor(
    val value: String,
    private val methodEnd: Int,
) {
    constructor(
        method: String,
        authority: String,
        segments: List<String> = emptyList(),
    ) : this(buildDidString(method, authority, segments))

    private constructor(rawWire: String) : this(
        value = rawWire,
        methodEnd = validateDidRange(rawWire).also {
            require(it > 0) { "Invalid DID format: $rawWire" }
        },
    )

    val method: String
        get() = value.substring(4, methodEnd)

    val authority: String
        get() {
            val start = methodEnd + 1
            val nextColon = value.indexOf(':', start)
            return if (nextColon == -1) value.substring(start) else value.substring(start, nextColon)
        }

    val segments: List<String>
        get() {
            val start = methodEnd + 1
            val firstColon = value.indexOf(':', start)
            if (firstColon == -1) return emptyList()
            return value.substring(firstColon + 1).split(':')
        }

    override fun toString(): String = value

    override fun equals(other: Any?): Boolean =
        this === other || (other is DID && value == other.value)

    override fun hashCode(): Int = value.hashCode()

    companion object {
        fun isValidDID(didString: String): Boolean = validateDidRange(didString) > 0

        internal fun isCanonicalPlcDid(value: String): Boolean =
            value.length == 32 && value.startsWith("did:plc:") &&
                (8 until value.length).all { value[it] in 'a'..'z' || value[it] in '2'..'7' }

        fun parse(didString: String): DID {
            val mEnd = validateDidRange(didString)
            require(mEnd > 0) { "Invalid DID format: $didString" }
            return DID(didString, mEnd)
        }

        private fun buildDidString(method: String, authority: String, segments: List<String>): String {
            require(method.isNotEmpty()) { "DID method cannot be empty" }
            val sb = StringBuilder(4 + method.length + 1 + authority.length + segments.size * 8)
            sb.append("did:").append(method).append(':').append(authority)
            for (seg in segments) {
                sb.append(':').append(seg)
            }
            return sb.toString()
        }
    }
}

object DIDSerializer : KSerializer<DID> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("DID", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: DID) {
        encoder.encodeString(value.value)
    }

    override fun deserialize(decoder: Decoder): DID =
        deserializeWrapping { DID.parse(decoder.decodeString()) }
}

// MARK: - Handle

@Serializable(with = HandleSerializer::class)
data class Handle(val value: String) {
    init {
        require(isValid(value)) { "Invalid handle format: $value" }
    }

    val wireValue: String get() = value

    val normalized: String
        get() {
            for (i in value.indices) {
                if (isAsciiUpper(value[i])) {
                    return value.lowercase(java.util.Locale.ROOT)
                }
            }
            return value
        }

    fun isValidTLD(): Boolean = isValidTLD(value)

    override fun toString(): String = value

    companion object {
        private val DISALLOWED_TLDS = arrayOf(
            "alt",
            "arpa",
            "example",
            "internal",
            "invalid",
            "local",
            "localhost",
            "onion",
        )

        fun isValid(handle: String): Boolean = validateHandleRange(handle) >= 0

        fun parse(handle: String): Handle = Handle(handle)

        /**
         * Registration policy check: syntactically valid handle AND TLD is not one of the
         * reserved special-use TLDs (`.alt`, `.arpa`, `.example`, `.internal`, `.invalid`,
         * `.local`, `.localhost`, `.onion`).
         */
        fun isValidTLD(handle: String): Boolean {
            val tldStart = validateHandleRange(handle)
            if (tldStart < 0) return false
            val tldLen = handle.length - tldStart
            for (reserved in DISALLOWED_TLDS) {
                if (reserved.length == tldLen && handle.regionMatches(tldStart, reserved, 0, tldLen, ignoreCase = true)) {
                    return false
                }
            }
            return true
        }
    }
}

object HandleSerializer : KSerializer<Handle> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("Handle", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: Handle) {
        encoder.encodeString(value.value)
    }

    override fun deserialize(decoder: Decoder): Handle =
        deserializeWrapping { Handle(decoder.decodeString()) }
}

// MARK: - AT Identifier

@Serializable(with = ATIdentifierSerializer::class)
sealed class ATIdentifier {
    data class DIDIdentifier(val did: DID) : ATIdentifier()
    data class HandleIdentifier(val handle: Handle) : ATIdentifier()

    final override fun toString(): String = when (this) {
        is DIDIdentifier -> did.value
        is HandleIdentifier -> handle.value
    }

    companion object {
        fun isValid(value: String): Boolean = validateAuthorityRange(value, 0, value.length)

        fun parse(value: String): ATIdentifier {
            return if (value.startsWith("did:")) {
                DIDIdentifier(DID.parse(value))
            } else {
                HandleIdentifier(Handle(value))
            }
        }
    }
}

object ATIdentifierSerializer : KSerializer<ATIdentifier> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("ATIdentifier", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: ATIdentifier) {
        encoder.encodeString(
            when (value) {
                is ATIdentifier.DIDIdentifier -> value.did.value
                is ATIdentifier.HandleIdentifier -> value.handle.value
            }
        )
    }

    override fun deserialize(decoder: Decoder): ATIdentifier =
        deserializeWrapping { ATIdentifier.parse(decoder.decodeString()) }
}

// MARK: - CID (Lexicon `cid` string format)

@Serializable(with = CIDSerializer::class)
data class CID(val value: String) {
    init {
        require(isValidSyntax(value)) { "Invalid CID syntax: $value" }
    }

    fun toCidV1(): CidV1 = CidV1.parse(value)

    override fun toString(): String = value

    companion object {
        fun isValidSyntax(value: String): Boolean {
            val len = value.length
            if (len < 8 || len > 256) return false
            if (len == 46 && value[0] == 'Q' && value[1] == 'm') return false
            var i = 0
            while (i < len) {
                val c = value[i]
                if (!(isAsciiAlnum(c) || c == '+' || c == '=')) return false
                i++
            }
            return true
        }

        fun parse(value: String): CID = CID(value)
    }
}

object CIDSerializer : KSerializer<CID> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("CID", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: CID) {
        encoder.encodeString(value.value)
    }

    override fun deserialize(decoder: Decoder): CID =
        deserializeWrapping { CID(decoder.decodeString()) }
}

// MARK: - NSID

@Serializable(with = NSIDSerializer::class)
class NSID private constructor(
    val value: String,
    private val lastDotIndex: Int,
) {
    constructor(authority: String, name: String) : this("$authority.$name")

    private constructor(rawWire: String) : this(
        value = rawWire,
        lastDotIndex = validateNsidRange(rawWire).also {
            require(it > 0) { "Invalid NSID format: $rawWire" }
        },
    )

    val authority: String
        get() = value.substring(0, lastDotIndex)

    val name: String
        get() = value.substring(lastDotIndex + 1)

    override fun toString(): String = value

    override fun equals(other: Any?): Boolean =
        this === other || (other is NSID && value == other.value)

    override fun hashCode(): Int = value.hashCode()

    companion object {
        fun isValidNSID(nsidString: String): Boolean = validateNsidRange(nsidString) > 0

        fun parse(nsidString: String): NSID {
            val dotIdx = validateNsidRange(nsidString)
            require(dotIdx > 0) { "Invalid NSID format: $nsidString" }
            return NSID(nsidString, dotIdx)
        }
    }
}

object NSIDSerializer : KSerializer<NSID> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("NSID", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: NSID) {
        encoder.encodeString(value.value)
    }

    override fun deserialize(decoder: Decoder): NSID =
        deserializeWrapping { NSID.parse(decoder.decodeString()) }
}

// MARK: - Language (BCP 47)

@Serializable(with = LanguageSerializer::class)
data class Language(val value: String) {
    init {
        require(isValid(value)) { "Invalid BCP-47 language tag: $value" }
    }

    override fun toString(): String = value

    companion object {
        private val GRANDFATHERED = arrayOf(
            "en-gb-oed",
            "i-ami",
            "i-bnn",
            "i-default",
            "i-enochian",
            "i-hak",
            "i-klingon",
            "i-lux",
            "i-mingo",
            "i-navajo",
            "i-pwn",
            "i-tao",
            "i-tay",
            "i-tsu",
            "sgn-be-fr",
            "sgn-be-nl",
            "sgn-ch-de",
            "art-lojban",
            "cel-gaulish",
            "no-bok",
            "no-nyn",
            "zh-guoyu",
            "zh-hakka",
            "zh-min",
            "zh-min-nan",
            "zh-xiang",
        )

        fun parse(value: String): Language = Language(value)

        fun isValid(raw: String): Boolean {
            val len = raw.length
            // Ultra-fast path for 2- or 3-letter lowercase ISO 639 primary tags ("en", "ja", "ban", etc.)
            if (len == 2) {
                return isAsciiLower(raw[0]) && isAsciiLower(raw[1])
            }
            if (len == 3 && raw[1] != '-') {
                return isAsciiLower(raw[0]) && isAsciiLower(raw[1]) && isAsciiLower(raw[2])
            }
            if (len < 2 || len > 256) return false

            // Pass 1: verify all '-' subtags are 1..8 ASCII alphanumerics
            var segStart = 0
            var subtagCount = 0
            for (i in 0..len) {
                if (i == len || raw[i] == '-') {
                    val subLen = i - segStart
                    if (subLen < 1 || subLen > 8) return false
                    subtagCount++
                    segStart = i + 1
                } else if (!isAsciiAlnum(raw[i])) {
                    return false
                }
            }

            // Check grandfathered tags (case-insensitive)
            for (gf in GRANDFATHERED) {
                if (gf.length == len && raw.equals(gf, ignoreCase = true)) {
                    return true
                }
            }

            // Parse subtags by index cursor
            val starts = IntArray(subtagCount)
            val ends = IntArray(subtagCount)
            var idx = 0
            var s = 0
            for (i in 0..len) {
                if (i == len || raw[i] == '-') {
                    starts[idx] = s
                    ends[idx] = i
                    idx++
                    s = i + 1
                }
            }

            fun subLen(k: Int): Int = ends[k] - starts[k]
            fun isAllAlpha(k: Int): Boolean {
                for (p in starts[k] until ends[k]) if (!isAsciiAlpha(raw[p])) return false
                return true
            }
            fun isAllLower(k: Int): Boolean {
                for (p in starts[k] until ends[k]) if (!isAsciiLower(raw[p])) return false
                return true
            }
            fun isAllDigit(k: Int): Boolean {
                for (p in starts[k] until ends[k]) if (!isAsciiDigit(raw[p])) return false
                return true
            }
            fun isPrivateSingleton(k: Int): Boolean =
                subLen(k) == 1 && (raw[starts[k]] == 'x' || raw[starts[k]] == 'X')

            var cur = 0

            // Private-use whole tag: x-... or X-...
            if (isPrivateSingleton(0)) {
                return subtagCount >= 2
            }

            // Primary language subtag: 2..3 lowercase ASCII letters (per ATProto validity rules)
            val primLen = subLen(0)
            if (primLen !in 2..3 || !isAllLower(0)) {
                return false
            }
            cur++

            // Up to 3 extlang subtags (3 ASCII letters each)
            var extLangs = 0
            while (cur < subtagCount && extLangs < 3 && subLen(cur) == 3 && isAllAlpha(cur)) {
                extLangs++
                cur++
            }

            // Optional script subtag (4 ASCII letters)
            if (cur < subtagCount && subLen(cur) == 4 && isAllAlpha(cur)) {
                cur++
            }

            // Optional region subtag (2 ASCII letters OR 3 ASCII digits)
            if (cur < subtagCount &&
                ((subLen(cur) == 2 && isAllAlpha(cur)) || (subLen(cur) == 3 && isAllDigit(cur)))
            ) {
                cur++
            }

            // Variants: length 5..8 alphanum OR (length 4 starting with digit). Reject case-insensitive duplicates!
            val varStartIdx = cur
            while (cur < subtagCount) {
                val sl = subLen(cur)
                val isVar = sl >= 5 || (sl == 4 && isAsciiDigit(raw[starts[cur]]))
                if (!isVar) break
                // Check against earlier variants for case-insensitive duplicates
                for (prev in varStartIdx until cur) {
                    if (subLen(prev) == sl &&
                        raw.regionMatches(starts[prev], raw, starts[cur], sl, ignoreCase = true)
                    ) {
                        return false
                    }
                }
                cur++
            }

            // Extensions: singleton (len 1, not x/X) followed by >= 1 subtags of len >= 2
            var seenSingletonsMask = 0L
            while (cur < subtagCount && subLen(cur) == 1 && !isPrivateSingleton(cur)) {
                val ch = raw[starts[cur]]
                val bitIdx = when {
                    isAsciiDigit(ch) -> ch - '0'
                    isAsciiLower(ch) -> ch - 'a' + 10
                    else -> ch - 'A' + 10
                }
                val bit = 1L shl bitIdx
                if ((seenSingletonsMask and bit) != 0L) {
                    return false // duplicate extension singleton
                }
                seenSingletonsMask = seenSingletonsMask or bit
                cur++
                var extParts = 0
                while (cur < subtagCount && subLen(cur) >= 2) {
                    extParts++
                    cur++
                }
                if (extParts == 0) return false
            }

            // Optional trailing private-use sequence: x/X followed by >= 1 subtags of len 1..8
            if (cur < subtagCount && isPrivateSingleton(cur)) {
                cur++
                if (cur >= subtagCount) return false
                cur = subtagCount
            }

            return cur == subtagCount
        }
    }
}

object LanguageSerializer : KSerializer<Language> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("Language", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: Language) {
        encoder.encodeString(value.value)
    }

    override fun deserialize(decoder: Decoder): Language =
        deserializeWrapping { Language(decoder.decodeString()) }
}

// MARK: - Blob

/**
 * A blob reference. `"$type": "blob"` is a wire discriminator, so it is written under every Json
 * configuration, including ones with `encodeDefaults` off such as `DEFAULT_JSON`.
 */
@OptIn(ExperimentalSerializationApi::class)
@Serializable
data class Blob(
    @SerialName("\$type")
    @EncodeDefault(EncodeDefault.Mode.ALWAYS)
    val type: String = "blob",
    val ref: ATProtoLink? = null,
    val mimeType: String,
    val size: Int,
    val cid: String? = null
)

@Serializable
data class ATProtoLink(
    @SerialName("\$link")
    val link: String
)

// MARK: - Bytes

@Serializable(with = BytesSerializer::class)
data class Bytes(val data: ByteArray) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is Bytes) return false
        return data.contentEquals(other.data)
    }

    override fun hashCode(): Int = data.contentHashCode()
}

@OptIn(ExperimentalEncodingApi::class)
private val UNPADDED_STANDARD_BASE64: Base64 =
    Base64.Default.withPadding(Base64.PaddingOption.ABSENT)

@OptIn(ExperimentalEncodingApi::class)
internal fun encodeAtprotoBase64Unpadded(bytes: ByteArray): String =
    UNPADDED_STANDARD_BASE64.encode(bytes)

/**
 * Decodes `$bytes` base64: padded or unpadded, standard or URL-safe alphabet (not mixed),
 * ignoring non-zero trailing bits per RFC 4648 §3.5 and official ATProto interop vectors.
 */
internal fun decodeAtprotoBase64(text: String): ByteArray {
    val paddingStart = text.indexOf('=').let { if (it < 0) text.length else it }
    val padding = text.length - paddingStart
    for (i in paddingStart until text.length) {
        require(text[i] == '=') { "base64 padding is not at the end" }
    }
    val canonicalPadding = when (paddingStart % 4) {
        0 -> 0
        2 -> 2
        3 -> 1
        else -> throw IllegalArgumentException("base64 has an impossible length")
    }
    require(padding == 0 || padding == canonicalPadding) { "base64 padding is not canonical" }

    var standard = false
    var urlSafe = false
    val out = ByteArray(paddingStart * 3 / 4)
    var outIdx = 0
    var buffer = 0
    var bits = 0
    for (i in 0 until paddingStart) {
        val char = text[i]
        val sextet = when (char) {
            in 'A'..'Z' -> char - 'A'
            in 'a'..'z' -> char - 'a' + 26
            in '0'..'9' -> char - '0' + 52
            '+' -> {
                standard = true
                62
            }
            '/' -> {
                standard = true
                63
            }
            '-' -> {
                urlSafe = true
                62
            }
            '_' -> {
                urlSafe = true
                63
            }
            else -> throw IllegalArgumentException("not a base64 character: $char")
        }
        buffer = (buffer shl 6) or sextet
        bits += 6
        if (bits >= 8) {
            bits -= 8
            out[outIdx++] = ((buffer ushr bits) and 0xFF).toByte()
            buffer = buffer and ((1 shl bits) - 1)
        }
    }
    require(!(standard && urlSafe)) { "base64 mixes the standard and URL-safe alphabets" }
    return out
}

object BytesSerializer : KSerializer<Bytes> {
    override val descriptor: SerialDescriptor =
        buildClassSerialDescriptor("Bytes") {
            element<String>("\$bytes")
        }

    override fun serialize(encoder: Encoder, value: Bytes) {
        val encoded = encodeAtprotoBase64Unpadded(value.data)
        if (encoder is JsonEncoder) {
            val obj = buildJsonObject {
                put("\$bytes", JsonPrimitive(encoded))
            }
            encoder.encodeJsonElement(obj)
            return
        }
        encoder.encodeStructure(descriptor) {
            encodeStringElement(descriptor, 0, encoded)
        }
    }

    override fun deserialize(decoder: Decoder): Bytes {
        if (decoder is JsonDecoder) {
            val element = decoder.decodeJsonElement()
            val base64 = when (element) {
                is JsonPrimitive ->
                    if (element.isString) element.content
                    else throw SerializationException(
                        "Bytes expects \$bytes-wrapped object or base64 string, got $element"
                    )
                is JsonObject -> {
                    if (element.size != 1) {
                        throw SerializationException(
                            "Bytes JSON object must contain only \$bytes, got ${element.keys}"
                        )
                    }
                    val field = element["\$bytes"] as? JsonPrimitive
                    if (field == null || !field.isString) {
                        throw SerializationException(
                            "Bytes JSON object missing string \$bytes field: $element"
                        )
                    }
                    field.content
                }
                else -> throw SerializationException(
                    "Unexpected JSON shape for Bytes: $element"
                )
            }
            return deserializeWrapping { Bytes(decodeAtprotoBase64(base64)) }
        }

        return decoder.decodeStructure(descriptor) {
            var base64String = ""
            while (true) {
                when (val index = decodeElementIndex(descriptor)) {
                    0 -> base64String = decodeStringElement(descriptor, 0)
                    CompositeDecoder.DECODE_DONE -> break
                    else -> throw SerializationException("Unexpected index: $index")
                }
            }
            deserializeWrapping { Bytes(decodeAtprotoBase64(base64String)) }
        }
    }
}

// MARK: - AT Protocol Date (Strict RFC 3339)

@Serializable(with = ATProtocolDateSerializer::class)
data class ATProtocolDate(val value: String) {
    init {
        require(isValid(value)) { "Invalid ATProtocolDate: $value" }
    }

    override fun toString(): String = value

    companion object {
        private const val MIN_UTC_SECONDS: Long = -62_167_219_200L // 0000-01-01T00:00:00Z
        private const val MAX_UTC_SECONDS: Long = 253_402_300_799L // 9999-12-31T23:59:59Z
        private const val SECONDS_PER_DAY: Long = 86_400L

        fun parse(value: String): ATProtocolDate = ATProtocolDate(value)

        fun isValid(text: String): Boolean {
            val len = text.length
            // Shortest valid: YYYY-MM-DDTHH:MM:SSZ = 20 chars; max 64 bytes
            if (len < 20 || len > 64) return false

            val year = parseDigits4(text, 0)
            if (year < 0 || text[4] != '-') return false
            val month = parseDigits2(text, 5)
            if (month !in 1..12 || text[7] != '-') return false
            val day = parseDigits2(text, 8)
            if (day !in 1..daysInMonth(year, month) || text[10] != 'T') return false

            val hour = parseDigits2(text, 11)
            if (hour !in 0..23 || text[13] != ':') return false
            val minute = parseDigits2(text, 14)
            if (minute !in 0..59 || text[16] != ':') return false
            val second = parseDigits2(text, 17)
            if (second !in 0..59) return false

            var pos = 19
            if (pos < len && text[pos] == '.') {
                pos++
                val fracStart = pos
                while (pos < len && isAsciiDigit(text[pos])) {
                    pos++
                }
                if (pos == fracStart) return false // '.' must be followed by >= 1 digit
            }

            if (pos >= len) return false
            val offsetSeconds: Long = when (val tzChar = text[pos]) {
                'Z' -> {
                    pos++
                    0L
                }
                '+', '-' -> {
                    if (pos + 6 != len) return false
                    val offHour = parseDigits2(text, pos + 1)
                    if (offHour !in 0..23 || text[pos + 3] != ':') return false
                    val offMin = parseDigits2(text, pos + 4)
                    if (offMin !in 0..59) return false
                    if (tzChar == '-' && offHour == 0 && offMin == 0) {
                        return false // -00:00 is forbidden by ATProto datetime spec
                    }
                    pos += 6
                    val mag = offHour * 3600L + offMin * 60L
                    if (tzChar == '-') -mag else mag
                }
                else -> return false
            }

            if (pos != len) return false

            val utcSeconds = daysFromCivil(year.toLong(), month.toLong(), day.toLong()) * SECONDS_PER_DAY +
                (hour * 3600L + minute * 60L + second.toLong()) - offsetSeconds
            return utcSeconds in MIN_UTC_SECONDS..MAX_UTC_SECONDS
        }

        @Suppress("NOTHING_TO_INLINE")
        private inline fun parseDigits2(s: String, idx: Int): Int {
            val c0 = s[idx] - '0'
            val c1 = s[idx + 1] - '0'
            if (c0 !in 0..9 || c1 !in 0..9) return -1
            return c0 * 10 + c1
        }

        @Suppress("NOTHING_TO_INLINE")
        private inline fun parseDigits4(s: String, idx: Int): Int {
            val hi = parseDigits2(s, idx)
            val lo = parseDigits2(s, idx + 2)
            if (hi < 0 || lo < 0) return -1
            return hi * 100 + lo
        }

        private fun daysInMonth(year: Int, month: Int): Int = when (month) {
            2 -> if (year % 400 == 0 || (year % 4 == 0 && year % 100 != 0)) 29 else 28
            4, 6, 9, 11 -> 30
            else -> 31
        }

        private fun daysFromCivil(year: Long, month: Long, day: Long): Long {
            val adjustedYear = if (month <= 2L) year - 1L else year
            val era = Math.floorDiv(adjustedYear, 400L)
            val yoe = adjustedYear - era * 400L
            val mp = if (month > 2L) month - 3L else month + 9L
            val doy = (153L * mp + 2L) / 5L + day - 1L
            val doe = yoe * 365L + yoe / 4L - yoe / 100L + doy
            return era * 146_097L + doe - 719_468L
        }
    }
}

object ATProtocolDateSerializer : KSerializer<ATProtocolDate> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("ATProtocolDate", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: ATProtocolDate) {
        encoder.encodeString(value.value)
    }

    override fun deserialize(decoder: Decoder): ATProtocolDate =
        deserializeWrapping { ATProtocolDate(decoder.decodeString()) }
}

// MARK: - AT Protocol URI

@Serializable(with = ATProtocolURISerializer::class)
class ATProtocolURI private constructor(
    val value: String,
    @Suppress("UNUSED_PARAMETER") validated: Boolean,
) {
    enum class Grammar {
        RESTRICTED,
        RESTRICTED_OR_SPACE,
    }

    constructor(value: String) : this(
        value = value,
        validated = require(isValid(value, Grammar.RESTRICTED_OR_SPACE)) {
            "Invalid ATProtocolURI: $value"
        }.let { true },
    )

    val isSpace: Boolean
        get() = value.startsWith(SpaceRef.SPACE_URI_PREFIX) || SpaceRef.fromLegacySpaceUri(value) != null

    val authority: String
        get() {
            val normalized = SpaceRef.fromLegacySpaceUri(value) ?: value
            val prefixLen = if (normalized.startsWith(SpaceRef.SPACE_URI_PREFIX)) {
                SpaceRef.SPACE_URI_PREFIX.length
            } else {
                5 // "at://"
            }
            val slash = normalized.indexOf('/', prefixLen)
            return if (slash == -1) normalized.substring(prefixLen) else normalized.substring(prefixLen, slash)
        }

    val collection: String?
        get() {
            val normalized = SpaceRef.fromLegacySpaceUri(value) ?: value
            if (normalized.startsWith(SpaceRef.SPACE_URI_PREFIX)) {
                val parts = normalized.substring(SpaceRef.SPACE_URI_PREFIX.length).split('/')
                return if (parts.size == 6) parts[4] else null
            }
            val slash1 = normalized.indexOf('/', 5)
            if (slash1 == -1) return null
            val slash2 = normalized.indexOf('/', slash1 + 1)
            return if (slash2 == -1) normalized.substring(slash1 + 1) else normalized.substring(slash1 + 1, slash2)
        }

    val recordKey: String?
        get() {
            val normalized = SpaceRef.fromLegacySpaceUri(value) ?: value
            if (normalized.startsWith(SpaceRef.SPACE_URI_PREFIX)) {
                val parts = normalized.substring(SpaceRef.SPACE_URI_PREFIX.length).split('/')
                return if (parts.size == 6) parts[5] else null
            }
            val slash1 = normalized.indexOf('/', 5)
            if (slash1 == -1) return null
            val slash2 = normalized.indexOf('/', slash1 + 1)
            if (slash2 == -1) return null
            return normalized.substring(slash2 + 1)
        }

    fun copy(value: String = this.value): ATProtocolURI = ATProtocolURI(value)

    override fun toString(): String = value

    override fun equals(other: Any?): Boolean =
        this === other || (other is ATProtocolURI && value == other.value)

    override fun hashCode(): Int = value.hashCode()

    companion object {
        fun parse(value: String, grammar: Grammar = Grammar.RESTRICTED_OR_SPACE): ATProtocolURI {
            require(isValid(value, grammar)) { "Invalid ATProtocolURI: $value" }
            return ATProtocolURI(value, true)
        }

        internal fun decodeWire(value: String): ATProtocolURI {
            if (isValid(value, Grammar.RESTRICTED_OR_SPACE)) {
                return ATProtocolURI(value, true)
            }
            // Accept spaces alpha form (`at://{did}/space/...`) during wire decode only, keeping wire string
            if (value.length <= 8192) {
                val rewritten = SpaceRef.fromLegacySpaceUri(value)
                if (rewritten != null && isValidSpaceBody(rewritten, SpaceRef.SPACE_URI_PREFIX.length)) {
                    return ATProtocolURI(value, true)
                }
            }
            throw IllegalArgumentException("Invalid ATProtocolURI: $value")
        }

        fun isValid(value: String, grammar: Grammar = Grammar.RESTRICTED_OR_SPACE): Boolean {
            val len = value.length
            // Every valid character in Restricted / Space AT-URIs is ASCII (< 0x80), so char length == UTF-8 byte length.
            if (len < 6 || len > 8192) return false

            if (grammar == Grammar.RESTRICTED_OR_SPACE) {
                if (value.startsWith(SpaceRef.SPACE_URI_PREFIX)) {
                    return isValidSpaceBody(value, SpaceRef.SPACE_URI_PREFIX.length)
                }
                if (SpaceRef.fromLegacySpaceUri(value) != null) {
                    return false // Legacy alpha space URI rejected by strict parse/isValid
                }
            }

            if (!value.startsWith("at://")) return false
            val authStart = 5
            val slash1 = value.indexOf('/', authStart)
            if (slash1 == -1) {
                return validateAuthorityRange(value, authStart, len)
            }
            if (!validateAuthorityRange(value, authStart, slash1)) return false

            val colStart = slash1 + 1
            val slash2 = value.indexOf('/', colStart)
            if (slash2 == -1) {
                return validateNsidRange(value, colStart, len) > 0
            }
            if (validateNsidRange(value, colStart, slash2) <= 0) return false

            val rkeyStart = slash2 + 1
            if (value.indexOf('/', rkeyStart) != -1) return false
            return validateRecordKeyRange(value, rkeyStart, len)
        }

        private fun isValidSpaceBody(s: String, startOffset: Int): Boolean {
            val len = s.length
            // Expect 3 segments: spaceDid/spaceType/skey
            // OR 6 segments: spaceDid/spaceType/skey/authorDid/collection/rkey
            val s1 = s.indexOf('/', startOffset)
            if (s1 == -1 || validateDidRange(s, startOffset, s1) <= 0) return false
            val s2 = s.indexOf('/', s1 + 1)
            if (s2 == -1 || validateNsidRange(s, s1 + 1, s2) <= 0) return false
            val s3 = s.indexOf('/', s2 + 1)
            if (s3 == -1) {
                return validateRecordKeyRange(s, s2 + 1, len)
            }
            if (!validateRecordKeyRange(s, s2 + 1, s3)) return false

            val s4 = s.indexOf('/', s3 + 1)
            if (s4 == -1 || validateDidRange(s, s3 + 1, s4) <= 0) return false
            val s5 = s.indexOf('/', s4 + 1)
            if (s5 == -1 || validateNsidRange(s, s4 + 1, s5) <= 0) return false
            if (s.indexOf('/', s5 + 1) != -1) return false
            return validateRecordKeyRange(s, s5 + 1, len)
        }
    }
}

object ATProtocolURISerializer : KSerializer<ATProtocolURI> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("ATProtocolURI", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: ATProtocolURI) {
        encoder.encodeString(value.value)
    }

    override fun deserialize(decoder: Decoder): ATProtocolURI =
        deserializeWrapping { ATProtocolURI.decodeWire(decoder.decodeString()) }
}

// MARK: - TID (Timestamp Identifier)

@Serializable(with = TIDSerializer::class)
data class TID(val value: String) : Comparable<TID> {
    val decodedValue: Long = decodeTidOrMinOne(value).also {
        require(it != -1L || value == "7zzzzzzzzzzzz") { "Invalid TID: $value" }
    }

    override fun toString(): String = value

    override fun compareTo(other: TID): Int =
        decodedValue.toULong().compareTo(other.decodedValue.toULong())

    val timestampMicros: Long
        get() = (decodedValue ushr 10) and MAX_TIMESTAMP_MICROS

    val clockId: Int
        get() = (decodedValue and 0x3FFL).toInt()

    companion object {
        const val MAX_TIMESTAMP_MICROS: Long = (1L shl 53) - 1L
        private val TID_CHARS = "234567abcdefghijklmnopqrstuvwxyz".toCharArray()

        fun isValid(value: String): Boolean {
            if (value.length != 13) return false
            val d0 = tidDigit(value[0])
            // Top bit of the 64-bit value is 0, so the first base32 digit is 0..7 ("234567ab").
            if (d0 !in 0..7) return false
            for (i in 1 until 13) {
                if (tidDigit(value[i]) < 0) return false
            }
            return true
        }

        fun parse(value: String): TID {
            require(isValid(value)) { "Invalid TID: $value" }
            return TID(value)
        }

        fun fromParts(timestampMicros: Long, clockId: Int): TID {
            require(timestampMicros in 0L..MAX_TIMESTAMP_MICROS) { "TID timestamp out of 53-bit range" }
            require(clockId in 0..1023) { "TID clockId out of 10-bit range" }
            val packed = (timestampMicros shl 10) or clockId.toLong()
            val chars = CharArray(13)
            var rem = packed
            for (i in 12 downTo 0) {
                chars[i] = TID_CHARS[(rem and 0x1FL).toInt()]
                rem = rem ushr 5
            }
            return TID(String(chars))
        }

        @Suppress("NOTHING_TO_INLINE")
        private inline fun tidDigit(c: Char): Int = when (c) {
            in '2'..'7' -> c - '2'
            in 'a'..'z' -> c - 'a' + 6
            else -> -1
        }

        private fun decodeTidOrMinOne(s: String): Long {
            if (s.length != 13) throw IllegalArgumentException("TID must be 13 characters: $s")
            val d0 = tidDigit(s[0])
            if (d0 !in 0..15) throw IllegalArgumentException("Invalid first TID character '${s[0]}' in $s")
            var result = d0.toLong()
            for (i in 1 until 13) {
                val d = tidDigit(s[i])
                if (d < 0) throw IllegalArgumentException("Invalid TID character '${s[i]}' in $s")
                result = (result shl 5) or d.toLong()
            }
            return result
        }
    }
}

object TIDSerializer : KSerializer<TID> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("TID", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: TID) {
        encoder.encodeString(value.value)
    }

    override fun deserialize(decoder: Decoder): TID =
        deserializeWrapping { TID.parse(decoder.decodeString()) }
}

// MARK: - Record Key

@Serializable(with = RecordKeySerializer::class)
class RecordKey private constructor(val value: String) {
    override fun toString(): String = value

    override fun equals(other: Any?): Boolean =
        this === other || (other is RecordKey && value == other.value)

    override fun hashCode(): Int = value.hashCode()

    companion object {
        fun isValidRecordKey(key: String): Boolean = validateRecordKeyRange(key)

        fun create(keyString: String): RecordKey {
            require(validateRecordKeyRange(keyString)) { "Invalid record key: $keyString" }
            return RecordKey(keyString)
        }

        fun parse(keyString: String): RecordKey = create(keyString)
    }
}

object RecordKeySerializer : KSerializer<RecordKey> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("RecordKey", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: RecordKey) {
        encoder.encodeString(value.value)
    }

    override fun deserialize(decoder: Decoder): RecordKey =
        deserializeWrapping { RecordKey.create(decoder.decodeString()) }
}

// MARK: - Space Reference

@Serializable(with = SpaceRefSerializer::class)
class SpaceRef private constructor(
    val value: String,
    val spaceDID: String,
    val spaceType: String,
    val skey: String,
) {
    fun uriString(): String = value

    override fun toString(): String = value

    override fun equals(other: Any?): Boolean =
        this === other || (other is SpaceRef && value == other.value)

    override fun hashCode(): Int = value.hashCode()

    companion object {
        const val SPACE_URI_PREFIX = "at:space/"

        fun fromLegacySpaceUri(input: String): String? {
            if (!input.startsWith("at://")) return null
            val slash = input.indexOf('/', 5)
            if (slash <= 5) return null
            for (i in 5 until slash) {
                val c = input[i]
                if (c == '?' || c == '#' || c == ' ' || c == '\t' || c == '\n' || c == '\u000B' || c == '\u000C' || c == '\r') {
                    return null
                }
            }
            if (!input.startsWith("/space/", slash)) return null
            val authority = input.substring(5, slash)
            val tail = input.substring(slash + 7)
            return "$SPACE_URI_PREFIX$authority/$tail"
        }

        fun isValidDID(did: String): Boolean = validateDidRange(did) > 0

        fun isValidNSID(nsid: String): Boolean = validateNsidRange(nsid) > 0

        fun isValidRecordKey(key: String): Boolean = validateRecordKeyRange(key)

        fun parse(uriString: String): SpaceRef {
            require(uriString.startsWith(SPACE_URI_PREFIX)) { "URI must start with '$SPACE_URI_PREFIX'" }
            require(uriString.length <= 8192) { "SpaceRef URI exceeds maximum length of 8192 bytes" }
            val start = SPACE_URI_PREFIX.length
            val s1 = uriString.indexOf('/', start)
            require(s1 > start) { "URI must have spaceDid, spaceType, and skey segments" }
            val s2 = uriString.indexOf('/', s1 + 1)
            require(s2 > s1 + 1 && uriString.indexOf('/', s2 + 1) == -1) {
                "URI must have exactly spaceDid, spaceType, and skey segments"
            }
            require(validateDidRange(uriString, start, s1) > 0) { "invalid authority DID" }
            require(validateNsidRange(uriString, s1 + 1, s2) > 0) { "invalid spaceType NSID" }
            require(validateRecordKeyRange(uriString, s2 + 1, uriString.length)) { "invalid skey RecordKey" }

            return SpaceRef(
                value = uriString,
                spaceDID = uriString.substring(start, s1),
                spaceType = uriString.substring(s1 + 1, s2),
                skey = uriString.substring(s2 + 1),
            )
        }

        fun create(spaceDID: String, spaceType: String, skey: String): SpaceRef =
            parse("$SPACE_URI_PREFIX$spaceDID/$spaceType/$skey")
    }
}

object SpaceRefSerializer : KSerializer<SpaceRef> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("SpaceRef", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: SpaceRef) {
        encoder.encodeString(value.value)
    }

    override fun deserialize(decoder: Decoder): SpaceRef =
        deserializeWrapping { SpaceRef.parse(decoder.decodeString()) }
}
