import Foundation
@testable import PetrelOAuthScopes
import Testing

@Suite("SpacePermission coverage, group-host split scopes, and include expansion")
struct SpacePermissionCoverageTests {
    private struct CoverageCase {
        let have: String
        let need: String
        let expected: Bool
    }

    @Test("covers matrix and admission equivalence match Rust/Kotlin")
    func coverageAndAdmission() throws {
        let cases: [CoverageCase] = [
            .init(have: "space:com.atmoboards.forum", need: "space:com.atmoboards.forum", expected: true),
            .init(have: "space:com.atmoboards.forum?authority=*", need: "space:com.atmoboards.forum", expected: true),
            .init(have: "space:com.atmoboards.forum", need: "space:com.atmoboards.forum?authority=*", expected: false),
            .init(have: "space:com.atmoboards.forum?action=read", need: "space:com.atmoboards.forum?action=read_self", expected: true),
            .init(have: "space:com.atmoboards.forum?action=read_self", need: "space:com.atmoboards.forum?action=read", expected: false),
            .init(have: "space:com.atmoboards.forum?action=read", need: "space:com.atmoboards.forum", expected: false),
            .init(have: "space:com.atmoboards.forum?collection=*", need: "space:com.atmoboards.forum", expected: true),
            .init(have: "space:com.atmoboards.forum?collection=com.atmoboards.thread", need: "space:com.atmoboards.forum", expected: false),
            .init(have: "space:*?authority=*&collection=*", need: "space:com.atmoboards.forum", expected: true),
            .init(have: "space:*?authority=*", need: "space:com.atmoboards.forum", expected: false),
            .init(have: "space:*?authority=*", need: "space:com.atmoboards.forum?action=read", expected: true),
            .init(
                have: "space:com.atmoboards.forum?authority=*&action=read&manage=update&manage=delete",
                need: "space:com.atmoboards.forum?authority=did:plc:abc&action=read_self&manage=update",
                expected: true
            ),
            .init(
                have: "space:com.atmoboards.forum?authority=*&action=read&manage=update",
                need: "space:com.atmoboards.forum?authority=did:plc:abc&action=read_self&manage=delete",
                expected: false
            ),
            .init(have: "transition:generic", need: "space:com.atmoboards.forum?action=read", expected: false),
            .init(have: "space:com.atmoboards.forum?manage=update", need: "space:com.atmoboards.forum", expected: false),
        ]
        for item in cases {
            let granted = try ATProtoScopeSet(strict: item.have)
            let needed = try ATProtoScopeSet(strict: item.need)
            #expect(granted.covers(needed) == item.expected, "\(item.have) vs \(item.need)")
            #expect(granted.covers(granted), "\(item.have)")
            #expect(needed.covers(needed), "\(item.need)")
        }

        let setA: Set = ["atproto", "space:com.atmoboards.forum"]
        let setB: Set = [
            "atproto",
            "space?spaceType=com.atmoboards.forum&authority=self&skey=*&action=delete&action=update&action=create&action=read&action=read_self",
        ]
        #expect(OAuthScopeAdmissionPolicy.isDeclared(setA, by: setB))
        #expect(OAuthScopeAdmissionPolicy.isDeclared(setB, by: setA))
        _ = try OAuthScopeAdmissionPolicy.admit(requested: setB, declaredBy: setA, unknownScopes: .reject)
    }

    @Test("group-host split-scope coverage handles separate_management and self rewrite")
    func groupHostSplitScopeCoverage() throws {
        let groupDID = "did:plc:group1234567890abcdefgh"
        let otherDID = "did:plc:other1234567890abcdefgh"

        let requested = try ATProtoScopeSet(
            strict:
            "atproto repo:online.tidder.community "
                + "space:online.tidder.communitySpace?authority=self&collection=online.tidder.post&collection=online.tidder.comment&manage=create&manage=update"
        )
        let granted = try ATProtoScopeSet(
            strict:
            "atproto repo:online.tidder.community "
                + "space:online.tidder.communitySpace?authority=\(groupDID)&collection=online.tidder.post&collection=online.tidder.comment&action=read&action=create&action=update&action=delete "
                + "space:online.tidder.communitySpace?authority=\(groupDID)&action=read&manage=create&manage=update"
        )
        #expect(granted.covers(requested, forAccount: groupDID))
        #expect(!granted.covers(requested, forAccount: otherDID))

        let combined = try SpacePermission.parse(
            "space:online.tidder.communitySpace?authority=self&collection=online.tidder.post&manage=create&manage=update"
        )
        let split = combined.splitManagement()
        #expect(split.count == 2)
        #expect(split[0].manage.isEmpty && split[0].collection == [.nsid("online.tidder.post")])
        #expect(split[1].collection.isEmpty && split[1].action == [.read] && split[1].manage == [.create, .update])

        let readSelfSplit = try SpacePermission.parse(
            "space:online.tidder.communitySpace?authority=self&collection=online.tidder.post&action=read_self&action=create&manage=update"
        ).splitManagement()
        #expect(readSelfSplit.count == 2)
        #expect(readSelfSplit[1].action == [.readSelf] && readSelfSplit[1].manage == [.update])

        let readOnlyReq = try ATProtoScopeSet(strict: "atproto space:online.tidder.communitySpace?authority=self&action=read")
        #expect(granted.covers(readOnlyReq, forAccount: groupDID))
    }

    @Test("group-host split-scope coverage fails closed on missing manage, missing collection, and empty write collection")
    func groupHostSplitScopeFailClosed() throws {
        let groupDID = "did:plc:group1234567890abcdefgh"
        let otherDID = "did:plc:other1234567890abcdefgh"
        let requested = try ATProtoScopeSet(
            strict:
            "atproto repo:online.tidder.community "
                + "space:online.tidder.communitySpace?authority=self&collection=online.tidder.post&collection=online.tidder.comment&manage=create&manage=update"
        )

        let manageOnlyReq = try ATProtoScopeSet(strict: "atproto space:online.tidder.communitySpace?authority=self&manage=create&manage=update")
        let wildcardSplitManage = try ATProtoScopeSet(
            strict:
            "atproto space:*?authority=\(groupDID)&manage=create&manage=delete space:*?authority=\(groupDID)&manage=update"
        )
        #expect(wildcardSplitManage.covers(manageOnlyReq, forAccount: groupDID))
        #expect(!wildcardSplitManage.covers(manageOnlyReq, forAccount: otherDID))
        #expect(try !wildcardSplitManage.covers(ATProtoScopeSet(strict: "atproto space:online.tidder.communitySpace?authority=self"), forAccount: groupDID))

        let missingManage = try ATProtoScopeSet(
            strict:
            "atproto repo:online.tidder.community "
                + "space:online.tidder.communitySpace?authority=\(groupDID)&collection=online.tidder.post&collection=online.tidder.comment "
                + "space:online.tidder.communitySpace?authority=\(groupDID)&action=read&manage=create"
        )
        #expect(!missingManage.covers(requested, forAccount: groupDID))

        let missingCollection = try ATProtoScopeSet(
            strict:
            "atproto repo:online.tidder.community "
                + "space:online.tidder.communitySpace?authority=\(groupDID)&collection=online.tidder.post "
                + "space:online.tidder.communitySpace?authority=\(groupDID)&action=read&manage=create&manage=update"
        )
        #expect(!missingCollection.covers(requested, forAccount: groupDID))

        let emptyWriteReq = try ATProtoScopeSet(strict: "atproto space:online.tidder.communitySpace?authority=self&action=create&manage=create")
        let splitWildcard = try ATProtoScopeSet(
            strict:
            "atproto space:online.tidder.communitySpace?authority=\(groupDID)&collection=*&action=create "
                + "space:online.tidder.communitySpace?authority=\(groupDID)&action=read&manage=create"
        )
        #expect(!splitWildcard.covers(emptyWriteReq, forAccount: groupDID))
    }

    @Test("include: permission-set expansion supports resource:space and rejects malformed entries")
    func includeExpansionForSpace() throws {
        let authManageAdminJSON = """
        {
          "type": "permission-set",
          "permissions": [
            {"type": "permission", "resource": "space", "spaceType": "org.atgrp.meta", "authority": "self", "skey": "self", "collection": ["org.atgrp.about", "org.atgrp.config", "com.atproto.label.record"], "action": ["read", "create", "update", "delete"], "manage": ["update"]},
            {"type": "permission", "resource": "space", "spaceType": "org.atgrp.inbox", "authority": "*", "skey": "self", "collection": ["org.atgrp.invite"], "action": ["read_self", "create", "update", "delete"]},
            {"type": "permission", "resource": "rpc", "aud": "*", "lxm": ["org.atgrp.listJoinRequests", "org.atgrp.mod.updateSubject"]}
          ]
        }
        """
        let adminInclude = try IncludeScope.parse("include:org.atgrp.authManageAdmin")
        let adminSet = try JSONDecoder().decode(LexiconPermissionSet.self, from: Data(authManageAdminJSON.utf8))
        let adminExpanded = adminInclude.expansion(of: adminSet)
        #expect(adminExpanded.rejections.isEmpty)
        #expect(adminExpanded.permissions.count == 3)
        #expect(try adminInclude.expandToScopeStrings(adminSet) == [
            "space:org.atgrp.meta?skey=self&collection=com.atproto.label.record&collection=org.atgrp.about&collection=org.atgrp.config&manage=update",
            "space:org.atgrp.inbox?authority=*&skey=self&collection=org.atgrp.invite&action=read_self&action=create&action=update&action=delete",
            "rpc?lxm=org.atgrp.listJoinRequests&lxm=org.atgrp.mod.updateSubject&aud=*",
        ])

        let rejectionCases: [(String, [IncludeScope.ExpansionRejectionReason])] = [
            (#"[{"type":"permission","resource":"space","spaceType":"app.bsky.group"}]"#, [.outsideNamespaceAuthority]),
            (#"[{"type":"permission","resource":"space","spaceType":"*"}]"#, [.outsideNamespaceAuthority]),
            (#"[{"type":"permission","resource":"space","action":["read"]}]"#, [.invalidPermission]),
            (#"[{"type":"permission","resource":"space","spaceType":["org.atgrp.meta"]}]"#, [.invalidPermission]),
            (#"[{"type":"permission","resource":"space","spaceType":"org.atgrp.meta","collection":"org.atgrp.about"}]"#, [.invalidPermission]),
            (#"[{"type":"permission","resource":"space","spaceType":"org.atgrp.meta","spaceDid":"*"}]"#, [.invalidPermission]),
            (#"[{"type":"permission","resource":"space","spaceType":"org.atgrp.meta","collection":[]}]"#, [.invalidPermission]),
        ]
        for (permissionsJSON, expectedReasons) in rejectionCases {
            let doc = "{\"type\":\"permission-set\",\"permissions\":\(permissionsJSON)}"
            let set = try JSONDecoder().decode(LexiconPermissionSet.self, from: Data(doc.utf8))
            let result = adminInclude.expansion(of: set)
            #expect(result.permissions.isEmpty)
            #expect(result.rejections.map(\.reason) == expectedReasons)
        }
    }

    @Test("all 5 org.atgrp.auth*.json permission sets expand cleanly with zero rejections")
    func allFiveOrgAtgrpPermissionSetsExpand() throws {
        let groupDID = "did:plc:group234567abcdefghijklm"
        for fixture in OrgAtgrpPermissionSetFixtures.all {
            let include = try IncludeScope.parse("include:\(fixture.nsid)")
            let permSet = try JSONDecoder().decode(LexiconPermissionSet.self, from: Data(fixture.json.utf8))
            let expanded = include.expansion(of: permSet)
            #expect(expanded.rejections.isEmpty, "unexpected rejections for \(fixture.nsid): \(expanded.rejections)")
            #expect(expanded.permissions.count == fixture.expectedCount, "count mismatch for \(fixture.nsid)")

            let scopes = try include.expandToScopeStrings(permSet)
            let requestedSet = try ATProtoScopeSet(strict: (["atproto"] + scopes).joined(separator: " "))
            #expect(requestedSet.rejected.isEmpty)

            let splitTokens = try Self.splitTokensForHost(expanded.permissions, groupDID: groupDID)
            let grantedSet = try ATProtoScopeSet(strict: splitTokens.joined(separator: " "))
            #expect(grantedSet.covers(requestedSet, forAccount: groupDID), "split coverage failed for \(fixture.nsid)")
        }
    }

    private static func splitTokensForHost(
        _ permissions: [IncludedPermission],
        groupDID: String
    ) throws -> [String] {
        var tokens = ["atproto"]
        for perm in permissions {
            switch perm {
            case let .space(space):
                for piece in try space.withResolvedAuthority(groupDID).splitManagement() {
                    try tokens.append(piece.canonicalScopeString())
                }
            case let .rpc(rpc):
                try tokens.append(rpc.canonicalScopeString())
            case let .repo(repo):
                try tokens.append(repo.canonicalScopeString())
            }
        }
        return tokens
    }
}

private enum OrgAtgrpPermissionSetFixtures {
    struct Fixture {
        let nsid: String
        let expectedCount: Int
        let json: String
    }

    static let all: [Fixture] = [
        .init(
            nsid: "org.atgrp.authManageAdmin",
            expectedCount: 4,
            json: """
            {"type":"permission-set","permissions":[
              {"type":"permission","resource":"space","spaceType":"org.atgrp.meta","authority":"self","skey":"self","collection":["org.atgrp.about","org.atgrp.config","com.atproto.label.record"],"action":["read","create","update","delete"],"manage":["update"]},
              {"type":"permission","resource":"space","spaceType":"org.atgrp.members","authority":"self","skey":"self","collection":["org.atgrp.rule","org.atgrp.labeler","org.atgrp.role","org.atgrp.membership","com.atproto.label.record"],"action":["read","create","update","delete"],"manage":["update"]},
              {"type":"permission","resource":"space","spaceType":"org.atgrp.inbox","authority":"*","skey":"self","collection":["org.atgrp.invite"],"action":["read_self","create","update","delete"]},
              {"type":"permission","resource":"rpc","aud":"*","lxm":["org.atgrp.listJoinRequests","org.atgrp.denyJoinRequest","org.atgrp.internal.listInvites","org.atgrp.mod.querySubjects","org.atgrp.mod.querySubjectHistory","org.atgrp.internal.getModSubjectBlob","org.atgrp.mod.updateSubject"]}
            ]}
            """
        ),
        .init(
            nsid: "org.atgrp.authManageBasic",
            expectedCount: 2,
            json: """
            {"type":"permission-set","permissions":[
              {"type":"permission","resource":"space","spaceType":"org.atgrp.meta","authority":"self","skey":"self","collection":["org.atgrp.about"],"action":["read","create","update","delete"]},
              {"type":"permission","resource":"space","spaceType":"org.atgrp.members","authority":"self","skey":"self","collection":["org.atgrp.rule"],"action":["read","create","update","delete"]}
            ]}
            """
        ),
        .init(
            nsid: "org.atgrp.authManageMembers",
            expectedCount: 3,
            json: """
            {"type":"permission-set","permissions":[
              {"type":"permission","resource":"space","spaceType":"org.atgrp.members","authority":"self","skey":"self","collection":["org.atgrp.membership"],"action":["read","create","update","delete"]},
              {"type":"permission","resource":"space","spaceType":"org.atgrp.inbox","authority":"*","skey":"self","collection":["org.atgrp.invite"],"action":["read_self","create","update","delete"]},
              {"type":"permission","resource":"rpc","aud":"*","lxm":["org.atgrp.listJoinRequests","org.atgrp.denyJoinRequest","org.atgrp.internal.listInvites"]}
            ]}
            """
        ),
        .init(
            nsid: "org.atgrp.authModerate",
            expectedCount: 4,
            json: """
            {"type":"permission-set","permissions":[
              {"type":"permission","resource":"space","spaceType":"org.atgrp.meta","authority":"self","skey":"self","collection":["com.atproto.label.record"],"action":["read","create","update","delete"]},
              {"type":"permission","resource":"space","spaceType":"org.atgrp.members","authority":"self","skey":"self","collection":["com.atproto.label.record"],"action":["read","create","update","delete"]},
              {"type":"permission","resource":"space","spaceType":"org.atgrp.members","authority":"self","skey":"self","collection":["org.atgrp.membership"],"action":["read","delete"]},
              {"type":"permission","resource":"rpc","aud":"*","lxm":["org.atgrp.mod.querySubjects","org.atgrp.mod.querySubjectHistory","org.atgrp.internal.getModSubjectBlob","org.atgrp.mod.updateSubject"]}
            ]}
            """
        ),
        .init(
            nsid: "org.atgrp.authParticipate",
            expectedCount: 4,
            json: """
            {"type":"permission-set","permissions":[
              {"type":"permission","resource":"space","spaceType":"org.atgrp.meta","authority":"*","skey":"self","action":["read"]},
              {"type":"permission","resource":"space","spaceType":"org.atgrp.members","authority":"*","skey":"self","collection":["org.atgrp.confirmation"],"action":["read","create","update","delete"]},
              {"type":"permission","resource":"space","spaceType":"org.atgrp.inbox","authority":"self","skey":"self","action":["read"],"manage":["create"]},
              {"type":"permission","resource":"rpc","aud":"*","lxm":["org.atgrp.requestJoin","org.atgrp.cancelJoinRequest","org.atgrp.internal.getJoinRequest","org.atgrp.leaveGroup","org.atgrp.internal.getActorInvites","org.atgrp.internal.declineInvite","org.atgrp.mod.submitReport","org.atgrp.mod.submitAppeal","org.atgrp.mod.querySelfHistory"]}
            ]}
            """
        ),
    ]
}
