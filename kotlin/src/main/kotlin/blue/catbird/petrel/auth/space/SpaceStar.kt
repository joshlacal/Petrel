package blue.catbird.petrel.auth.space

import blue.catbird.petrel.auth.service.HexCodec
import blue.catbird.petrel.core.cbor.AtprotoDataValue
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.cbor.DagCbor
import blue.catbird.petrel.core.cbor.DagCborException
import blue.catbird.petrel.core.cbor.DagCborLimits
import blue.catbird.petrel.core.types.CID
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.NSID
import blue.catbird.petrel.core.types.RecordKey
import blue.catbird.petrel.core.types.SpaceRef
import blue.catbird.petrel.core.types.TID
import java.io.ByteArrayOutputStream
import java.util.Arrays
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

data class StarRepoMetadata(
    val ver: Long,
    val space: SpaceRef,
    val repo: DID,
    val rev: TID,
    val data: ByteArray,
) {
    override fun equals(other: Any?): Boolean =
        this === other || (
            other is StarRepoMetadata &&
                ver == other.ver &&
                space == other.space &&
                repo == other.repo &&
                rev == other.rev &&
                data.contentEquals(other.data)
            )

    override fun hashCode(): Int {
        var r = ver.hashCode()
        r = 31 * r + space.hashCode()
        r = 31 * r + repo.hashCode()
        r = 31 * r + rev.hashCode()
        r = 31 * r + data.contentHashCode()
        return r
    }
}

data class StarRecordEntry(
    val path: String,
    val collection: NSID,
    val rkey: RecordKey,
    val cid: CidV1,
    val cbor: ByteArray,
    val value: AtprotoDataValue.Map,
) {
    override fun equals(other: Any?): Boolean =
        this === other || (
            other is StarRecordEntry &&
                path == other.path &&
                collection == other.collection &&
                rkey == other.rkey &&
                cid == other.cid &&
                cbor.contentEquals(other.cbor) &&
                value == other.value
            )

    override fun hashCode(): Int {
        var r = path.hashCode()
        r = 31 * r + cid.hashCode()
        r = 31 * r + cbor.contentHashCode()
        return r
    }
}

data class StarRepo(
    val metadata: StarRepoMetadata,
    val records: List<StarRecordEntry>,
)

/**
 * STAR v1 (`*l\x01\x00`) Space repository archive encoder, decoder, and verifier.
 */
object SpaceStar {
    val STAR_MAGIC = byteArrayOf(0x2A, 0x6C) // "*l"
    const val STAR_VERSION: Int = 1
    const val DEFAULT_MAX_ARCHIVE_BYTES: Int = 5 * 1024 * 1024
    const val SAFE_INT_MIN: Long = -9_007_199_254_740_991L
    const val SAFE_INT_MAX: Long = 9_007_199_254_740_991L

    private const val MAX_HEADER_BYTES = 64 * 1024
    private const val MAX_PATH_BYTES = 4096
    private const val MAX_RECORD_BYTES = 1024 * 1024
    private const val TAG_END = 0x00
    private const val TAG_RECORD = 0x01
    private const val TAG_BLOB = 0x02
    private const val HEADER_TYPE_TAG = "atproto-space-repo"

    /**
     * Encodes `(space, repo, rev, records)` into canonical STAR v1 archive bytes (`*l\x01\x00`).
     */
    fun writeStarRepo(
        space: SpaceRef,
        repo: DID,
        rev: TID,
        records: List<Pair<String, AtprotoDataValue>>,
    ): ByteArray {
        val seen = HashSet<String>(records.size)
        val prepared = ArrayList<Triple<String, ByteArray, CidV1>>(records.size)
        val setHash = SpaceSetHash()

        for ((path, value) in records) {
            parseRecordPath(path)
            if (!seen.add(path)) {
                throw SpaceException.InvalidArchive("duplicate record path in archive: $path")
            }
            if (value !is AtprotoDataValue.Map) {
                throw SpaceException.InvalidArchive("STAR record must be an object")
            }
            val cbor = try {
                DagCbor.encode(value)
            } catch (e: DagCborException) {
                throw SpaceException.InvalidCbor(e.message ?: "DAG-CBOR encode failed", e)
            }
            checkFrameSize(cbor.size, MAX_RECORD_BYTES)
            val cid = CidV1.forDagCbor(cbor)
            setHash.add(path, cid.toBase32())
            prepared.add(Triple(path, cbor, cid))
        }

        prepared.sortWith { a, b ->
            Arrays.compareUnsigned(a.first.encodeToByteArray(), b.first.encodeToByteArray())
        }

        val data = setHash.digest()
        val headerMap = AtprotoDataValue.Map(
            linkedMapOf(
                "\$type" to AtprotoDataValue.Text(HEADER_TYPE_TAG),
                "ver" to AtprotoDataValue.Integer(1L),
                "space" to AtprotoDataValue.Text(space.value),
                "repo" to AtprotoDataValue.Text(repo.value),
                "rev" to AtprotoDataValue.Text(rev.value),
                "data" to AtprotoDataValue.Bytes(data),
            ),
        )
        val headerCbor = DagCbor.encode(headerMap)

        val out = ByteArrayOutputStream(4 + 8 + headerCbor.size + prepared.size * 64 + 1)
        out.write(STAR_MAGIC)
        out.write(STAR_VERSION and 0xFF)
        out.write((STAR_VERSION ushr 8) and 0xFF)
        writeUvarint(headerCbor.size.toLong(), out)
        out.write(headerCbor)

        for ((path, cbor, _) in prepared) {
            val pathBytes = path.encodeToByteArray()
            out.write(TAG_RECORD)
            writeUvarint(pathBytes.size.toLong(), out)
            out.write(pathBytes)
            writeUvarint(cbor.size.toLong(), out)
            out.write(cbor)
        }
        out.write(TAG_END)
        return out.toByteArray()
    }

    fun readStarMetadata(bytes: ByteArray): StarRepoMetadata = decodeStarHeader(bytes).first

    fun readStarRepo(bytes: ByteArray, maxArchiveBytes: Int = DEFAULT_MAX_ARCHIVE_BYTES): StarRepo {
        val (metadata, cursor) = readBoundedHeader(bytes, maxArchiveBytes)
        return readStarRecords(bytes, metadata, cursor)
    }

    fun readStarRepoAuthenticated(
        bytes: ByteArray,
        expectedSpace: SpaceRef,
        expectedRepo: DID? = null,
        expectedRev: TID? = null,
        expectedData: ByteArray? = null,
        maxArchiveBytes: Int = DEFAULT_MAX_ARCHIVE_BYTES,
    ): StarRepo {
        val (metadata, cursor) = readBoundedHeader(bytes, maxArchiveBytes)
        if (metadata.space != expectedSpace) {
            throw SpaceException.InvalidArchive("STAR space mismatch: expected $expectedSpace, got ${metadata.space}")
        }
        if (expectedRepo != null && metadata.repo != expectedRepo) {
            throw SpaceException.InvalidArchive("STAR repo mismatch: expected $expectedRepo, got ${metadata.repo}")
        }
        if (expectedRev != null && metadata.rev != expectedRev) {
            throw SpaceException.InvalidArchive("STAR rev mismatch: expected $expectedRev, got ${metadata.rev}")
        }
        if (expectedData != null && !metadata.data.contentEquals(expectedData)) {
            throw SpaceException.DataHashMismatch(
                expected = HexCodec.encode(expectedData),
                actual = HexCodec.encode(metadata.data),
            )
        }
        return readStarRecords(bytes, metadata, cursor)
    }

    /**
     * Converts a JSON element into canonical DAG-CBOR [AtprotoDataValue], enforcing JS safe integer bounds.
     */
    fun verifyJsonValueForDagCbor(json: JsonElement): AtprotoDataValue {
        checkSafeJsonNumbers(json)
        return try {
            DagCbor.fromJsonDataModel(json)
        } catch (e: DagCborException) {
            throw SpaceException.InvalidCbor(e.message ?: "invalid data-model JSON", e)
        }
    }

    /**
     * Verifies that a `getRecord` JSON value canonically encodes to [expectedCid], returning its DAG-CBOR bytes.
     */
    fun verifyRecordCid(recordJson: JsonElement, expectedCid: CID): ByteArray {
        val parsedExpected = try {
            expectedCid.toCidV1()
        } catch (e: IllegalArgumentException) {
            throw SpaceException.InvalidCid(e.message ?: "invalid CID '$expectedCid'")
        }
        val value = verifyJsonValueForDagCbor(recordJson)
        val cbor = DagCbor.encode(value)
        val actualCid = CidV1.forDagCbor(cbor)
        if (actualCid != parsedExpected) {
            throw SpaceException.DataHashMismatch(
                expected = parsedExpected.toBase32(),
                actual = actualCid.toBase32(),
            )
        }
        return cbor
    }

    private fun checkSafeJsonNumbers(el: JsonElement) {
        when (el) {
            is JsonPrimitive -> {
                if (!el.isString && el.content != "true" && el.content != "false" && el.content != "null") {
                    val v = try {
                        DagCbor.parseExactSigned64Integer(el.content)
                    } catch (_: DagCborException) {
                        throw SpaceException.UnsafeInteger(el.content)
                    }
                    if (v !in SAFE_INT_MIN..SAFE_INT_MAX) {
                        throw SpaceException.UnsafeInteger(el.content)
                    }
                }
            }
            is JsonArray -> el.forEach(::checkSafeJsonNumbers)
            is JsonObject -> el.values.forEach(::checkSafeJsonNumbers)
        }
    }

    private fun readBoundedHeader(bytes: ByteArray, maxArchiveBytes: Int): Pair<StarRepoMetadata, Int> {
        if (bytes.size > maxArchiveBytes) {
            throw SpaceException.ArchiveTooLarge(actual = bytes.size, max = maxArchiveBytes)
        }
        return decodeStarHeader(bytes)
    }

    private fun decodeStarHeader(bytes: ByteArray): Pair<StarRepoMetadata, Int> {
        if (bytes.size < 4) {
            throw SpaceException.InvalidArchive("archive shorter than 4-byte STAR magic+version header")
        }
        if (bytes[0] != STAR_MAGIC[0] || bytes[1] != STAR_MAGIC[1]) {
            throw SpaceException.InvalidArchive("invalid STAR magic bytes")
        }
        val version = (bytes[2].toInt() and 0xFF) or ((bytes[3].toInt() and 0xFF) shl 8)
        if (version != STAR_VERSION) {
            throw SpaceException.InvalidArchive("unsupported STAR version $version")
        }
        val cursor = IntArray(1) { 4 }
        val headerLen = readUvarintInt(bytes, cursor)
        checkFrameSize(headerLen, MAX_HEADER_BYTES)
        val headerBytes = takeSlice(bytes, cursor, headerLen)
        val decoded = try {
            DagCbor.decode(headerBytes, DagCborLimits.STANDARD)
        } catch (e: DagCborException) {
            throw SpaceException.InvalidCbor(e.message ?: "invalid STAR header DAG-CBOR", e)
        }
        if (decoded !is AtprotoDataValue.Map) {
            throw SpaceException.InvalidArchive("STAR header must be a DAG-CBOR map")
        }
        val entries = decoded.entries
        if (entries.size != 6) {
            throw SpaceException.InvalidArchive("unexpected STAR metadata fields")
        }
        val kind = (entries["\$type"] as? AtprotoDataValue.Text)?.value
            ?: throw SpaceException.InvalidArchive("STAR header missing \$type")
        val ver = (entries["ver"] as? AtprotoDataValue.Integer)?.value
            ?: throw SpaceException.InvalidArchive("STAR header missing ver")
        val spaceStr = (entries["space"] as? AtprotoDataValue.Text)?.value
            ?: throw SpaceException.InvalidArchive("STAR header missing space")
        val repoStr = (entries["repo"] as? AtprotoDataValue.Text)?.value
            ?: throw SpaceException.InvalidArchive("STAR header missing repo")
        val revStr = (entries["rev"] as? AtprotoDataValue.Text)?.value
            ?: throw SpaceException.InvalidArchive("STAR header missing rev")
        val dataBytes = (entries["data"] as? AtprotoDataValue.Bytes)?.value
            ?: throw SpaceException.InvalidArchive("STAR header missing data bytes")

        if (!DagCbor.encode(decoded).contentEquals(headerBytes)) {
            throw SpaceException.InvalidArchive("unexpected STAR metadata encoding")
        }
        if (kind != HEADER_TYPE_TAG) {
            throw SpaceException.InvalidArchive("unexpected STAR header \$type '$kind'")
        }
        if (ver != 1L) {
            throw SpaceException.InvalidArchive("unsupported STAR header ver=$ver")
        }
        val space = parseSpaceRefStrict(spaceStr)
        val repo = parseDidStrict(repoStr)
        val rev = try {
            TID.parse(revStr)
        } catch (e: IllegalArgumentException) {
            throw SpaceException.InvalidTid(e.message ?: "invalid STAR rev '$revStr'")
        }
        if (dataBytes.size != 32) {
            throw SpaceException.InvalidArchive("STAR header data must be 32 bytes")
        }
        return StarRepoMetadata(ver = 1L, space = space, repo = repo, rev = rev, data = dataBytes.copyOf()) to cursor[0]
    }

    private fun readStarRecords(bytes: ByteArray, metadata: StarRepoMetadata, startCursor: Int): StarRepo {
        val cursor = IntArray(1) { startCursor }
        val records = ArrayList<StarRecordEntry>()
        val setHash = SpaceSetHash()
        var prevPathBytes: ByteArray? = null

        while (true) {
            if (cursor[0] >= bytes.size) {
                throw SpaceException.InvalidArchive("unexpected EOF before end tag")
            }
            val tag = bytes[cursor[0]++].toInt() and 0xFF
            when (tag) {
                TAG_END -> {
                    if (cursor[0] != bytes.size) {
                        throw SpaceException.InvalidArchive("trailing bytes after STAR end marker")
                    }
                    break
                }
                TAG_RECORD -> {
                    val pathLen = readUvarintInt(bytes, cursor)
                    checkFrameSize(pathLen, MAX_PATH_BYTES)
                    val pathBytes = takeSlice(bytes, cursor, pathLen)
                    val path = try {
                        DagCbor.decodeStrictUtf8(pathBytes, 0, pathBytes.size)
                    } catch (_: DagCborException) {
                        throw SpaceException.InvalidArchive("non-utf8 record path")
                    }
                    val (collection, rkey) = parseRecordPath(path)
                    prevPathBytes?.let { prev ->
                        if (Arrays.compareUnsigned(prev, pathBytes) >= 0) {
                            throw SpaceException.InvalidArchive("STAR paths must increase strictly at '$path'")
                        }
                    }
                    prevPathBytes = pathBytes

                    val cborLen = readUvarintInt(bytes, cursor)
                    checkFrameSize(cborLen, MAX_RECORD_BYTES)
                    val cborBytes = takeSlice(bytes, cursor, cborLen)
                    val value = try {
                        DagCbor.decode(cborBytes, DagCborLimits.REPOSITORY_BLOCK)
                    } catch (e: DagCborException) {
                        throw SpaceException.InvalidCbor(e.message ?: "invalid record DAG-CBOR", e)
                    }
                    if (value !is AtprotoDataValue.Map) {
                        throw SpaceException.InvalidArchive("STAR record must be an object")
                    }
                    val cid = CidV1.forDagCbor(cborBytes)
                    setHash.add(path, cid.toBase32())
                    records.add(
                        StarRecordEntry(
                            path = path,
                            collection = collection,
                            rkey = rkey,
                            cid = cid,
                            cbor = cborBytes,
                            value = value,
                        ),
                    )
                }
                TAG_BLOB -> throw SpaceException.BlobNotSupported("STAR blob entries are not supported")
                else -> throw SpaceException.InvalidArchive("unknown STAR entry tag 0x${tag.toString(16)}")
            }
        }

        val computed = setHash.digest()
        if (!computed.contentEquals(metadata.data)) {
            throw SpaceException.DataHashMismatch(
                expected = HexCodec.encode(metadata.data),
                actual = HexCodec.encode(computed),
            )
        }
        return StarRepo(metadata = metadata, records = records)
    }

    private fun parseRecordPath(path: String): Pair<NSID, RecordKey> {
        checkFrameSize(path.encodeToByteArray().size, MAX_PATH_BYTES)
        val slash = path.indexOf('/')
        if (slash <= 0 || slash == path.lastIndex || path.indexOf('/', slash + 1) >= 0) {
            throw SpaceException.InvalidArchive("record path '$path' must be <collection>/<rkey>")
        }
        val col = try {
            NSID.parse(path.substring(0, slash))
        } catch (e: IllegalArgumentException) {
            throw SpaceException.InvalidNsid(e.message ?: "invalid NSID in path '$path'")
        }
        val rkey = try {
            RecordKey.parse(path.substring(slash + 1))
        } catch (e: IllegalArgumentException) {
            throw SpaceException.InvalidRecordKey(e.message ?: "invalid rkey in path '$path'")
        }
        return col to rkey
    }

    private fun checkFrameSize(actual: Int, max: Int) {
        if (actual > max) {
            throw SpaceException.InvalidArchive("STAR frame exceeds $max bytes")
        }
    }

    private fun writeUvarint(nInit: Long, out: ByteArrayOutputStream) {
        var n = nInit.toULong()
        while (n >= 0x80UL) {
            out.write(((n and 0x7FUL).toInt()) or 0x80)
            n = n shr 7
        }
        out.write((n and 0x7FUL).toInt())
    }

    private fun readUvarintInt(bytes: ByteArray, cursor: IntArray): Int {
        var value = 0UL
        var shift = 0
        for (idx in 0 until 10) {
            if (cursor[0] >= bytes.size) throw SpaceException.InvalidArchive("truncated uvarint")
            val b = bytes[cursor[0]++].toInt() and 0xFF
            if (idx == 9 && b > 1) throw SpaceException.InvalidArchive("uvarint overflow")
            value = value or ((b and 0x7F).toULong() shl shift)
            if ((b and 0x80) == 0) {
                if (idx > 0 && b == 0) throw SpaceException.InvalidArchive("non-minimal STAR frame length")
                if (value > Int.MAX_VALUE.toULong()) throw SpaceException.InvalidArchive("uvarint exceeds Int")
                return value.toInt()
            }
            shift += 7
        }
        throw SpaceException.InvalidArchive("uvarint too long")
    }

    private fun takeSlice(bytes: ByteArray, cursor: IntArray, len: Int): ByteArray {
        val start = cursor[0]
        if (len < 0 || start > bytes.size - len) {
            throw SpaceException.InvalidArchive("unexpected EOF in STAR section")
        }
        cursor[0] = start + len
        return bytes.copyOfRange(start, start + len)
    }
}
