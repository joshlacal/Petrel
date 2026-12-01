package blue.catbird.petrel.auth.service

import java.util.Base64
import kotlinx.serialization.DeserializationStrategy
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject

/**
 * Lowercase hexadecimal encoder and case-insensitive hexadecimal decoder.
 */
object HexCodec {
    private val LUT = "0123456789abcdef".toCharArray()

    fun encode(data: ByteArray): String {
        val out = CharArray(data.size * 2)
        for (i in data.indices) {
            val v = data[i].toInt() and 0xFF
            out[i * 2] = LUT[v ushr 4]
            out[i * 2 + 1] = LUT[v and 0x0F]
        }
        return String(out)
    }

    fun decode(value: String): ByteArray? {
        if (value.length % 2 != 0) return null
        val out = ByteArray(value.length / 2)
        for (i in out.indices) {
            val hi = nibble(value[i * 2].code) ?: return null
            val lo = nibble(value[i * 2 + 1].code) ?: return null
            out[i] = ((hi shl 4) or lo).toByte()
        }
        return out
    }

    internal fun nibble(ch: Int): Int? = when (ch) {
        in '0'.code..'9'.code -> ch - '0'.code
        in 'a'.code..'f'.code -> ch - 'a'.code + 10
        in 'A'.code..'F'.code -> ch - 'A'.code + 10
        else -> null
    }
}

/**
 * Canonical unpadded Base64URL codec used across JOSE (JWT, DPoP, JWK) and ATProto.
 * Rejects padding (`=`), standard Base64 (`+`, `/`), empty strings, size overflows, and
 * non-canonical trailing bits.
 */
object JwtBase64Url {
    const val DEFAULT_MAX_BYTES: Int = 16_384

    private val ENCODER = Base64.getUrlEncoder().withoutPadding()
    private val DECODER = Base64.getUrlDecoder()

    fun encode(data: ByteArray): String = ENCODER.encodeToString(data)

    fun decode(value: String, maxBytes: Int = DEFAULT_MAX_BYTES): ByteArray {
        if (value.isEmpty()) {
            throw IllegalArgumentException("invalid base64url value")
        }
        for (i in value.indices) {
            val c = value[i]
            val ok = (c in 'A'..'Z') || (c in 'a'..'z') || (c in '0'..'9') || c == '-' || c == '_'
            if (!ok) {
                throw IllegalArgumentException("invalid base64url value")
            }
        }
        val maxEncoded = (maxBytes / 3).toLong() * 4L + when (maxBytes % 3) {
            0 -> 0L
            1 -> 2L
            else -> 3L
        }
        if (value.length.toLong() > maxEncoded) {
            throw IllegalArgumentException("invalid base64url value")
        }
        val decoded = try {
            DECODER.decode(value)
        } catch (_: IllegalArgumentException) {
            throw IllegalArgumentException("invalid base64url value")
        }
        if (decoded.size > maxBytes || encode(decoded) != value) {
            throw IllegalArgumentException("invalid base64url value")
        }
        return decoded
    }
}

/**
 * Duplicate-member-free RFC 8259 UTF-8 JSON validator & strict deserializer.
 * Rejects duplicate object keys, nesting depth > [MAXIMUM_NESTING_DEPTH], lone UTF-16 surrogates,
 * non-UTF-8 bytes, trailing tokens, and non-integer tokens for specified top-level integer members.
 */
object StrictJson {
    const val MAXIMUM_NESTING_DEPTH: Int = 64

    internal val STRICT_JSON: Json = Json {
        isLenient = false
        ignoreUnknownKeys = true
        allowSpecialFloatingPointValues = false
        coerceInputValues = false
    }

    /**
     * Validates complete duplicate-free UTF-8 JSON and returns the set of top-level object keys
     * present (empty if root is not an object).
     */
    fun validate(
        data: ByteArray,
        topLevelIntegerMembers: Set<String> = emptySet(),
    ): Set<String> {
        // Validate strict UTF-8 first via CodingErrorAction.REPORT
        val decoder = Charsets.UTF_8.newDecoder()
            .onMalformedInput(java.nio.charset.CodingErrorAction.REPORT)
            .onUnmappableCharacter(java.nio.charset.CodingErrorAction.REPORT)
        try {
            decoder.decode(java.nio.ByteBuffer.wrap(data))
        } catch (_: java.nio.charset.CharacterCodingException) {
            throw IllegalArgumentException("invalid JSON UTF-8")
        }

        val parser = Parser(data, topLevelIntegerMembers)
        return parser.parseDocument()
    }

    fun <T> decode(
        data: ByteArray,
        deserializer: DeserializationStrategy<T>,
        topLevelIntegerMembers: Set<String> = emptySet(),
    ): Pair<T, Set<String>> {
        val topKeys = validate(data, topLevelIntegerMembers)
        val text = String(data, Charsets.UTF_8)
        val decoded = try {
            STRICT_JSON.decodeFromString(deserializer, text)
        } catch (e: Exception) {
            throw IllegalArgumentException("invalid JSON: ${e.message}", e)
        }
        return decoded to topKeys
    }

    fun decodeObject(
        data: ByteArray,
        topLevelIntegerMembers: Set<String> = emptySet(),
    ): Pair<JsonObject, Set<String>> =
        decode(data, JsonObject.serializer(), topLevelIntegerMembers)

    private class Parser(
        private val bytes: ByteArray,
        private val topLevelIntegerMembers: Set<String>,
    ) {
        private var index: Int = 0
        private var rootKeys: Set<String> = emptySet()

        fun parseDocument(): Set<String> {
            skipWhitespace()
            parseValue(isTopLevel = true, requiresIntegerToken = false, nestingDepth = 0)
            skipWhitespace()
            if (index != bytes.size) {
                throw IllegalArgumentException("invalid JSON")
            }
            return rootKeys
        }

        private fun parseValue(
            isTopLevel: Boolean,
            requiresIntegerToken: Boolean,
            nestingDepth: Int,
        ) {
            skipWhitespace()
            if (index >= bytes.size) {
                throw IllegalArgumentException("invalid JSON")
            }
            val b = bytes[index].toInt() and 0xFF
            if (requiresIntegerToken && b != '-'.code && b !in '0'.code..'9'.code) {
                throw IllegalArgumentException("JSON member must be an integer")
            }
            when (b) {
                '{'.code -> {
                    val nextDepth = nextNestingDepth(nestingDepth)
                    val keys = parseObject(isTopLevel, nextDepth)
                    if (isTopLevel) {
                        rootKeys = keys
                    }
                }
                '['.code -> {
                    val nextDepth = nextNestingDepth(nestingDepth)
                    parseArray(nextDepth)
                }
                '"'.code -> {
                    parseString()
                }
                't'.code -> consumeLiteral("true")
                'f'.code -> consumeLiteral("false")
                'n'.code -> consumeLiteral("null")
                '-'.code, in '0'.code..'9'.code -> parseNumber(requiresIntegerToken)
                else -> throw IllegalArgumentException("invalid JSON")
            }
        }

        private fun parseObject(isTopLevel: Boolean, nestingDepth: Int): Set<String> {
            consume('{'.code)
            skipWhitespace()
            if (consumeIf('}'.code)) {
                return emptySet()
            }
            val keys = LinkedHashSet<String>()
            while (true) {
                skipWhitespace()
                val key = parseString()
                if (!keys.add(key)) {
                    throw IllegalArgumentException("duplicate JSON member")
                }
                skipWhitespace()
                consume(':'.code)
                val requiresInt = isTopLevel && key in topLevelIntegerMembers
                parseValue(isTopLevel = false, requiresIntegerToken = requiresInt, nestingDepth = nestingDepth)
                skipWhitespace()
                if (consumeIf('}'.code)) {
                    return keys
                }
                consume(','.code)
            }
        }

        private fun parseArray(nestingDepth: Int) {
            consume('['.code)
            skipWhitespace()
            if (consumeIf(']'.code)) {
                return
            }
            while (true) {
                parseValue(isTopLevel = false, requiresIntegerToken = false, nestingDepth = nestingDepth)
                skipWhitespace()
                if (consumeIf(']'.code)) {
                    return
                }
                consume(','.code)
            }
        }

        private fun nextNestingDepth(currentDepth: Int): Int {
            if (currentDepth >= MAXIMUM_NESTING_DEPTH) {
                throw IllegalArgumentException("JSON exceeds maximum nesting depth")
            }
            return currentDepth + 1
        }

        private fun parseString(): String {
            consume('"'.code)
            val sb = StringBuilder()
            var chunkStart = index
            while (index < bytes.size) {
                val b = bytes[index].toInt() and 0xFF
                if (b == '"'.code) {
                    appendUtf8Chunk(chunkStart, index, sb)
                    index++
                    return sb.toString()
                }
                if (b == '\\'.code) {
                    appendUtf8Chunk(chunkStart, index, sb)
                    index++
                    if (index >= bytes.size) {
                        throw IllegalArgumentException("invalid JSON string")
                    }
                    val esc = bytes[index++].toInt() and 0xFF
                    when (esc) {
                        '"'.code -> sb.append('"')
                        '\\'.code -> sb.append('\\')
                        '/'.code -> sb.append('/')
                        'b'.code -> sb.append('\b')
                        'f'.code -> sb.append('\u000C')
                        'n'.code -> sb.append('\n')
                        'r'.code -> sb.append('\r')
                        't'.code -> sb.append('\t')
                        'u'.code -> appendUnicodeEscape(sb)
                        else -> throw IllegalArgumentException("invalid JSON string")
                    }
                    chunkStart = index
                } else {
                    if (b < 0x20) {
                        throw IllegalArgumentException("invalid JSON string")
                    }
                    index++
                }
            }
            throw IllegalArgumentException("invalid JSON string")
        }

        private fun appendUnicodeEscape(sb: StringBuilder) {
            val first = parseHex16()
            if (first in 0xD800..0xDBFF) {
                if (!consumeIf('\\'.code) || !consumeIf('u'.code)) {
                    throw IllegalArgumentException("invalid JSON surrogate")
                }
                val second = parseHex16()
                if (second !in 0xDC00..0xDFFF) {
                    throw IllegalArgumentException("invalid JSON surrogate")
                }
                val codePoint = 0x10000 + ((first - 0xD800) shl 10) + (second - 0xDC00)
                sb.appendCodePoint(codePoint)
            } else if (first in 0xDC00..0xDFFF) {
                throw IllegalArgumentException("invalid JSON surrogate")
            } else {
                sb.append(first.toChar())
            }
        }

        private fun parseHex16(): Int {
            if (index + 4 > bytes.size) {
                throw IllegalArgumentException("invalid JSON escape")
            }
            var result = 0
            repeat(4) {
                val n = HexCodec.nibble(bytes[index++].toInt() and 0xFF)
                    ?: throw IllegalArgumentException("invalid JSON escape")
                result = (result shl 4) or n
            }
            return result
        }

        private fun parseNumber(requiresIntegerToken: Boolean) {
            consumeIf('-'.code)
            if (index >= bytes.size) {
                throw IllegalArgumentException("invalid JSON number")
            }
            val first = bytes[index].toInt() and 0xFF
            if (first == '0'.code) {
                index++
            } else if (first in '1'.code..'9'.code) {
                index++
                while (index < bytes.size && (bytes[index].toInt() and 0xFF) in '0'.code..'9'.code) {
                    index++
                }
            } else {
                throw IllegalArgumentException("invalid JSON number")
            }

            val hasFraction = consumeIf('.'.code)
            if (hasFraction) {
                if (index >= bytes.size || (bytes[index].toInt() and 0xFF) !in '0'.code..'9'.code) {
                    throw IllegalArgumentException("invalid JSON number")
                }
                while (index < bytes.size && (bytes[index].toInt() and 0xFF) in '0'.code..'9'.code) {
                    index++
                }
            }

            var hasExponent = false
            if (index < bytes.size) {
                val expChar = bytes[index].toInt() and 0xFF
                if (expChar == 'e'.code || expChar == 'E'.code) {
                    hasExponent = true
                    index++
                    if (!consumeIf('+'.code)) {
                        consumeIf('-'.code)
                    }
                    if (index >= bytes.size || (bytes[index].toInt() and 0xFF) !in '0'.code..'9'.code) {
                        throw IllegalArgumentException("invalid JSON number")
                    }
                    while (index < bytes.size && (bytes[index].toInt() and 0xFF) in '0'.code..'9'.code) {
                        index++
                    }
                }
            }

            if (requiresIntegerToken && (hasFraction || hasExponent)) {
                throw IllegalArgumentException("JSON member must be an integer")
            }
        }

        private fun consumeLiteral(literal: String) {
            for (c in literal) {
                consume(c.code)
            }
        }

        private fun skipWhitespace() {
            while (index < bytes.size) {
                val b = bytes[index].toInt() and 0xFF
                if (b == ' '.code || b == '\t'.code || b == '\n'.code || b == '\r'.code) {
                    index++
                } else {
                    break
                }
            }
        }

        private fun consume(expected: Int) {
            if (!consumeIf(expected)) {
                throw IllegalArgumentException("invalid JSON")
            }
        }

        private fun consumeIf(expected: Int): Boolean {
            if (index < bytes.size && (bytes[index].toInt() and 0xFF) == expected) {
                index++
                return true
            }
            return false
        }

        private fun appendUtf8Chunk(start: Int, end: Int, sb: StringBuilder) {
            if (end > start) {
                sb.append(String(bytes, start, end - start, Charsets.UTF_8))
            }
        }
    }
}
