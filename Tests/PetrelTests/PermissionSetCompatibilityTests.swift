import Foundation
import Petrel
import Testing

/// Source-compatibility contract tests for the canonical `PetrelOAuthScopes.LexiconPermissionSet`
/// consolidation.
///
/// Proves that:
/// 1. Previous SDK client examples (`includeScope() -> String`, non-optional `nsid: String`,
///    `ATProtoPermissionSet` alias, `LexiconPermission(resource:parameters:inheritAud:)`,
///    `LexiconPermission.parameters`, and `LexiconPermissionSet(nsid:title:titleLang:detail:detailLang:permissions:)`)
///    continue to compile and behave identically.
/// 2. The current `PetrelCatbird` overlay (`BlueCatbirdChatAuthFull`) compiles unchanged and
///    expands through `IncludeScope.expand(_:)` onto the canonical scope model.
@Suite("Permission-set source compatibility")
struct PermissionSetCompatibilityTests {
    @Test("Previous client examples compile with non-optional nsid, includeScope(), and ATProtoPermissionSet alias")
    func previousClientExamplesCompileUnchanged() {
        let scope: String = AppBskyAuthCreatePosts.permissionSet.includeScope()
        let fullScope = "atproto " + AppBskyAuthCreatePosts.permissionSet.includeScope()
        let scopedWithAud: String = AppBskyAuthCreatePosts.permissionSet.includeScope(
            audience: "did:web:api.example.com#svc_appview"
        )
        let nsid: String = AppBskyAuthCreatePosts.permissionSet.nsid
        let alias: ATProtoPermissionSet = AppBskyAuthCreatePosts.permissionSet

        #expect(nsid == "app.bsky.authCreatePosts")
        #expect(scope == "include:app.bsky.authCreatePosts")
        #expect(fullScope == "atproto include:app.bsky.authCreatePosts")
        #expect(scopedWithAud == "include:app.bsky.authCreatePosts?aud=did:web:api.example.com%23svc_appview")
        #expect(alias == AppBskyAuthCreatePosts.permissionSet)
    }

    @Test("Legacy initializers and parameters accessor map cleanly onto canonical fields")
    func legacyInitializersAndParametersAccessor() {
        let rpcInherit = LexiconPermission(
            resource: "rpc",
            parameters: ["lxm": ["com.example.list"]],
            inheritAud: true
        )
        let rpcFixed = LexiconPermission(
            resource: "rpc",
            parameters: ["aud": ["did:web:api.example.com#svc"], "lxm": ["com.example.get"]],
            inheritAud: false
        )
        let repoDefaultInherit = LexiconPermission(
            resource: "repo",
            parameters: ["action": ["create"], "collection": ["com.example.post"]]
        )
        let rpcInheritOnly = LexiconPermission(resource: "rpc", inheritAud: true)
        let emptyPerm = LexiconPermission(resource: "repo")

        #expect(rpcInherit.inheritAud)
        #expect(rpcInherit.methods == ["com.example.list"])
        #expect(rpcInherit.parameters == ["lxm": ["com.example.list"]])
        #expect(rpcInherit.fields["inheritAud"] == .bool(true))

        #expect(!rpcFixed.inheritAud)
        #expect(rpcFixed.audience == "did:web:api.example.com#svc")
        #expect(rpcFixed.fields["aud"] == .string("did:web:api.example.com#svc"))
        #expect(rpcFixed.parameters["aud"] == ["did:web:api.example.com#svc"])

        #expect(repoDefaultInherit.collections == ["com.example.post"])
        #expect(repoDefaultInherit.actions == ["create"])
        #expect(!repoDefaultInherit.inheritAud)

        #expect(rpcInheritOnly.inheritAud)
        #expect(emptyPerm.fields.isEmpty)

        let set = LexiconPermissionSet(
            nsid: "com.example.authLegacy",
            title: "Legacy Set",
            titleLang: ["es": "Conjunto"],
            detail: "Legacy detail",
            detailLang: ["es": "Detalle"],
            permissions: [rpcInherit, repoDefaultInherit]
        )
        let nsid: String = set.nsid
        let scope: String = set.includeScope()
        #expect(nsid == "com.example.authLegacy")
        #expect(scope == "include:com.example.authLegacy")
        #expect(set.requiresAudience)
        #expect(set.title(for: "es-MX") == "Conjunto")
        #expect(set.detail(for: "es") == "Detalle")
    }

    @Test("Unchanged PetrelCatbird overlay compiles and expands on the canonical scope model")
    func unchangedPetrelCatbirdOverlayCompilesAndExpands() throws {
        let set: ATProtoPermissionSet = BlueCatbirdChatAuthFull.permissionSet
        let nsid: String = set.nsid
        let scope: String = set.includeScope()
        let scopeWithAud: String = set.includeScope(audience: "did:web:chat.example.com#catbird_chat")

        #expect(nsid == "blue.catbird.chat.authFull")
        #expect(scope == "include:blue.catbird.chat.authFull")
        #expect(scopeWithAud == "include:blue.catbird.chat.authFull?aud=did:web:chat.example.com%23catbird_chat")
        #expect(set.requiresAudience)
        #expect(set.permissions.count == 3)

        let rpc = set.permissions[0]
        #expect(rpc.resource == "rpc")
        #expect(rpc.inheritAud)
        #expect(rpc.methods.contains("blue.catbird.chat.sendMessage"))
        #expect(rpc.parameters["lxm"]?.contains("blue.catbird.chat.sendMessage") == true)

        let chatRepo = set.permissions[1]
        #expect(chatRepo.collections == ["blue.catbird.chat.device", "blue.catbird.chat.deviceRevocation"])
        #expect(chatRepo.actions == ["create"])
        #expect(!chatRepo.inheritAud)

        let include = try IncludeScope.parse(scopeWithAud)
        let expanded = include.expand(set)
        #expect(expanded.count == 2)
    }
}
