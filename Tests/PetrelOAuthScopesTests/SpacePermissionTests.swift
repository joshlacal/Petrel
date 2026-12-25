import Foundation
@testable import PetrelOAuthScopes
import Testing

@Suite("SpacePermission parsing, formatting, and matching parity")
struct SpacePermissionTests {
    private static let forum = SpaceTarget(
        spaceType: "com.atmoboards.forum",
        authority: "did:plc:abc",
        skey: "default"
    )
    private static let wildcard = SpaceTarget(spaceType: "*", authority: "*", skey: "*")
    private static let thread = "com.atmoboards.thread"

    private func forumGrant(_ params: String) throws -> SpacePermission {
        try SpacePermission.parse("space:com.atmoboards.forum?authority=*\(params)")
    }

    @Test("parses defaults and fully-specified space scopes")
    func parsesDefaultsAndFull() throws {
        let bare = try SpacePermission.parse("space:com.atmoboards.forum")
        #expect(bare.spaceType == .nsid("com.atmoboards.forum"))
        #expect(bare.authority == .selfAuthority)
        #expect(bare.skey == .any)
        #expect(bare.collection.isEmpty)
        #expect(!bare.hasCollections)
        #expect(bare.isSelfAuthority)
        #expect(bare.action == SPACE_DEFAULT_ACTIONS)
        #expect(bare.manage.isEmpty)
        #expect(!bare.scopeParameters.wasStated("authority"))
        #expect(!bare.scopeParameters.wasStated("skey"))
        #expect(!bare.scopeParameters.wasStated("action"))
        #expect(!bare.scopeParameters.wasStated("collection"))
        #expect(!bare.scopeParameters.wasStated("manage"))

        let full = try SpacePermission.parse(
            "space:com.atmoboards.forum?authority=did:plc:abc&skey=default&collection=com.atmoboards.thread&action=create&action=update&manage=update&manage=delete"
        )
        #expect(full.spaceType == .nsid("com.atmoboards.forum"))
        #expect(full.authority == .did("did:plc:abc"))
        #expect(full.skey == .recordKey("default"))
        #expect(full.collection == [.nsid(Self.thread)])
        #expect(full.hasCollections)
        #expect(!full.isSelfAuthority)
        #expect(full.action == [.create, .update])
        #expect(full.manage == [.update, .delete])
    }

    @Test("rejects invalid space scopes including abandoned spaceDid parameter")
    func rejectsInvalidVectors() throws {
        let invalidVectors = [
            "repo:com.atmoboards.forum", "space", "space:", "space:invalid", "space:123",
            "space?type=com.atmoboards.forum", "space?spaceType=123",
            "space?spaceType=com.example.bookmarks&spaceType=com.example.prefs",
            "space:com.example.bookmarks?spaceType=com.example.bookmarks",
            "space:*?authority=not-a-did", "space:com.example.forum?authority=123",
            "space:com.example.forum?authority=did:web:example.com&authority=did:web:example.org",
            "space:com.atmoboards.forum?spaceDid=did:plc:abc", "space:com.atmoboards.forum?spaceDid=*",
            "space:com.atmoboards.forum?action=bogus", "space:com.example.forum?action=123",
            "space:com.atmoboards.forum?manage=bogus", "space:com.example.forum?manage=123",
            "space:com.atmoboards.forum?manage=read", "space:com.atmoboards.forum?collection=not_an_nsid",
            "space:com.example.forum?collection=123", "space:com.atmoboards.forum?skey=",
            "space:com.atmoboards.forum?skey=.", "space:com.atmoboards.forum?skey=..",
            "space:com.atmoboards.forum?skey=a%2Fb", "space:com.example.forum?skey=/",
            "space:com.example.forum?skey=1&skey=2",
        ]
        for vector in invalidVectors {
            #expect(throws: ScopeParseError.self) { _ = try SpacePermission.parse(vector) }
            if vector.hasPrefix("space") {
                #expect(throws: ScopeParseError.self) { _ = try ATProtoScope.parse(vector) }
            }
        }
        #expect(throws: ScopeParseError.unknownParameter(prefix: "space", key: "spaceDid")) {
            _ = try SpacePermission.parse("space:com.atmoboards.forum?spaceDid=did:plc:abc")
        }
    }

    @Test("accepts all valid space vectors and does not put them in ATProtoScopeSet.rejected")
    func acceptsValidVectors() throws {
        let validVectors = [
            "space:com.example.bookmarks",
            "space:com.atmoboards.forum?authority=*",
            "space:com.atmoboards.forum?authority=*&action=read",
            "space:com.atmoboards.forum?authority=*&action=read_self",
            "space:com.atmoboards.forum?authority=*&collection=*",
            "space:com.atmoboards.forum?authority=did:plc:abc123&skey=default&collection=com.atmoboards.thread&action=create&action=update",
            "space:com.atmoboards.forum?authority=*&action=read_self&manage=update&manage=delete",
            "space:com.atmoboards.forum?authority=*&manage=update&manage=delete",
            "space:*?authority=did:plc:abc123",
            "space?spaceType=com.example.bookmarks",
            "space:*",
            "space:com.example.bookmarks?authority=self",
            "space:com.example.bookmarks?skey=*",
            "space:com.example.bookmarks?collection=*",
            "space:com.example.forum?action=read_self&authority=%2A",
        ]
        for vector in validVectors {
            let parsed = try SpacePermission.parse(vector)
            #expect(try ATProtoScope.parse(vector) == .space(parsed))
            let set = ATProtoScopeSet(scope: "atproto \(vector)")
            #expect(set.rejected.isEmpty, "unexpected rejection for \(vector)")
            #expect(set.spacePermissions == [parsed])
        }

        let strict = try ATProtoScopeSet(
            strict:
            "atproto "
                + "space:blue.catbird.labyrinth.conversation?action=create&action=delete&action=read&action=update&authority=*&collection=blue.catbird.labyrinth.batch "
                + "space:blue.catbird.labyrinth.mailbox?action=create&action=delete&action=read&action=update&collection=blue.catbird.labyrinth.device&manage=create&manage=delete"
        )
        #expect(strict.spacePermissions.count == 2)
        #expect(strict.rejected.isEmpty)
    }

    @Test("canonical formatting matches Rust/Kotlin/TS reference")
    func canonicalFormattingConsistency() throws {
        let cases: [(String, String)] = [
            ("space:com.atmoboards.forum", "space:com.atmoboards.forum"),
            ("space?spaceType=com.atmoboards.forum", "space:com.atmoboards.forum"),
            ("space:com.atmoboards.forum?authority=self&skey=*", "space:com.atmoboards.forum"),
            ("space:com.atmoboards.forum?action=delete&action=update&action=create&action=read", "space:com.atmoboards.forum"),
            ("space:com.atmoboards.forum?action=delete&action=read_self", "space:com.atmoboards.forum?action=read_self&action=delete"),
            ("space:com.atmoboards.forum?manage=delete&manage=update", "space:com.atmoboards.forum?manage=update&manage=delete"),
            (
                "space:com.atmoboards.forum?collection=com.atmoboards.thread&collection=com.atmoboards.reply&collection=com.atmoboards.thread",
                "space:com.atmoboards.forum?collection=com.atmoboards.reply&collection=com.atmoboards.thread"
            ),
            ("space:com.atmoboards.forum?collection=com.atmoboards.thread&collection=*", "space:com.atmoboards.forum?collection=*"),
            ("space:*?authority=*", "space:*?authority=*"),
            (
                "space?action=create&collection=com.atmoboards.thread&skey=default&authority=did:plc:abc&spaceType=com.atmoboards.forum",
                "space:com.atmoboards.forum?authority=did:plc:abc&skey=default&collection=com.atmoboards.thread&action=create"
            ),
            ("space:com.atmoboards.forum?action=read&manage=update", "space:com.atmoboards.forum?action=read&manage=update"),
            ("space:com.example.forum?action=read_self&authority=%2A", "space:com.example.forum?authority=*&action=read_self"),
        ]
        for (input, expected) in cases {
            let parsed = try SpacePermission.parse(input)
            #expect(try parsed.canonicalScopeString() == expected)
            #expect(ATProtoScope.space(parsed).scopeString == expected)
        }

        let built = try ATProtoScope.space(
            type: "com.atmoboards.forum",
            authority: "did:plc:abc",
            skey: "default",
            collections: [Self.thread],
            actions: [.create]
        )
        #expect(try built.canonicalScopeString() == "space:com.atmoboards.forum?authority=did:plc:abc&skey=default&collection=com.atmoboards.thread&action=create")
    }

    @Test("matches, scopeNeeded, grantingScope, withResolvedAuthority, withDefaultCollections")
    func matchesAndHelpers() throws {
        #expect(
            try SpacePermission.scopeNeeded(for: Self.forum, operation: .read)
                == "space:com.atmoboards.forum?authority=did:plc:abc&skey=default&action=read"
        )
        #expect(
            try SpacePermission.scopeNeeded(for: Self.forum, operation: .create(collection: Self.thread))
                == "space:com.atmoboards.forum?authority=did:plc:abc&skey=default&collection=com.atmoboards.thread&action=create"
        )
        #expect(
            try SpacePermission.scopeNeeded(for: Self.forum, operation: .manage(.update))
                == "space:com.atmoboards.forum?authority=did:plc:abc&skey=default&action=read_self&manage=update"
        )
        #expect(
            try SpacePermission.scopeNeeded(for: Self.wildcard, operation: .readSelf)
                == "space:*?authority=*&action=read_self"
        )

        let ops: [SpaceOperation] = [
            .read, .readSelf, .create(collection: Self.thread), .delete(collection: "*"), .manage(.delete),
        ]
        for op in ops {
            let scope = try SpacePermission.grantingScope(for: Self.forum, operation: op)
            #expect(try SpacePermission.parse(scope).matches(Self.forum, operation: op))
        }

        #expect(try forumGrant("").matches(Self.forum, operation: .read))
        #expect(try !forumGrant("").matches(Self.forum, operation: .create(collection: Self.thread)))
        #expect(try forumGrant("&collection=*").matches(Self.forum, operation: .create(collection: Self.thread)))
        #expect(try forumGrant("&action=read").matches(Self.forum, operation: .readSelf))
        #expect(try !forumGrant("&action=read_self").matches(Self.forum, operation: .read))
        #expect(try !SpacePermission.parse("space:com.atmoboards.forum").matches(Self.forum, operation: .read))

        let resolved = try SpacePermission.parse("space:com.atmoboards.forum?action=read")
            .withResolvedAuthority("did:plc:abc")
        #expect(try resolved.canonicalScopeString() == "space:com.atmoboards.forum?authority=did:plc:abc&action=read")
        #expect(resolved.matches(Self.forum, operation: .read))

        let materialized = try forumGrant("").withDefaultCollections([Self.thread, "com.atmoboards.reply"])
        #expect(
            try materialized.canonicalScopeString()
                == "space:com.atmoboards.forum?authority=*&collection=com.atmoboards.reply&collection=com.atmoboards.thread"
        )
        #expect(materialized.matches(Self.forum, operation: .create(collection: Self.thread)))
    }

    @Test("SpaceTarget.parseSpaceRef and transition:generic isolation")
    func spaceRefAndTransitionIsolation() throws {
        let target = try #require(SpaceTarget.parseSpaceRef("at:space/did:plc:owner/com.atmoboards.forum/default"))
        #expect(target == SpaceTarget(spaceType: "com.atmoboards.forum", authority: "did:plc:owner", skey: "default"))
        #expect(SpaceTarget.parseSpaceRef("at:space/did:plc:owner/com.atmoboards.forum/default/did:plc:alice/com.atmoboards.thread/abc") == nil)
        #expect(SpaceTarget.parseSpaceRef("at://did:plc:owner/com.atmoboards.forum/default") == nil)
        #expect(SpaceTarget.parseSpaceRef("at:space/did:plc:owner/com.atmoboards.forum/default#frag") == nil)

        let generic = try ATProtoScopeSet(strict: "atproto transition:generic transition:chat.bsky transition:email")
        #expect(!generic.allowsSpace(target, operation: .read))
        #expect(!generic.allowsSpace(target, operation: .readSelf))
        #expect(!generic.allowsSpace(target, operation: .create(collection: Self.thread)))
        #expect(!generic.allowsSpace(target, operation: .manage(.update)))
        #expect(throws: ScopeDenied(needed: "space:com.atmoboards.forum?authority=did:plc:owner&skey=default&action=read")) {
            try generic.requireSpace(target, operation: .read)
        }
    }
}
