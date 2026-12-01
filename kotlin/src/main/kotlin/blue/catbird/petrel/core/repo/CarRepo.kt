package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.AtprotoDataValue
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.cbor.DagCbor
import blue.catbird.petrel.core.cbor.DagCborLimits
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.TID
import java.io.ByteArrayOutputStream
import java.io.InputStream

/**
 * Streaming CARv1 archive reader, AT Protocol v3 commit verifier, and Merkle Search Tree (MST) walker.
 */
object CarRepo {

    private const val MAX_HEADER_BYTES = 1024
    private const val MAX_SINGLE_BLOCK_BYTES = 1_048_576
    private const val MAX_BLOCK_COUNT = 250_000
    private const val MAX_MST_DEPTH = 128

    data class CarHeader(
        val version: Long,
        val roots: List<CidV1>,
    )

    data class CarArchive(
        val header: CarHeader,
        val rootCid: CidV1,
        val blocks: Map<CidV1, ByteArray>,
        val frameCount: Int,
        val totalBlockBytes: Long,
    )

    data class RepoCommit(
        val cid: CidV1,
        val did: DID,
        val version: Long,
        val rev: TID,
        val dataCid: CidV1,
        val prevCid: CidV1?,
        val signature: ByteArray,
        val unsignedCommitBytes: ByteArray,
    ) {
        fun verifySignature(publicKey: ATProtoCrypto.PublicKey): Boolean =
            publicKey.verify(unsignedCommitBytes, signature)

        fun verifySignature(didKeyOrMultikey: String): Boolean =
            ATProtoCrypto.verify(didKeyOrMultikey, unsignedCommitBytes, signature)

        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is RepoCommit) return false
            return cid == other.cid &&
                did == other.did &&
                version == other.version &&
                rev == other.rev &&
                dataCid == other.dataCid &&
                prevCid == other.prevCid &&
                signature.contentEquals(other.signature) &&
                unsignedCommitBytes.contentEquals(other.unsignedCommitBytes)
        }

        override fun hashCode(): Int = cid.hashCode()
    }

    data class MstRecordEntry(
        val key: String,
        val cid: CidV1,
    ) {
        val collection: String
            get() {
                val slash = key.indexOf('/')
                return if (slash == -1) key else key.substring(0, slash)
            }

        val rkey: String
            get() {
                val slash = key.indexOf('/')
                return if (slash == -1) "" else key.substring(slash + 1)
            }
    }

    data class LoadedRepository(
        val archive: CarArchive,
        val commit: RepoCommit,
        val signatureVerified: Boolean?,
        val records: List<MstRecordEntry>,
    )

    /**
     * Computes canonical AT Protocol MST key height (`SHA-256(key)` leading 2-bit zero chunks).
     */
    fun keyHeight(key: String): Int = keyHeight(key.toByteArray(Charsets.UTF_8))

    fun keyHeight(keyBytes: ByteArray): Int {
        val hash = CidV1.sha256(keyBytes)
        var pairs = 0
        for (b in hash) {
            val u = b.toInt() and 0xFF
            if (u == 0) {
                pairs += 4
            } else {
                pairs += (Integer.numberOfLeadingZeros(u) - 24) / 2
                break
            }
        }
        return pairs
    }

    /**
     * Parses a CARv1 byte array, verifying canonical varints and every block's SHA-256 digest against its [CidV1].
     */
    fun readCar(
        carBytes: ByteArray,
        verifyBlockHashes: Boolean = true,
        maxBlockCount: Int = MAX_BLOCK_COUNT,
        maxSingleBlockBytes: Int = MAX_SINGLE_BLOCK_BYTES,
    ): CarArchive {
        require(carBytes.isNotEmpty()) { "CARv1 input is empty" }
        val (headerLenLong, afterHeaderVarint) = CidV1.readMinimalVarint(carBytes, 0, carBytes.size)
        require(headerLenLong in 1..MAX_HEADER_BYTES.toLong()) {
            "Invalid CARv1 header length: $headerLenLong"
        }
        val headerLen = headerLenLong.toInt()
        val headerEnd = afterHeaderVarint + headerLen
        require(headerEnd <= carBytes.size) { "Truncated CARv1 header" }

        val header = parseCarHeader(carBytes, afterHeaderVarint, headerLen)
        val rootCid = header.roots.first()

        val blocks = java.util.LinkedHashMap<CidV1, ByteArray>(256)
        var pos = headerEnd
        var frameCount = 0
        var totalBlockBytes = 0L

        while (pos < carBytes.size) {
            val (frameLenLong, frameStart) = CidV1.readMinimalVarint(carBytes, pos, carBytes.size)
            require(frameLenLong > 0L && frameLenLong <= (maxSingleBlockBytes + 1024).toLong()) {
                "CARv1 frame length out of bounds: $frameLenLong"
            }
            val frameEnd = frameStart + frameLenLong.toInt()
            require(frameEnd <= carBytes.size) { "Truncated CARv1 block frame at offset $pos" }

            val (cid, payloadStart) = CidV1.readFromPrefix(carBytes, frameStart, frameEnd)
            val payloadLen = frameEnd - payloadStart
            require(payloadLen <= maxSingleBlockBytes) {
                "CARv1 block payload exceeds maxSingleBlockBytes ($payloadLen > $maxSingleBlockBytes)"
            }
            if (verifyBlockHashes) {
                require(cid.matchesContent(carBytes, payloadStart, payloadLen)) {
                    "CARv1 block SHA-256 hash mismatch for CID $cid"
                }
            }

            val existing = blocks[cid]
            if (existing != null) {
                require(sliceEquals(existing, carBytes, payloadStart, payloadLen)) {
                    "Conflicting duplicate block in CARv1 for CID $cid"
                }
            } else {
                require(blocks.size < maxBlockCount) {
                    "CARv1 block count exceeds limit ($maxBlockCount)"
                }
                blocks[cid] = carBytes.copyOfRange(payloadStart, frameEnd)
                totalBlockBytes += payloadLen
            }
            frameCount++
            pos = frameEnd
        }

        return CarArchive(
            header = header,
            rootCid = rootCid,
            blocks = blocks,
            frameCount = frameCount,
            totalBlockBytes = totalBlockBytes,
        )
    }

    /**
     * Streams a CARv1 archive from an [InputStream], verifying every block's SHA-256 against its [CidV1].
     */
    fun readCarStream(
        input: InputStream,
        verifyBlockHashes: Boolean = true,
        maxArchiveBytes: Int = 100 * 1024 * 1024,
    ): CarArchive {
        val out = ByteArrayOutputStream(65_536)
        val buf = ByteArray(16_384)
        var total = 0
        while (true) {
            val n = input.read(buf)
            if (n < 0) break
            total += n
            require(total <= maxArchiveBytes) { "CAR stream exceeded maxArchiveBytes ($maxArchiveBytes)" }
            out.write(buf, 0, n)
        }
        return readCar(out.toByteArray(), verifyBlockHashes = verifyBlockHashes)
    }

    private fun parseCarHeader(bytes: ByteArray, offset: Int, length: Int): CarHeader {
        val headerVal = DagCbor.decode(bytes, DagCborLimits.STANDARD, offset, length)
        val map = headerVal as? AtprotoDataValue.Map
            ?: throw IllegalArgumentException("CARv1 header must be a CBOR map")
        val version = (map.entries["version"] as? AtprotoDataValue.Integer)?.value
            ?: throw IllegalArgumentException("CARv1 header missing integer version")
        require(version == 1L) { "Unsupported CAR version: $version (expected 1)" }
        val rootsArr = (map.entries["roots"] as? AtprotoDataValue.Array)?.items
            ?: throw IllegalArgumentException("CARv1 header missing roots array")
        require(rootsArr.isNotEmpty()) { "CARv1 header roots must not be empty" }
        val roots = rootsArr.map { item ->
            (item as? AtprotoDataValue.Link)?.cid
                ?: throw IllegalArgumentException("CARv1 root entry must be a CID link")
        }
        return CarHeader(version = version, roots = roots)
    }

    /**
     * Parses and structurally validates a v3 signed commit block, computing its canonical unsigned bytes.
     */
    fun parseCommit(commitCid: CidV1, commitBytes: ByteArray, verifyCid: Boolean = true): RepoCommit {
        if (verifyCid) {
            require(commitCid.blessedKind == CidV1.BlessedKind.DAG_CBOR && commitCid.matchesContent(commitBytes)) {
                "Commit block CID mismatch for $commitCid"
            }
        }
        val decoded = DagCbor.decode(commitBytes, DagCborLimits.REPOSITORY_BLOCK)
        val map = (decoded as? AtprotoDataValue.Map)?.entries
            ?: throw IllegalArgumentException("Commit block must be a DAG-CBOR map")

        val version = (map["version"] as? AtprotoDataValue.Integer)?.value
            ?: throw IllegalArgumentException("Commit missing integer 'version'")
        require(version == 3L) { "Unsupported commit version: $version (expected 3)" }

        val didStr = (map["did"] as? AtprotoDataValue.Text)?.value
            ?: throw IllegalArgumentException("Commit missing 'did' string")
        val did = DID.parse(didStr)

        val revStr = (map["rev"] as? AtprotoDataValue.Text)?.value
            ?: throw IllegalArgumentException("Commit missing 'rev' TID")
        val rev = TID.parse(revStr)

        val dataCid = (map["data"] as? AtprotoDataValue.Link)?.cid
            ?: throw IllegalArgumentException("Commit missing 'data' MST root CID")
        require(dataCid.blessedKind == CidV1.BlessedKind.DAG_CBOR) {
            "Commit data CID must use dag-cbor + sha2-256"
        }

        val prevCid: CidV1? = when (val prevVal = map["prev"]) {
            null, is AtprotoDataValue.Null -> null
            is AtprotoDataValue.Link -> prevVal.cid
            else -> throw IllegalArgumentException("Invalid 'prev' field in commit")
        }

        val sigBytes = (map["sig"] as? AtprotoDataValue.Bytes)?.value
            ?: throw IllegalArgumentException("Commit missing 'sig' byte string")
        require(sigBytes.size == 64) { "Commit signature must be 64 bytes (got ${sigBytes.size})" }

        val unsignedMap = java.util.LinkedHashMap<String, AtprotoDataValue>(map.size)
        for ((k, v) in map) {
            if (k != "sig") unsignedMap[k] = v
        }
        val unsignedBytes = DagCbor.encode(AtprotoDataValue.Map(unsignedMap))

        return RepoCommit(
            cid = commitCid,
            did = did,
            version = version,
            rev = rev,
            dataCid = dataCid,
            prevCid = prevCid,
            signature = sigBytes,
            unsignedCommitBytes = unsignedBytes,
        )
    }

    /**
     * Walks an MST starting at [rootCid] in ascending key order, reconstructing full `collection/rkey` keys.
     * Rejects non-canonical structure: unsorted keys, keys on the wrong layer, non-minimal prefix
     * compression, empty non-root nodes, a root with no keys above a lone subtree, cycles, excess depth.
     */
    fun walkMst(
        rootCid: CidV1,
        blocks: Map<CidV1, ByteArray>,
        onEntry: ((MstRecordEntry) -> Unit)? = null,
    ): List<MstRecordEntry> {
        val results = ArrayList<MstRecordEntry>(256)
        val visitedNodes = HashSet<CidV1>()
        var lastGlobalKeyBytes: ByteArray? = null

        // `layer` is null only for the root, whose layer is its first key's height.
        fun visit(nodeCid: CidV1, depth: Int, expectedLayer: Int?) {
            require(depth <= MAX_MST_DEPTH) { "MST depth exceeded $MAX_MST_DEPTH" }
            require(visitedNodes.add(nodeCid)) { "Cycle detected in MST at $nodeCid" }
            val nodeBytes = blocks[nodeCid]
                ?: throw IllegalArgumentException("Missing MST node block in CAR: $nodeCid")

            val (leftCid, entries) = decodeMstNode(nodeBytes)
            val layer = expectedLayer ?: when {
                entries.isNotEmpty() -> keyHeight(entries[0].fullKeyBytes)
                leftCid == null -> 0
                else -> throw IllegalArgumentException("Non-canonical MST root: no keys above a single subtree")
            }
            require(expectedLayer == null || entries.isNotEmpty() || leftCid != null) { "Empty non-root MST node $nodeCid" }
            for (rawEntry in entries) {
                require(keyHeight(rawEntry.fullKeyBytes) == layer) { "MST key ${rawEntry.keyString} does not belong on layer $layer" }
            }
            require(layer > 0 || (leftCid == null && entries.all { it.rightSubtree == null })) {
                "MST node $nodeCid at layer 0 has a subtree"
            }
            if (leftCid != null) {
                visit(leftCid, depth + 1, layer - 1)
            }
            for (rawEntry in entries) {
                val prevGlobal = lastGlobalKeyBytes
                if (prevGlobal != null && DagCbor.compareCanonicalLengthLexDummyLexOnly(prevGlobal, rawEntry.fullKeyBytes) >= 0) {
                    throw IllegalArgumentException("MST keys out of strictly ascending lexicographical order")
                }
                lastGlobalKeyBytes = rawEntry.fullKeyBytes
                val entry = MstRecordEntry(key = rawEntry.keyString, cid = rawEntry.valueCid)
                results.add(entry)
                onEntry?.invoke(entry)
                if (rawEntry.rightSubtree != null) {
                    visit(rawEntry.rightSubtree, depth + 1, layer - 1)
                }
            }
        }

        visit(rootCid, depth = 0, expectedLayer = null)
        return results
    }

    /**
     * Loads a CARv1 repository, verifies all block hashes, parses the v3 commit, optionally verifies
     * the commit signature against [publicKeyDidOrMultikey], walks all MST entries, and verifies that
     * every referenced record block is present in the archive.
     */
    fun loadRepository(
        carBytes: ByteArray,
        publicKeyDidOrMultikey: String? = null,
    ): LoadedRepository {
        val archive = readCar(carBytes, verifyBlockHashes = true)
        val commitBytes = archive.blocks[archive.rootCid]
            ?: throw IllegalArgumentException("CAR root commit block ${archive.rootCid} missing from archive")
        val commit = parseCommit(archive.rootCid, commitBytes, verifyCid = false) // already hash-verified by readCar
        val sigVerified = publicKeyDidOrMultikey?.let { key ->
            val ok = commit.verifySignature(key)
            require(ok) { "Repository commit signature verification failed for ${commit.did}" }
            true
        }
        val records = walkMst(commit.dataCid, archive.blocks)
        for (rec in records) {
            require(archive.blocks.containsKey(rec.cid)) {
                "Missing record block ${rec.cid} for ${rec.key}"
            }
        }
        return LoadedRepository(
            archive = archive,
            commit = commit,
            signatureVerified = sigVerified,
            records = records,
        )
    }

    internal class RawExpandedMstEntry(
        val fullKeyBytes: ByteArray,
        val keyString: String,
        val valueCid: CidV1,
        val rightSubtree: CidV1?,
    )

    internal fun decodeMstNode(nodeBytes: ByteArray): Pair<CidV1?, List<RawExpandedMstEntry>> {
        val nodeVal = DagCbor.decode(nodeBytes, DagCborLimits.REPOSITORY_BLOCK)
        val map = (nodeVal as? AtprotoDataValue.Map)?.entries
            ?: throw IllegalArgumentException("MST node must be a DAG-CBOR map")
        if (map.size != 2 || !map.containsKey("e") || !map.containsKey("l")) {
            throw IllegalArgumentException("MST node must have exact keys 'e' and 'l'")
        }
        val leftCid: CidV1? = when (val lVal = map["l"]) {
            is AtprotoDataValue.Null -> null
            is AtprotoDataValue.Link -> lVal.cid
            else -> throw IllegalArgumentException("Invalid MST 'l' pointer")
        }
        val entriesArr = (map["e"] as? AtprotoDataValue.Array)?.items
            ?: throw IllegalArgumentException("Invalid MST 'e' entries array")

        val expanded = ArrayList<RawExpandedMstEntry>(entriesArr.size)
        var prevNodeKeyBytes = ByteArray(0)

        for (item in entriesArr) {
            val eMap = (item as? AtprotoDataValue.Map)?.entries
                ?: throw IllegalArgumentException("MST entry must be a map")
            if (eMap.size != 4) {
                throw IllegalArgumentException("MST entry must contain exact keys k, p, t, v")
            }
            val pLenLong = (eMap["p"] as? AtprotoDataValue.Integer)?.value
                ?: throw IllegalArgumentException("MST entry missing integer 'p'")
            require(pLenLong in 0..prevNodeKeyBytes.size.toLong()) {
                "MST entry prefix length $pLenLong exceeds previous key length ${prevNodeKeyBytes.size}"
            }
            val pLen = pLenLong.toInt()
            val suffix = (eMap["k"] as? AtprotoDataValue.Bytes)?.value
                ?: throw IllegalArgumentException("MST entry missing byte string 'k'")
            val valCid = (eMap["v"] as? AtprotoDataValue.Link)?.cid
                ?: throw IllegalArgumentException("MST entry missing link 'v'")
            val treeCid: CidV1? = when (val tVal = eMap["t"]) {
                is AtprotoDataValue.Null -> null
                is AtprotoDataValue.Link -> tVal.cid
                else -> throw IllegalArgumentException("MST entry invalid 't'")
            }

            val fullBytes = ByteArray(pLen + suffix.size)
            if (pLen > 0) System.arraycopy(prevNodeKeyBytes, 0, fullBytes, 0, pLen)
            System.arraycopy(suffix, 0, fullBytes, pLen, suffix.size)
            require(sharedPrefixLength(prevNodeKeyBytes, fullBytes) == pLen) {
                "MST entry prefix length $pLen is not the canonical shared-prefix length"
            }
            require(fullBytes.isNotEmpty() && fullBytes.size <= 1024) {
                "MST reconstructed key byte length out of bounds: ${fullBytes.size}"
            }
            if (prevNodeKeyBytes.isNotEmpty() && compareUnsignedLexicographical(prevNodeKeyBytes, fullBytes) >= 0) {
                throw IllegalArgumentException("Intra-node MST keys are not strictly sorted")
            }
            prevNodeKeyBytes = fullBytes
            val keyStr = DagCbor.decodeStrictUtf8(fullBytes, 0, fullBytes.size)
            expanded.add(RawExpandedMstEntry(fullBytes, keyStr, valCid, treeCid))
        }
        return leftCid to expanded
    }

    private fun sharedPrefixLength(a: ByteArray, b: ByteArray): Int {
        var i = 0
        while (i < minOf(a.size, b.size) && a[i] == b[i]) i++
        return i
    }

    private fun compareUnsignedLexicographical(a: ByteArray, b: ByteArray): Int {
        val minLen = minOf(a.size, b.size)
        for (i in 0 until minLen) {
            val av = a[i].toInt() and 0xFF
            val bv = b[i].toInt() and 0xFF
            if (av != bv) return av - bv
        }
        return a.size - b.size
    }

    private fun sliceEquals(existing: ByteArray, src: ByteArray, offset: Int, len: Int): Boolean {
        if (existing.size != len) return false
        for (i in 0 until len) {
            if (existing[i] != src[offset + i]) return false
        }
        return true
    }
}

private fun DagCbor.compareCanonicalLengthLexDummyLexOnly(a: ByteArray, b: ByteArray): Int {
    // MST keys are ordered bytewise lexicographically (NOT length-first like CBOR map keys!)
    val minLen = minOf(a.size, b.size)
    for (i in 0 until minLen) {
        val av = a[i].toInt() and 0xFF
        val bv = b[i].toInt() and 0xFF
        if (av != bv) return av - bv
    }
    return a.size - b.size
}
