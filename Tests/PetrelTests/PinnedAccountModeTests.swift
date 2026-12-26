import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
@testable import Petrel
import XCTest

final class PinnedAccountModeTests: XCTestCase {
    private let accountADID = "did:plc:accounta000000000000000000"
    private let accountBDID = "did:plc:accountb000000000000000000"
    private let missingDID = "did:plc:missing0000000000000000000"
    private let gatewayURL = URL(string: "https://gateway.example")!
    private let pdsAURL = URL(string: "https://pds-a.example")!
    private let pdsBURL = URL(string: "https://pds-b.example")!
    private var backend: GroupAwareInMemorySecureStorage!

    override func setUp() async throws {
        try await super.setUp()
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

    private func makeOAuthConfig() -> OAuthConfig {
        OAuthConfig(
            clientId: "https://client.example/client-metadata.json",
            redirectUri: "https://client.example/oauth/callback",
            scope: "atproto"
        )
    }

    private func makeGatewayConfig() -> GatewayConfiguration {
        .legacyEquivalent(gatewayURL: gatewayURL)
    }

    private func seedAccounts(
        namespace: String,
        accessGroup: String? = nil,
        sessionA: String = "00000000-0000-4000-8000-00000000000a",
        sessionB: String? = "00000000-0000-4000-8000-00000000000b"
    ) async throws -> KeychainStorage {
        let storage = KeychainStorage(namespace: namespace, accessGroup: accessGroup)
        let accountA = Account(
            did: accountADID,
            handle: "alice.example",
            pdsURL: pdsAURL,
            bskyAppViewDID: "did:web:appview-a.example#bsky_appview",
            bskyChatDID: "did:web:chat-a.example#bsky_chat"
        )
        let accountB = Account(
            did: accountBDID,
            handle: "bob.example",
            pdsURL: pdsBURL,
            bskyAppViewDID: "did:web:appview-b.example#bsky_appview",
            bskyChatDID: "did:web:chat-b.example#bsky_chat"
        )
        try await storage.saveAccount(accountA, for: accountADID)
        try await storage.saveAccount(accountB, for: accountBDID)
        try await storage.saveGatewaySession(sessionA, for: accountADID)
        if let sessionB {
            try await storage.saveGatewaySession(sessionB, for: accountBDID)
        }
        try await storage.saveCurrentDID(accountADID)
        return storage
    }

    func testPinnedClientLeavesKeychainCurrentDIDUntouchedAndIsolatesContinuity() async throws {
        let namespace = "test.pinned.isolation.\(UUID().uuidString)"
        let storage = try await seedAccounts(namespace: namespace)

        let mainClient = try await ATProtoClient(
            oauthConfig: makeOAuthConfig(),
            namespace: namespace,
            authMode: .gateway(makeGatewayConfig())
        )
        let mainBefore = await mainClient.authContinuitySnapshot()
        let mainMode = await mainClient.accountSelectionMode
        XCTAssertEqual(mainBefore.did, accountADID)
        XCTAssertEqual(mainMode, .persisted)

        let pinnedClient = try await ATProtoClient(
            oauthConfig: makeOAuthConfig(),
            namespace: namespace,
            authMode: .gateway(makeGatewayConfig()),
            accountSelectionMode: .pinned(did: accountBDID)
        )

        let pinnedMode = await pinnedClient.accountSelectionMode
        XCTAssertEqual(pinnedMode, .pinned(did: accountBDID))
        let pinnedAccount = await pinnedClient.getCurrentAccount()
        XCTAssertEqual(pinnedAccount?.did, accountBDID)

        // Keychain currentDID must remain Account A.
        let storedCurrentDID = try await storage.getCurrentDID()
        XCTAssertEqual(storedCurrentDID, accountADID)

        // Main client continuity snapshot must remain stable with no generation bump.
        let mainAfter = await mainClient.authContinuitySnapshot()
        XCTAssertEqual(mainAfter, mainBefore)

        // Pinned client continuity snapshot reports Account B even while Keychain currentDID is Account A.
        let pinnedSnapshot = await pinnedClient.authContinuitySnapshot()
        XCTAssertEqual(pinnedSnapshot.did, accountBDID)
        XCTAssertTrue(pinnedSnapshot.mode.isGateway)

        // Cold launch restores Account A.
        let coldLaunchClient = try await ATProtoClient(
            oauthConfig: makeOAuthConfig(),
            namespace: namespace,
            authMode: .gateway(makeGatewayConfig())
        )
        let coldAccount = await coldLaunchClient.getCurrentAccount()
        XCTAssertEqual(coldAccount?.did, accountADID)
    }

    func testPinnedClientRejectsSwitchingToDifferentDIDWithoutMutatingKeychain() async throws {
        let namespace = "test.pinned.reject-switch.\(UUID().uuidString)"
        let storage = try await seedAccounts(namespace: namespace)

        let pinnedClient = try await ATProtoClient(
            oauthConfig: makeOAuthConfig(),
            namespace: namespace,
            authMode: .gateway(makeGatewayConfig()),
            accountSelectionMode: .pinned(did: accountBDID)
        )

        do {
            try await pinnedClient.switchToAccount(did: accountADID)
            XCTFail("Expected switchToAccount to throw for a different DID on a pinned client")
        } catch let error as AccountError {
            XCTAssertEqual(
                error,
                .pinnedAccountSwitchNotAllowed(pinnedDID: accountBDID, requestedDID: accountADID)
            )
        }

        // Switching to the same pinned DID succeeds and still does not write Keychain currentDID.
        try await pinnedClient.switchToAccount(did: accountBDID)
        let storedCurrentDID = try await storage.getCurrentDID()
        XCTAssertEqual(storedCurrentDID, accountADID)
        let pinnedAccount = await pinnedClient.getCurrentAccount()
        XCTAssertEqual(pinnedAccount?.did, accountBDID)
    }

    func testPinnedClientRejectsEmptyDID() async throws {
        let namespace = "test.pinned.empty-did.\(UUID().uuidString)"
        do {
            _ = try await ATProtoClient(
                oauthConfig: makeOAuthConfig(),
                namespace: namespace,
                authMode: .gateway(makeGatewayConfig()),
                accountSelectionMode: .pinned(did: "")
            )
            XCTFail("Expected empty pinned DID to throw AccountError.invalidAccount")
        } catch let error as AccountError {
            XCTAssertEqual(error, .invalidAccount)
        }
    }

    func testPinnedClientForMissingAccountDoesNotClearKeychainCurrentDID() async throws {
        let namespace = "test.pinned.missing-account.\(UUID().uuidString)"
        let storage = try await seedAccounts(namespace: namespace)

        let pinnedClient = try await ATProtoClient(
            oauthConfig: makeOAuthConfig(),
            namespace: namespace,
            authMode: .gateway(makeGatewayConfig()),
            accountSelectionMode: .pinned(did: missingDID)
        )

        let account = await pinnedClient.getCurrentAccount()
        XCTAssertNil(account)

        let snapshot = await pinnedClient.authContinuitySnapshot()
        XCTAssertNil(snapshot.did)

        let storedCurrentDID = try await storage.getCurrentDID()
        XCTAssertEqual(storedCurrentDID, accountADID)
    }

    func testPinnedClientDoesNotRunLegacyGatewayMigration() async throws {
        let namespace = "test.pinned.no-legacy-migration.\(UUID().uuidString)"
        let storage = try await seedAccounts(namespace: namespace, sessionB: nil)

        // Seed a legacy global gateway session; pinned client for Account B must not migrate it.
        try backend.store(
            key: "gatewaySession",
            value: Data("legacy-session-for-other-account".utf8),
            namespace: KeychainStorage.legacyGlobalGatewaySessionNamespace,
            accessGroup: nil
        )

        let pinnedClient = try await ATProtoClient(
            oauthConfig: makeOAuthConfig(),
            namespace: namespace,
            authMode: .gateway(makeGatewayConfig()),
            accountSelectionMode: .pinned(did: accountBDID)
        )

        let snapshot = await pinnedClient.authContinuitySnapshot()
        XCTAssertNil(snapshot.did)

        // Verify Account B did not receive the legacy session and Keychain currentDID stayed Account A.
        let storedCurrentDID = try await storage.getCurrentDID()
        XCTAssertEqual(storedCurrentDID, accountADID)
        let migratedKey = "\(namespace).gatewaySession.\(accountBDID)"
        XCTAssertThrowsError(try backend.retrieve(key: migratedKey, namespace: namespace, accessGroup: nil))
    }

    func testPinnedClientConfiguresNonGatewayPDSAndServiceDIDsForPinnedAccountOnly() async throws {
        let namespace = "test.pinned.service-dids.\(UUID().uuidString)"
        let storage = try await seedAccounts(namespace: namespace)

        let pinnedClient = try await ATProtoClient(
            oauthConfig: makeOAuthConfig(),
            namespace: namespace,
            authMode: .publicOAuth,
            accountSelectionMode: .pinned(did: accountBDID)
        )

        let baseURL = await pinnedClient.networkService.baseURL
        XCTAssertEqual(baseURL, pdsBURL)
        let appViewDID = await pinnedClient.networkService.getServiceDID(for: "app.bsky")
        let chatDID = await pinnedClient.networkService.getServiceDID(for: "chat.bsky")
        XCTAssertEqual(appViewDID, "did:web:appview-b.example#bsky_appview")
        XCTAssertEqual(chatDID, "did:web:chat-b.example#bsky_chat")

        let storedCurrentDID = try await storage.getCurrentDID()
        XCTAssertEqual(storedCurrentDID, accountADID)
    }

    func testPinnedAccountManagerNeverMutatesKeychainCurrentDIDOnClearOrRemove() async throws {
        let namespace = "test.pinned.account-manager-ops.\(UUID().uuidString)"
        let storage = try await seedAccounts(namespace: namespace)
        let accountManager = await AccountManager(
            storage: storage,
            selectionMode: .pinned(did: accountBDID)
        )

        await accountManager.clearCurrentAccount()
        var currentDID = try await storage.getCurrentDID()
        XCTAssertEqual(currentDID, accountADID)

        await accountManager.clearCurrentAccount(ifMatches: accountBDID)
        currentDID = try await storage.getCurrentDID()
        XCTAssertEqual(currentDID, accountADID)

        try await accountManager.removeAccount(did: accountBDID)
        currentDID = try await storage.getCurrentDID()
        XCTAssertEqual(currentDID, accountADID)
        let removedAccount = await accountManager.getCurrentAccount()
        XCTAssertNil(removedAccount)
        currentDID = try await storage.getCurrentDID()
        XCTAssertEqual(currentDID, accountADID)
    }

    func testActiveAccountGatewayScopeUpgradeGuardRemainsValidDuringPinnedClientActivity() async throws {
        let namespace = "test.pinned.scope-upgrade.\(UUID().uuidString)"
        let storage = try await seedAccounts(namespace: namespace)

        let mainAccountManager = await AccountManager(storage: storage, selectionMode: .persisted)
        let mainClient = try await ATProtoClient(
            oauthConfig: makeOAuthConfig(),
            namespace: namespace,
            authMode: .gateway(makeGatewayConfig())
        )
        let mainBefore = await mainClient.authContinuitySnapshot()
        XCTAssertEqual(mainBefore.did, accountADID)

        // Spin up a pinned client for Account B and exercise it.
        let pinnedClient = try await ATProtoClient(
            oauthConfig: makeOAuthConfig(),
            namespace: namespace,
            authMode: .gateway(makeGatewayConfig()),
            accountSelectionMode: .pinned(did: accountBDID)
        )
        let pinnedSnapshot = await pinnedClient.authContinuitySnapshot()
        XCTAssertEqual(pinnedSnapshot.did, accountBDID)

        // Verify the exact active-identity guard used by ConfidentialGatewayStrategy
        // (startGatewayScopeUpgradeLocked / completeGatewayScopeUpgradeLocked) still passes for Account A.
        let activeAccount = await mainAccountManager.getCurrentAccount()
        let keychainCurrentDID = try await storage.getCurrentDID()
        XCTAssertEqual(activeAccount?.did, accountADID)
        XCTAssertEqual(keychainCurrentDID, accountADID)

        // Calling completeGatewayScopeUpgrade with no pending upgrade should fail with GatewayError.invalidSession
        // (proving it passed the active-identity AuthError.invalidCredentials guard!).
        let callbackURL = URL(string: "https://gateway.example/oauth/callback")!
        do {
            _ = try await mainClient.completeGatewayScopeUpgrade(
                callbackURL: callbackURL,
                for: accountADID
            )
            XCTFail("Expected GatewayError.invalidSession when no pending upgrade exists")
        } catch ConfidentialGatewayStrategy.GatewayError.invalidSession {
            // Expected: passed active-identity guard and reached pending-upgrade check.
        }

        let mainAfter = await mainClient.authContinuitySnapshot()
        XCTAssertEqual(mainAfter, mainBefore)
    }
}
