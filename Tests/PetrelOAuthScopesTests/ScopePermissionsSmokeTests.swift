import Foundation
import PetrelOAuthScopes
import Testing

@Suite("ScopePermissions")
struct ScopePermissionsSmokeTests {
    @Test("granular repo scope matches only its collection and actions")
    func repoScope() throws {
        let permissions = ScopePermissions(scope: "atproto repo:app.bsky.feed.post?action=create")
        #expect(permissions.hasBaseATProtocolScope)
        #expect(permissions.allowsRepo(.init(collection: "app.bsky.feed.post", action: .create)))
        #expect(!permissions.allowsRepo(.init(collection: "app.bsky.feed.post", action: .delete)))
        #expect(!permissions.allowsRepo(.init(collection: "app.bsky.feed.like", action: .create)))
    }

    @Test("an unknown resource grants nothing and is recorded as rejected")
    func unknownResource() {
        let permissions = ScopePermissions(scope: "atproto unknown:com.example.thing")
        #expect(permissions.rejected.keys.contains("unknown:com.example.thing"))
        #expect(!permissions.allowsRepo(.init(collection: "com.example.thing", action: .create)))
    }

    @Test("space resource is recognized and does not grant repo permissions")
    func spaceResource() {
        let permissions = ScopePermissions(scope: "atproto space:com.example.thing")
        #expect(permissions.rejected.isEmpty)
        #expect(permissions.spacePermissions.count == 1)
        #expect(!permissions.allowsRepo(.init(collection: "com.example.thing", action: .create)))
    }
}
