package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.types.encodeAtprotoBase64Unpadded
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.cbor.Cbor
import kotlinx.serialization.decodeFromByteArray
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.util.logging.Logger

/**
 * ATProto subscription WebSocket frame helpers.
 *
 * An ATProto subscription binary frame is two concatenated CBOR items:
 *   1. Header `{ op: Int, t: String }` (`op = 1` for message, `-1` for error).
 *   2. Payload matching one of the schema union refs.
 *
 * Byte strings are wrapped as unpadded `{"$bytes": "<base64>"}` and CBOR Tag 42
 * (`0x00 || cidBytes`) is decoded to `{"$link": "<cid_base32>"}`.
 */

private val cborLogger = Logger.getLogger("blue.catbird.petrel.runtime.subscription.CborFrames")

/**
 * Security resource limits for CBOR subscription frames.
 */
data class CborLimits(
    val maxFrameBytes: Int = 5_000_000,
    val maxDepth: Int = 64,
    val maxNodes: Int = 10_000,
    val maxDecodedBytes: Int = 15 * 1024 * 1024,
)

/**
 * Exception thrown when a CBOR subscription frame exceeds configured resource limits.
 */
class CborLimitExceeded(
    val reason: Reason,
    message: String = "CBOR limit exceeded: $reason",
) : IllegalArgumentException(message) {
    enum class Reason {
        FRAME_SIZE,
        DEPTH,
        NODES,
        DECODED_BYTES,
    }
}

/**
 * Shared budget tracker carried through CBOR item scanning, parsing, and JSON conversion.
 */
internal class CborBudget(val limits: CborLimits = CborLimits()) {
    var nodeCount: Int = 0
        private set
    var decodedBytes: Long = 0L
        private set

    fun checkDepth(depth: Int) {
        if (depth > limits.maxDepth) {
            throw CborLimitExceeded(CborLimitExceeded.Reason.DEPTH)
        }
    }

    fun chargeNode() {
        nodeCount++
        if (nodeCount > limits.maxNodes) {
            throw CborLimitExceeded(CborLimitExceeded.Reason.NODES)
        }
    }

    fun checkNodes(count: Int) {
        if (count < 0) {
            throw CborLimitExceeded(CborLimitExceeded.Reason.NODES)
        }
        val next = nodeCount.toLong() + count.toLong()
        if (next > limits.maxNodes.toLong()) {
            throw CborLimitExceeded(CborLimitExceeded.Reason.NODES)
        }
    }

    fun chargeDecodedBytes(bytes: Long) {
        if (bytes < 0) {
            throw CborLimitExceeded(CborLimitExceeded.Reason.DECODED_BYTES)
        }
        val next = decodedBytes + bytes
        if (next > limits.maxDecodedBytes.toLong() || next < 0) {
            throw CborLimitExceeded(CborLimitExceeded.Reason.DECODED_BYTES)
        }
        decodedBytes = next
    }
}

@Serializable
data class CborFrameHeader(
    @SerialName("op") val op: Int = 0,
    @SerialName("t") val t: String = "",
)

sealed class CborFrame {
    data class Message(val header: CborFrameHeader, val payload: JsonObject) : CborFrame()
    data class Error(val name: String, val message: String?) : CborFrame()
}

@Serializable
private data class CborErrorPayload(
    @SerialName("error") val error: String? = null,
    @SerialName("message") val message: String? = null,
)

/**
 * Parse a binary WebSocket frame into a [CborFrame], or `null` if malformed/truncated.
 * Throws [CborLimitExceeded] if configured resource bounds are exceeded.
 */
@OptIn(ExperimentalSerializationApi::class)
fun parseBinaryFrame(data: ByteArray, limits: CborLimits = CborLimits()): CborFrame? {
    if (data.size > limits.maxFrameBytes) {
        throw CborLimitExceeded(CborLimitExceeded.Reason.FRAME_SIZE)
    }
    if (data.isEmpty()) return null
    return try {
        val budget = CborBudget(limits)
        val parsedHeader = tryParseHeaderInPlace(data, budget)
        val header: CborFrameHeader
        val headerLength: Int
        if (parsedHeader != null) {
            header = parsedHeader.first
            headerLength = parsedHeader.second
        } else {
            headerLength = CborItemScanner.measureItem(data, 0, budget, depth = 1)
            if (headerLength <= 0 || headerLength > data.size) {
                cborLogger.warning("Invalid CBOR header length: $headerLength for ${data.size} bytes")
                return null
            }
            header = Cbor.decodeFromByteArray<CborFrameHeader>(data.copyOfRange(0, headerLength))
        }

        if (header.op == -1) {
            val payloadLen = CborItemScanner.measureItem(data, headerLength, budget, depth = 1)
            if (payloadLen <= 0 || headerLength + payloadLen != data.size) {
                return null
            }
            val err = try {
                Cbor.decodeFromByteArray<CborErrorPayload>(data.copyOfRange(headerLength, data.size))
            } catch (e: Exception) {
                CborErrorPayload(error = "UnknownServerError", message = e.message)
            }
            return CborFrame.Error(err.error ?: "UnknownServerError", err.message)
        }

        if (header.op != 1) return null
        if (header.t.isBlank()) return null

        val payload = decodeCborSliceToJsonObject(data, headerLength, data.size, budget) ?: return null
        CborFrame.Message(header, payload)
    } catch (e: CborLimitExceeded) {
        throw e
    } catch (e: Exception) {
        cborLogger.warning("Failed to parse binary CBOR frame: ${e.message}")
        null
    }
}

/**
 * Fast zero-copy parser for definite-length CBOR header maps (`{"op": 1, "t": "#commit"}`).
 * Returns `null` for indefinite/exotic headers so the caller falls back to `Cbor.decodeFromByteArray`.
 */
internal fun tryParseHeaderInPlace(data: ByteArray, budget: CborBudget): Pair<CborFrameHeader, Int>? {
    val first = data[0].toInt() and 0xFF
    val major = first ushr 5
    val ai = first and 0x1F
    if (major != 5 || ai > 23) return null

    budget.checkDepth(1)
    budget.chargeNode()
    budget.checkNodes(ai * 2)

    var pos = 1
    var op = 0
    var t = ""

    for (entry in 0 until ai) {
        if (pos >= data.size) return null
        budget.checkDepth(2)
        budget.chargeNode()

        val kInitial = data[pos].toInt() and 0xFF
        if ((kInitial ushr 5) != 3) return null
        val (kLenLong, kHdr) = CborDirectJsonDecoder.readArg(data, pos, kInitial and 0x1F)
        if (kHdr < 0 || kLenLong < 0 || kLenLong > 64) return null
        val kLen = kLenLong.toInt()
        val kStart = pos + kHdr
        val kEnd = kStart + kLen
        if (kEnd > data.size) return null
        budget.chargeDecodedBytes(kLenLong)
        pos = kEnd

        if (pos >= data.size) return null
        budget.checkDepth(2)
        budget.chargeNode()
        val vInitial = data[pos].toInt() and 0xFF
        val vMajor = vInitial ushr 5
        val vAi = vInitial and 0x1F
        val (vArg, vHdr) = CborDirectJsonDecoder.readArg(data, pos, vAi)
        if (vHdr < 0) return null

        val isKeyOp = kLen == 2 && data[kStart] == 'o'.code.toByte() && data[kStart + 1] == 'p'.code.toByte()
        val isKeyT = kLen == 1 && data[kStart] == 't'.code.toByte()

        when {
            isKeyOp && vMajor == 0 -> {
                op = vArg.toInt()
                pos += vHdr
            }
            isKeyOp && vMajor == 1 -> {
                op = (-1L - vArg).toInt()
                pos += vHdr
            }
            isKeyT && vMajor == 3 && vAi != 31 -> {
                if (vArg < 0 || vArg > 256) return null
                val vLen = vArg.toInt()
                val vStart = pos + vHdr
                val vEnd = vStart + vLen
                if (vEnd > data.size) return null
                budget.chargeDecodedBytes(vArg)
                t = CborDirectJsonDecoder.decodeUtf8Fast(data, vStart, vLen)
                pos = vEnd
            }
            else -> return null
        }
    }
    return CborFrameHeader(op = op, t = t) to pos
}

/**
 * Decode CBOR payload bytes to a [JsonObject] using canonical unpadded `$bytes` and Tag-42 `$link`.
 * Returns `null` if the payload is not a map or cannot be parsed.
 * Throws [CborLimitExceeded] if resource bounds are exceeded.
 */
fun decodeCborPayloadToJson(payload: ByteArray, limits: CborLimits = CborLimits()): JsonObject? =
    decodeCborSliceToJsonObject(payload, 0, payload.size, CborBudget(limits))

internal fun decodeCborPayloadToJson(payload: ByteArray, budget: CborBudget): JsonObject? =
    decodeCborSliceToJsonObject(payload, 0, payload.size, budget)

private fun decodeCborSliceToJsonObject(
    data: ByteArray,
    startOffset: Int,
    endOffset: Int,
    budget: CborBudget,
): JsonObject? {
    if (startOffset >= endOffset) return null
    return try {
        val reader = CborDirectJsonDecoder(data, startOffset, endOffset, budget)
        val root = reader.readElement(depth = 1)
        if (reader.pos != endOffset) return null
        root as? JsonObject
    } catch (e: CborLimitExceeded) {
        throw e
    } catch (e: Exception) {
        cborLogger.fine("CBOR payload parse failed: ${e.message}")
        null
    }
}

// ---------------------------------------------------------------------------
// CBOR Item Length Scanner (preserved for framed item boundary measurement)
// ---------------------------------------------------------------------------

internal object CborItemScanner {

    fun measureItem(data: ByteArray, offset: Int, budget: CborBudget, depth: Int): Int {
        budget.checkDepth(depth)
        budget.chargeNode()

        if (offset >= data.size) return -1

        val initial = data[offset].toInt() and 0xFF
        val majorType = initial ushr 5
        val additionalInfo = initial and 0x1F
        val (argValue, headerSize) = CborDirectJsonDecoder.readArg(data, offset, additionalInfo)
        if (headerSize < 0) return -1

        return when (majorType) {
            0, 1 -> headerSize
            2, 3 -> {
                if (additionalInfo == 31) {
                    scanIndefiniteChunks(data, offset + 1, budget, depth + 1)
                } else {
                    if (argValue < 0 || argValue > Int.MAX_VALUE) return -1
                    budget.chargeDecodedBytes(argValue)
                    val total = headerSize + argValue.toInt()
                    if (offset + total > data.size || offset + total < 0) -1 else total
                }
            }
            4 -> {
                if (additionalInfo == 31) {
                    scanIndefiniteContainer(data, offset + 1, isMap = false, budget = budget, depth = depth + 1)
                } else {
                    if (argValue < 0 || argValue > budget.limits.maxNodes) {
                        throw CborLimitExceeded(CborLimitExceeded.Reason.NODES)
                    }
                    budget.checkNodes(argValue.toInt())
                    var pos = offset + headerSize
                    for (i in 0 until argValue.toInt()) {
                        val len = measureItem(data, pos, budget, depth + 1)
                        if (len < 0) return -1
                        pos += len
                    }
                    pos - offset
                }
            }
            5 -> {
                if (additionalInfo == 31) {
                    scanIndefiniteContainer(data, offset + 1, isMap = true, budget = budget, depth = depth + 1)
                } else {
                    if (argValue < 0 || argValue > budget.limits.maxNodes / 2) {
                        throw CborLimitExceeded(CborLimitExceeded.Reason.NODES)
                    }
                    budget.checkNodes(argValue.toInt() * 2)
                    var pos = offset + headerSize
                    for (i in 0 until argValue.toInt()) {
                        val keyLen = measureItem(data, pos, budget, depth + 1)
                        if (keyLen < 0) return -1
                        pos += keyLen
                        val valLen = measureItem(data, pos, budget, depth + 1)
                        if (valLen < 0) return -1
                        pos += valLen
                    }
                    pos - offset
                }
            }
            6 -> {
                val innerLen = measureItem(data, offset + headerSize, budget, depth + 1)
                if (innerLen < 0) -1 else headerSize + innerLen
            }
            7 -> when (additionalInfo) {
                in 0..23 -> headerSize
                24 -> if (offset + 2 <= data.size) 2 else -1
                25 -> if (offset + 3 <= data.size) 3 else -1
                26 -> if (offset + 5 <= data.size) 5 else -1
                27 -> if (offset + 9 <= data.size) 9 else -1
                31 -> 1
                else -> -1
            }
            else -> -1
        }
    }

    private fun scanIndefiniteChunks(data: ByteArray, startPos: Int, budget: CborBudget, depth: Int): Int {
        budget.checkDepth(depth)
        var pos = startPos
        while (pos < data.size) {
            if ((data[pos].toInt() and 0xFF) == 0xFF) {
                return (pos + 1) - (startPos - 1)
            }
            val len = measureItem(data, pos, budget, depth)
            if (len < 0) return -1
            pos += len
        }
        return -1
    }

    private fun scanIndefiniteContainer(
        data: ByteArray,
        startPos: Int,
        isMap: Boolean,
        budget: CborBudget,
        depth: Int,
    ): Int {
        budget.checkDepth(depth)
        var pos = startPos
        while (pos < data.size) {
            if ((data[pos].toInt() and 0xFF) == 0xFF) {
                return (pos + 1) - (startPos - 1)
            }
            val len = measureItem(data, pos, budget, depth)
            if (len < 0) return -1
            pos += len
            if (isMap) {
                val valLen = measureItem(data, pos, budget, depth)
                if (valLen < 0) return -1
                pos += valLen
            }
        }
        return -1
    }
}

// ---------------------------------------------------------------------------
// Single-pass CBOR -> JsonElement decoder (no intermediate Value AST)
// ---------------------------------------------------------------------------

internal class CborDirectJsonDecoder(
    private val data: ByteArray,
    var pos: Int,
    private val endLimit: Int,
    private val budget: CborBudget,
) {
    fun readElement(depth: Int): JsonElement {
        budget.checkDepth(depth)
        budget.chargeNode()

        if (pos >= endLimit) throw IllegalArgumentException("Unexpected end of CBOR at $pos")

        val initial = data[pos].toInt() and 0xFF
        val majorType = initial ushr 5
        val ai = initial and 0x1F
        val (argValue, headerSize) = readArg(data, pos, ai)
        if (headerSize < 0 || ai == 31) throw IllegalArgumentException("Malformed or indefinite CBOR header at $pos")

        return when (majorType) {
            0 -> {
                pos += headerSize
                if (argValue >= 0L) JsonPrimitive(argValue) else JsonPrimitive(argValue.toULong().toString())
            }
            1 -> {
                pos += headerSize
                JsonPrimitive(-1L - argValue)
            }
            2 -> {
                if (argValue < 0 || argValue > (endLimit - pos - headerSize)) {
                    throw takeIfExceedsByteBudget(argValue, budget)
                        ?: IllegalArgumentException("Truncated CBOR byte string at $pos")
                }
                val len = argValue.toInt()
                val start = pos + headerSize
                val end = start + len
                pos = end
                val base64Len = (len.toLong() * 4L + 2L) / 3L
                budget.chargeDecodedBytes(base64Len)
                val raw = data.copyOfRange(start, end)
                val map = java.util.Collections.singletonMap<String, JsonElement>(
                    "\$bytes",
                    JsonPrimitive(encodeAtprotoBase64Unpadded(raw)),
                )
                JsonObject(map)
            }
            3 -> {
                if (argValue < 0) throw CborLimitExceeded(CborLimitExceeded.Reason.DECODED_BYTES)
                budget.chargeDecodedBytes(argValue)
                if (argValue > (endLimit - pos - headerSize)) {
                    throw IllegalArgumentException("Truncated CBOR text string at $pos")
                }
                val len = argValue.toInt()
                val start = pos + headerSize
                pos = start + len
                JsonPrimitive(decodeUtf8Fast(data, start, len))
            }
            4 -> {
                if (argValue < 0 || argValue > budget.limits.maxNodes) {
                    throw CborLimitExceeded(CborLimitExceeded.Reason.NODES)
                }
                val count = argValue.toInt()
                budget.checkNodes(count)
                pos += headerSize
                val list = ArrayList<JsonElement>(minOf(count, 64))
                for (i in 0 until count) {
                    list.add(readElement(depth + 1))
                }
                JsonArray(list)
            }
            5 -> {
                if (argValue < 0 || argValue > budget.limits.maxNodes / 2) {
                    throw CborLimitExceeded(CborLimitExceeded.Reason.NODES)
                }
                val count = argValue.toInt()
                budget.checkNodes(count * 2)
                pos += headerSize
                val map = java.util.LinkedHashMap<String, JsonElement>(minOf(count + 2, 64))
                for (i in 0 until count) {
                    val keyStr = readMapKey(depth + 1)
                    val elem = readElement(depth + 1)
                    map[keyStr] = elem
                }
                JsonObject(map)
            }
            6 -> {
                pos += headerSize
                if (argValue == 42L) {
                    readTag42CidLink(depth + 1)
                } else {
                    readElement(depth + 1)
                }
            }
            7 -> when (ai) {
                20 -> {
                    pos += 1
                    JsonPrimitive(false)
                }
                21 -> {
                    pos += 1
                    JsonPrimitive(true)
                }
                22 -> {
                    pos += 1
                    JsonNull
                }
                25 -> {
                    if (pos + 3 > endLimit) throw IllegalArgumentException("Truncated float16")
                    val bits = ((data[pos + 1].toInt() and 0xFF) shl 8) or (data[pos + 2].toInt() and 0xFF)
                    pos += 3
                    JsonPrimitive(float16ToDouble(bits))
                }
                26 -> {
                    if (pos + 5 > endLimit) throw IllegalArgumentException("Truncated float32")
                    val bits = ((data[pos + 1].toInt() and 0xFF) shl 24) or
                        ((data[pos + 2].toInt() and 0xFF) shl 16) or
                        ((data[pos + 3].toInt() and 0xFF) shl 8) or
                        (data[pos + 4].toInt() and 0xFF)
                    pos += 5
                    JsonPrimitive(Float.fromBits(bits).toDouble())
                }
                27 -> {
                    if (pos + 9 > endLimit) throw IllegalArgumentException("Truncated float64")
                    var bits = 0L
                    for (i in 1..8) {
                        bits = (bits shl 8) or (data[pos + i].toLong() and 0xFFL)
                    }
                    pos += 9
                    JsonPrimitive(Double.fromBits(bits))
                }
                else -> throw IllegalArgumentException("Unknown CBOR simple value: $ai")
            }
            else -> throw IllegalArgumentException("Unknown CBOR major type: $majorType")
        }
    }

    private fun readMapKey(depth: Int): String {
        budget.checkDepth(depth)
        budget.chargeNode()
        if (pos >= endLimit) throw IllegalArgumentException("Unexpected end of CBOR map key at $pos")
        val initial = data[pos].toInt() and 0xFF
        val major = initial ushr 5
        val ai = initial and 0x1F
        if (major == 3 && ai != 31) {
            val (argValue, headerSize) = readArg(data, pos, ai)
            if (headerSize < 0 || argValue < 0) throw IllegalArgumentException("Malformed CBOR map key")
            budget.chargeDecodedBytes(argValue)
            if (argValue > (endLimit - pos - headerSize)) {
                throw IllegalArgumentException("Truncated CBOR map key")
            }
            val len = argValue.toInt()
            val start = pos + headerSize
            pos = start + len
            return decodeUtf8Fast(data, start, len)
        }
        // Fallback for non-text CBOR keys
        return when (val elem = readElementWithoutExtraCharge(initial, major, ai)) {
            is JsonPrimitive -> elem.content
            else -> elem.toString()
        }
    }

    private fun readElementWithoutExtraCharge(initial: Int, major: Int, ai: Int): JsonElement {
        val (argValue, headerSize) = readArg(data, pos, ai)
        if (headerSize < 0) throw IllegalArgumentException("Malformed CBOR key")
        return when (major) {
            0 -> {
                pos += headerSize
                JsonPrimitive(argValue)
            }
            1 -> {
                pos += headerSize
                JsonPrimitive(-1L - argValue)
            }
            else -> throw IllegalArgumentException("Unsupported CBOR map key header: $initial")
        }
    }

    private fun readTag42CidLink(depth: Int): JsonObject {
        budget.checkDepth(depth)
        budget.chargeNode()
        if (pos >= endLimit) throw IllegalArgumentException("Unexpected end of CBOR inside Tag 42")
        val initial = data[pos].toInt() and 0xFF
        val major = initial ushr 5
        val ai = initial and 0x1F
        if (major != 2 || ai == 31) {
            throw IllegalArgumentException("CBOR Tag 42 must wrap a definite-length byte string")
        }
        val (argValue, headerSize) = readArg(data, pos, ai)
        if (headerSize < 0 || argValue < 2 || argValue > (endLimit - pos - headerSize)) {
            throw IllegalArgumentException("Invalid CBOR Tag 42 byte string length")
        }
        val len = argValue.toInt()
        val start = pos + headerSize
        pos = start + len
        if (data[start].toInt() != 0x00) {
            throw IllegalArgumentException("CBOR Tag 42 CID missing leading 0x00 multibase identity byte")
        }
        val cid = CidV1.fromBytes(data, start + 1, len - 1)
        val cidStr = cid.toBase32()
        budget.chargeDecodedBytes(cidStr.length.toLong())
        return JsonObject(
            java.util.Collections.singletonMap<String, JsonElement>("\$link", JsonPrimitive(cidStr))
        )
    }

    companion object {
        fun readArg(data: ByteArray, offset: Int, ai: Int): Pair<Long, Int> = when {
            ai < 24 -> ai.toLong() to 1
            ai == 24 -> {
                if (offset + 2 > data.size) -1L to -1
                else (data[offset + 1].toInt() and 0xFF).toLong() to 2
            }
            ai == 25 -> {
                if (offset + 3 > data.size) -1L to -1
                else {
                    val v = ((data[offset + 1].toInt() and 0xFF).toLong() shl 8) or
                        (data[offset + 2].toInt() and 0xFF).toLong()
                    v to 3
                }
            }
            ai == 26 -> {
                if (offset + 5 > data.size) -1L to -1
                else {
                    val v = ((data[offset + 1].toInt() and 0xFF).toLong() shl 24) or
                        ((data[offset + 2].toInt() and 0xFF).toLong() shl 16) or
                        ((data[offset + 3].toInt() and 0xFF).toLong() shl 8) or
                        (data[offset + 4].toInt() and 0xFF).toLong()
                    v to 5
                }
            }
            ai == 27 -> {
                if (offset + 9 > data.size) -1L to -1
                else {
                    var v = 0L
                    for (i in 1..8) {
                        v = (v shl 8) or (data[offset + i].toInt() and 0xFF).toLong()
                    }
                    v to 9
                }
            }
            ai == 31 -> 0L to 1
            else -> -1L to -1
        }

        fun decodeUtf8Fast(bytes: ByteArray, offset: Int, length: Int): String {
            if (length == 0) return ""
            var allAscii = true
            val end = offset + length
            for (i in offset until end) {
                if (bytes[i].toInt() < 0) {
                    allAscii = false
                    break
                }
            }
            return if (allAscii) {
                String(bytes, offset, length, Charsets.ISO_8859_1)
            } else {
                String(bytes, offset, length, Charsets.UTF_8)
            }
        }

        private fun float16ToDouble(bits: Int): Double {
            val sign = (bits ushr 15) and 1
            val exp = (bits ushr 10) and 0x1F
            val mantissa = bits and 0x3FF
            return when {
                exp == 0 -> {
                    val v = (mantissa.toDouble() / 1024.0) * Math.pow(2.0, -14.0)
                    if (sign == 1) -v else v
                }
                exp == 31 -> {
                    if (mantissa == 0) {
                        if (sign == 1) Double.NEGATIVE_INFINITY else Double.POSITIVE_INFINITY
                    } else Double.NaN
                }
                else -> {
                    val v = (1.0 + mantissa.toDouble() / 1024.0) * Math.pow(2.0, (exp - 15).toDouble())
                    if (sign == 1) -v else v
                }
            }
        }
    }
}

internal fun takeIfExceedsByteBudget(argValue: Long, budget: CborBudget): CborLimitExceeded? {
    if (argValue < 0 || argValue > budget.limits.maxDecodedBytes) {
        return CborLimitExceeded(CborLimitExceeded.Reason.DECODED_BYTES)
    }
    val base64Len = (argValue * 4L + 2L) / 3L
    if (budget.decodedBytes + base64Len > budget.limits.maxDecodedBytes) {
        return CborLimitExceeded(CborLimitExceeded.Reason.DECODED_BYTES)
    }
    return null
}
