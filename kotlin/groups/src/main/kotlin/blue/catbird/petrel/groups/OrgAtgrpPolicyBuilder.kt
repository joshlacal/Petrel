package blue.catbird.petrel.groups

import blue.catbird.petrel.core.types.RecordKey
import blue.catbird.petrel.generated.OrgAtgrpPolicy
import blue.catbird.petrel.generated.OrgAtgrpPolicyGrant
import blue.catbird.petrel.oauth.scopes.ScopeEncoding

/**
 * Type-safe builder for `org.atgrp.policy` space policies.
 *
 * Enforces the `org.atgrp.policy` lexicon constraints:
 * - At most 100 grants
 * - Unique valid ATProto record-key (`format: record-key`, 1..512 chars) role keys
 * - At most 100 permissions per grant, each a valid RFC 6749 OAuth scope token up to 2000 bytes
 */
class OrgAtgrpPolicyBuilder {
    var publicRead: Boolean? = null
    var unlisted: Boolean? = null

    private val grants = LinkedHashMap<String, OrgAtgrpPolicyGrant>()

    fun publicRead(enabled: Boolean = true): OrgAtgrpPolicyBuilder = apply {
        this.publicRead = enabled
    }

    fun unlisted(enabled: Boolean = true): OrgAtgrpPolicyBuilder = apply {
        this.unlisted = enabled
    }

    fun grant(
        role: String,
        read: Boolean? = null,
        write: Boolean? = null,
        permissions: List<String>? = null,
    ): OrgAtgrpPolicyBuilder = apply {
        require(RecordKey.isValidRecordKey(role)) {
            "Role key must be a valid ATProto record-key (got '$role')"
        }
        require(!grants.containsKey(role)) {
            "Duplicate grant for role '$role'"
        }
        require(grants.size < MAX_GRANTS) {
            "org.atgrp.policy allows at most $MAX_GRANTS grants"
        }
        val normalizedPermissions = permissions?.let { list ->
            require(list.size <= MAX_PERMISSIONS_PER_GRANT) {
                "org.atgrp.policy#grant allows at most $MAX_PERMISSIONS_PER_GRANT permissions"
            }
            for (scope in list) {
                require(scope.encodeToByteArray().size <= MAX_SCOPE_BYTES && ScopeEncoding.isScopeToken(scope)) {
                    "Invalid OAuth scope token in grant for role '$role': '$scope'"
                }
            }
            list.toList()
        }
        grants[role] = OrgAtgrpPolicyGrant(
            role = role,
            read = read,
            write = write,
            permissions = normalizedPermissions,
        )
    }

    fun build(): OrgAtgrpPolicy = OrgAtgrpPolicy(
        publicRead = publicRead,
        unlisted = unlisted,
        grants = grants.values.toList(),
    )

    companion object {
        const val MAX_GRANTS: Int = 100
        const val MAX_PERMISSIONS_PER_GRANT: Int = 100
        const val MAX_SCOPE_BYTES: Int = 2000
    }
}

/**
 * Builds a validated [OrgAtgrpPolicy] using a concise Kotlin DSL.
 */
fun orgAtgrpPolicy(block: OrgAtgrpPolicyBuilder.() -> Unit): OrgAtgrpPolicy =
    OrgAtgrpPolicyBuilder().apply(block).build()
