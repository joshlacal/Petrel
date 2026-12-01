package blue.catbird.petrel.oauth.scopes

import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class UpstreamOAuthScopesTest {

    private val repoRoot: File by lazy {
        var dir: File? = File(System.getProperty("user.dir")).absoluteFile
        while (dir != null) {
            if (File(dir, "Tests/PetrelOAuthScopesTests/Fixtures/upstream-oauth-scopes.json").exists()) {
                return@lazy dir
            }
            dir = dir.parentFile
        }
        error("Could not locate upstream-oauth-scopes.json from ${System.getProperty("user.dir")}")
    }

    private val corpus: JsonObject by lazy {
        val text = File(repoRoot, "Tests/PetrelOAuthScopesTests/Fixtures/upstream-oauth-scopes.json")
            .readText(Charsets.UTF_8)
        val obj = Json.parseToJsonElement(text).jsonObject
        assertEquals("0e1042e65d5df27030849167773728b84d469182", obj.getValue("referenceCommit").jsonPrimitive.content)
        assertEquals("https://github.com/bluesky-social/atproto", obj.getValue("referenceRepository").jsonPrimitive.content)
        assertEquals("packages/oauth/oauth-scopes", obj.getValue("source").jsonPrimitive.content)
        assertEquals(14, obj.size)
        obj
    }

    private fun rows(key: String, expected: Int): JsonArray {
        val arr = corpus.getValue(key).jsonArray
        assertEquals(expected, arr.size, key)
        return arr
    }

    private fun JsonObject.str(key: String): String =
        getValue(key).jsonPrimitive.content

    private fun JsonObject.optStr(key: String): String? {
        val el = this[key] ?: return null
        if (el is JsonNull) return null
        return (el as? JsonPrimitive)?.takeIf { it.isString }?.content
    }

    private fun canonical(input: String): String? =
        runCatching { AtProtoScope.parse(input).canonicalScopeString() }.getOrNull()

    @Test
    fun upstreamScopeValues184() {
        for (elem in rows("values", 184)) {
            val row = elem.jsonObject
            val input = row.str("input")
            val expected = row.optStr("canonical")

            if (input == "blob:im*ge/*" || input == "blob:*a/*") {
                assertTrue(expected != null)
                assertEquals(null, canonical(input))
                continue
            }
            if (input == "space:com.example.group" || input == "space:com.example.group?action=read") {
                assertEquals(null, expected)
                assertEquals(input, canonical(input))
                continue
            }

            val threw = row.optStr("threw")
            if (threw != null) {
                assertFailsWith<ScopeParseException.MalformedPercentEncoding>("Expected MalformedPercentEncoding on $input") {
                    AtProtoScope.parse(input)
                }
                assertTrue(row.getValue("isAtprotoOauthScope") is JsonNull, input)
            } else {
                val parsedOk = runCatching { AtProtoScope.parse(input) }.isSuccess
                assertEquals(row.getValue("isAtprotoOauthScope").jsonPrimitive.boolean, parsedOk, "isAtprotoOauthScope on $input")
            }

            if (input == "rpc:app.bsky.feed.getFeed?aud=did:web:localhost%253A8080%23svc" ||
                input == "rpc:app.bsky.feed.getFeed?aud=did:web:example.com%23a%2541"
            ) {
                val rendered = canonical(input)
                assertEquals(input, rendered, input)
                assertEquals(input, rendered?.let(::canonical), input)
                continue
            }

            assertEquals(expected, canonical(input), "canonical on $input")
            if (expected != null) {
                assertEquals(
                    row.getValue("roundTripStable").jsonPrimitive.boolean,
                    canonical(expected) == expected,
                    "roundTripStable on $input",
                )
            } else {
                assertTrue(row.getValue("roundTripStable") is JsonNull, input)
            }
        }
    }

    @Test
    fun upstreamWholeScopeStrings8() {
        for (elem in rows("strings", 8)) {
            val row = elem.jsonObject
            val input = row.str("input")
            val scopes = input.split(' ').mapNotNull(::canonical).sorted()
            val expected = if (input == "atproto space:com.example.group") {
                "atproto space:com.example.group"
            } else {
                row.str("normalized")
            }
            assertEquals(expected, scopes.joinToString(" "), input)
        }
    }

    @Test
    fun upstreamGranularAndTransitionPermissions1188() {
        val grants = corpus.getValue("matches").jsonObject
        assertEquals(22, grants.size)
        for ((name, grantEl) in grants) {
            val grant = grantEl.jsonObject
            val wire = grant.str("scope")
            val granular = wire.split(' ').filter { !it.startsWith("transition:") }.joinToString(" ")
            for ((kind, scopeStr) in listOf("granular" to granular, "transition" to wire)) {
                val set = ScopeSet.fromScopeString(scopeStr)
                var count = 0
                for ((resource, resultsEl) in grant.getValue(kind).jsonObject) {
                    for (rowEl in resultsEl.jsonArray) {
                        count++
                        val row = rowEl.jsonObject
                        val arg = row.getValue("arg").jsonObject
                        val allowed = when (resource) {
                            "repo" -> set.allowsRepo(arg.str("collection"), arg.str("action"))
                            "rpc" -> set.allowsRpc(arg.str("lxm"), arg.str("aud"))
                            "blob" -> set.allowsBlob(arg.str("mime"))
                            "account" -> set.allowsAccount(arg.str("attr"), arg.str("action"))
                            "identity" -> set.allowsIdentity(arg.str("attr"))
                            else -> error("Unexpected resource: $resource")
                        }
                        assertTrue(row.getValue("threw") is JsonNull, "$name/$kind/$resource")
                        val expected = if ((resource == "rpc" && !ScopeIdentifiers.isNsid(arg.str("lxm"))) ||
                            (resource == "blob" && !ScopeMediaTypes.isMime(arg.str("mime")))
                        ) {
                            false
                        } else {
                            row.getValue("allowed").jsonPrimitive.boolean
                        }
                        assertEquals(expected, allowed, "$name/$kind/$resource $arg")
                    }
                }
                assertEquals(27, count, "$name/$kind")
            }
        }
    }

    @Test
    fun upstreamMissingScopeDiagnostics9() {
        val none = ScopeSet.parse("atproto")
        for (elem in rows("missing", 9)) {
            val row = elem.jsonObject
            val arg = row.getValue("arg").jsonObject
            val resource = row.str("resource")
            val ex = assertFailsWith<ScopeDeniedException> {
                when (resource) {
                    "repo" -> none.requireRepo(arg.str("collection"), arg.str("action"))
                    "rpc" -> none.requireRpc(arg.str("lxm"), arg.str("aud"))
                    "blob" -> none.requireBlob(arg.str("mime"))
                    "account" -> none.requireAccount(arg.str("attr"), arg.str("action"))
                    "identity" -> none.requireIdentity(arg.str("attr"))
                    else -> error("Unexpected resource: $resource")
                }
            }
            assertEquals(row.str("scope"), ex.needed)
        }
    }

    @Test
    fun upstreamPermissionSetExpansionAndAuthority30() {
        for (elem in rows("includes", 9)) {
            val row = elem.jsonObject
            val include = IncludeScope.parse(row.str("scope"))
            val set = LexiconPermissionSet.fromJsonObject(row.getValue("permissionSet").jsonObject)
            val expected = row.getValue("scopes").jsonArray.map { it.jsonPrimitive.content }.toMutableList()
            if (row.str("name") == "resourcesThatMayNotAppearInASet") {
                assertTrue(expected.isEmpty())
                expected.add("space:com.example.group")
            }
            assertTrue(row.getValue("threw") is JsonNull)
            assertEquals(expected, include.expandToScopeStrings(set), row.str("name"))
        }

        for (elem in rows("authority", 21)) {
            val row = elem.jsonObject
            val nsid = row.str("nsid")
            val other = row.str("other")
            val expected = row.getValue("isParentAuthority").jsonPrimitive.boolean &&
                ScopeIdentifiers.isNsid(nsid) &&
                ScopeIdentifiers.isNsid(other)
            assertEquals(expected, isParentAuthorityOf(nsid, other), row.toString())
        }
    }

    @Test
    fun upstreamAtomSyntaxAndPercentEncoders140() {
        val hardenedDidRefRejects = setOf(
            "did:web:%C3%A9xample.com#svc",
            "did:web:localhost%3A#svc",
            "did:web:1.2.3.4#svc",
            "did:web:0x7f.1#svc",
            "did:web:example..com#svc",
            "did:web:.example.com#svc",
            "did:web:example.com.#svc",
            "did:web:.#svc",
            "did:web:-example.com#svc",
            "did:web:exa_mple.com#svc",
        )
        for (elem in rows("didRefs", 66)) {
            val row = elem.jsonObject
            val input = row.str("input")
            val upstream = row.getValue("isAtprotoDidRefAbsolute").jsonPrimitive.boolean
            val isHardened = input in hardenedDidRefRejects
            assertTrue(!isHardened || upstream)
            assertEquals(upstream && !isHardened, ScopeIdentifiers.isAtprotoDidRefAbsolute(input), input)
        }

        for (elem in rows("nsids", 35)) {
            val row = elem.jsonObject
            val input = row.str("input")
            assertEquals(row.getValue("isNsid").jsonPrimitive.boolean, ScopeIdentifiers.isNsid(input), input)
        }

        for (elem in rows("accepts", 20)) {
            val row = elem.jsonObject
            val input = row.str("input")
            val swiftRejects = input == "im*ge/*" || input == "*a/*"
            val upstream = row.getValue("isAccept").jsonPrimitive.boolean
            assertTrue(!swiftRejects || upstream)
            assertEquals(upstream && !swiftRejects, ScopeMediaTypes.isAccept(input), "isAccept on $input")
            assertEquals(row.getValue("isMime").jsonPrimitive.boolean, ScopeMediaTypes.isMime(input), "isMime on $input")
        }

        for (elem in rows("encoders", 19)) {
            val row = elem.jsonObject
            val input = row.str("raw")
            assertEquals(row.str("encodeURIComponent"), ScopeEncoding.encodeUriComponent(input), "encodeURIComponent on $input")
            assertEquals(row.str("urlSearchParams"), ScopeEncoding.encodeFormComponent(input), "urlSearchParams on $input")
        }
    }

    @Test
    fun rejectsRpcWildcardAudienceAndMethodAndPreservesSpaceAndOpaqueScopes() {
        // Explicit rejection of rpc:*?aud=*
        assertFailsWith<ScopeParseException.ForbiddenCombination> {
            AtProtoScope.parse("rpc:*?aud=*")
        }
        assertFailsWith<ScopeParseException.ForbiddenCombination> {
            RpcPermission.of(listOf("*"), "*")
        }

        // Opaque unrecognized scopes + space:* passthrough
        val wire = listOf(
            "atproto",
            "blob:*/*",
            "repo:app.bsky.feed.post?action=create",
            "rpc:*?aud=did:web:chat.catbird.blue%23atproto_mls",
            "space:blue.catbird.labyrinth.conversation?action=create&action=read&authority=*&collection=blue.catbird.labyrinth.batch",
            "unrecognized:Example?foo=%3a+%FF",
        ).joinToString(" ")
        val parsed = ScopeSet.parse(wire)
        assertEquals(wire, parsed.scopeString())
        assertTrue(parsed.includesAtproto())
        assertTrue(parsed.allowsRepo("app.bsky.feed.post", "create"))
        assertFalse(parsed.allowsRepo("app.bsky.feed.post", "delete"))

        val spaceTarget = SpaceTarget("blue.catbird.labyrinth.conversation", "did:plc:z72i7hdynmk6r22z27h6tvur", "conv-1")
        assertTrue(parsed.allowsSpace(spaceTarget, SpaceOperation.Read))
        assertTrue(parsed.allowsSpace(spaceTarget, SpaceOperation.Create("blue.catbird.labyrinth.batch")))
        assertFalse(parsed.allowsSpace(spaceTarget, SpaceOperation.Delete("blue.catbird.labyrinth.batch")))

        // Admission policy rejects openid and missing atproto
        assertFailsWith<OAuthScopeAdmissionException.ForbiddenScope> {
            OAuthScopeTokenizer.tokenize("atproto openid")
        }
        val declared = ScopeSet.parse("atproto transition:generic")
        val admitted = OAuthScopeAdmissionPolicy.admit(ScopeSet.parse("atproto transition:generic"), declared)
        assertEquals("atproto transition:generic", admitted.scopeString())
    }
}
