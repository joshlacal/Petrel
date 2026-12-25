package blue.catbird.petrel.oauth.scopes

import blue.catbird.petrel.auth.gateway.GatewayScopeGrantMatching
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject

class GroupSplitScopeTest {
    private val groupDid = "did:plc:group0000000000000000000"
    private val otherDid = "did:plc:other0000000000000000000"

    private val repoRoot: File by lazy {
        var dir: File? = File(System.getProperty("user.dir")).absoluteFile
        while (dir != null) {
            if (File(dir, "generator/lexicons-groups/org/atgrp/authManageAdmin.json").exists()) {
                return@lazy dir
            }
            dir = dir.parentFile
        }
        error("Could not locate generator/lexicons-groups from ${System.getProperty("user.dir")}")
    }

    @Test
    fun `separateManagement splits combined space scope into records and manage halves`() {
        val combined = SpacePermission.parse(
            "space:org.atgrp.meta?authority=self&skey=self&collection=org.atgrp.about&collection=org.atgrp.config&manage=update",
        )
        val parts = combined.separateManagement()
        assertEquals(2, parts.size)

        val recordsPart = parts[0]
        assertTrue(recordsPart.hasCollections)
        assertFalse(recordsPart.hasManage)
        assertEquals(listOf("org.atgrp.about", "org.atgrp.config"), recordsPart.collections)

        val managePart = parts[1]
        assertFalse(managePart.hasCollections)
        assertTrue(managePart.hasManage)
        assertEquals(listOf("update"), managePart.manage)

        // Already-separated scopes remain single-element lists
        assertEquals(1, recordsPart.separateManagement().size)
        assertEquals(1, managePart.separateManagement().size)
    }

    @Test
    fun `split grants with resolved group DID cover combined requested scopes`() {
        val requested = ScopeSet.parse(
            "atproto " +
                "space:org.atgrp.meta?authority=self&skey=self&collection=org.atgrp.about&collection=org.atgrp.config&manage=update",
        )
        val grantedByGroupHost = ScopeSet.parse(
            "atproto " +
                "space:org.atgrp.meta?authority=$groupDid&skey=self&collection=org.atgrp.about&collection=org.atgrp.config " +
                "space:org.atgrp.meta?authority=$groupDid&skey=self&manage=update",
        )

        // Without subjectDid, authority=self does not match concrete groupDid
        assertFalse(grantedByGroupHost.covers(requested))
        // With subjectDid = groupDid, split grants cover the combined request
        assertTrue(grantedByGroupHost.covers(requested, subjectDid = groupDid))
        // Wrong subjectDid must fail closed
        assertFalse(grantedByGroupHost.covers(requested, subjectDid = otherDid))

        // Partial grants (missing manage OR missing records) must fail closed
        val missingManage = ScopeSet.parse(
            "atproto space:org.atgrp.meta?authority=$groupDid&skey=self&collection=org.atgrp.about&collection=org.atgrp.config",
        )
        assertFalse(missingManage.covers(requested, subjectDid = groupDid))

        val missingRecords = ScopeSet.parse(
            "atproto space:org.atgrp.meta?authority=$groupDid&skey=self&manage=update",
        )
        assertFalse(missingRecords.covers(requested, subjectDid = groupDid))
    }

    @Test
    fun `empty write collection and manage-only grants fail closed`() {
        val target = SpaceTarget("org.atgrp.meta", groupDid, "self")

        // Empty collection name on write operation always fails closed
        val wildcardGrant = ScopeSet.parse("atproto space:org.atgrp.meta?authority=$groupDid&skey=self&collection=*")
        assertFalse(wildcardGrant.allowsSpace(target, SpaceOperation.Create("")))
        assertFalse(wildcardGrant.allowsSpace(target, SpaceOperation.Update("")))
        assertFalse(wildcardGrant.allowsSpace(target, SpaceOperation.Delete("")))

        // Grant with no collection fails closed on record writes
        val noCollectionGrant = ScopeSet.parse("atproto space:org.atgrp.meta?authority=$groupDid&skey=self")
        assertTrue(noCollectionGrant.allowsSpace(target, SpaceOperation.Read))
        assertFalse(noCollectionGrant.allowsSpace(target, SpaceOperation.Create("org.atgrp.about")))
        assertFalse(noCollectionGrant.allowsSpace(target, SpaceOperation.Update("org.atgrp.about")))
        assertFalse(noCollectionGrant.allowsSpace(target, SpaceOperation.Delete("org.atgrp.about")))

        // Manage-only grant (no collection) never satisfies record writes or bare record-write space scopes
        val manageOnlyGrant = ScopeSet.parse("atproto space:org.atgrp.meta?authority=$groupDid&skey=self&manage=update")
        assertTrue(manageOnlyGrant.allowsSpace(target, SpaceOperation.Manage(SpaceManageOp.Update)))
        assertFalse(manageOnlyGrant.allowsSpace(target, SpaceOperation.Create("org.atgrp.about")))
        assertFalse(
            manageOnlyGrant.covers(
                ScopeSet.parse("atproto space:org.atgrp.meta?authority=self&skey=self"),
                subjectDid = groupDid,
            ),
        )
    }

    @Test
    fun `all five org atgrp permission-set lexicons expand and match group-host split grants`() {
        val files = listOf(
            "org.atgrp.authManageAdmin" to "authManageAdmin.json",
            "org.atgrp.authManageBasic" to "authManageBasic.json",
            "org.atgrp.authManageMembers" to "authManageMembers.json",
            "org.atgrp.authModerate" to "authModerate.json",
            "org.atgrp.authParticipate" to "authParticipate.json",
        )
        for ((nsid, fileName) in files) {
            val raw = File(repoRoot, "generator/lexicons-groups/org/atgrp/$fileName").readText(Charsets.UTF_8)
            val main = Json.parseToJsonElement(raw).jsonObject
                .getValue("defs").jsonObject
                .getValue("main").jsonObject
            val permSet = LexiconPermissionSet.fromJsonObject(main)
            val include = IncludeScope.parse("include:$nsid")
            val expansion = include.expansion(permSet)
            assertTrue(expansion.rejections.isEmpty(), "Unexpected rejections expanding $nsid: ${expansion.rejections}")
            assertTrue(expansion.permissions.isNotEmpty(), "Expected expanded permissions for $nsid")

            // Simulate group-host concrete token emission (resolve self -> groupDid + separateManagement)
            val requestedScope = ScopeSet.fromRawScopes(
                setOf("atproto") + expansion.permissions.map { it.scopeString() },
            )
            val emittedTokens = LinkedHashSet<String>().apply {
                add("atproto")
                for (perm in expansion.permissions) {
                    when (perm) {
                        is IncludedPermission.Space -> {
                            val resolved = perm.permission.withResolvedAuthority(groupDid)
                            for (part in resolved.separateManagement()) {
                                add(part.wireScopeString())
                            }
                        }
                        else -> add(perm.scopeString())
                    }
                }
            }
            val grantedByHost = ScopeSet.fromRawScopes(emittedTokens)
            assertTrue(
                grantedByHost.covers(requestedScope, subjectDid = groupDid),
                "Split group-host grant should cover expanded $nsid",
            )
            assertTrue(
                GatewayScopeGrantMatching.grants(
                    granted = emittedTokens,
                    coverAll = requestedScope.rawScopes,
                    accountDid = groupDid,
                ),
                "GatewayScopeGrantMatching should accept split group-host grants for $nsid",
            )
        }
    }
}
