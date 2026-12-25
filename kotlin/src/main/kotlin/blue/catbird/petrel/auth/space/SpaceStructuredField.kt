package blue.catbird.petrel.auth.space

import java.util.Base64

/**
 * Shared RFC 8941 Structured Field parser and serializer matching the ATProto Spaces profile.
 */
object SpaceStructuredField {
    const val MAX_HEADER_BYTES: Int = 8192

    enum class DuplicatePolicy {
        /** Reject duplicate dictionary or parameter keys (used by Space MAC headers). */
        Reject,

        /** Later values overwrite earlier entries in-place, preserving the first position (RFC 8941 §4.2.2/§4.2.3.2). */
        OverwriteLast,
    }

    sealed class BareItem {
        data class Integer(val value: Long) : BareItem()
        data class Decimal(val value: Double) : BareItem()
        data class Str(val value: String) : BareItem()
        data class Token(val value: String) : BareItem()
        data class ByteSeq(val value: ByteArray) : BareItem() {
            override fun equals(other: Any?): Boolean =
                this === other || (other is ByteSeq && value.contentEquals(other.value))

            override fun hashCode(): Int = value.contentHashCode()
        }
        data class Bool(val value: Boolean) : BareItem()

        fun asStringStrict(): String? = (this as? Str)?.value
        fun asToken(): String? = (this as? Token)?.value
        fun asInt(): Long? = (this as? Integer)?.value
        fun asBytes(): ByteArray? = (this as? ByteSeq)?.value

        fun format(): String = when (this) {
            is Integer -> value.toString()
            is Decimal -> value.toString()
            is Str -> "\"${escapeString(value)}\""
            is Token -> value
            is ByteSeq -> ":${Base64.getEncoder().encodeToString(value)}:"
            is Bool -> if (value) "?1" else "?0"
        }
    }

    data class Item(
        val bare: BareItem,
        val params: List<Pair<String, BareItem>> = emptyList(),
    ) {
        fun param(key: String): BareItem? =
            params.lastOrNull { it.first == key }?.second

        fun format(): String = buildString {
            append(bare.format())
            formatParamsInto(params, this)
        }
    }

    sealed class Member {
        data class Single(val item: Item) : Member()
        data class InnerList(
            val items: List<Item>,
            val params: List<Pair<String, BareItem>> = emptyList(),
        ) : Member()

        fun asItem(): Item? = (this as? Single)?.item

        fun param(key: String): BareItem? {
            val list = when (this) {
                is Single -> item.params
                is InnerList -> params
            }
            return list.lastOrNull { it.first == key }?.second
        }

        fun format(): String = when (this) {
            is Single -> item.format()
            is InnerList -> buildString {
                append('(')
                items.forEachIndexed { idx, item ->
                    if (idx > 0) append(' ')
                    append(item.format())
                }
                append(')')
                formatParamsInto(params, this)
            }
        }
    }

    data class Dictionary(
        val entries: List<Pair<String, Member>>,
    ) {
        operator fun get(key: String): Member? =
            entries.lastOrNull { it.first == key }?.second

        fun format(): String = entries.joinToString(", ") { (key, member) ->
            if (member is Member.Single && member.item.bare is BareItem.Bool && member.item.bare.value) {
                buildString {
                    append(key)
                    formatParamsInto(member.item.params, this)
                }
            } else {
                "$key=${member.format()}"
            }
        }
    }

    fun parseDictionary(input: String, policy: DuplicatePolicy): Dictionary {
        val bytes = input.encodeToByteArray()
        if (bytes.size > MAX_HEADER_BYTES) {
            throw SpaceException.MalformedHeader("structured field exceeds $MAX_HEADER_BYTES bytes")
        }
        val parser = Parser(bytes, policy)
        parser.skipOws()
        val entries = ArrayList<Pair<String, Member>>()
        if (parser.isEof()) return Dictionary(entries)

        while (true) {
            val key = parser.parseKey()
            val member = if (parser.peek() == '='.code) {
                parser.advance()
                parser.parseItemOrInnerList()
            } else {
                val params = parser.parseParams()
                Member.Single(Item(BareItem.Bool(true), params))
            }
            insertKv(entries, key, member, policy, "dictionary key")
            parser.skipOws()
            if (parser.isEof()) break
            if (parser.peek() != ','.code) {
                throw SpaceException.MalformedHeader("expected ',' at byte ${parser.pos}")
            }
            parser.advance()
            parser.skipOws()
            if (parser.isEof()) {
                throw SpaceException.MalformedHeader("trailing comma in structured field dictionary")
            }
        }
        return Dictionary(entries)
    }

    fun parseItem(input: String, policy: DuplicatePolicy): Item {
        val bytes = input.encodeToByteArray()
        if (bytes.size > MAX_HEADER_BYTES) {
            throw SpaceException.MalformedHeader("structured field exceeds $MAX_HEADER_BYTES bytes")
        }
        val parser = Parser(bytes, policy)
        parser.skipSp()
        val item = parser.parseItem()
        parser.skipSp()
        if (!parser.isEof()) {
            throw SpaceException.MalformedHeader("trailing bytes at position ${parser.pos}")
        }
        return item
    }

    fun escapeString(value: String): String = buildString(value.length) {
        for (ch in value) {
            if (ch == '\\' || ch == '"') append('\\')
            append(ch)
        }
    }

    internal fun formatParamsInto(params: List<Pair<String, BareItem>>, out: StringBuilder) {
        for ((k, v) in params) {
            out.append(';').append(k)
            if (v !is BareItem.Bool || !v.value) {
                out.append('=').append(v.format())
            }
        }
    }

    private fun <V> insertKv(
        list: MutableList<Pair<String, V>>,
        key: String,
        value: V,
        policy: DuplicatePolicy,
        label: String,
    ) {
        val idx = list.indexOfFirst { it.first == key }
        if (idx >= 0) {
            when (policy) {
                DuplicatePolicy.Reject -> throw SpaceException.MalformedHeader("duplicate $label: $key")
                DuplicatePolicy.OverwriteLast -> {
                    list[idx] = key to value
                    return
                }
            }
        }
        list.add(key to value)
    }

    private class Parser(
        private val src: ByteArray,
        private val policy: DuplicatePolicy,
    ) {
        var pos: Int = 0

        fun isEof(): Boolean = pos >= src.size

        fun peek(): Int = if (pos < src.size) src[pos].toInt() and 0xFF else -1

        fun advance(): Int {
            if (pos >= src.size) return -1
            return src[pos++].toInt() and 0xFF
        }

        fun skipSp() {
            while (peek() == ' '.code) pos++
        }

        fun skipOws() {
            while (peek().let { it == ' '.code || it == '\t'.code }) pos++
        }

        fun parseKey(): String {
            val start = pos
            val first = peek()
            if (first !in 'a'.code..'z'.code && first != '*'.code) {
                throw SpaceException.MalformedHeader("invalid structured field key at byte $pos")
            }
            pos++
            while (true) {
                val b = peek()
                if (b in 'a'.code..'z'.code || b in '0'.code..'9'.code ||
                    b == '_'.code || b == '-'.code || b == '.'.code || b == '*'.code
                ) {
                    pos++
                } else {
                    break
                }
            }
            return String(src, start, pos - start, Charsets.US_ASCII)
        }

        fun parseItemOrInnerList(): Member =
            if (peek() == '('.code) parseInnerList() else Member.Single(parseItem())

        fun parseInnerList(): Member {
            if (advance() != '('.code) throw SpaceException.MalformedHeader("expected '('")
            val items = ArrayList<Item>()
            while (true) {
                skipSp()
                if (peek() == ')'.code) {
                    advance()
                    break
                }
                if (isEof()) throw SpaceException.MalformedHeader("unterminated inner list")
                items.add(parseItem())
                val next = peek()
                if (next == ' '.code || next == ')'.code) continue
                throw SpaceException.MalformedHeader("expected SP or ')' in inner list at byte $pos")
            }
            val params = parseParams()
            return Member.InnerList(items, params)
        }

        fun parseItem(): Item {
            val bare = parseBareItem()
            val params = parseParams()
            return Item(bare, params)
        }

        fun parseParams(): List<Pair<String, BareItem>> {
            val params = ArrayList<Pair<String, BareItem>>()
            while (peek() == ';'.code) {
                advance()
                skipSp()
                val key = parseKey()
                val value = if (peek() == '='.code) {
                    advance()
                    parseBareItem()
                } else {
                    BareItem.Bool(true)
                }
                insertKv(params, key, value, policy, "parameter key")
            }
            return params
        }

        fun parseBareItem(): BareItem = when (val b = peek()) {
            '"'.code -> parseString()
            ':'.code -> parseByteSeq()
            '?'.code -> parseBoolean()
            '-'.code, in '0'.code..'9'.code -> parseNumber()
            in 'a'.code..'z'.code, in 'A'.code..'Z'.code, '*'.code -> parseToken()
            else -> throw SpaceException.MalformedHeader("unexpected structured field item at byte $pos")
        }

        private fun parseString(): BareItem {
            if (advance() != '"'.code) throw SpaceException.MalformedHeader("expected '\"'")
            val sb = StringBuilder()
            while (true) {
                val b = advance()
                if (b < 0) throw SpaceException.MalformedHeader("unterminated structured field string")
                if (b == '"'.code) return BareItem.Str(sb.toString())
                if (b == '\\'.code) {
                    val esc = advance()
                    if (esc != '\\'.code && esc != '"'.code) {
                        throw SpaceException.MalformedHeader("invalid escape sequence in structured field string")
                    }
                    sb.append(esc.toChar())
                } else if (b !in 0x20..0x7E) {
                    throw SpaceException.MalformedHeader("invalid control/non-ASCII byte in structured field string")
                } else {
                    sb.append(b.toChar())
                }
            }
        }

        private fun parseByteSeq(): BareItem {
            if (advance() != ':'.code) throw SpaceException.MalformedHeader("expected ':'")
            val start = pos
            while (true) {
                val b = peek()
                if (b < 0) throw SpaceException.MalformedHeader("unterminated byte sequence")
                if (b == ':'.code) {
                    val encoded = String(src, start, pos - start, Charsets.US_ASCII)
                    advance()
                    val decoded = try {
                        Base64.getDecoder().decode(encoded)
                    } catch (e: IllegalArgumentException) {
                        throw SpaceException.MalformedHeader("invalid base64 byte sequence: ${e.message}")
                    }
                    return BareItem.ByteSeq(decoded)
                }
                val ok = (b in 'A'.code..'Z'.code) || (b in 'a'.code..'z'.code) ||
                    (b in '0'.code..'9'.code) || b == '+'.code || b == '/'.code || b == '='.code
                if (!ok) {
                    throw SpaceException.MalformedHeader("invalid character in structured field byte sequence")
                }
                pos++
            }
        }

        private fun parseBoolean(): BareItem {
            advance() // '?'
            return when (advance()) {
                '1'.code -> BareItem.Bool(true)
                '0'.code -> BareItem.Bool(false)
                else -> throw SpaceException.MalformedHeader("invalid boolean in structured field")
            }
        }

        private fun parseNumber(): BareItem {
            val start = pos
            if (peek() == '-'.code) advance()
            val digitStart = pos
            while (peek() in '0'.code..'9'.code) pos++
            val intDigits = pos - digitStart
            if (intDigits == 0) {
                throw SpaceException.MalformedHeader("missing digits in structured field number")
            }
            return if (peek() == '.'.code) {
                if (intDigits > 12) {
                    throw SpaceException.MalformedHeader("decimal integer part exceeds 12 digits")
                }
                advance()
                val fracStart = pos
                while (peek() in '0'.code..'9'.code) pos++
                val fracDigits = pos - fracStart
                if (fracDigits == 0 || fracDigits > 3) {
                    throw SpaceException.MalformedHeader("decimal fractional part must have 1-3 digits")
                }
                val raw = String(src, start, pos - start, Charsets.US_ASCII)
                val v = raw.toDoubleOrNull() ?: throw SpaceException.MalformedHeader("invalid decimal")
                BareItem.Decimal(v)
            } else {
                if (intDigits > 15) {
                    throw SpaceException.MalformedHeader("integer exceeds 15 digits")
                }
                val raw = String(src, start, pos - start, Charsets.US_ASCII)
                val v = raw.toLongOrNull() ?: throw SpaceException.MalformedHeader("invalid integer")
                BareItem.Integer(v)
            }
        }

        private fun parseToken(): BareItem {
            val start = pos
            advance()
            while (true) {
                val b = peek()
                if (b >= 0 && isTokenChar(b)) pos++ else break
            }
            return BareItem.Token(String(src, start, pos - start, Charsets.US_ASCII))
        }

        private fun isTokenChar(b: Int): Boolean =
            (b in 'A'.code..'Z'.code) || (b in 'a'.code..'z'.code) || (b in '0'.code..'9'.code) ||
                "!#$%&'*+-.^_`|~:/".indexOf(b.toChar()) >= 0
    }
}
