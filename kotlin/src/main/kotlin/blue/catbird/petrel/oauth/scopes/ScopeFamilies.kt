package blue.catbird.petrel.oauth.scopes

import java.util.TreeMap
import java.util.TreeSet

internal val REPO_ACTIONS = listOf("create", "update", "delete")

internal class ParameterDef(
    val key: String,
    val multiple: Boolean,
    val required: Boolean,
    val defaultValues: List<String>,
    val validate: (String) -> Boolean,
) {
    companion object {
        fun required(key: String, multiple: Boolean, validate: (String) -> Boolean) =
            ParameterDef(key, multiple, required = true, defaultValues = emptyList(), validate = validate)

        fun optional(
            key: String,
            multiple: Boolean,
            defaultValues: List<String>,
            validate: (String) -> Boolean,
        ) = ParameterDef(key, multiple, required = false, defaultValues = defaultValues, validate = validate)
    }
}

/**
 * Validated, ordered values in one scope, including schema defaults.
 */
class ScopeParameterValues internal constructor(
    private val slots: TreeMap<String, Slot> = TreeMap(),
) {
    internal data class Slot(val values: List<String>, val stated: Boolean)

    fun single(key: String): String? = multiple(key).firstOrNull()

    fun multiple(key: String): List<String> = slots[key]?.values ?: emptyList()

    fun wasStated(key: String): Boolean = slots[key]?.stated == true

    internal fun set(key: String, values: List<String>, stated: Boolean) {
        slots[key] = Slot(values.toList(), stated)
    }

    internal fun contains(key: String, value: String): Boolean =
        multiple(key).any { it == value }

    internal fun copyOf(): ScopeParameterValues =
        ScopeParameterValues(TreeMap(slots))

    override fun equals(other: Any?): Boolean =
        this === other || (other is ScopeParameterValues && slots == other.slots)

    override fun hashCode(): Int = slots.hashCode()
    override fun toString(): String = slots.toString()
}

internal class ScopeSchema(
    val prefix: String,
    val positional: String,
    val parameters: List<ParameterDef>,
) {
    fun parse(input: String): ScopeParameterValues {
        if (!ScopeStringSyntax.isScopeString(input, prefix)) {
            throw ScopeParseException.PrefixMismatch(prefix)
        }
        val syntax = ScopeStringSyntax.parse(input)
        val named = syntax.parameters.orderedKeys().map { k -> k to syntax.parameters.values(k) }
        return read(syntax.positional, named)
    }

    fun read(positionalValue: String?, parametersInput: Iterable<Pair<String, List<String>>>): ScopeParameterValues {
        val named = LinkedHashMap<String, List<String>>()
        for ((k, vals) in parametersInput) {
            if (parameters.none { it.key == k }) {
                throw ScopeParseException.UnknownParameter(prefix, k)
            }
            named[k] = vals
        }

        val result = ScopeParameterValues()
        for (param in parameters) {
            val key = param.key
            val pos = positionalValue?.takeIf { key == positional }
            val vals = named.remove(key)
            if (vals != null) {
                if (!param.multiple && vals.size != 1) {
                    throw ScopeParseException.RepeatedSingleValue(key)
                }
                if (pos != null) {
                    throw ScopeParseException.PositionalConflict(key)
                }
                if (vals.isEmpty()) {
                    throw ScopeParseException.EmptyMultiValue(key)
                }
                if (!vals.all(param.validate)) {
                    throw ScopeParseException.InvalidParameter(key)
                }
                result.set(key, vals, stated = true)
            } else if (pos != null) {
                if (!param.validate(pos)) {
                    throw ScopeParseException.InvalidPositional(key)
                }
                result.set(key, listOf(pos), stated = true)
            } else if (param.required) {
                throw ScopeParseException.MissingRequiredParameter(key)
            } else if (param.defaultValues.isNotEmpty()) {
                result.set(key, param.defaultValues, stated = false)
            }
        }
        if (prefix == "rpc" && result.single("aud") == "*" && result.contains("lxm", "*")) {
            throw ScopeParseException.ForbiddenCombination(prefix)
        }
        return result
    }

    fun build(params: List<Pair<String, List<String>>>): ScopeParameterValues =
        read(null, params.filter { it.second.isNotEmpty() })

    fun format(values: ScopeParameterValues, wire: Boolean): String {
        var posOut: String? = null
        val bag = ScopeParameterBag()
        for (param in parameters) {
            val raw = values.multiple(param.key)
            val normalized = normalize(param.key, raw)
            if (!param.required && normalized.toSortedSet() == param.defaultValues.toSortedSet()) {
                continue
            }
            if (param.key == positional && normalized.size == 1) {
                posOut = normalized[0]
            } else {
                val seen = LinkedHashSet<String>()
                for (v in normalized) {
                    if (seen.add(v)) {
                        bag.append(param.key, v)
                    }
                }
            }
        }
        val syntax = ScopeStringSyntax(prefix, posOut, bag)
        return if (wire) syntax.wireString() else syntax.canonicalString()
    }

    fun needed(params: List<Pair<String, String>>): String {
        val values = ScopeParameterValues()
        for ((k, v) in params) {
            values.set(k, listOf(v), stated = true)
        }
        return format(values, wire = true)
    }

    fun meaning(values: ScopeParameterValues): Map<String, Set<String>> {
        val out = TreeMap<String, Set<String>>()
        for (param in parameters) {
            val key = param.key
            val raw = values.multiple(key)
            val normalized = when {
                prefix == "account" && key == "action" && values.contains(key, "manage") ->
                    listOf("manage")
                prefix == "space" && key == "action" && values.contains(key, "read") ->
                    normalize(key, raw).filter { it != "read_self" }
                else -> normalize(key, raw)
            }
            out[key] = TreeSet(normalized)
        }
        return out
    }

    private fun normalize(key: String, raw: List<String>): List<String> = when {
        key == "collection" || key == "lxm" -> {
            if (raw.any { it == "*" }) listOf("*") else TreeSet(raw).toList()
        }
        key == "action" && prefix == "repo" -> {
            REPO_ACTIONS.filter { act -> raw.any { it == act } }
        }
        key == "action" && prefix == "space" -> {
            SPACE_ACTIONS.filter { act -> raw.any { it == act } }
        }
        key == "manage" && prefix == "space" -> {
            SPACE_MANAGE_OPS.filter { op -> raw.any { it == op } }
        }
        key == "accept" -> ScopeMediaTypes.normalizeAccept(raw)
        else -> raw.toList()
    }
}

/**
 * MIME media-type and blob `accept` pattern validators.
 */
object ScopeMediaTypes {
    private fun isMimeToken(part: String): Boolean {
        val bytes = part.encodeToByteArray()
        if (bytes.isEmpty() || bytes.size > 127) return false
        val first = bytes[0].toInt() and 0xFF
        if (!isAsciiAlnum(first)) return false
        return bytes.all {
            val u = it.toInt() and 0xFF
            isAsciiAlnum(u) || "!#$&^_.+-".indexOf(u.toChar()) >= 0
        }
    }

    private fun isAsciiAlnum(b: Int): Boolean =
        (b in 'A'.code..'Z'.code) || (b in 'a'.code..'z'.code) || (b in '0'.code..'9'.code)

    internal fun mediaParts(value: String): Pair<String, String>? {
        val slash = value.indexOf('/')
        if (slash <= 0 || slash == value.lastIndex) return null
        val kind = value.substring(0, slash)
        val sub = value.substring(slash + 1)
        if (sub.contains('/')) return null
        return if (isMimeToken(kind) && (sub == "*" || isMimeToken(sub))) kind to sub else null
    }

    fun isMime(value: String): Boolean =
        mediaParts(value)?.let { (_, sub) -> sub != "*" } == true

    fun isAccept(value: String): Boolean =
        value == "*/*" || mediaParts(value) != null

    internal fun acceptCovers(grant: String, need: String): Boolean {
        if (grant == "*/*" || grant.equals(need, ignoreCase = true)) return true
        if (!grant.endsWith("/*")) return false
        val grantKind = grant.substring(0, grant.length - 2)
        val (needKind, _) = mediaParts(need) ?: return false
        return grantKind.equals(needKind, ignoreCase = true)
    }

    internal fun normalizeAccept(raw: List<String>): List<String> {
        if (raw.any { it == "*/*" }) return listOf("*/*")
        val folded = raw.map { it.lowercase() }
        val wildcards = folded.mapNotNull {
            if (it.endsWith("/*")) it.substring(0, it.length - 2) else null
        }.toSet()
        return folded.filter { v ->
            val parts = mediaParts(v)
            if (parts != null && parts.second != "*") {
                parts.first !in wildcards
            } else {
                true
            }
        }.sorted()
    }
}

internal object ScopeSchemas {
    fun isRepoAction(v: String): Boolean = v in REPO_ACTIONS
    fun isAccountAction(v: String): Boolean = v == "read" || v == "manage"
    fun isAccountAttr(v: String): Boolean = v == "email" || v == "repo" || v == "status"
    fun isIdentityAttr(v: String): Boolean = v == "handle" || v == "*"
    fun nsidOrAny(v: String): Boolean = v == "*" || ScopeIdentifiers.isNsid(v)
    fun audienceOrAny(v: String): Boolean = v == "*" || ScopeIdentifiers.isAtprotoDidRefAbsolute(v)

    val REPO = ScopeSchema(
        prefix = "repo",
        positional = "collection",
        parameters = listOf(
            ParameterDef.required("collection", multiple = true, validate = ::nsidOrAny),
            ParameterDef.optional("action", multiple = true, defaultValues = REPO_ACTIONS, validate = ::isRepoAction),
        ),
    )

    val RPC = ScopeSchema(
        prefix = "rpc",
        positional = "lxm",
        parameters = listOf(
            ParameterDef.required("lxm", multiple = true, validate = ::nsidOrAny),
            ParameterDef.required("aud", multiple = false, validate = ::audienceOrAny),
        ),
    )

    val ACCOUNT = ScopeSchema(
        prefix = "account",
        positional = "attr",
        parameters = listOf(
            ParameterDef.required("attr", multiple = false, validate = ::isAccountAttr),
            ParameterDef.optional("action", multiple = true, defaultValues = listOf("read"), validate = ::isAccountAction),
        ),
    )

    val BLOB = ScopeSchema(
        prefix = "blob",
        positional = "accept",
        parameters = listOf(
            ParameterDef.required("accept", multiple = true, validate = ScopeMediaTypes::isAccept),
        ),
    )

    val IDENTITY = ScopeSchema(
        prefix = "identity",
        positional = "attr",
        parameters = listOf(
            ParameterDef.required("attr", multiple = false, validate = ::isIdentityAttr),
        ),
    )

    val INCLUDE = ScopeSchema(
        prefix = "include",
        positional = "nsid",
        parameters = listOf(
            ParameterDef.required("nsid", multiple = false, validate = ScopeIdentifiers::isNsid),
            ParameterDef.optional("aud", multiple = false, defaultValues = emptyList(), validate = ScopeIdentifiers::isAtprotoDidRefAbsolute),
        ),
    )
}

/**
 * Grants write actions on repository collections (`repo:<collection>?action=...`).
 */
@ConsistentCopyVisibility
data class RepoPermission internal constructor(val parameters: ScopeParameterValues) {
    fun canonicalScopeString(): String = ScopeSchemas.REPO.format(parameters, wire = false)
    fun wireScopeString(): String = ScopeSchemas.REPO.format(parameters, wire = true)
    internal fun sameGrant(other: RepoPermission): Boolean =
        ScopeSchemas.REPO.meaning(parameters) == ScopeSchemas.REPO.meaning(other.parameters)

    fun matches(collection: String, action: String): Boolean =
        parameters.contains("action", action) &&
            (parameters.contains("collection", "*") || parameters.contains("collection", collection))

    companion object {
        fun parse(value: String): RepoPermission = RepoPermission(ScopeSchemas.REPO.parse(value))

        fun of(collections: List<String>, actions: List<String> = emptyList()): RepoPermission =
            RepoPermission(ScopeSchemas.REPO.build(listOf("collection" to collections, "action" to actions)))

        fun scopeNeeded(collection: String, action: String): String {
            if (!ScopeSchemas.isRepoAction(action)) {
                throw ScopeParseException.InvalidParameter("action")
            }
            return ScopeSchemas.REPO.needed(listOf("collection" to collection, "action" to action))
        }

        fun grantingScope(collection: String, action: String): String {
            val scope = scopeNeeded(collection, action)
            val perm = parse(scope)
            if (!perm.matches(collection, action)) {
                throw ScopeParseException.ForbiddenCombination("repo")
            }
            return scope
        }

        internal fun fromLexicon(fields: Map<String, List<String>>): RepoPermission =
            RepoPermission(ScopeSchemas.REPO.read(null, fields.entries.map { it.key to it.value }))
    }
}

/**
 * Grants access to RPC methods constrained by service audience (`rpc:<lxm>?aud=<aud>`).
 * Explicitly rejects wildcard combinations `rpc:*?aud=*`.
 */
@ConsistentCopyVisibility
data class RpcPermission internal constructor(val parameters: ScopeParameterValues) {
    fun canonicalScopeString(): String = ScopeSchemas.RPC.format(parameters, wire = false)
    fun wireScopeString(): String = ScopeSchemas.RPC.format(parameters, wire = true)
    internal fun sameGrant(other: RpcPermission): Boolean =
        ScopeSchemas.RPC.meaning(parameters) == ScopeSchemas.RPC.meaning(other.parameters)

    fun matches(lxm: String, aud: String): Boolean =
        (parameters.single("aud") == "*" || parameters.single("aud") == aud) &&
            (parameters.contains("lxm", "*") || parameters.contains("lxm", lxm))

    companion object {
        fun parse(value: String): RpcPermission = RpcPermission(ScopeSchemas.RPC.parse(value))

        fun of(methods: List<String>, aud: String): RpcPermission =
            RpcPermission(ScopeSchemas.RPC.build(listOf("lxm" to methods, "aud" to listOf(aud))))

        fun scopeNeeded(lxm: String, aud: String): String =
            ScopeSchemas.RPC.needed(listOf("lxm" to lxm, "aud" to aud))

        fun grantingScope(lxm: String, aud: String): String {
            val scope = scopeNeeded(lxm, aud)
            val perm = parse(scope)
            if (!perm.matches(lxm, aud)) {
                throw ScopeParseException.ForbiddenCombination("rpc")
            }
            return scope
        }

        internal fun fromLexicon(fields: Map<String, List<String>>): RpcPermission =
            RpcPermission(ScopeSchemas.RPC.read(null, fields.entries.map { it.key to it.value }))
    }
}

/**
 * Grants access to account attributes (`account:<attr>?action=...`).
 */
@ConsistentCopyVisibility
data class AccountPermission internal constructor(val parameters: ScopeParameterValues) {
    fun canonicalScopeString(): String = ScopeSchemas.ACCOUNT.format(parameters, wire = false)
    fun wireScopeString(): String = ScopeSchemas.ACCOUNT.format(parameters, wire = true)
    internal fun sameGrant(other: AccountPermission): Boolean =
        ScopeSchemas.ACCOUNT.meaning(parameters) == ScopeSchemas.ACCOUNT.meaning(other.parameters)

    fun matches(attr: String, action: String): Boolean =
        ScopeSchemas.isAccountAction(action) &&
            parameters.single("attr") == attr &&
            (parameters.contains("action", action) || parameters.contains("action", "manage"))

    companion object {
        fun parse(value: String): AccountPermission = AccountPermission(ScopeSchemas.ACCOUNT.parse(value))

        fun of(attr: String, action: String): AccountPermission = withActions(attr, listOf(action))

        fun withActions(attr: String, actions: List<String>): AccountPermission =
            AccountPermission(ScopeSchemas.ACCOUNT.build(listOf("attr" to listOf(attr), "action" to actions)))

        fun scopeNeeded(attr: String, action: String): String =
            ScopeSchemas.ACCOUNT.needed(listOf("attr" to attr, "action" to action))

        fun grantingScope(attr: String, action: String): String {
            val scope = scopeNeeded(attr, action)
            val perm = parse(scope)
            if (!perm.matches(attr, action)) {
                throw ScopeParseException.ForbiddenCombination("account")
            }
            return scope
        }
    }
}

/**
 * Grants blob uploads by MIME media type (`blob:<accept>`).
 */
@ConsistentCopyVisibility
data class BlobPermission internal constructor(val parameters: ScopeParameterValues) {
    fun canonicalScopeString(): String = ScopeSchemas.BLOB.format(parameters, wire = false)
    fun wireScopeString(): String = ScopeSchemas.BLOB.format(parameters, wire = true)
    internal fun sameGrant(other: BlobPermission): Boolean =
        ScopeSchemas.BLOB.meaning(parameters) == ScopeSchemas.BLOB.meaning(other.parameters)

    fun matches(mime: String): Boolean =
        ScopeMediaTypes.isMime(mime) &&
            parameters.multiple("accept").any { grant -> ScopeMediaTypes.acceptCovers(grant, mime) }

    companion object {
        fun parse(value: String): BlobPermission = BlobPermission(ScopeSchemas.BLOB.parse(value))

        fun of(patterns: List<String>): BlobPermission =
            BlobPermission(ScopeSchemas.BLOB.build(listOf("accept" to patterns)))

        fun scopeNeeded(mime: String): String =
            ScopeSchemas.BLOB.needed(listOf("accept" to mime))

        fun grantingScope(mime: String): String {
            val scope = scopeNeeded(mime)
            val perm = parse(scope)
            if (!perm.matches(mime)) {
                throw ScopeParseException.ForbiddenCombination("blob")
            }
            return scope
        }
    }
}

/**
 * Grants access to identity attributes (`identity:<attr>`).
 */
@ConsistentCopyVisibility
data class IdentityPermission internal constructor(val parameters: ScopeParameterValues) {
    fun canonicalScopeString(): String = ScopeSchemas.IDENTITY.format(parameters, wire = false)
    fun wireScopeString(): String = ScopeSchemas.IDENTITY.format(parameters, wire = true)
    internal fun sameGrant(other: IdentityPermission): Boolean =
        ScopeSchemas.IDENTITY.meaning(parameters) == ScopeSchemas.IDENTITY.meaning(other.parameters)

    fun matches(attr: String): Boolean =
        ScopeSchemas.isIdentityAttr(attr) &&
            (parameters.single("attr") == "*" || parameters.single("attr") == attr)

    companion object {
        fun parse(value: String): IdentityPermission = IdentityPermission(ScopeSchemas.IDENTITY.parse(value))

        fun of(attr: String): IdentityPermission =
            IdentityPermission(ScopeSchemas.IDENTITY.build(listOf("attr" to listOf(attr))))

        fun scopeNeeded(attr: String): String =
            ScopeSchemas.IDENTITY.needed(listOf("attr" to attr))

        fun grantingScope(attr: String): String {
            val scope = scopeNeeded(attr)
            val perm = parse(scope)
            if (!perm.matches(attr)) {
                throw ScopeParseException.ForbiddenCombination("identity")
            }
            return scope
        }
    }
}

/**
 * Refers to an external Lexicon permission set (`include:<nsid>?aud=...`).
 */
@ConsistentCopyVisibility
data class IncludeScope internal constructor(val parameters: ScopeParameterValues) {
    fun canonicalScopeString(): String = ScopeSchemas.INCLUDE.format(parameters, wire = false)
    fun wireScopeString(): String = ScopeSchemas.INCLUDE.format(parameters, wire = true)
    internal fun sameGrant(other: IncludeScope): Boolean =
        ScopeSchemas.INCLUDE.meaning(parameters) == ScopeSchemas.INCLUDE.meaning(other.parameters)

    fun isParentAuthorityOf(child: String): Boolean {
        val nsid = parameters.single("nsid") ?: return false
        return isParentAuthorityOf(nsid, child)
    }

    fun expand(set: LexiconPermissionSet): List<IncludedPermission> =
        IncludeScopeExpander.expand(this, set)

    fun expandToScopeStrings(set: LexiconPermissionSet): List<String> =
        expand(set).map { it.scopeString() }

    fun expansion(set: LexiconPermissionSet): ScopeExpansion =
        IncludeScopeExpander.expansion(this, set)

    companion object {
        fun parse(value: String): IncludeScope = IncludeScope(ScopeSchemas.INCLUDE.parse(value))

        fun of(nsid: String, aud: String? = null): IncludeScope =
            IncludeScope(
                ScopeSchemas.INCLUDE.build(
                    listOf("nsid" to listOf(nsid), "aud" to listOfNotNull(aud)),
                ),
            )
    }
}

/**
 * Recognized AT Protocol OAuth scope or an uninterpreted opaque wire token.
 */
sealed class AtProtoScope {
    data object Atproto : AtProtoScope()
    data object TransitionGeneric : AtProtoScope()
    data object TransitionEmail : AtProtoScope()
    data object TransitionChatBsky : AtProtoScope()
    data class Repo(val permission: RepoPermission) : AtProtoScope()
    data class Rpc(val permission: RpcPermission) : AtProtoScope()
    data class Blob(val permission: BlobPermission) : AtProtoScope()
    data class Account(val permission: AccountPermission) : AtProtoScope()
    data class Identity(val permission: IdentityPermission) : AtProtoScope()
    data class Include(val permission: IncludeScope) : AtProtoScope()
    data class Space(val permission: SpacePermission) : AtProtoScope()
    data class Unrecognized(val raw: String) : AtProtoScope()

    fun canonicalScopeString(): String = format(wire = false)

    fun wireScopeString(): String {
        val canonical = format(wire = false)
        val reparsed = runCatching { parseOrUnrecognized(canonical) }.getOrNull()
        return if (reparsed != null && sameGrant(reparsed)) {
            canonical
        } else {
            format(wire = true)
        }
    }

    private fun format(wire: Boolean): String = when (this) {
        is Atproto -> "atproto"
        is TransitionGeneric -> "transition:generic"
        is TransitionEmail -> "transition:email"
        is TransitionChatBsky -> "transition:chat.bsky"
        is Repo -> ScopeSchemas.REPO.format(permission.parameters, wire)
        is Rpc -> ScopeSchemas.RPC.format(permission.parameters, wire)
        is Blob -> ScopeSchemas.BLOB.format(permission.parameters, wire)
        is Account -> ScopeSchemas.ACCOUNT.format(permission.parameters, wire)
        is Identity -> ScopeSchemas.IDENTITY.format(permission.parameters, wire)
        is Include -> ScopeSchemas.INCLUDE.format(permission.parameters, wire)
        is Space -> permission.formatScope(wire)
        is Unrecognized -> {
            if (!ScopeEncoding.isScopeToken(raw)) {
                throw ScopeParseException.NotAScopeToken()
            }
            val parsedKnown = runCatching { parse(raw) }
            if (parsedKnown.isSuccess || parsedKnown.exceptionOrNull() !is ScopeParseException.UnknownPrefix) {
                throw ScopeParseException.ForbiddenCombination("opaque")
            }
            raw
        }
    }

    internal fun sameGrant(other: AtProtoScope): Boolean = when {
        this is Repo && other is Repo -> permission.sameGrant(other.permission)
        this is Rpc && other is Rpc -> permission.sameGrant(other.permission)
        this is Blob && other is Blob -> permission.sameGrant(other.permission)
        this is Account && other is Account -> permission.sameGrant(other.permission)
        this is Identity && other is Identity -> permission.sameGrant(other.permission)
        this is Include && other is Include -> permission.sameGrant(other.permission)
        this is Space && other is Space -> permission.sameGrant(other.permission)
        else -> this == other
    }

    companion object {
        fun parse(value: String): AtProtoScope {
            when (value) {
                "atproto" -> return Atproto
                "transition:generic" -> return TransitionGeneric
                "transition:email" -> return TransitionEmail
                "transition:chat.bsky" -> return TransitionChatBsky
            }
            val splitIdx = value.indexOfFirst { it == ':' || it == '?' }
            val prefix = if (splitIdx >= 0) value.substring(0, splitIdx) else value
            return when (prefix) {
                "repo" -> Repo(RepoPermission.parse(value))
                "rpc" -> Rpc(RpcPermission.parse(value))
                "blob" -> Blob(BlobPermission.parse(value))
                "account" -> Account(AccountPermission.parse(value))
                "identity" -> Identity(IdentityPermission.parse(value))
                "include" -> Include(IncludeScope.parse(value))
                "space" -> Space(SpacePermission.parse(value))
                else -> throw ScopeParseException.UnknownPrefix()
            }
        }

        fun parseOrUnrecognized(value: String): AtProtoScope =
            try {
                parse(value)
            } catch (e: ScopeParseException.UnknownPrefix) {
                if (ScopeEncoding.isScopeToken(value)) {
                    Unrecognized(value)
                } else {
                    throw e
                }
            }
    }
}
