package blue.catbird.petrel.oauth.scopes

val SPACE_ACTIONS: List<String> = listOf("read_self", "read", "create", "update", "delete")
val SPACE_DEFAULT_ACTIONS: List<String> = listOf("read", "create", "update", "delete")
val SPACE_MANAGE_OPS: List<String> = listOf("create", "update", "delete")

fun isSpaceAction(value: String): Boolean = value in SPACE_ACTIONS
fun isSpaceManageOp(value: String): Boolean = value in SPACE_MANAGE_OPS
fun isSpaceTypeParam(value: String): Boolean = value == "*" || ScopeIdentifiers.isNsid(value)
fun isSpaceAuthorityParam(value: String): Boolean = value == "*" || value == "self" || ScopeIdentifiers.isDid(value)
fun isSpaceKeyParam(value: String): Boolean = value == "*" || ScopeIdentifiers.isRecordKey(value)
fun isSpaceCollectionParam(value: String): Boolean = value == "*" || ScopeIdentifiers.isNsid(value)

internal val SPACE_SCHEMA = ScopeSchema(
    prefix = "space",
    positional = "spaceType",
    parameters = listOf(
        ParameterDef.required("spaceType", multiple = false, validate = ::isSpaceTypeParam),
        ParameterDef.optional("authority", multiple = false, defaultValues = listOf("self"), validate = ::isSpaceAuthorityParam),
        ParameterDef.optional("skey", multiple = false, defaultValues = listOf("*"), validate = ::isSpaceKeyParam),
        ParameterDef.optional("collection", multiple = true, defaultValues = emptyList(), validate = ::isSpaceCollectionParam),
        ParameterDef.optional("action", multiple = true, defaultValues = SPACE_DEFAULT_ACTIONS, validate = ::isSpaceAction),
        ParameterDef.optional("manage", multiple = true, defaultValues = emptyList(), validate = ::isSpaceManageOp),
    ),
)

enum class SpaceAction(val wireName: String) {
    ReadSelf("read_self"),
    Read("read"),
    Create("create"),
    Update("update"),
    Delete("delete");

    companion object {
        fun parse(value: String): SpaceAction? = entries.firstOrNull { it.wireName == value }
    }
}

enum class SpaceManageOp(val wireName: String) {
    Create("create"),
    Update("update"),
    Delete("delete");

    companion object {
        fun parse(value: String): SpaceManageOp? = entries.firstOrNull { it.wireName == value }
    }
}

data class SpaceTarget(
    val spaceType: String,
    val authority: String,
    val skey: String,
) {
    val isValid: Boolean
        get() = isSpaceTypeParam(spaceType) &&
            isSpaceAuthorityParam(authority) &&
            isSpaceKeyParam(skey)

    companion object {
        fun parseSpaceRef(uri: String): SpaceTarget? {
            if (!uri.startsWith("at:space/")) return null
            val rest = uri.substring("at:space/".length)
            if (rest.contains('?') || rest.contains('#')) return null
            val parts = rest.split('/')
            if (parts.size != 3) return null
            val (authority, spaceType, skey) = parts
            if (!ScopeIdentifiers.isDid(authority) ||
                !ScopeIdentifiers.isNsid(spaceType) ||
                !ScopeIdentifiers.isRecordKey(skey)
            ) {
                return null
            }
            return SpaceTarget(spaceType = spaceType, authority = authority, skey = skey)
        }
    }
}

sealed class SpaceOperation {
    data object Read : SpaceOperation()
    data object ReadSelf : SpaceOperation()
    data class Create(val collection: String) : SpaceOperation()
    data class Update(val collection: String) : SpaceOperation()
    data class Delete(val collection: String) : SpaceOperation()
    data class Manage(val op: SpaceManageOp) : SpaceOperation()
}

/**
 * Grants record and/or administrative access to ATProto Spaces (`space:<spaceType>?...`).
 */
@ConsistentCopyVisibility
data class SpacePermission internal constructor(val parameters: ScopeParameterValues) {
    val spaceType: String get() = parameters.single("spaceType") ?: ""
    val authority: String get() = parameters.single("authority") ?: "self"
    val skey: String get() = parameters.single("skey") ?: "*"
    val collections: List<String> get() = parameters.multiple("collection")
    val actions: List<String> get() = parameters.multiple("action")
    val manage: List<String> get() = parameters.multiple("manage")
    val hasCollections: Boolean get() = collections.isNotEmpty()
    val hasManage: Boolean get() = manage.isNotEmpty()
    val isSelfAuthority: Boolean get() = authority == "self"

    /**
     * Splits a combined `space:` scope that names both `collection` and `manage` into separate
     * record-access and space-management permissions, matching `group-host`'s `separate_management`.
     * Scopes that name only one (or neither) are returned unchanged as a single-element list.
     */
    fun separateManagement(): List<SpacePermission> {
        if (!hasManage || !hasCollections) return listOf(this)
        val recordsParams = parameters.copyOf()
        recordsParams.set("manage", emptyList(), stated = false)
        val manageParams = parameters.copyOf()
        manageParams.set("collection", emptyList(), stated = false)
        return listOf(SpacePermission(recordsParams), SpacePermission(manageParams))
    }

    fun withDefaultCollections(defaultCollections: List<String>): SpacePermission {
        if (!defaultCollections.all(::isSpaceCollectionParam)) {
            throw ScopeParseException.InvalidParameter("collection")
        }
        if (hasCollections || defaultCollections.isEmpty()) return this
        val copy = parameters.copyOf()
        copy.set("collection", defaultCollections, stated = false)
        return SpacePermission(copy)
    }

    fun withResolvedAuthority(userDid: String): SpacePermission {
        if (!ScopeIdentifiers.isDid(userDid)) {
            throw ScopeParseException.InvalidParameter("authority")
        }
        if (!isSelfAuthority) return this
        val copy = parameters.copyOf()
        copy.set("authority", listOf(userDid), stated = true)
        return SpacePermission(copy)
    }

    fun canonicalScopeString(): String = SPACE_SCHEMA.format(parameters, wire = false)
    fun wireScopeString(): String = SPACE_SCHEMA.format(parameters, wire = true)
    internal fun formatScope(wire: Boolean): String = SPACE_SCHEMA.format(parameters, wire = wire)
    internal fun sameGrant(other: SpacePermission): Boolean =
        SPACE_SCHEMA.meaning(parameters) == SPACE_SCHEMA.meaning(other.parameters)

    internal fun matchesTarget(target: SpaceTarget): Boolean =
        target.isValid &&
            (spaceType == "*" || spaceType == target.spaceType) &&
            (authority == "*" || authority == target.authority) &&
            (skey == "*" || skey == target.skey)

    fun matches(target: SpaceTarget, operation: SpaceOperation): Boolean {
        if (!matchesTarget(target)) return false
        return when (operation) {
            is SpaceOperation.Manage -> parameters.contains("manage", operation.op.wireName)
            is SpaceOperation.Read -> parameters.contains("action", "read")
            is SpaceOperation.ReadSelf ->
                parameters.contains("action", "read") || parameters.contains("action", "read_self")
            is SpaceOperation.Create -> matchesWrite("create", operation.collection)
            is SpaceOperation.Update -> matchesWrite("update", operation.collection)
            is SpaceOperation.Delete -> matchesWrite("delete", operation.collection)
        }
    }

    private fun matchesWrite(action: String, collection: String): Boolean =
        isSpaceCollectionParam(collection) &&
            parameters.contains("action", action) &&
            (parameters.contains("collection", "*") || parameters.contains("collection", collection))

    companion object {
        fun parse(value: String): SpacePermission = SpacePermission(SPACE_SCHEMA.parse(value))

        fun of(
            spaceType: String,
            authority: String? = null,
            skey: String? = null,
            collections: List<String> = emptyList(),
            actions: List<String> = emptyList(),
            manage: List<String> = emptyList(),
        ): SpacePermission = SpacePermission(
            SPACE_SCHEMA.build(
                listOf(
                    "spaceType" to listOf(spaceType),
                    "authority" to listOfNotNull(authority),
                    "skey" to listOfNotNull(skey),
                    "collection" to collections,
                    "action" to actions,
                    "manage" to manage,
                ),
            ),
        )

        fun scopeNeeded(target: SpaceTarget, operation: SpaceOperation): String {
            if (!isSpaceTypeParam(target.spaceType)) throw ScopeParseException.InvalidParameter("spaceType")
            if (!isSpaceAuthorityParam(target.authority)) throw ScopeParseException.InvalidParameter("authority")
            if (!isSpaceKeyParam(target.skey)) throw ScopeParseException.InvalidParameter("skey")
            val values = ScopeParameterValues()
            values.set("spaceType", listOf(target.spaceType), stated = true)
            values.set("authority", listOf(target.authority), stated = true)
            values.set("skey", listOf(target.skey), stated = true)
            when (operation) {
                is SpaceOperation.Read -> values.set("action", listOf("read"), stated = true)
                is SpaceOperation.ReadSelf -> values.set("action", listOf("read_self"), stated = true)
                is SpaceOperation.Create -> {
                    if (!isSpaceCollectionParam(operation.collection)) throw ScopeParseException.InvalidParameter("collection")
                    values.set("collection", listOf(operation.collection), stated = true)
                    values.set("action", listOf("create"), stated = true)
                }
                is SpaceOperation.Update -> {
                    if (!isSpaceCollectionParam(operation.collection)) throw ScopeParseException.InvalidParameter("collection")
                    values.set("collection", listOf(operation.collection), stated = true)
                    values.set("action", listOf("update"), stated = true)
                }
                is SpaceOperation.Delete -> {
                    if (!isSpaceCollectionParam(operation.collection)) throw ScopeParseException.InvalidParameter("collection")
                    values.set("collection", listOf(operation.collection), stated = true)
                    values.set("action", listOf("delete"), stated = true)
                }
                is SpaceOperation.Manage -> {
                    values.set("action", listOf("read_self"), stated = true)
                    values.set("manage", listOf(operation.op.wireName), stated = true)
                }
            }
            return SPACE_SCHEMA.format(values, wire = true)
        }

        fun grantingScope(target: SpaceTarget, operation: SpaceOperation): String {
            val scope = scopeNeeded(target, operation)
            val perm = parse(scope)
            if (!perm.matches(target, operation)) {
                throw ScopeParseException.ForbiddenCombination("space")
            }
            return scope
        }

        internal fun fromLexicon(fields: Map<String, List<String>>): SpacePermission =
            SpacePermission(SPACE_SCHEMA.read(null, fields.entries.map { it.key to it.value }))
    }
}
