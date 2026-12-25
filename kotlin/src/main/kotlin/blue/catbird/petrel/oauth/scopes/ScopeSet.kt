package blue.catbird.petrel.oauth.scopes

import java.util.Arrays
import java.util.TreeMap
import java.util.TreeSet

private val UTF8_BYTE_ORDER: Comparator<String> = Comparator { a, b ->
    if (a == b) 0 else Arrays.compareUnsigned(a.encodeToByteArray(), b.encodeToByteArray())
}

/**
 * Thrown when a scope set does not authorize a requested operation; carries the narrowest [needed] scope.
 */
data class ScopeDeniedException(
    val needed: String,
) : Exception("the grant does not allow the request")

typealias ScopeDenied = ScopeDeniedException

/**
 * An OAuth scope set that retains each wire token verbatim (sorted byte-wise in UTF-8 / ASCII order)
 * while parsing recognized AT Protocol permission families.
 */
class ScopeSet private constructor(
    val rawScopes: Set<String>,
    val scopes: List<AtProtoScope>,
    val rejected: Map<String, ScopeParseException>,
) {
    fun includesAtproto(): Boolean = "atproto" in rawScopes

    fun scopeString(): String = rawScopes.joinToString(" ")

    fun normalizedScopeString(): String {
        val sorted = TreeSet(UTF8_BYTE_ORDER)
        for (scope in scopes) {
            runCatching { scope.wireScopeString() }.getOrNull()?.let { sorted.add(it) }
        }
        sorted.addAll(rejected.keys)
        return sorted.joinToString(" ")
    }

    fun allowsRepo(collection: String, action: String): Boolean {
        if (!ScopeSchemas.isRepoAction(action)) return false
        return ("transition:generic" in rawScopes) ||
            scopes.any { it is AtProtoScope.Repo && it.permission.matches(collection, action) }
    }

    fun allowsRpc(lxm: String, aud: String): Boolean {
        if (!ScopeIdentifiers.isNsid(lxm)) return false
        return transitionAllowsRpc(lxm) ||
            scopes.any { it is AtProtoScope.Rpc && it.permission.matches(lxm, aud) }
    }

    private fun transitionAllowsRpc(lxm: String): Boolean =
        if (lxm.length >= 10 && lxm.regionMatches(0, "chat.bsky.", 0, 10, ignoreCase = true)) {
            "transition:chat.bsky" in rawScopes
        } else {
            "transition:generic" in rawScopes
        }

    fun allowsBlob(mime: String): Boolean {
        if (!ScopeMediaTypes.isMime(mime)) return false
        return ("transition:generic" in rawScopes) ||
            scopes.any { it is AtProtoScope.Blob && it.permission.matches(mime) }
    }

    fun allowsAccount(attr: String, action: String): Boolean =
        (attr == "email" && action == "read" && "transition:email" in rawScopes) ||
            scopes.any { it is AtProtoScope.Account && it.permission.matches(attr, action) }

    fun allowsIdentity(attr: String): Boolean =
        scopes.any { it is AtProtoScope.Identity && it.permission.matches(attr) }

    fun spacePermissions(): List<SpacePermission> =
        scopes.mapNotNull { (it as? AtProtoScope.Space)?.permission }

    /**
     * Resolves `authority=self` to [subjectDid] on every `space:` permission in this scope set.
     */
    fun withResolvedSpaceAuthority(subjectDid: String): ScopeSet {
        if (!ScopeIdentifiers.isDid(subjectDid)) {
            throw ScopeParseException.InvalidParameter("authority")
        }
        val resolved = scopes.map { scope ->
            when (scope) {
                is AtProtoScope.Space -> AtProtoScope.Space(scope.permission.withResolvedAuthority(subjectDid))
                else -> scope
            }
        }
        val raw = TreeSet(UTF8_BYTE_ORDER).apply {
            for (scope in resolved) {
                runCatching { scope.wireScopeString() }.getOrNull()?.let { add(it) }
            }
            addAll(rejected.keys)
        }
        return ScopeSet(raw, resolved, rejected)
    }

    fun allowsSpace(target: SpaceTarget, operation: SpaceOperation): Boolean =
        scopes.any { it is AtProtoScope.Space && it.permission.matches(target, operation) }

    fun requireRepo(collection: String, action: String) {
        requireAllowed(allowsRepo(collection, action), "repo") {
            RepoPermission.scopeNeeded(collection, action)
        }
    }

    fun requireRpc(lxm: String, aud: String) {
        requireAllowed(allowsRpc(lxm, aud), "rpc") {
            RpcPermission.scopeNeeded(lxm, aud)
        }
    }

    fun requireBlob(mime: String) {
        requireAllowed(allowsBlob(mime), "blob") {
            BlobPermission.scopeNeeded(mime)
        }
    }

    fun requireAccount(attr: String, action: String) {
        requireAllowed(allowsAccount(attr, action), "account") {
            AccountPermission.scopeNeeded(attr, action)
        }
    }

    fun requireIdentity(attr: String) {
        requireAllowed(allowsIdentity(attr), "identity") {
            IdentityPermission.scopeNeeded(attr)
        }
    }

    fun requireSpace(target: SpaceTarget, operation: SpaceOperation) {
        requireAllowed(allowsSpace(target, operation), "space") {
            SpacePermission.scopeNeeded(target, operation)
        }
    }

    fun coversScope(scope: AtProtoScope): Boolean = coversScope(scope, subjectDid = null)

    /**
     * Whether this grant allows every operation described by [scope], optionally resolving
     * `authority=self` on `space:` scopes against [subjectDid] (e.g. a group account DID).
     */
    fun coversScope(scope: AtProtoScope, subjectDid: String?): Boolean {
        if (subjectDid != null && !ScopeIdentifiers.isDid(subjectDid)) return false
        return when (scope) {
            is AtProtoScope.Atproto -> includesAtproto()
            is AtProtoScope.TransitionGeneric -> "transition:generic" in rawScopes
            is AtProtoScope.TransitionEmail -> "transition:email" in rawScopes
            is AtProtoScope.TransitionChatBsky -> "transition:chat.bsky" in rawScopes
            is AtProtoScope.Unrecognized -> scope.raw in rawScopes
            is AtProtoScope.Include -> scopes.any { it.sameGrant(scope) }
            is AtProtoScope.Repo -> {
                val p = scope.permission.parameters
                p.multiple("action").all { act ->
                    p.multiple("collection").all { col -> allowsRepo(col, act) }
                }
            }
            is AtProtoScope.Rpc -> {
                val p = scope.permission.parameters
                val aud = p.single("aud") ?: ""
                p.multiple("lxm").all { lxm -> coversRpc(lxm, aud) }
            }
            is AtProtoScope.Blob -> {
                scope.permission.parameters.multiple("accept").all { need ->
                    ("transition:generic" in rawScopes) ||
                        scopes.any { s ->
                            s is AtProtoScope.Blob &&
                                s.permission.parameters.multiple("accept").any { ScopeMediaTypes.acceptCovers(it, need) }
                        }
                }
            }
            is AtProtoScope.Account -> {
                val p = scope.permission.parameters
                val attr = p.single("attr") ?: ""
                p.multiple("action").all { act -> allowsAccount(attr, act) }
            }
            is AtProtoScope.Identity -> allowsIdentity(scope.permission.parameters.single("attr") ?: "")
            is AtProtoScope.Space -> coversSpace(scope.permission, subjectDid)
        }
    }

    fun covers(needed: ScopeSet): Boolean = covers(needed, subjectDid = null)

    /**
     * Whether this grant covers every scope in [needed], optionally resolving `authority=self`
     * on `space:` scopes to [subjectDid] (supporting `group-host` split-scope tokens).
     */
    fun covers(needed: ScopeSet, subjectDid: String?): Boolean {
        if (subjectDid != null && !ScopeIdentifiers.isDid(subjectDid)) return false
        return needed.scopes.all { coversScope(it, subjectDid) } && needed.rejected.keys.all { it in rawScopes }
    }

    private fun coversRpc(lxm: String, aud: String): Boolean {
        val transition = if (lxm == "*") {
            "transition:generic" in rawScopes && "transition:chat.bsky" in rawScopes
        } else {
            transitionAllowsRpc(lxm)
        }
        return transition || scopes.any { it is AtProtoScope.Rpc && it.permission.matches(lxm, aud) }
    }

    private fun coversSpace(needed: SpacePermission, subjectDid: String?): Boolean {
        val effectiveNeeded = if (subjectDid != null) needed.withResolvedAuthority(subjectDid) else needed
        val resolvedGrants = if (subjectDid != null) {
            spacePermissions().map { it.withResolvedAuthority(subjectDid) }
        } else {
            spacePermissions()
        }
        val target = SpaceTarget(effectiveNeeded.spaceType, effectiveNeeded.authority, effectiveNeeded.skey)
        val manageOk = effectiveNeeded.manage.all { verb ->
            val op = SpaceManageOp.parse(verb) ?: return@all false
            resolvedGrants.any { it.matches(target, SpaceOperation.Manage(op)) }
        }
        if (!manageOk) return false

        val cols = effectiveNeeded.collections
        return effectiveNeeded.actions.all { action ->
            when (action) {
                "read" -> resolvedGrants.any { it.matches(target, SpaceOperation.Read) }
                "read_self" -> resolvedGrants.any { it.matches(target, SpaceOperation.ReadSelf) }
                "create", "update", "delete" -> {
                    if (cols.isEmpty()) {
                        if (effectiveNeeded.hasManage && !effectiveNeeded.parameters.wasStated("action")) {
                            // Manage-only scope with empty collections and default actions grants no record writes.
                            true
                        } else {
                            // Fail closed for manage-only grants lacking collections.
                            resolvedGrants.any { grant ->
                                (!grant.hasManage || grant.hasCollections) &&
                                    grant.matchesTarget(target) &&
                                    grant.parameters.contains("action", action) &&
                                    (grant.parameters.contains("collection", "*") ||
                                        (!grant.hasCollections && grant.spaceType == effectiveNeeded.spaceType))
                            }
                        }
                    } else {
                        cols.all { col ->
                            val op = when (action) {
                                "create" -> SpaceOperation.Create(col)
                                "update" -> SpaceOperation.Update(col)
                                else -> SpaceOperation.Delete(col)
                            }
                            resolvedGrants.any { it.matches(target, op) }
                        }
                    }
                }
                else -> false
            }
        }
    }

    private inline fun requireAllowed(allowed: Boolean, prefix: String, needed: () -> String) {
        if (!allowed) {
            val req = runCatching(needed).getOrElse { "$prefix:<unrenderable target>" }
            throw ScopeDeniedException(req)
        }
    }

    override fun equals(other: Any?): Boolean =
        this === other || (other is ScopeSet && rawScopes == other.rawScopes)

    override fun hashCode(): Int = rawScopes.hashCode()
    override fun toString(): String = scopeString()

    companion object {
        fun empty(): ScopeSet = ScopeSet(emptySet(), emptyList(), emptyMap())

        fun parse(value: String): ScopeSet {
            val tokens = ScopeEncoding.splitScopes(value)
            val raw = TreeSet(UTF8_BYTE_ORDER)
            for (token in tokens) {
                if (!ScopeEncoding.isScopeToken(token)) {
                    throw ScopeTokenException()
                }
                raw.add(token)
            }
            return fromRawScopes(raw)
        }

        fun fromScopeString(wire: String): ScopeSet =
            fromRawScopes(TreeSet(UTF8_BYTE_ORDER).apply { addAll(ScopeEncoding.splitScopes(wire)) })

        fun fromRawScopes(raw: Set<String>): ScopeSet {
            val sorted = TreeSet(UTF8_BYTE_ORDER).apply { addAll(raw) }
            val grants = ArrayList<AtProtoScope>()
            val rejected = TreeMap<String, ScopeParseException>(UTF8_BYTE_ORDER)
            for (token in sorted) {
                try {
                    grants.add(AtProtoScope.parse(token))
                } catch (e: ScopeParseException) {
                    rejected[token] = e
                }
            }
            return ScopeSet(sorted, grants, rejected)
        }

        fun fromScopes(scopesInput: Iterable<AtProtoScope>): ScopeSet {
            val typed = TreeMap<String, AtProtoScope>(UTF8_BYTE_ORDER)
            val rejected = TreeMap<String, ScopeParseException>(UTF8_BYTE_ORDER)
            for (scope in scopesInput) {
                val wire = scope.wireScopeString()
                if (scope is AtProtoScope.Unrecognized) {
                    rejected[wire] = ScopeParseException.UnknownPrefix()
                } else {
                    typed.putIfAbsent(wire, scope)
                }
            }
            val raw = TreeSet(UTF8_BYTE_ORDER).apply {
                addAll(typed.keys)
                addAll(rejected.keys)
            }
            return ScopeSet(raw, typed.values.toList(), rejected)
        }

        fun parseStrict(wire: String): ScopeSet {
            val scopes = fromScopeString(wire)
            for (token in ScopeEncoding.splitScopes(wire)) {
                scopes.rejected[token]?.let { throw it }
            }
            return scopes
        }
    }
}

// ---------------------------------------------------------------------------
// Authorization Server Scope Admission & Budget Policy
// ---------------------------------------------------------------------------

data class OAuthScopeBudget(
    val bytesPerScope: Int,
    val scopeCount: Int,
    val bytesPerSet: Int,
) {
    companion object {
        val RAW_INPUT = OAuthScopeBudget(bytesPerScope = 1024, scopeCount = 64, bytesPerSet = 8192)
        val EXPANDED_GRANT = OAuthScopeBudget(bytesPerScope = 1024, scopeCount = 256, bytesPerSet = 32768)
    }
}

sealed class OAuthScopeAdmissionException(
    val oauthErrorCode: String,
    message: String,
    cause: Throwable? = null,
) : Exception(message, cause) {
    class EmptyScopeRequest : OAuthScopeAdmissionException("invalid_request", "scope request is empty")
    class DuplicateScope : OAuthScopeAdmissionException("invalid_request", "scope request contains a duplicate")
    class NotAScopeToken : OAuthScopeAdmissionException("invalid_request", "scope request has a non-RFC 6749 token")
    data class TooManyScopes(val count: Int, val limit: Int) :
        OAuthScopeAdmissionException("invalid_request", "scope request has $count tokens, limit $limit")
    data class RawScopeTooLong(val bytes: Int, val limit: Int) :
        OAuthScopeAdmissionException("invalid_request", "raw scope has $bytes bytes, limit $limit")
    data class RawRequestTooLong(val bytes: Int, val limit: Int) :
        OAuthScopeAdmissionException("invalid_request", "scope request has $bytes bytes, limit $limit")
    class ForbiddenScope :
        OAuthScopeAdmissionException("invalid_scope", "OpenID Connect scopes are incompatible with AT Protocol")
    data class UnparseableScope(val parseError: ScopeParseException) :
        OAuthScopeAdmissionException("invalid_scope", "scope did not parse: ${parseError.message}", parseError)
    class NotRegistered :
        OAuthScopeAdmissionException("invalid_scope", "requested scope is not declared")
    class MissingBaseScope :
        OAuthScopeAdmissionException("invalid_scope", "missing atproto scope")
    data class ExpandedScopeTooLong(val bytes: Int, val limit: Int) :
        OAuthScopeAdmissionException("invalid_request", "expanded scope has $bytes bytes, limit $limit")
    data class ExpandedGrantTooManyScopes(val count: Int, val limit: Int) :
        OAuthScopeAdmissionException("invalid_request", "expanded grant has $count tokens, limit $limit")
    data class ExpandedGrantTooLong(val bytes: Int, val limit: Int) :
        OAuthScopeAdmissionException("invalid_request", "expanded grant has $bytes bytes, limit $limit")
}

enum class OAuthUnknownScopePolicy {
    Reject,
    Ignore,
}

object OAuthScopeTokenizer {
    fun tokenize(raw: String, budget: OAuthScopeBudget = OAuthScopeBudget.RAW_INPUT): ScopeSet {
        val rawByteLen = raw.encodeToByteArray().size
        if (rawByteLen > budget.bytesPerSet) {
            throw OAuthScopeAdmissionException.RawRequestTooLong(rawByteLen, budget.bytesPerSet)
        }
        val tokens = ScopeEncoding.splitScopes(raw)
        if (tokens.isEmpty()) {
            throw OAuthScopeAdmissionException.EmptyScopeRequest()
        }
        if (tokens.size > budget.scopeCount) {
            throw OAuthScopeAdmissionException.TooManyScopes(tokens.size, budget.scopeCount)
        }
        val unique = TreeSet<String>()
        for (token in tokens) {
            if (!unique.add(token)) {
                throw OAuthScopeAdmissionException.DuplicateScope()
            }
            if (!ScopeEncoding.isScopeToken(token)) {
                throw OAuthScopeAdmissionException.NotAScopeToken()
            }
            val tokenBytes = token.encodeToByteArray().size
            if (tokenBytes > budget.bytesPerScope) {
                throw OAuthScopeAdmissionException.RawScopeTooLong(tokenBytes, budget.bytesPerScope)
            }
            if (token == "openid") {
                throw OAuthScopeAdmissionException.ForbiddenScope()
            }
        }
        return ScopeSet.fromRawScopes(unique)
    }
}

object OAuthScopeAdmissionPolicy {
    fun admit(
        requested: ScopeSet,
        declared: ScopeSet,
        unknownPolicy: OAuthUnknownScopePolicy = OAuthUnknownScopePolicy.Reject,
    ): ScopeSet {
        if ("openid" in requested.rawScopes) {
            throw OAuthScopeAdmissionException.ForbiddenScope()
        }
        for ((token, error) in requested.rejected) {
            if (!ScopeEncoding.isScopeToken(token)) {
                throw OAuthScopeAdmissionException.NotAScopeToken()
            }
            if (error !is ScopeParseException.UnknownPrefix || unknownPolicy == OAuthUnknownScopePolicy.Reject) {
                throw OAuthScopeAdmissionException.UnparseableScope(error)
            }
        }
        if (!recognizedAreDeclared(requested, declared)) {
            throw OAuthScopeAdmissionException.NotRegistered()
        }
        if (!requested.includesAtproto()) {
            throw OAuthScopeAdmissionException.MissingBaseScope()
        }
        val kept = requested.rawScopes.filter { it !in requested.rejected.keys }.toSet()
        return ScopeSet.fromRawScopes(kept)
    }

    fun isDeclared(requested: ScopeSet, declared: ScopeSet): Boolean =
        recognizedAreDeclared(requested, declared) &&
            requested.rejected.all { (scope, error) ->
                scope != "openid" &&
                    error is ScopeParseException.UnknownPrefix &&
                    ScopeEncoding.isScopeToken(scope) &&
                    scope in declared.rawScopes
            }

    private fun recognizedAreDeclared(requested: ScopeSet, declared: ScopeSet): Boolean =
        requested.scopes.all { scope ->
            declared.scopes.any { decl -> decl.sameGrant(scope) }
        }

    fun enforceExpandedGrantBudget(
        scopes: ScopeSet,
        budget: OAuthScopeBudget = OAuthScopeBudget.EXPANDED_GRANT,
    ) {
        val count = scopes.rawScopes.size
        if (count > budget.scopeCount) {
            throw OAuthScopeAdmissionException.ExpandedGrantTooManyScopes(count, budget.scopeCount)
        }
        var total = (count - 1).coerceAtLeast(0)
        for (scope in scopes.rawScopes) {
            val len = scope.encodeToByteArray().size
            if (len > budget.bytesPerScope) {
                throw OAuthScopeAdmissionException.ExpandedScopeTooLong(len, budget.bytesPerScope)
            }
            total += len
        }
        if (total > budget.bytesPerSet) {
            throw OAuthScopeAdmissionException.ExpandedGrantTooLong(total, budget.bytesPerSet)
        }
    }
}
