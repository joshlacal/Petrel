package blue.catbird.petrel.core.cbor

import java.security.MessageDigest

/**
 * Canonical AT Protocol CIDv1 implementation (`dag-cbor` `0x71`, `raw` `0x55`, SHA-256 `0x12`).
 *
 * Enforces minimal unsigned LEB128 varints in binary form and strict lowercase unpadded
 * RFC 4648 `b` multibase base32 in string form.
 */
class CidV1 private constructor(
    private val rawBytes: ByteArray,
    val codec: Long,
    val hashCodeId: Long,
    private val digestOffset: Int,
    @Volatile private var cachedBase32: String? = null,
) : Comparable<CidV1> {

    enum class BlessedKind {
        RAW,
        DAG_CBOR,
    }

    val version: Int get() = 1

    val digestLength: Int get() = rawBytes.size - digestOffset

    val bytes: ByteArray get() = rawBytes.copyOf()

    val digest: ByteArray get() = rawBytes.copyOfRange(digestOffset, rawBytes.size)

    internal fun internalBytes(): ByteArray = rawBytes

    val blessedKind: BlessedKind?
        get() {
            if (hashCodeId != HASH_SHA2_256 || digestLength != 32) return null
            return when (codec) {
                CODEC_RAW -> BlessedKind.RAW
                CODEC_DAG_CBOR -> BlessedKind.DAG_CBOR
                else -> null
            }
        }

    val isBlessed: Boolean get() = blessedKind != null

    /**
     * Verifies that [content] hashes to this CID's SHA-256 digest under a blessed codec.
     */
    fun matchesContent(content: ByteArray, offset: Int = 0, length: Int = content.size - offset): Boolean {
        if (!isBlessed) return false
        val md = sha256Digest()
        md.reset()
        md.update(content, offset, length)
        val computed = md.digest()
        var diff = 0
        for (i in 0 until 32) {
            diff = diff or (rawBytes[digestOffset + i].toInt() xor computed[i].toInt())
        }
        return diff == 0
    }

    fun toBase32(): String {
        cachedBase32?.let { return it }
        val encoded = encodeBase32WithMultibasePrefix(rawBytes)
        cachedBase32 = encoded
        return encoded
    }

    override fun toString(): String = toBase32()

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is CidV1) return false
        return rawBytes.contentEquals(other.rawBytes)
    }

    override fun hashCode(): Int = rawBytes.contentHashCode()

    override fun compareTo(other: CidV1): Int {
        val a = rawBytes
        val b = other.rawBytes
        val minLen = minOf(a.size, b.size)
        for (i in 0 until minLen) {
            val av = a[i].toInt() and 0xFF
            val bv = b[i].toInt() and 0xFF
            if (av != bv) return av - bv
        }
        return a.size - b.size
    }

    companion object {
        const val CODEC_RAW: Long = 0x55L
        const val CODEC_DAG_CBOR: Long = 0x71L
        const val HASH_SHA2_256: Long = 0x12L

        private const val MAX_DIGEST_LEN = 64
        private const val MAX_BINARY_LEN = 1 + 10 + 10 + 1 + MAX_DIGEST_LEN
        private const val MAX_STRING_LEN = 1 + ((MAX_BINARY_LEN * 8 + 4) / 5)

        private val BASE32_CHARS = "abcdefghijklmnopqrstuvwxyz234567".toCharArray()

        private val SHA256_TL = object : ThreadLocal<MessageDigest>() {
            override fun initialValue(): MessageDigest = MessageDigest.getInstance("SHA-256")
        }

        internal fun sha256Digest(): MessageDigest = SHA256_TL.get()

        internal fun sha256(input: ByteArray, offset: Int = 0, length: Int = input.size - offset): ByteArray {
            val md = sha256Digest()
            md.reset()
            md.update(input, offset, length)
            return md.digest()
        }

        fun forDagCbor(block: ByteArray, offset: Int = 0, length: Int = block.size - offset): CidV1 =
            fromSha256(CODEC_DAG_CBOR.toByte(), block, offset, length)

        fun forRaw(block: ByteArray, offset: Int = 0, length: Int = block.size - offset): CidV1 =
            fromSha256(CODEC_RAW.toByte(), block, offset, length)

        private fun fromSha256(codecByte: Byte, block: ByteArray, offset: Int, length: Int): CidV1 {
            val digest = sha256(block, offset, length)
            val raw = ByteArray(36)
            raw[0] = 0x01
            raw[1] = codecByte
            raw[2] = 0x12
            raw[3] = 0x20
            System.arraycopy(digest, 0, raw, 4, 32)
            return CidV1(
                rawBytes = raw,
                codec = codecByte.toLong() and 0xFFL,
                hashCodeId = HASH_SHA2_256,
                digestOffset = 4,
            )
        }

        /**
         * Parses a binary CIDv1 from [bytes][offset .. offset + length].
         */
        fun fromBytes(bytes: ByteArray, offset: Int = 0, length: Int = bytes.size - offset): CidV1 {
            require(offset >= 0 && length > 0 && offset + length <= bytes.size) {
                "CID byte slice out of bounds"
            }
            val end = offset + length
            val version = bytes[offset].toInt() and 0xFF
            require(version == 1) { "Only CIDv1 is supported (got version byte 0x${version.toString(16)})" }

            var pos = offset + 1
            val (codec, posAfterCodec) = readMinimalVarint(bytes, pos, end)
            pos = posAfterCodec
            val (hashCode, posAfterHash) = readMinimalVarint(bytes, pos, end)
            pos = posAfterHash
            val (digestLen, posAfterLen) = readMinimalVarint(bytes, pos, end)
            pos = posAfterLen

            val remaining = end - pos
            require(digestLen in 1..MAX_DIGEST_LEN.toLong() && remaining.toLong() == digestLen) {
                "CID digest length ($digestLen) must be in 1..$MAX_DIGEST_LEN and match remaining bytes ($remaining)"
            }

            val copy = bytes.copyOfRange(offset, end)
            return CidV1(
                rawBytes = copy,
                codec = codec,
                hashCodeId = hashCode,
                digestOffset = pos - offset,
            )
        }

        /**
         * Reads a binary CIDv1 prefix starting at [offset] up to [limit], returning `(CidV1, nextOffset)`.
         */
        fun readFromPrefix(bytes: ByteArray, offset: Int, limit: Int = bytes.size): Pair<CidV1, Int> {
            require(offset in 0 until limit && limit <= bytes.size) { "CID prefix offset out of bounds" }
            val version = bytes[offset].toInt() and 0xFF
            require(version == 1) { "Only CIDv1 is supported in readFromPrefix (got 0x${version.toString(16)})" }

            var pos = offset + 1
            val (codec, posAfterCodec) = readMinimalVarint(bytes, pos, limit)
            pos = posAfterCodec
            val (hashCode, posAfterHash) = readMinimalVarint(bytes, pos, limit)
            pos = posAfterHash
            val (digestLen, posAfterLen) = readMinimalVarint(bytes, pos, limit)
            pos = posAfterLen

            require(digestLen in 1..MAX_DIGEST_LEN.toLong()) {
                "Invalid CID digest length: $digestLen"
            }
            val end = pos + digestLen.toInt()
            require(end <= limit) { "Truncated CID digest" }

            val copy = bytes.copyOfRange(offset, end)
            val cid = CidV1(
                rawBytes = copy,
                codec = codec,
                hashCodeId = hashCode,
                digestOffset = pos - offset,
            )
            return cid to end
        }

        /**
         * Parses canonical multibase `b` lowercase unpadded base32 CIDv1 string.
         */
        fun parse(text: String): CidV1 {
            require(text.length in 9..MAX_STRING_LEN && text[0] == 'b') {
                "CIDv1 string must start with multibase 'b' and be 9..$MAX_STRING_LEN chars"
            }
            val decoded = decodeLowercaseBase32Strict(text, startIndex = 1)
            val cid = fromBytes(decoded)
            cid.cachedBase32 = text
            return cid
        }

        fun parseBlessed(text: String): CidV1 {
            val cid = parse(text)
            require(cid.isBlessed) { "CID is not blessed (requires dag-cbor or raw with sha2-256): $text" }
            return cid
        }

        internal fun readMinimalVarint(bytes: ByteArray, start: Int, end: Int): Pair<Long, Int> {
            var value = 0L
            var index = 0
            while (index < 9 && start + index < end) {
                val b = bytes[start + index].toInt() and 0xFF
                val payload = (b and 0x7F).toLong()
                value = value or (payload shl (index * 7))
                if ((b and 0x80) == 0) {
                    if (index != 0 && payload == 0L) {
                        throw IllegalArgumentException("Non-minimal varint in CID")
                    }
                    return value to (start + index + 1)
                }
                index++
            }
            throw IllegalArgumentException("Truncated or overflowing varint in CID")
        }

        internal fun encodeBase32WithMultibasePrefix(bytes: ByteArray): String {
            val outLen = 1 + ((bytes.size * 8 + 4) / 5)
            val chars = CharArray(outLen)
            chars[0] = 'b'
            var outIdx = 1
            var buffer = 0
            var bits = 0
            for (b in bytes) {
                buffer = (buffer shl 8) or (b.toInt() and 0xFF)
                bits += 8
                while (bits >= 5) {
                    bits -= 5
                    chars[outIdx++] = BASE32_CHARS[(buffer shr bits) and 0x1F]
                }
            }
            if (bits > 0) {
                chars[outIdx++] = BASE32_CHARS[(buffer shl (5 - bits)) and 0x1F]
            }
            return String(chars, 0, outIdx)
        }

        private fun decodeLowercaseBase32Strict(text: String, startIndex: Int): ByteArray {
            val charLen = text.length - startIndex
            val rem = charLen % 8
            if (rem == 1 || rem == 3 || rem == 6) {
                throw IllegalArgumentException("Invalid unpadded base32 length")
            }
            val out = ByteArray(charLen * 5 / 8)
            var outIdx = 0
            var buffer = 0
            var bits = 0
            for (i in startIndex until text.length) {
                val c = text[i]
                val v = when (c) {
                    in 'a'..'z' -> c - 'a'
                    in '2'..'7' -> c - '2' + 26
                    else -> throw IllegalArgumentException("Non-canonical base32 character: $c")
                }
                buffer = (buffer shl 5) or v
                bits += 5
                if (bits >= 8) {
                    bits -= 8
                    out[outIdx++] = ((buffer shr bits) and 0xFF).toByte()
                    buffer = buffer and ((1 shl bits) - 1)
                }
            }
            // Reject non-zero trailing pad bits (ensures canonical base32 spelling)
            if (bits > 0 && buffer != 0) {
                throw IllegalArgumentException("Non-zero trailing bits in canonical base32 CID")
            }
            return out
        }
    }
}
