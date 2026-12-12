package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.repo.CommitDiffVerifier
import blue.catbird.petrel.core.repo.CommitDiffVerifier.CommitVerificationException
import blue.catbird.petrel.core.repo.CommitDiffVerifier.Reason
import blue.catbird.petrel.core.repo.CarRepo
import blue.catbird.petrel.core.repo.RepoOp
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposCommit
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposRepoOp
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposSync
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/**
 * Verifies a firehose `#commit` event against the account's signing key (sync 1.1).
 *
 * Checks that the event's `commit` link and `rev` name the signed commit carried in `blocks`,
 * that the commit is for `repo` and signed by [signingKey], that `ops` agree with the new tree,
 * and that inverting them yields `prevData`. An event without `prevData` verifies only when it
 * starts a repository from empty.
 *
 * Resolve [signingKey] (a `did:key` or multikey) from the account's DID document, for example
 * `IdentityResolver().resolveIdentity(event.repo).signingKey().toDidKey()`.
 *
 * @throws CommitVerificationException naming the failed check.
 */
fun ComAtprotoSyncSubscribeReposCommit.verify(signingKey: String): CommitDiffVerifier.VerifiedCommit {
    // `tooBig` is advisory; consumers ignore its value (draft-holmgren-at-repository-04).
    val commitLink = commit.cidLink("commit")
        ?: throw CommitVerificationException(Reason.INVALID_COMMIT, "event has no commit link")
    val verified = CommitDiffVerifier.verifyCar(
        car = blocks.data,
        ops = ops.map { it.toRepoOp() },
        prevData = prevData.cidLink("prevData"),
        expectedDid = repo,
        signingKey = signingKey,
    )
    if (verified.commit.cid != commitLink) {
        throw CommitVerificationException(Reason.INVALID_COMMIT, "event names commit $commitLink, blocks carry ${verified.commit.cid}")
    }
    if (verified.commit.rev.value != rev) {
        throw CommitVerificationException(Reason.INVALID_COMMIT, "event rev $rev differs from the signed rev ${verified.commit.rev.value}")
    }
    return verified
}

/**
 * Verifies a firehose `#sync` event's signed commit object against [signingKey]
 * (`draft-holmgren-at-repository-04` §8.4.3).
 *
 * @throws CommitVerificationException naming the failed check.
 */
fun ComAtprotoSyncSubscribeReposSync.verify(signingKey: String): CarRepo.RepoCommit {
    val archive = try {
        CarRepo.readCar(blocks.data, verifyBlockHashes = true)
    } catch (e: IllegalArgumentException) {
        throw CommitVerificationException(Reason.INVALID_CAR, e.message ?: "invalid sync CAR", e)
    }
    val commitBytes = archive.blocks[archive.rootCid]
        ?: throw CommitVerificationException(Reason.INVALID_COMMIT, "sync CAR missing root commit ${archive.rootCid}")
    val commit = try {
        CarRepo.parseCommit(archive.rootCid, commitBytes, verifyCid = false)
    } catch (e: IllegalArgumentException) {
        throw CommitVerificationException(Reason.INVALID_COMMIT, e.message ?: "invalid commit block", e)
    }
    if (commit.did != did) {
        throw CommitVerificationException(Reason.DID_MISMATCH, "sync commit DID ${commit.did} differs from event DID $did")
    }
    if (commit.rev.value != rev) {
        throw CommitVerificationException(Reason.INVALID_COMMIT, "sync event rev $rev differs from signed rev ${commit.rev.value}")
    }
    if (!commit.verifySignature(signingKey)) {
        throw CommitVerificationException(Reason.BAD_SIGNATURE, "invalid signature on sync commit ${commit.cid}")
    }
    return commit
}

private fun ComAtprotoSyncSubscribeReposRepoOp.toRepoOp(): RepoOp {
    val kind = RepoOp.Action.entries.firstOrNull { it.wire == action }
        ?: throw CommitVerificationException(Reason.INVALID_OPS, "unknown op action '$action' for $path")
    return try {
        RepoOp(kind, path, cid.cidLink("ops.cid"), prev.cidLink("ops.prev"))
    } catch (e: CommitVerificationException) {
        throw e
    } catch (e: IllegalArgumentException) {
        throw CommitVerificationException(Reason.INVALID_OPS, "$action $path: ${e.message}", e)
    }
}

/** Reads a `{"$link": "<cid>"}` value; absent and JSON null both mean no link. */
private fun JsonElement?.cidLink(field: String): CidV1? {
    if (this == null || this is JsonNull) return null
    val text = ((this as? JsonObject)?.get("\$link") as? JsonPrimitive)?.takeIf { it.isString }?.content
        ?: throw CommitVerificationException(Reason.INVALID_OPS, "$field is not a CID link")
    return try {
        CidV1.parse(text)
    } catch (e: IllegalArgumentException) {
        throw CommitVerificationException(Reason.INVALID_OPS, "$field is not a valid CID: ${e.message}", e)
    }
}
