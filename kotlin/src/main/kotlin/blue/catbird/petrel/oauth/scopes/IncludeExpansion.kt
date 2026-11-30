package blue.catbird.petrel.oauth.scopes

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull

/**
 * Decoded Lexicon permission entry inside a `permission-set` document.
 */
data class LexiconPermission(
    val kind: String,
    val resource: String,
    val fields: Map<String, JsonElement> = emptyMap(),
) {
    companion object {
        fun fromJsonObject(obj: JsonObject): LexiconPermission {
            val kind = (obj["type"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw IllegalArgumentException("LexiconPermission missing string 'type'")
            val resource = (obj["resource"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw IllegalArgumentException("LexiconPermission missing string 'resource'")
            val rest = LinkedHashMap<String, JsonElement>()
            for ((k, v) in obj) {
                if (k != "type" && k != "resource") {
                    rest[k] = v
                }
            }
            return LexiconPermission(kind = kind, resource = resource, fields = rest)
        }
    }
}

/**
 * The `main` definition of a Lexicon `permission-set`.
 */
data class LexiconPermissionSet(
    val kind: String,
    val permissions: List<LexiconPermission>,
    val title: String? = null,
    val detail: String? = null,
    val titleLang: Map<String, String> = emptyMap(),
    val detailLang: Map<String, String> = emptyMap(),
) {
    fun localizedTitle(languages: List<String>): String? =
        localized(titleLang, languages) ?: title

    fun localizedDetail(languages: List<String>): String? =
        localized(detailLang, languages) ?: detail

    private fun localized(values: Map<String, String>, languages: List<String>): String? {
        fun find(tag: String): String? =
            values.entries.firstOrNull { it.key.equals(tag, ignoreCase = true) }?.value

        for (tag in languages) {
            find(tag)?.let { return it }
            val dash = tag.indexOf('-')
            if (dash > 0) {
                find(tag.substring(0, dash))?.let { return it }
            }
        }
        return null
    }

    companion object {
        fun fromJsonObject(obj: JsonObject): LexiconPermissionSet {
            val kind = (obj["type"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw IllegalArgumentException("LexiconPermissionSet missing string 'type'")
            val permsArr = obj["permissions"] as? JsonArray
                ?: throw IllegalArgumentException("LexiconPermissionSet missing 'permissions' array")
            val perms = permsArr.map { elem ->
                LexiconPermission.fromJsonObject(
                    elem as? JsonObject ?: throw IllegalArgumentException("permission entry must be an object"),
                )
            }
            val title = (obj["title"] as? JsonPrimitive)?.takeIf { it.isString }?.content
            val detail = (obj["detail"] as? JsonPrimitive)?.takeIf { it.isString }?.content
            val titleLang = decodeDisplayMap(obj["title:lang"])
            val detailLang = decodeDisplayMap(obj["detail:lang"])
            return LexiconPermissionSet(
                kind = kind,
                permissions = perms,
                title = title,
                detail = detail,
                titleLang = titleLang,
                detailLang = detailLang,
            )
        }

        private fun decodeDisplayMap(elem: JsonElement?): Map<String, String> {
            val mapObj = elem as? JsonObject ?: return emptyMap()
            val out = LinkedHashMap<String, String>()
            for ((k, v) in mapObj) {
                val prim = v as? JsonPrimitive ?: return emptyMap()
                if (!prim.isString) return emptyMap()
                out[k] = prim.content
            }
            return out
        }
    }
}

sealed class IncludedPermission {
    data class Repo(val permission: RepoPermission) : IncludedPermission()
    data class Rpc(val permission: RpcPermission) : IncludedPermission()
    data class Space(val permission: SpacePermission) : IncludedPermission()

    fun canonicalScopeString(): String = when (this) {
        is Repo -> permission.canonicalScopeString()
        is Rpc -> permission.canonicalScopeString()
        is Space -> permission.canonicalScopeString()
    }

    fun scopeString(): String = when (this) {
        is Repo -> permission.wireScopeString()
        is Rpc -> permission.wireScopeString()
        is Space -> permission.wireScopeString()
    }

    internal fun targets(): List<String> = when (this) {
        is Repo -> permission.parameters.multiple("collection")
        is Rpc -> permission.parameters.multiple("lxm")
        is Space -> permission.parameters.multiple("spaceType")
    }
}

enum class ExpansionRejectionReason {
    NotAllowedInPermissionSet,
    InvalidPermission,
    OutsideNamespaceAuthority,
}

data class ExpansionRejection(
    val index: Int,
    val permission: LexiconPermission,
    val reason: ExpansionRejectionReason,
)

data class ScopeExpansion(
    val permissions: List<IncludedPermission>,
    val rejections: List<ExpansionRejection>,
)

fun isParentAuthorityOf(nsid: String, child: String): Boolean {
    if (!ScopeIdentifiers.isNsid(nsid) || !ScopeIdentifiers.isNsid(child)) return false
    val lastDot = nsid.lastIndexOf('.')
    if (lastDot <= 0) return false
    val parent = nsid.substring(0, lastDot)
    return child.startsWith("$parent.") && child.length > parent.length + 1
}

internal object IncludeScopeExpander {
    fun expand(include: IncludeScope, set: LexiconPermissionSet): List<IncludedPermission> {
        if (set.kind != "permission-set") return emptyList()
        return set.permissions.mapNotNull { expandEntry(include, it).first }
    }

    fun expansion(include: IncludeScope, set: LexiconPermissionSet): ScopeExpansion {
        val perms = ArrayList<IncludedPermission>()
        val rejections = ArrayList<ExpansionRejection>()
        if (set.kind != "permission-set") {
            for ((index, entry) in set.permissions.withIndex()) {
                rejections.add(ExpansionRejection(index, entry, ExpansionRejectionReason.InvalidPermission))
            }
            return ScopeExpansion(perms, rejections)
        }
        for ((index, entry) in set.permissions.withIndex()) {
            val (ok, err) = expandEntry(include, entry)
            if (ok != null) {
                perms.add(ok)
            } else if (err != null) {
                rejections.add(ExpansionRejection(index, entry, err))
            }
        }
        return ScopeExpansion(perms, rejections)
    }

    private fun expandEntry(
        include: IncludeScope,
        entry: LexiconPermission,
    ): Pair<IncludedPermission?, ExpansionRejectionReason?> {
        if (entry.kind != "permission") {
            return null to ExpansionRejectionReason.InvalidPermission
        }
        val permission: IncludedPermission = when (entry.resource) {
            "repo" -> {
                val params = LinkedHashMap<String, List<String>>()
                for ((k, v) in entry.fields) {
                    val arr = jsonStringArray(v) ?: return null to ExpansionRejectionReason.InvalidPermission
                    params[k] = arr
                }
                val repoPerm = runCatching { RepoPermission.fromLexicon(params) }.getOrNull()
                    ?: return null to ExpansionRejectionReason.InvalidPermission
                IncludedPermission.Repo(repoPerm)
            }
            "rpc" -> {
                val audElem = entry.fields["aud"]
                if (audElem != null && jsonString(audElem) != "*") {
                    return null to ExpansionRejectionReason.NotAllowedInPermissionSet
                }
                val rpcPerm = expandRpc(include, entry)
                    ?: return null to ExpansionRejectionReason.InvalidPermission
                IncludedPermission.Rpc(rpcPerm)
            }
            "space" -> {
                val spacePerm = expandSpace(entry)
                    ?: return null to ExpansionRejectionReason.InvalidPermission
                IncludedPermission.Space(spacePerm)
            }
            else -> return null to ExpansionRejectionReason.NotAllowedInPermissionSet
        }

        if (permission.targets().any { !include.isParentAuthorityOf(it) }) {
            return null to ExpansionRejectionReason.OutsideNamespaceAuthority
        }
        return permission to null
    }

    private fun expandRpc(include: IncludeScope, entry: LexiconPermission): RpcPermission? {
        val named = LinkedHashMap<String, List<String>>()
        val audElem = entry.fields["aud"]
        val inheritElem = entry.fields["inheritAud"]
        if (audElem != null && inheritElem == null && jsonString(audElem) == "*") {
            named["aud"] = listOf("*")
        } else if (audElem == null && inheritElem != null && jsonTrue(inheritElem)) {
            val inherited = include.parameters.single("aud") ?: return null
            named["aud"] = listOf(inherited)
        } else {
            return null
        }

        for ((k, v) in entry.fields) {
            if (k != "aud" && k != "inheritAud") {
                val arr = jsonStringArray(v) ?: return null
                named[k] = arr
            }
        }
        return runCatching { RpcPermission.fromLexicon(named) }.getOrNull()
    }

    private fun expandSpace(entry: LexiconPermission): SpacePermission? {
        val named = LinkedHashMap<String, List<String>>()
        for ((k, v) in entry.fields) {
            val vals = when (k) {
                "spaceType", "authority", "skey" -> listOf(jsonString(v) ?: return null)
                "collection", "action", "manage" -> jsonStringArray(v) ?: return null
                else -> return null
            }
            named[k] = vals
        }
        return runCatching { SpacePermission.fromLexicon(named) }.getOrNull()
    }

    private fun jsonString(elem: JsonElement?): String? =
        (elem as? JsonPrimitive)?.takeIf { it.isString }?.content

    private fun jsonTrue(elem: JsonElement?): Boolean =
        (elem as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull == true

    private fun jsonStringArray(elem: JsonElement): List<String>? {
        val arr = elem as? JsonArray ?: return null
        val out = ArrayList<String>(arr.size)
        for (item in arr) {
            val s = jsonString(item) ?: return null
            out.add(s)
        }
        return out
    }
}
