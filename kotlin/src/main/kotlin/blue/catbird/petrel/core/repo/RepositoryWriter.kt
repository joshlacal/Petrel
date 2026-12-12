package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.AtprotoDataValue as Value
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.cbor.DagCbor
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.NSID
import blue.catbird.petrel.core.types.RecordKey
import blue.catbird.petrel.core.types.TID
import java.util.SortedMap
import java.util.TreeMap

/**
 * Edits one account's in-memory record set and exports signed v3 CAR snapshots and commit diffs.
 * Confine a writer to one caller. A failed commit leaves the last revision intact.
 */
class RepositoryWriter(val did: DID) {
    private data class Record(val cid: CidV1, val bytes: ByteArray)
    private data class Leaf(val key: String, val height: Int, val cid: CidV1)

    private val records = TreeMap<String, Record>()
    private var lastRevision: TID? = null
    private var previousRoot: CidV1? = null
    private var previousNodes: Set<CidV1> = emptySet()
    private var previousRecords: Map<String, CidV1> = emptyMap()

    fun put(collection: NSID, key: RecordKey, record: Value.Map): CidV1 {
        require(collection.authority == collection.authority.lowercase()) { "Collection authority must be lowercase" }
        require(record.entries["\$type"] == Value.Text(collection.value)) { "Record type must match its collection" }
        val bytes = DagCbor.encode(record)
        require(bytes.size <= MAX_BLOCK_BYTES) { "Record exceeds the maximum block size" }
        val cid = CidV1.forDagCbor(bytes)
        records["${collection.value}/${key.value}"] = Record(cid, bytes)
        return cid
    }

    fun delete(collection: NSID, key: RecordKey): Boolean =
        records.remove("${collection.value}/${key.value}") != null

    /** Rebuilds the canonical MST and signs its root. Each export contains all reachable blocks. */
    fun commit(revision: TID, signingKey: ATProtoCrypto.KeyPair): ByteArray =
        commitWithDiff(revision, signingKey).car

    /**
     * Supplies unsigned canonical commit bytes to an application-managed signer.
     * The signer must hash with SHA-256 and return a 64-byte low-S ECDSA signature.
     * The result is verified before advancing the writer's revision.
     */
    fun commit(revision: TID, publicKey: ATProtoCrypto.PublicKey, sign: (ByteArray) -> ByteArray): ByteArray =
        commitWithDiff(revision, publicKey, sign).car

    /** As [commit], also returning the operations and diff relative to the previous revision. */
    fun commitWithDiff(revision: TID, signingKey: ATProtoCrypto.KeyPair): RepositoryCommit =
        commitWithDiff(revision, signingKey.publicKey, signingKey::sign)

    fun commitWithDiff(revision: TID, publicKey: ATProtoCrypto.PublicKey, sign: (ByteArray) -> ByteArray): RepositoryCommit {
        lastRevision?.let { require(revision > it) { "Repository revision must advance" } }
        val nodes = LinkedHashMap<CidV1, ByteArray>()
        val currentRecords = records.mapValuesTo(TreeMap()) { it.value.cid }
        val root = buildCanonicalMst(currentRecords, nodes)
        val fields = mapOf(
            "did" to Value.Text(did.value),
            "version" to Value.Integer(3),
            "rev" to Value.Text(revision.value),
            "prev" to Value.Null,
            "data" to Value.Link(root),
        )
        val unsigned = DagCbor.encode(Value.Map(fields))
        val signature = sign(unsigned.copyOf())
        require(publicKey.verify(unsigned, signature)) { "Invalid repository commit signature" }
        val commit = DagCbor.encode(Value.Map(fields + ("sig" to Value.Bytes(signature))))
        val cid = CidV1.forDagCbor(commit)

        val full = LinkedHashMap<CidV1, ByteArray>()
        full[cid] = commit
        // Full export: pre-order (commit, root node, then depth-first: node, left subtree, and per
        // entry the record block followed by its right subtree), draft-holmgren-at-repository-04 5.3.
        val recordBytes = HashMap<CidV1, ByteArray>(records.size * 2)
        for (record in records.values) recordBytes[record.cid] = record.bytes
        fun visit(node: MstNode) {
            full.putIfAbsent(node.cid(), nodes.getValue(node.cid()))
            for (entry in node.entries()) {
                when (entry) {
                    is MstSubtree -> visit(entry.node)
                    is MstLeaf -> full.putIfAbsent(entry.value, recordBytes.getValue(entry.value))
                }
            }
        }
        visit(Mst.load(root, nodes).root)
        require(full.size <= MAX_BLOCK_COUNT) { "Repository exceeds the maximum block count" }

        val ops = RepositoryDiff.ops(previousRecords, currentRecords)
        val oldRecordCids = previousRecords.values.toHashSet()
        val newBlocks = LinkedHashMap<CidV1, ByteArray>()
        newBlocks[cid] = commit
        for ((id, bytes) in nodes.entries.reversed()) if (id !in previousNodes) newBlocks.putIfAbsent(id, bytes)
        for (record in records.values) if (record.cid !in oldRecordCids) newBlocks.putIfAbsent(record.cid, record.bytes)

        val tree = Mst.load(root, nodes)
        val proofBlocks = LinkedHashMap<CidV1, ByteArray>()
        for (op in ops) proofBlocks.putAll(tree.coveringProof(op.path))
        val firehose = LinkedHashMap(newBlocks)
        for ((id, bytes) in proofBlocks) firehose.putIfAbsent(id, bytes)
        // A created or updated record may reuse content an earlier revision already stored, so
        // its block is not "new". The event must still carry the record for every write.
        for (op in ops) {
            if (op.cid != null) firehose.putIfAbsent(op.cid, records.getValue(op.path).bytes)
        }

        val result = RepositoryCommit(
            commitCid = cid,
            revision = revision,
            dataCid = root,
            prevData = previousRoot,
            ops = ops,
            car = CarWriter.write(cid, full),
            diffCar = CarWriter.write(cid, newBlocks),
            proofBlocks = proofBlocks,
            firehoseCar = CarWriter.write(cid, firehose),
        )
        lastRevision = revision
        previousRoot = root
        previousNodes = nodes.keys.toHashSet()
        previousRecords = currentRecords
        return result
    }

    private fun buildTree(nodes: MutableMap<CidV1, ByteArray>): CidV1 =
        buildCanonicalMst(records.mapValuesTo(TreeMap()) { it.value.cid }, nodes)

    companion object {
        private const val MAX_BLOCK_BYTES = 1_048_576
        private const val MAX_BLOCK_COUNT = 250_000

        /**
         * Builds the canonical MST for sorted [entries] bottom-up in one pass (independent of [Mst]'s
         * incremental edits), storing every node in [nodes] and returning the root CID.
         */
        internal fun buildCanonicalMst(entries: SortedMap<String, CidV1>, nodes: MutableMap<CidV1, ByteArray>): CidV1 {
            val leaves = entries.map { (key, cid) -> Leaf(key, CarRepo.keyHeight(key), cid) }
            fun node(start: Int, end: Int, height: Int): CidV1 {
                val entryValues = ArrayList<Value>()
                var next = start
                fun lowerSubtree(): Value {
                    val first = next
                    while (next < end && leaves[next].height < height) next++
                    return if (first == next) Value.Null else Value.Link(node(first, next, height - 1))
                }
                val left = lowerSubtree()
                var previous = ""
                while (next < end) {
                    val leaf = leaves[next++]
                    var prefix = 0
                    while (prefix < minOf(previous.length, leaf.key.length) && previous[prefix] == leaf.key[prefix]) prefix++
                    entryValues.add(Value.Map(mapOf(
                        "p" to Value.Integer(prefix.toLong()),
                        "k" to Value.Bytes(leaf.key.substring(prefix).toByteArray(Charsets.US_ASCII)),
                        "v" to Value.Link(leaf.cid),
                        "t" to lowerSubtree(),
                    )))
                    previous = leaf.key
                }
                val bytes = DagCbor.encode(Value.Map(mapOf("l" to left, "e" to Value.Array(entryValues))))
                require(bytes.size <= MAX_BLOCK_BYTES) { "MST node exceeds the maximum block size" }
                val cid = CidV1.forDagCbor(bytes)
                nodes[cid] = bytes
                return cid
            }
            return node(0, leaves.size, leaves.maxOfOrNull { it.height } ?: 0)
        }

        /** Imports a complete snapshot after checking its signer, account, blocks, and canonical MST. */
        fun open(car: ByteArray, expectedDid: DID, verificationKey: String): RepositoryWriter {
            val loaded = CarRepo.loadRepository(car, verificationKey)
            require(loaded.commit.did == expectedDid) { "Repository account mismatch" }
            val writer = RepositoryWriter(expectedDid)
            for (entry in loaded.records) {
                val collection = NSID.parse(entry.collection)
                RecordKey.parse(entry.rkey)
                require(collection.authority == collection.authority.lowercase() && entry.key == "${entry.collection}/${entry.rkey}") {
                    "Invalid repository path"
                }
                writer.records[entry.key] = Record(entry.cid, loaded.archive.blocks.getValue(entry.cid))
            }
            val nodes = HashMap<CidV1, ByteArray>()
            require(writer.buildTree(nodes) == loaded.commit.dataCid) { "Noncanonical repository MST" }
            writer.lastRevision = loaded.commit.rev
            writer.previousRoot = loaded.commit.dataCid
            writer.previousNodes = nodes.keys
            writer.previousRecords = writer.records.mapValuesTo(TreeMap()) { it.value.cid }
            return writer
        }
    }
}
