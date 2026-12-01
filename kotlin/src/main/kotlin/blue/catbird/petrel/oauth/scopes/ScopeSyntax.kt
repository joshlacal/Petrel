package blue.catbird.petrel.oauth.scopes

/**
 * Thrown when a scope value contains bytes outside the RFC 6749 scope-token alphabet.
 */
class ScopeTokenException : Exception("scope value contains an invalid RFC 6749 scope token") {
    override fun equals(other: Any?): Boolean = other is ScopeTokenException
    override fun hashCode(): Int = ScopeTokenException::class.hashCode()
}

/**
 * Why a scope or one of its parameters was rejected.
 */
sealed class ScopeParseException(message: String) : Exception(message) {
    class NotAScopeToken : ScopeParseException("not an RFC 6749 scope token") {
        override fun equals(other: Any?): Boolean = other is NotAScopeToken
        override fun hashCode(): Int = NotAScopeToken::class.hashCode()
    }

    class MalformedPercentEncoding : ScopeParseException("invalid positional percent encoding") {
        override fun equals(other: Any?): Boolean = other is MalformedPercentEncoding
        override fun hashCode(): Int = MalformedPercentEncoding::class.hashCode()
    }

    class UnknownPrefix : ScopeParseException("unknown scope prefix") {
        override fun equals(other: Any?): Boolean = other is UnknownPrefix
        override fun hashCode(): Int = UnknownPrefix::class.hashCode()
    }

    data class PrefixMismatch(val expected: String) : ScopeParseException("expected a $expected scope")
    data class UnknownParameter(val prefix: String, val key: String) : ScopeParseException("unknown $prefix parameter")
    data class RepeatedSingleValue(val key: String) : ScopeParseException("$key is single-valued")
    data class PositionalConflict(val key: String) : ScopeParseException("$key is both positional and named")
    data class EmptyMultiValue(val key: String) : ScopeParseException("$key has no values")
    data class InvalidParameter(val key: String) : ScopeParseException("invalid value for $key")
    data class InvalidPositional(val key: String) : ScopeParseException("invalid positional value for $key")
    data class MissingRequiredParameter(val key: String) : ScopeParseException("$key is required")
    data class ForbiddenCombination(val prefix: String) : ScopeParseException("forbidden $prefix parameters")
}

typealias ScopeParseError = ScopeParseException

/**
 * Result of looking up a key that accepts a single value.
 */
sealed class SingleLookup {
    data object Absent : SingleLookup()
    data class Present(val value: String) : SingleLookup()
    data class Repeated(val values: List<String>) : SingleLookup()
}

/**
 * Named parameters of a scope in the order they were written.
 */
class ScopeParameterBag(
    entries: List<Pair<String, String>> = emptyList(),
) {
    private val list = ArrayList<Pair<String, String>>(entries)

    val entries: List<Pair<String, String>> get() = list.toList()

    fun append(key: String, value: String) {
        list.add(key to value)
    }

    fun set(key: String, value: String) {
        list.removeAll { it.first == key }
        list.add(key to value)
    }

    fun orderedKeys(): List<String> {
        val seen = LinkedHashSet<String>()
        for ((k, _) in list) seen.add(k)
        return seen.toList()
    }

    fun values(key: String): List<String> =
        list.filter { it.first == key }.map { it.second }

    fun single(key: String): SingleLookup {
        val vals = values(key)
        return when (vals.size) {
            0 -> SingleLookup.Absent
            1 -> SingleLookup.Present(vals[0])
            else -> SingleLookup.Repeated(vals)
        }
    }

    override fun equals(other: Any?): Boolean =
        this === other || (other is ScopeParameterBag && list == other.list)

    override fun hashCode(): Int = list.hashCode()
    override fun toString(): String = list.toString()
}

/**
 * Lexical decomposition of `prefix:positional?key=value`.
 */
data class ScopeStringSyntax(
    val prefix: String,
    val positional: String?,
    val parameters: ScopeParameterBag = ScopeParameterBag(),
) {
    fun canonicalString(): String = format(canonical = true)

    fun wireString(): String = format(canonical = false)

    private fun format(canonical: Boolean): String {
        val sb = StringBuilder(prefix)
        if (positional != null) {
            sb.append(':')
            sb.append(unescapeScopeComponent(ScopeEncoding.encodeUriComponent(positional), unescapePlus = true))
        }
        val entries = parameters.entries
        for (index in entries.indices) {
            val (key, value) = entries[index]
            sb.append(if (index == 0) '?' else '&')
            sb.append(unescapeScopeComponent(ScopeEncoding.encodeFormComponent(key), unescapePlus = canonical))
            sb.append('=')
            sb.append(unescapeScopeComponent(ScopeEncoding.encodeFormComponent(value), unescapePlus = canonical))
        }
        val out = sb.toString()
        if (!ScopeEncoding.isScopeToken(out)) {
            throw ScopeParseException.NotAScopeToken()
        }
        return out
    }

    companion object {
        fun parse(value: String): ScopeStringSyntax {
            if (!ScopeEncoding.isScopeToken(value)) {
                throw ScopeParseException.NotAScopeToken()
            }
            val qIdx = value.indexOf('?')
            val head = if (qIdx >= 0) value.substring(0, qIdx) else value
            val query = if (qIdx >= 0) value.substring(qIdx + 1) else ""

            val colonIdx = head.indexOf(':')
            val (prefix, positional) = if (colonIdx >= 0) {
                val rawPos = head.substring(colonIdx + 1)
                val decoded = ScopeEncoding.percentDecode(rawPos, form = false, strict = true)
                    ?: throw ScopeParseException.MalformedPercentEncoding()
                val utf8 = ScopeEncoding.decodeStrictUtf8(decoded)
                    ?: throw ScopeParseException.MalformedPercentEncoding()
                head.substring(0, colonIdx) to utf8
            } else {
                head to null
            }

            val bag = ScopeParameterBag()
            if (query.isNotEmpty()) {
                for (raw in query.split('&')) {
                    if (raw.isEmpty()) continue
                    val eqIdx = raw.indexOf('=')
                    val k = if (eqIdx >= 0) raw.substring(0, eqIdx) else raw
                    val v = if (eqIdx >= 0) raw.substring(eqIdx + 1) else ""
                    bag.append(ScopeEncoding.decodeFormComponent(k), ScopeEncoding.decodeFormComponent(v))
                }
            }
            return ScopeStringSyntax(prefix, positional, bag)
        }

        fun isScopeString(value: String, prefix: String): Boolean {
            if (value == prefix) return true
            if (!value.startsWith(prefix)) return false
            val next = value[prefix.length]
            return next == ':' || next == '?'
        }

        private fun unescapeScopeComponent(encoded: String, unescapePlus: Boolean): String {
            var res = encoded
                .replace("%3A", ":")
                .replace("%2F", "/")
                .replace("%2C", ",")
                .replace("%40", "@")
            if (unescapePlus) {
                res = res.replace("%2B", "+")
            }
            return res
        }
    }
}

/**
 * Percent-encoding and RFC 6749 scope-token helpers.
 */
object ScopeEncoding {
    private val HEX = "0123456789ABCDEF".toCharArray()
    private val URI_UNRESERVED = booleanArrayOf128("-_.!~*'()")
    private val FORM_UNRESERVED = booleanArrayOf128("*-._")

    private fun booleanArrayOf128(chars: String): BooleanArray = BooleanArray(128).apply {
        for (c in 'A'..'Z') this[c.code] = true
        for (c in 'a'..'z') this[c.code] = true
        for (c in '0'..'9') this[c.code] = true
        for (c in chars) this[c.code] = true
    }

    fun isScopeToken(value: String): Boolean {
        if (value.isEmpty()) return false
        val bytes = value.encodeToByteArray()
        for (b in bytes) {
            val u = b.toInt() and 0xFF
            val ok = (u == 0x21) || (u in 0x23..0x5B) || (u in 0x5D..0x7E)
            if (!ok) return false
        }
        return true
    }

    internal fun splitScopes(value: String): List<String> =
        value.split(' ').filter { it.isNotEmpty() }

    /**
     * Encodes a positional scope component identically to JavaScript's `encodeURIComponent`.
     */
    fun encodeUriComponent(value: String): String =
        percentEncode(value, URI_UNRESERVED, form = false)

    /**
     * Encodes a query component identically to JavaScript's `URLSearchParams`.
     */
    fun encodeFormComponent(value: String): String =
        percentEncode(value, FORM_UNRESERVED, form = true)

    private fun percentEncode(value: String, allowed: BooleanArray, form: Boolean): String {
        val bytes = value.encodeToByteArray()
        val sb = StringBuilder(bytes.size)
        for (b in bytes) {
            val u = b.toInt() and 0xFF
            if (u < 128 && allowed[u]) {
                sb.append(u.toChar())
            } else if (form && u == ' '.code) {
                sb.append('+')
            } else {
                sb.append('%')
                sb.append(HEX[u ushr 4])
                sb.append(HEX[u and 0x0F])
            }
        }
        return sb.toString()
    }

    internal fun decodeFormComponent(input: String): String {
        val bytes = percentDecode(input, form = true, strict = false) ?: ByteArray(0)
        // Lossy UTF-8 replacement (U+FFFD) matching Rust String::from_utf8_lossy / WHATWG URLSearchParams
        return String(bytes, Charsets.UTF_8)
    }

    internal fun decodeStrictUtf8(bytes: ByteArray): String? {
        val decoder = Charsets.UTF_8.newDecoder()
            .onMalformedInput(java.nio.charset.CodingErrorAction.REPORT)
            .onUnmappableCharacter(java.nio.charset.CodingErrorAction.REPORT)
        return try {
            decoder.decode(java.nio.ByteBuffer.wrap(bytes)).toString()
        } catch (_: java.nio.charset.CharacterCodingException) {
            null
        }
    }

    internal fun percentDecode(input: String, form: Boolean, strict: Boolean): ByteArray? {
        val src = input.encodeToByteArray()
        val out = java.io.ByteArrayOutputStream(src.size)
        var i = 0
        while (i < src.size) {
            val b = src[i].toInt() and 0xFF
            if (b == '%'.code) {
                if (i + 2 < src.size) {
                    val hi = hexDigit(src[i + 1].toInt() and 0xFF)
                    val lo = hexDigit(src[i + 2].toInt() and 0xFF)
                    if (hi != null && lo != null) {
                        out.write((hi shl 4) or lo)
                        i += 3
                        continue
                    }
                }
                if (strict) return null
            }
            out.write(if (form && b == '+'.code) ' '.code else b)
            i++
        }
        return out.toByteArray()
    }

    internal fun hexDigit(byte: Int): Int? = when (byte) {
        in '0'.code..'9'.code -> byte - '0'.code
        in 'a'.code..'f'.code -> byte - 'a'.code + 10
        in 'A'.code..'F'.code -> byte - 'A'.code + 10
        else -> null
    }
}

/**
 * Identifier validators used across the AT Protocol OAuth scope grammar.
 */
object ScopeIdentifiers {

    fun isDid(value: String): Boolean {
        val (method, msid) = didParts(value) ?: return false
        if (method.isEmpty() || !method.all { it in 'a'..'z' }) return false
        val bytes = msid.encodeToByteArray()
        if (bytes.isEmpty() || !isNameByte(bytes.last().toInt() and 0xFF)) return false
        return bytes.all {
            val u = it.toInt() and 0xFF
            isNameByte(u) || u == ':'.code || u == '%'.code
        }
    }

    fun isNsid(value: String): Boolean {
        val bytes = value.encodeToByteArray()
        if (bytes.isEmpty() || bytes.size > 317 || value.any { it.code > 0x7F }) return false
        val labels = value.split('.')
        if (labels.size < 3) return false
        for ((index, label) in labels.withIndex()) {
            if (label.isEmpty() || label.length > 63) return false
            val first = label.first()
            val lastLabel = index == labels.lastIndex
            if (!isAsciiAlnum(first.code)) return false
            if ((index == 0 || lastLabel) && !isAsciiAlpha(first.code)) return false
            if (label.endsWith('-')) return false
            if (!label.all { isAsciiAlnum(it.code) || (!lastLabel && it == '-') }) return false
        }
        return true
    }

    fun isRecordKey(value: String): Boolean {
        if (value.isEmpty() || value == "." || value == "..") return false
        val bytes = value.encodeToByteArray()
        if (bytes.size > 512) return false
        return bytes.all {
            val u = it.toInt() and 0xFF
            isNameByte(u) || u == ':'.code || u == '~'.code
        }
    }

    fun isDidRefAbsolute(value: String): Boolean {
        val hashIdx = value.indexOf('#')
        if (hashIdx <= 0 || hashIdx == value.lastIndex) return false
        val did = value.substring(0, hashIdx)
        val fragment = value.substring(hashIdx + 1)
        if (fragment.contains('#')) return false
        val (method, msid) = didParts(did) ?: return false
        if (method.isEmpty() || !method.all { (it in 'a'..'z') || (it in '0'..'9') }) return false
        if (!isDidCoreMsid(msid)) return false
        return withPercentEscapes(
            bytes = fragment.encodeToByteArray(),
            hexPredicate = { ScopeEncoding.hexDigit(it) != null },
            acceptByte = { b ->
                isAsciiAlnum(b) || "-._~!$&'()*+,;=:@/?".indexOf(b.toChar()) >= 0
            },
        )
    }

    fun isAtprotoDid(value: String): Boolean {
        val (method, msid) = didParts(value) ?: return false
        return when (method) {
            "plc" -> msid.length == 24 && msid.all { (it in 'a'..'z') || (it in '2'..'7') }
            "web" -> isAtprotoWebMsid(msid)
            else -> false
        }
    }

    fun isAtprotoDidRefAbsolute(value: String): Boolean {
        if (!isDidRefAbsolute(value)) return false
        val hashIdx = value.indexOf('#')
        return hashIdx > 0 && isAtprotoDid(value.substring(0, hashIdx))
    }

    private fun didParts(value: String): Pair<String, String>? {
        if (value.encodeToByteArray().size > 2048 || !value.startsWith("did:")) return null
        val rest = value.substring(4)
        val colon = rest.indexOf(':')
        if (colon < 0) return null
        return rest.substring(0, colon) to rest.substring(colon + 1)
    }

    private fun isDidCoreMsid(msid: String): Boolean {
        if (msid.isEmpty() || msid.endsWith(':')) return false
        return withPercentEscapes(
            bytes = msid.encodeToByteArray(),
            hexPredicate = ::isUpperHex,
            acceptByte = { isNameByte(it) || it == ':'.code },
        )
    }

    private fun isAtprotoWebMsid(msid: String): Boolean {
        if (msid.contains(':') || !isDidCoreMsid(msid)) return false
        val portSep = msid.indexOf("%3A")
        val rawHost = if (portSep >= 0) {
            val h = msid.substring(0, portSep)
            val port = msid.substring(portSep + 3)
            if (h != "localhost" || port.isEmpty() || !port.all { it in '0'..'9' }) return false
            val portVal = port.toIntOrNull() ?: return false
            if (portVal !in 0..65535) return false
            h
        } else {
            msid
        }

        val decodedBytes = ScopeEncoding.percentDecode(rawHost, form = false, strict = true) ?: return false
        if (decodedBytes.any { (it.toInt() and 0xFF) >= 0x80 }) return false
        val decodedHost = String(decodedBytes, Charsets.US_ASCII)
        if (!isAsciiDnsDomain(decodedHost)) return false

        val lowerLabels = decodedHost.lowercase().split('.')
        if (endsInANumber(lowerLabels)) return false
        return lowerLabels.all(::isAcceptableDomainLabel)
    }

    private fun isAsciiDnsDomain(host: String): Boolean {
        if (host.isEmpty() || host.length > 253) return false
        return host.split('.').all { label ->
            label.isNotEmpty() &&
                label.length <= 63 &&
                isAsciiAlnum(label.first().code) &&
                isAsciiAlnum(label.last().code) &&
                label.all { isAsciiAlnum(it.code) || it == '-' }
        }
    }

    private fun isAcceptableDomainLabel(label: String): Boolean {
        if (!label.startsWith("xn--")) return true
        val codePoints = decodePunycode(label.substring(4)) ?: return false
        if (codePoints.none { it >= 0x80 }) return false
        return codePoints.all { cp ->
            if (cp < 0x80) return@all true
            when (Character.getType(cp).toByte()) {
                Character.CONTROL,
                Character.UNASSIGNED,
                Character.PRIVATE_USE,
                Character.SURROGATE,
                Character.SPACE_SEPARATOR,
                Character.LINE_SEPARATOR,
                Character.PARAGRAPH_SEPARATOR -> false
                else -> true
            }
        }
    }

    /**
     * RFC 3492 §6.2 Punycode decoder. Returns `null` when malformed.
     */
    private fun decodePunycode(input: String): IntArray? {
        val base = 36
        val tMin = 1
        val tMax = 26
        val skew = 38
        val damp = 700

        val output = ArrayList<Int>()
        val delim = input.lastIndexOf('-')
        val rest = if (delim >= 0) {
            for (idx in 0 until delim) {
                output.add(input[idx].code)
            }
            input.substring(delim + 1)
        } else {
            input
        }

        var n = 128
        var i = 0
        var bias = 72
        var pos = 0
        while (pos < rest.length) {
            val oldI = i
            var weight = 1
            var k = base
            while (true) {
                if (pos >= rest.length) return null
                val ch = rest[pos++].code
                val digit = when (ch) {
                    in 'a'.code..'z'.code -> ch - 'a'.code
                    in '0'.code..'9'.code -> ch - '0'.code + 26
                    else -> return null
                }
                if (digit > (Int.MAX_VALUE - i) / weight) return null
                i += digit * weight
                val threshold = when {
                    k <= bias -> tMin
                    k >= bias + tMax -> tMax
                    else -> k - bias
                }
                if (digit < threshold) break
                if (weight > Int.MAX_VALUE / (base - threshold)) return null
                weight *= (base - threshold)
                k += base
            }
            val count = output.size + 1
            var delta = if (oldI == 0) (i - oldI) / damp else (i - oldI) / 2
            delta += delta / count
            var adapted = 0
            while (delta > ((base - tMin) * tMax) / 2) {
                delta /= (base - tMin)
                adapted += base
            }
            bias = adapted + ((base - tMin + 1) * delta) / (delta + skew)

            if (i / count > Int.MAX_VALUE - n) return null
            n += i / count
            i %= count
            if (n > 0x10FFFF || n in 0xD800..0xDFFF) return null
            output.add(i, n)
            i++
        }
        return output.toIntArray()
    }

    private fun endsInANumber(labels: List<String>): Boolean {
        val parts = if (labels.lastOrNull()?.isEmpty() == true) {
            if (labels.size <= 1) return false
            labels.dropLast(1)
        } else {
            labels
        }
        val last = parts.lastOrNull() ?: return false
        if (last.isNotEmpty() && last.all { it in '0'..'9' }) return true
        return parseIpv4Number(last) != null
    }

    private fun parseIpv4Number(input: String): Long? {
        if (input.isEmpty()) return null
        val (digits, radix) = when {
            input.length >= 2 && input[0] == '0' && (input[1] == 'x' || input[1] == 'X') ->
                input.substring(2) to 16L
            input.length >= 2 && input[0] == '0' ->
                input.substring(1) to 8L
            else -> input to 10L
        }
        var value = 0L
        for (ch in digits) {
            val d = ScopeEncoding.hexDigit(ch.code) ?: return null
            if (d.toLong() >= radix) return null
            value = minOf(value * radix + d.toLong(), 1L shl 40)
        }
        return value
    }

    private inline fun withPercentEscapes(
        bytes: ByteArray,
        hexPredicate: (Int) -> Boolean,
        acceptByte: (Int) -> Boolean,
    ): Boolean {
        var i = 0
        while (i < bytes.size) {
            val b = bytes[i].toInt() and 0xFF
            if (b == '%'.code) {
                if (i + 2 >= bytes.size) return false
                val hi = bytes[i + 1].toInt() and 0xFF
                val lo = bytes[i + 2].toInt() and 0xFF
                if (!hexPredicate(hi) || !hexPredicate(lo)) return false
                i += 3
            } else if (acceptByte(b)) {
                i++
            } else {
                return false
            }
        }
        return true
    }

    private fun isNameByte(b: Int): Boolean =
        isAsciiAlnum(b) || b == '.'.code || b == '_'.code || b == '-'.code

    private fun isAsciiAlpha(b: Int): Boolean =
        (b in 'A'.code..'Z'.code) || (b in 'a'.code..'z'.code)

    private fun isAsciiAlnum(b: Int): Boolean =
        isAsciiAlpha(b) || (b in '0'.code..'9'.code)

    private fun isUpperHex(b: Int): Boolean =
        (b in '0'.code..'9'.code) || (b in 'A'.code..'F'.code)
}
