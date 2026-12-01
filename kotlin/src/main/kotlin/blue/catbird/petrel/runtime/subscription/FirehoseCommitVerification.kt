package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.repo.CommitDiffVerifier
import blue.catbird.petrel.core.repo.CommitDiffVerifier.CommitVerificationException
import blue.catbird.petrel.core.repo.CommitDiffVerifier.Reason
import blue.catbird.petrel.core.repo.RepoOp
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposCommit
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposRepoOp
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
    if (tooBig) throw CommitVerificationException(Reason.MISSING_BLOCK, "tooBig event carries no blocks to verify")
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
