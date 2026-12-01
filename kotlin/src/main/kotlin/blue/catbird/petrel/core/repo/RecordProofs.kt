package blue.catbird.petrel.core.repo

import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.types.DID

/**
 * Record inclusion and exclusion proofs in the `com.atproto.sync.getRecord` CAR shape: the signed
 * commit as root, the MST nodes on the path to the key, and the record block when present.
 */
object RecordProofs {

    /** Outcome of a verified proof. Both carry the verified commit. */
    sealed interface Result {
        val commit: CarRepo.RepoCommit

        data class Present(override val commit: CarRepo.RepoCommit, val cid: CidV1, val record: ByteArray) : Result {
            override fun equals(other: Any?) = other is Present && other.commit == commit && other.cid == cid
            override fun hashCode() = cid.hashCode()
        }

        data class Absent(override val commit: CarRepo.RepoCommit) : Result
    }

    /** Thrown when a proof does not establish the commit, the path, or the record. */
    class ProofException(message: String, cause: Throwable? = null) : IllegalArgumentException(message, cause)

    /** Builds a proof CAR for [path] (`collection/rkey`) from a loaded complete repository. */
    fun build(repository: CarRepo.LoadedRepository, path: String): ByteArray =
        build(repository.archive.blocks, repository.archive.rootCid, path)

    /** Builds a proof CAR for [path] from any block set holding the commit and the needed nodes. */
    fun build(blocks: Map<CidV1, ByteArray>, commitCid: CidV1, path: String): ByteArray {
        val commitBytes = blocks[commitCid] ?: throw MstBlockMissingException(commitCid)
        val commit = CarRepo.parseCommit(commitCid, commitBytes)
        val tree = Mst.load(commit.dataCid, blocks)
        val out = LinkedHashMap<CidV1, ByteArray>()
        out[commitCid] = commitBytes
        out.putAll(tree.pathProof(path))
        tree.get(path)?.let { cid -> out[cid] = blocks[cid] ?: throw MstBlockMissingException(cid) }
        return CarWriter.write(commitCid, out)
    }

    /**
     * Verifies a proof CAR for [path]: block hashes, v3 commit, commit DID == [expectedDid], commit
     * signature against [signingKey] (`did:key:` or multikey), each MST node on the path, and, for
     * a present record, the record block against the MST value CID.
     */
    fun verify(car: ByteArray, expectedDid: DID, path: String, signingKey: String): Result {
        val archive = try {
            CarRepo.readCar(car, verifyBlockHashes = true)
        } catch (e: IllegalArgumentException) {
            throw ProofException("Unreadable proof CAR: ${e.message}", e)
        }
        val commitBytes = archive.blocks[archive.rootCid] ?: throw ProofException("Proof CAR lacks its root commit block")
        val commit = try {
            CarRepo.parseCommit(archive.rootCid, commitBytes)
        } catch (e: IllegalArgumentException) {
            throw ProofException("Invalid commit in proof: ${e.message}", e)
        }
        if (commit.did != expectedDid) throw ProofException("Proof commit is for ${commit.did}, expected $expectedDid")
        val signed = try {
            commit.verifySignature(signingKey)
        } catch (e: IllegalArgumentException) {
            throw ProofException("Unusable signing key: ${e.message}", e)
        }
        if (!signed) throw ProofException("Proof commit signature does not verify")
        val lookup = try {
            Mst.load(commit.dataCid, archive.blocks).lookup(path)
        } catch (e: MstException) {
            throw ProofException("MST proof for $path is incomplete or invalid: ${e.message}", e)
        }
        return when (lookup) {
            Mst.Lookup.Absent -> Result.Absent(commit)
            is Mst.Lookup.Found -> {
                val record = archive.blocks[lookup.cid] ?: throw ProofException("Proof lacks record block ${lookup.cid}")
                Result.Present(commit, lookup.cid, record)
            }
        }
    }

    /** Verifies that [path] holds exactly [expectedCid]. */
    fun verifyInclusion(car: ByteArray, expectedDid: DID, path: String, signingKey: String, expectedCid: CidV1): Result.Present {
        val result = verify(car, expectedDid, path, signingKey)
        if (result !is Result.Present) throw ProofException("Proof shows $path is absent")
        if (result.cid != expectedCid) throw ProofException("Proof shows $path is ${result.cid}, expected $expectedCid")
        return result
    }

    /** Verifies that [path] is absent. */
    fun verifyExclusion(car: ByteArray, expectedDid: DID, path: String, signingKey: String): Result.Absent =
        verify(car, expectedDid, path, signingKey) as? Result.Absent ?: throw ProofException("Proof shows $path is present")
}
