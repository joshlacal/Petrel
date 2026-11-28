import Foundation
@testable import Petrel
import XCTest
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A sign-in leaves its account in `justAuthenticatedAccount`; switching to another account
/// afterwards must resolve to the account switched to, not the one that signed in.
final class JustAuthenticatedAccountTests: XCTestCase {
    private let signedInDID = "did:plc:justsignedin"
    private let otherDID = "did:plc:switchedback"
    private let gatewayURL = URL(string: "https://gateway.example")!
    private var backend: GroupAwareInMemorySecureStorage!

    override func setUp() async throws {
        try await super.setUp()
        // The override is process-wide; hold it for the whole test.
        await acquireStorageOverrideTestLock()
        backend = GroupAwareInMemorySecureStorage()
        KeychainManager._setStorageOverride(backend)
    }

    override func tearDown() async throws {
        KeychainManager._setStorageOverride(nil)
        backend = nil
        await releaseStorageOverrideTestLock()
        try await super.tearDown()
    }

    private func makeClientWithTwoAccounts() async throws -> ATProtoClient {
        let namespace = "test.just-authenticated.\(UUID().uuidString)"
        let storage = KeychainStorage(namespace: namespace)
        let client = try await ATProtoClient(
            oauthConfig: OAuthConfig(
                clientId: "https://client.example/client-metadata.json",
                redirectUri: "blue.catbird:/oauth/callback",
                scope: "atproto"
            ),
            namespace: namespace,
            authMode: .gateway(.legacyEquivalent(gatewayURL: gatewayURL))
        )
        for (did, handle) in [(signedInDID, "signedin.example"), (otherDID, "other.example")] {
            try await storage.saveAccount(Account(did: did, handle: handle, pdsURL: gatewayURL), for: did)
            try await storage.saveGatewaySession("session-\(handle)", for: did)
        }
        return client
    }

    private func markJustSignedIn(_ client: ATProtoClient) async {
        await client.setJustAuthenticatedAccountForTesting(
            (did: signedInDID, handle: "signedin.example", pdsURL: gatewayURL)
        )
    }

    func testSwitchingAwayFromJustSignedInAccountResolvesToTarget() async throws {
        let client = try await makeClientWithTwoAccounts()
        try await client.switchToAccount(did: signedInDID)
        await markJustSignedIn(client)

        try await client.switchToAccount(did: otherDID)

        let did = try await client.getDid()
        XCTAssertEqual(did, otherDID)
        let handle = try await client.getHandle()
        XCTAssertEqual(handle, "other.example")
    }

    func testCurrentAccountWinsOverLeftoverSignIn() async throws {
        let client = try await makeClientWithTwoAccounts()
        try await client.switchToAccount(did: otherDID)
        await markJustSignedIn(client)

        let info = await client.getActiveAccountInfo()
        XCTAssertEqual(info.did, otherDID)
    }

    func testJustSignedInAccountIsUsedBeforeAnyCurrentAccount() async throws {
        let client = try await makeClientWithTwoAccounts()
        await markJustSignedIn(client)

        let info = await client.getActiveAccountInfo()
        XCTAssertEqual(info.did, signedInDID)
    }
}

private extension ATProtoClient {
    func setJustAuthenticatedAccountForTesting(_ account: (did: String, handle: String?, pdsURL: URL)) {
        justAuthenticatedAccount = account
    }
}
