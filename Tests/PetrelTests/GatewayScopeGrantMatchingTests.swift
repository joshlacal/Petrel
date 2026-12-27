@testable import Petrel
import XCTest

/// An authorization server writes the account's DID into a `space:` scope that was asked
/// for with its own-account authority. These pin exactly that allowance and nothing wider.
final class GatewayScopeGrantMatchingTests: XCTestCase {
    private let did = "did:plc:alice1234567890abcdefgh"
    private let otherDID = "did:plc:mallory234567890abcdefgh"
    private let mailbox =
        "space:blue.catbird.labyrinth.mailbox?action=create&action=delete&action=read&action=update"
            + "&collection=blue.catbird.labyrinth.device&collection=blue.catbird.labyrinth.epoch"

    private func covers(_ granted: Set<String>, _ required: String) -> Bool {
        GatewayScopeGrantMatching.grants(granted, cover: required, accountDID: did)
    }

    func testExactStringCovers() {
        XCTAssertTrue(covers(["atproto", mailbox], mailbox))
        XCTAssertTrue(covers(["atproto", "identity:handle"], "identity:handle"))
    }

    func testOwnAccountAuthorityResolvedToTheAccountDIDCovers() {
        XCTAssertTrue(covers(["atproto", mailbox + "&authority=\(did)"], mailbox))
        // Parameter order is the server's to choose.
        let reordered = "space:blue.catbird.labyrinth.mailbox?authority=\(did)"
            + "&collection=blue.catbird.labyrinth.epoch&collection=blue.catbird.labyrinth.device"
            + "&action=update&action=read&action=delete&action=create"
        XCTAssertTrue(covers([reordered], mailbox))
        // A percent-encoded DID is the same DID.
        let encoded = did.replacingOccurrences(of: ":", with: "%3A")
        XCTAssertTrue(covers([mailbox + "&authority=\(encoded)"], mailbox))
        // An explicit `self` in the request is the same request.
        XCTAssertTrue(covers([mailbox + "&authority=\(did)"], mailbox + "&authority=self"))
    }

    func testAnotherAccountOrAWildcardAuthorityDoesNotCover() {
        XCTAssertFalse(covers([mailbox + "&authority=\(otherDID)"], mailbox))
        XCTAssertFalse(covers([mailbox + "&authority=*"], mailbox))
    }

    func testAWildcardAuthorityRequestNeedsTheWildcardGrant() {
        let conversation = "space:blue.catbird.labyrinth.conversation?action=read&authority=*"
            + "&collection=blue.catbird.labyrinth.batch"
        XCTAssertTrue(covers([conversation], conversation))
        let narrowed = conversation.replacingOccurrences(of: "authority=*", with: "authority=\(did)")
        XCTAssertFalse(covers([narrowed], conversation))
    }

    func testANarrowerGrantDoesNotCover() {
        let noRead = mailbox.replacingOccurrences(of: "&action=read", with: "") + "&authority=\(did)"
        XCTAssertFalse(covers([noRead], mailbox))
        let oneCollection = mailbox.replacingOccurrences(of: "&collection=blue.catbird.labyrinth.epoch", with: "")
            + "&authority=\(did)"
        XCTAssertFalse(covers([oneCollection], mailbox))
        let otherType = mailbox.replacingOccurrences(of: "labyrinth.mailbox", with: "labyrinth.conversation")
            + "&authority=\(did)"
        XCTAssertFalse(covers([otherType], mailbox))
    }

    func testScopesOutsideTheSpaceFamilyCompareExactly() {
        XCTAssertFalse(covers(["repo:blue.catbird.chat.device"], "repo:blue.catbird.chat.device?action=create"))
        XCTAssertFalse(covers(["transition:generic"], "blob:*/*"))
    }

    func testMalformedSpaceScopesNeverMatchByCanonicalForm() {
        XCTAssertNil(GatewayScopeGrantMatching.canonicalSpaceScope("space:a.b.c?action", accountDID: did))
        XCTAssertNil(GatewayScopeGrantMatching.canonicalSpaceScope("space:a.b.c?authority=self&authority=*", accountDID: did))
        XCTAssertNil(GatewayScopeGrantMatching.canonicalSpaceScope("space:a.b.c?action=read", accountDID: ""))
        XCTAssertNil(GatewayScopeGrantMatching.canonicalSpaceScope("repo:a.b.c?action=create", accountDID: did))
    }

    func testOnlyEquivalentSpaceDefaultsCover() {
        let defaults = "space:blue.catbird.labyrinth.mailbox?skey=*&authority=\(did)"
            + "&collection=blue.catbird.labyrinth.device&collection=blue.catbird.labyrinth.epoch"
        XCTAssertTrue(covers([defaults], mailbox))
        XCTAssertTrue(covers([mailbox], defaults))
        XCTAssertFalse(covers([defaults + "&action=read_self"], mailbox))
        XCTAssertFalse(covers([mailbox.replacingOccurrences(of: "=read", with: "=read_self")], mailbox))
        XCTAssertFalse(covers([defaults.replacingOccurrences(of: "skey=*", with: "skey=other")], mailbox))
        XCTAssertNil(GatewayScopeGrantMatching.canonicalSpaceScope(defaults + "&skey=*", accountDID: did))
    }

    func testEncodedAmpersandsCannotSynthesizeAnotherParameter() {
        let merged = mailbox.replacingOccurrences(of: ".device&collection=", with: ".device%26collection=")
        XCTAssertFalse(covers([merged], mailbox))
        XCTAssertFalse(covers([mailbox], merged))
    }

    func testUpgradeRetiresOnlyExplicitlyRequestedReplacements() {
        let oldKeys = "repo:blue.catbird.labyrinth.mailboxKeys"
        let newKeys = "repo:blue.catbird.partridge.mailboxKeys"
        let current = mailbox.replacingOccurrences(of: "labyrinth", with: "partridge")
        let prior = [mailbox + "&authority=\(did)", oldKeys, "atproto"]
        let replacements = [mailbox: current, oldKeys: newKeys]
        let required = GatewayScopeGrantMatching.requiredForUpgrade(
            prior: prior, requested: [current], replacements: replacements, accountDID: did
        )
        XCTAssertEqual(required, [current, oldKeys, "atproto"])
        let resolved = current + "&authority=" + did.replacingOccurrences(of: ":", with: "%3A")
        let granted: Set<String> = [resolved, oldKeys, "atproto"]
        XCTAssertTrue(GatewayScopeGrantMatching.grants(granted, coverAll: required, accountDID: did))
        XCTAssertFalse(covers(granted, mailbox))
        for missing in granted {
            XCTAssertFalse(GatewayScopeGrantMatching.grants(
                granted.subtracting([missing]), coverAll: required, accountDID: did
            ))
        }
    }

    func testNoImplicitMigrationOnUpgrade() {
        let current = mailbox.replacingOccurrences(of: "labyrinth", with: "partridge")
        let required = GatewayScopeGrantMatching.requiredForUpgrade(
            prior: [mailbox], requested: [current], replacements: [:], accountDID: did
        )
        XCTAssertEqual(required, [mailbox, current])
        let partial = current.replacingOccurrences(of: "&action=read", with: "")
        let unrequested = GatewayScopeGrantMatching.requiredForUpgrade(
            prior: [mailbox], requested: [partial], replacements: [mailbox: current], accountDID: did
        )
        XCTAssertEqual(unrequested, [mailbox, partial])
        let otherGrants = [mailbox + "&authority=\(otherDID)", mailbox + "&authority=*", mailbox + "&action=other"]
        let unrelated = GatewayScopeGrantMatching.requiredForUpgrade(
            prior: otherGrants, requested: [current], replacements: [mailbox: current], accountDID: did
        )
        XCTAssertEqual(unrelated, Set(otherGrants + [current]))
    }

    func testCoverAllNeedsEveryScope() {
        let granted: Set<String> = ["atproto", "blob:*/*", mailbox + "&authority=\(did)"]
        XCTAssertTrue(GatewayScopeGrantMatching.grants(granted, coverAll: ["atproto", mailbox], accountDID: did))
        XCTAssertFalse(
            GatewayScopeGrantMatching.grants(granted, coverAll: ["atproto", mailbox, "identity:handle"], accountDID: did)
        )
    }

    func testSplitManagementGrantCoversCombinedRequest() {
        let combined = "space:online.tidder.communitySpace?authority=self"
            + "&collection=online.tidder.post&manage=create&manage=update"
        let recordsHalf = "space:online.tidder.communitySpace?authority=\(did)"
            + "&collection=online.tidder.post&action=read&action=create&action=update&action=delete"
        let manageHalfNarrow = "space:online.tidder.communitySpace?authority=\(did)&action=read&manage=create&manage=update"
        let manageHalfFull = "space:online.tidder.communitySpace?authority=\(did)&manage=create&manage=update"

        // Covered when granted holds both halves (narrowed action=read or preserved default action)
        XCTAssertTrue(covers([recordsHalf, manageHalfNarrow], combined))
        XCTAssertTrue(covers([recordsHalf, manageHalfFull], combined))

        // Missing either half fails closed
        XCTAssertFalse(covers([recordsHalf], combined))
        XCTAssertFalse(covers([manageHalfNarrow], combined))

        // Narrower manage op or wrong/wildcard authority fails closed
        let narrowManage = "space:online.tidder.communitySpace?authority=\(did)&action=read&manage=create"
        XCTAssertFalse(covers([recordsHalf, narrowManage], combined))
        let wildcardManage = "space:online.tidder.communitySpace?authority=*&action=read&manage=create&manage=update"
        XCTAssertFalse(covers([recordsHalf, wildcardManage], combined))
        let otherManage = "space:online.tidder.communitySpace?authority=\(otherDID)&action=read&manage=create&manage=update"
        XCTAssertFalse(covers([recordsHalf, otherManage], combined))
    }
}
