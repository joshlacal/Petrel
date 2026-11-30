package blue.catbird.petrel.plc

import blue.catbird.petrel.core.cbor.CidV1
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.longOrNull

/**
 * One entry in a `GET /:did/log/audit` PLC audit log.
 */
data class PlcAuditEntry(
    val did: String,
    val operation: PlcOperation,
    val cid: String,
    val nullified: Boolean,
    val createdAt: String,
)

/**
 * Offline-verified `did:plc` audit log with recomputed `nullified` flags, signing key history,
 * and active head state.
 */
data class PlcVerifiedAuditLog(
    val did: String,
    val entries: List<PlcAuditEntry>,
    val signers: List<String>,
    val head: PlcAuditEntry,
) {
    fun activeEntries(): List<PlcAuditEntry> = entries.filter { !it.nullified }

    val isTombstoned: Boolean
        get() = head.operation.isTombstone

    fun documentData(): PlcDocumentData? = head.operation.documentData(did)

    /**
     * Verifies that [operation] is authorized to follow [head], returning the signing rotation key index.
     */
    fun verifyNextOperation(operation: PlcOperation): Int {
        val rotationKeys = head.operation.rotationKeys()
            ?: throw PlcException.Tombstoned(did)
        val prev = operation.prev
            ?: throw PlcException.Unauthorized("Next PLC operation must specify prev CID")
        if (!PlcAuditLogVerifier.cidsMatch(head.cid, prev)) {
            throw PlcException.Unauthorized("PLC operation prev '$prev' does not match active head '${head.cid}'")
        }
        return operation.verify(rotationKeys)
    }
}

sealed class PlcExportCursor {
    data class Sequence(val seq: Long) : PlcExportCursor() {
        override fun toString(): String = seq.toString()
    }
    data class Timestamp(val timestamp: String) : PlcExportCursor() {
        override fun toString(): String = timestamp
    }
}

data class PlcExportEntry(
    val did: String,
    val operation: PlcOperation,
    val cid: String,
    val createdAt: String,
    val sequence: Long? = null,
    val nullified: Boolean? = null,
) {
    fun cursor(): PlcExportCursor =
        if (sequence != null) PlcExportCursor.Sequence(sequence) else PlcExportCursor.Timestamp(createdAt)

    companion object {
        const val MAXIMUM_LINE_BYTES = 64 * 1024
        const val MAXIMUM_ENTRIES = PlcAuditLogVerifier.MAXIMUM_ENTRIES

        fun fromJsonLine(lineBytes: ByteArray): PlcExportEntry {
            if (lineBytes.isEmpty() || lineBytes.size > MAXIMUM_LINE_BYTES) {
                throw PlcException.Malformed("PLC export line exceeds 64 KiB bound (${lineBytes.size})")
            }
            val obj = PlcStrictJson.parse(lineBytes) as? JsonObject
                ?: throw PlcException.Malformed("PLC export line must be a JSON object")
            val did = (obj["did"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw PlcException.Malformed("PLC export entry missing 'did'")
            val cid = (obj["cid"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw PlcException.Malformed("PLC export entry missing 'cid'")
            val createdAt = (obj["createdAt"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw PlcException.Malformed("PLC export entry missing 'createdAt'")
            val opVal = obj["operation"]
                ?: throw PlcException.Malformed("PLC export entry missing 'operation'")

            val seqVal = obj["seq"]
            val seq = when {
                seqVal == null || seqVal is JsonNull -> null
                seqVal is JsonPrimitive && !seqVal.isString -> {
                    val v = seqVal.longOrNull ?: throw PlcException.Malformed("Invalid seq")
                    if (v < 0L) throw PlcException.Malformed("Negative seq")
                    v
                }
                else -> throw PlcException.Malformed("Invalid seq field")
            }

            val nullVal = obj["nullified"]
            val nullified = when {
                nullVal == null || nullVal is JsonNull -> null
                nullVal is JsonPrimitive && !nullVal.isString ->
                    nullVal.booleanOrNull ?: throw PlcException.Malformed("Invalid nullified")
                else -> throw PlcException.Malformed("Invalid nullified field")
            }

            val kindVal = obj["type"]
            if (kindVal != null && kindVal !is JsonNull) {
                val kind = (kindVal as? JsonPrimitive)?.takeIf { it.isString }?.content
                    ?: throw PlcException.Malformed("Invalid export entry type")
                if (kind != "sequenced_op") {
                    throw PlcException.Malformed("Unsupported export entry type '$kind'")
                }
            }

            PlcOperation.validateCanonicalPlcDid(did)
            if (PlcAuditLogVerifier.parsePlcTimestampMillis(createdAt) == null) {
                throw PlcException.Malformed("Invalid export entry createdAt '$createdAt'")
            }

            val operation = PlcOperation.decodeSignedJsonElement(opVal)
            if (operation.cidString() != cid) {
                throw PlcException.Unauthorized("PLC export entry CID mismatch")
            }
            return PlcExportEntry(
                did = did,
                operation = operation,
                cid = cid,
                createdAt = createdAt,
                sequence = seq,
                nullified = nullified,
            )
        }

        fun decodeJsonLines(data: ByteArray, maxEntries: Int = MAXIMUM_ENTRIES): List<PlcExportEntry> {
            val entries = ArrayList<PlcExportEntry>()
            var lineStart = 0
            for (i in 0..data.size) {
                if (i == data.size || data[i] == '\n'.code.toByte()) {
                    val lineLen = i - lineStart
                    if (lineLen > MAXIMUM_LINE_BYTES) {
                        throw PlcException.Malformed("PLC export line exceeds 64 KiB bound ($lineLen)")
                    }
                    var s = lineStart
                    var e = i
                    while (s < e && (data[s].toInt() and 0xFF) <= 0x20) s++
                    while (e > s && (data[e - 1].toInt() and 0xFF) <= 0x20) e--
                    if (s < e) {
                        if (entries.size >= maxEntries) {
                            throw PlcException.Malformed("PLC export exceeded entry cap ($maxEntries)")
                        }
                        entries.add(fromJsonLine(data.copyOfRange(s, e)))
                    }
                    lineStart = i + 1
                }
            }
            return entries
        }

        fun decodeJsonLines(jsonlText: String, maxEntries: Int = MAXIMUM_ENTRIES): List<PlcExportEntry> =
            decodeJsonLines(jsonlText.toByteArray(Charsets.UTF_8), maxEntries)
    }
}

/**
 * Offline cryptographic verifier for `did:plc` audit and operation logs:
 * - Recomputes every `dag-cbor` SHA-256 CIDv1 and verifies hash-chain `prev` links
 * - Verifies `did:plc:<24-char-base32>` genesis derivation on entry `0`
 * - Verifies K-256 & P-256 low-S rotation key signatures
 * - Enforces 72-hour recovery forks (strictly higher-priority rotation key index `< disputedIdx`)
 *   and recomputes `nullified` flags without trusting the directory
 */
object PlcAuditLogVerifier {
    const val RECOVERY_WINDOW_MILLIS: Long = 72L * 60L * 60L * 1_000L
    const val MAXIMUM_ENTRIES: Int = 10_000

    fun decode(data: ByteArray, did: String): List<PlcAuditEntry> {
        PlcOperation.validateCanonicalPlcDid(did)
        val arr = PlcStrictJson.parse(data) as? JsonArray
            ?: throw PlcException.Malformed("PLC audit log must be a JSON array")
        if (arr.isEmpty() || arr.size > MAXIMUM_ENTRIES) {
            throw PlcException.Malformed("PLC audit log entry count out of bounds (${arr.size})")
        }
        val out = ArrayList<PlcAuditEntry>(arr.size)
        for (item in arr) {
            val obj = item as? JsonObject
                ?: throw PlcException.Malformed("PLC audit entry must be a JSON object")
            val entryDid = (obj["did"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw PlcException.Malformed("PLC audit entry missing 'did'")
            val opVal = obj["operation"]
                ?: throw PlcException.Malformed("PLC audit entry missing 'operation'")
            val cidText = (obj["cid"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw PlcException.Malformed("PLC audit entry missing 'cid'")
            val nullified = (obj["nullified"] as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull
                ?: throw PlcException.Malformed("PLC audit entry missing boolean 'nullified'")
            val createdAt = (obj["createdAt"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw PlcException.Malformed("PLC audit entry missing 'createdAt'")

            if (entryDid != did) {
                throw PlcException.Malformed("PLC audit entry DID '$entryDid' does not match '$did'")
            }
            val op = PlcOperation.decodeSignedJsonElement(opVal)
            if (op.cidString() != cidText) {
                throw PlcException.Unauthorized("PLC audit entry CID mismatch")
            }
            out.add(
                PlcAuditEntry(
                    did = entryDid,
                    operation = op,
                    cid = cidText,
                    nullified = nullified,
                    createdAt = createdAt,
                )
            )
        }
        return out
    }

    fun decode(jsonText: String, did: String): List<PlcAuditEntry> =
        decode(jsonText.toByteArray(Charsets.UTF_8), did)

    fun verifyJson(data: ByteArray, did: String): PlcVerifiedAuditLog =
        verify(decode(data, did), did)

    fun verifyJson(jsonText: String, did: String): PlcVerifiedAuditLog =
        verifyJson(jsonText.toByteArray(Charsets.UTF_8), did)

    fun verify(entries: List<PlcAuditEntry>, did: String): PlcVerifiedAuditLog {
        PlcOperation.validateCanonicalPlcDid(did)
        if (entries.isEmpty() || entries.size > MAXIMUM_ENTRIES) {
            throw PlcException.Malformed("PLC audit log entry count out of bounds (${entries.size})")
        }

        val timestamps = validateEntriesEnvelope(entries, did)
        val signers = ArrayList<String>(entries.size)

        val genesis = entries[0].operation
        val derivedDid = genesis.genesisDid()
        val genesisKeys = genesis.rotationKeys()
            ?: throw PlcException.Unauthorized("PLC genesis operation has no rotation keys")
        if (derivedDid != did) {
            throw PlcException.Unauthorized("PLC genesis DID '$derivedDid' does not match '$did'")
        }
        val (_, genesisKey) = PlcOperation.verifyReturningKey(genesis, genesisKeys)
        signers.add(genesisKey.toDidKey())

        val active = ArrayList<Int>(entries.size).apply { add(0) }
        val activeIndexByCid = HashMap<String, Int>(entries.size * 2).apply { put(entries[0].cid, 0) }

        for (proposedIdx in 1 until entries.size) {
            val signerDidKey = replayEntry(
                entries = entries,
                timestamps = timestamps,
                active = active,
                activeIndexByCid = activeIndexByCid,
                proposedIndex = proposedIdx,
            )
            signers.add(signerDidKey)
        }

        val activeSet = active.toHashSet()
        val verifiedEntries = entries.mapIndexed { idx, entry ->
            entry.copy(nullified = idx !in activeSet)
        }
        val head = verifiedEntries[active.last()]

        return PlcVerifiedAuditLog(
            did = did,
            entries = verifiedEntries,
            signers = signers,
            head = head,
        )
    }

    fun validateOperationLog(operations: List<PlcOperation>, did: String): PlcDocumentData? {
        if (operations.isEmpty() || operations.size > MAXIMUM_ENTRIES) {
            throw PlcException.Malformed("PLC operation log size out of bounds (${operations.size})")
        }
        val first = operations[0]
        PlcOperation.verifyGenesis(first, did)
        var previous = first
        for (i in 1 until operations.size) {
            val op = operations[i]
            val rotationKeys = previous.rotationKeys()
                ?: throw PlcException.Unauthorized("PLC operation follows a tombstone")
            val prevCid = previous.cidString()
            val opPrev = op.prev
                ?: throw PlcException.Unauthorized("Subsequent PLC operation missing prev CID")
            if (!cidsMatch(prevCid, opPrev)) {
                throw PlcException.Unauthorized("PLC operation prev '$opPrev' does not match '$prevCid'")
            }
            op.verify(rotationKeys)
            previous = op
        }
        return previous.documentData(did)
    }

    private fun validateEntriesEnvelope(entries: List<PlcAuditEntry>, did: String): LongArray {
        val timestamps = LongArray(entries.size)
        val seenCids = HashSet<String>(entries.size * 2)
        for ((index, entry) in entries.withIndex()) {
            if (entry.did != did) {
                throw PlcException.Malformed("PLC audit entry DID mismatch at index $index")
            }
            val ts = parsePlcTimestampMillis(entry.createdAt)
                ?: throw PlcException.Malformed("Invalid PLC createdAt '${entry.createdAt}'")
            if (index > 0 && ts < timestamps[index - 1]) {
                throw PlcException.Malformed("Non-monotonic PLC audit timestamps at index $index")
            }
            timestamps[index] = ts

            val computedCid = entry.operation.cidString()
            if (computedCid != entry.cid || !seenCids.add(entry.cid)) {
                throw PlcException.Unauthorized("Invalid or duplicate PLC audit CID at index $index")
            }
            if (index == 0) {
                if (entry.operation.prev != null || entry.operation.isTombstone) {
                    throw PlcException.Unauthorized("PLC audit log does not start with genesis operation")
                }
            } else if (entry.operation.prev == null) {
                throw PlcException.Unauthorized("PLC audit log contains multiple genesis operations")
            }
        }
        return timestamps
    }

    private fun replayEntry(
        entries: List<PlcAuditEntry>,
        timestamps: LongArray,
        active: ArrayList<Int>,
        activeIndexByCid: HashMap<String, Int>,
        proposedIndex: Int,
    ): String {
        val proposed = entries[proposedIndex]
        val proposedPrev = proposed.operation.prev
            ?: throw PlcException.Unauthorized("PLC operation prev is missing")

        val headPos = active.size - 1
        val parentPos = when {
            entries[active[headPos]].cid == proposedPrev -> headPos
            activeIndexByCid.containsKey(proposedPrev) -> activeIndexByCid[proposedPrev]!!
            else -> {
                val canonical = canonicalizeNonCanonicalCid(proposedPrev)
                if (canonical != null && activeIndexByCid.containsKey(canonical)) {
                    activeIndexByCid[canonical]!!
                } else {
                    throw PlcException.Unauthorized("PLC audit operation prev '$proposedPrev' is not active")
                }
            }
        }

        val rotationKeys = entries[active[parentPos]].operation.rotationKeys()
            ?: throw PlcException.Unauthorized("PLC audit operation follows a tombstone")

        if (parentPos == headPos) {
            val (_, signerKey) = PlcOperation.verifyReturningKey(proposed.operation, rotationKeys)
            active.add(proposedIndex)
            activeIndexByCid[proposed.cid] = parentPos + 1
            return signerKey.toDidKey()
        }

        // Recovery fork: must strictly beat authority of first displaced operation within 72h
        val firstDisputedIdx = active[parentPos + 1]
        val disputedSignerIdx = entries[firstDisputedIdx].operation.verify(rotationKeys)
        if (disputedSignerIdx == 0) {
            throw PlcException.Unauthorized("PLC recovery cannot supersede highest-authority rotation key (index 0)")
        }
        val (_, recoveryKey) = PlcOperation.verifyReturningKey(
            proposed.operation,
            rotationKeys.subList(0, disputedSignerIdx),
        )

        val recoveryAge = timestamps[proposedIndex] - timestamps[firstDisputedIdx]
        if (recoveryAge < 0L || recoveryAge > RECOVERY_WINDOW_MILLIS) {
            throw PlcException.Unauthorized("PLC recovery fork outside 72-hour recovery window (${recoveryAge}ms)")
        }

        for (pos in active.size - 1 downTo parentPos + 1) {
            val displacedEntryIdx = active.removeAt(pos)
            activeIndexByCid.remove(entries[displacedEntryIdx].cid)
        }
        active.add(proposedIndex)
        activeIndexByCid[proposed.cid] = parentPos + 1
        return recoveryKey.toDidKey()
    }

    internal fun cidsMatch(canonical: String, candidate: String): Boolean =
        canonical == candidate || canonicalizeNonCanonicalCid(candidate) == canonical

    private fun canonicalizeNonCanonicalCid(candidate: String): String? {
        val lower = candidate.lowercase()
        return if (lower == candidate) {
            val cid = runCatching { CidV1.parse(candidate) }.getOrNull() ?: return null
            val norm = cid.toBase32()
            if (norm != candidate) norm else null
        } else {
            runCatching { CidV1.parse(lower).toBase32() }.getOrNull()
        }
    }

    /**
     * Strictly parses an ISO-8601 `YYYY-MM-DDTHH:mm:ss.sssZ` timestamp into Unix epoch milliseconds.
     */
    fun parsePlcTimestampMillis(value: String): Long? {
        if (value.length != 24 ||
            value[4] != '-' || value[7] != '-' || value[10] != 'T' ||
            value[13] != ':' || value[16] != ':' || value[19] != '.' || value[23] != 'Z'
        ) {
            return null
        }
        fun digits(start: Int, end: Int): Long? {
            var acc = 0L
            for (i in start until end) {
                val c = value[i]
                if (c !in '0'..'9') return null
                acc = acc * 10L + (c - '0')
            }
            return acc
        }
        val year = digits(0, 4) ?: return null
        val month = digits(5, 7) ?: return null
        val day = digits(8, 10) ?: return null
        val hour = digits(11, 13) ?: return null
        val minute = digits(14, 16) ?: return null
        val second = digits(17, 19) ?: return null
        val millis = digits(20, 23) ?: return null

        if (month !in 1L..12L || hour > 23L || minute > 59L || second > 59L) return null
        val isLeap = (year % 4L == 0L && year % 100L != 0L) || (year % 400L == 0L)
        val maxDay = when (month.toInt()) {
            1, 3, 5, 7, 8, 10, 12 -> 31L
            4, 6, 9, 11 -> 30L
            2 -> if (isLeap) 29L else 28L
            else -> return null
        }
        if (day !in 1L..maxDay) return null

        val shiftedYear = if (month <= 2L) year - 1L else year
        val era = (if (shiftedYear >= 0L) shiftedYear else shiftedYear - 399L) / 400L
        val yearOfEra = shiftedYear - era * 400L
        val dayOfYear = (153L * (month + if (month > 2L) -3L else 9L) + 2L) / 5L + day - 1L
        val dayOfEra = yearOfEra * 365L + yearOfEra / 4L - yearOfEra / 100L + dayOfYear
        val days = era * 146_097L + dayOfEra - 719_468L
        return (((days * 24L + hour) * 60L + minute) * 60L + second) * 1_000L + millis
    }
}
