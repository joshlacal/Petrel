#if os(iOS) || os(macOS)
    import Foundation
    @testable import Petrel
    import Testing

    @Suite("Startup Recovery Apple Keychain Contracts", .serialized)
    struct StartupRecoveryAppleKeychainTests {
        @Test("Gateway cold launch runs at most 4 Keychain IPCs for 1 account")
        func gatewaySingleAccountColdLaunchIPCContract() async throws {
            try await withSerializedStorageOverrideTest {
                let recorder = InstrumentedAppleKeychain()
                let store = AppleKeychainStore(
                    operations: recorder.operations,
                    defaultAccessGroup: "test.startup.group"
                )
                KeychainManager._setStorageOverride(store)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.gateway.single.\(UUID().uuidString)"
                let did = "did:plc:singlegateway0000000000"
                let storage = KeychainStorage(namespace: namespace)
                try await storage.saveAccount(
                    makeStartupTestAccount(did: did, handle: "single.example"),
                    for: did
                )
                try await storage.saveGatewaySession("gw-single-session", for: did)
                try await storage.saveCurrentDID(did)

                KeychainManager.clearCache()
                recorder.resetRecordedOps()

                let client = try await ATProtoClient(
                    oauthConfig: makeStartupTestOAuthConfig(),
                    namespace: namespace,
                    authMode: .gateway(makeStartupTestGatewayConfig())
                )
                let initOps = recorder.snapshot()
                #expect(initOps.count <= 4)
                #expect(initOps.allSatisfy { !($0.account?.contains(".session.") ?? false) })
                #expect(initOps.allSatisfy { !($0.account?.contains("dpopKey") ?? false) })
                #expect(initOps.allSatisfy { !($0.tag?.contains("dpopKey") ?? false) })
                #expect(initOps.allSatisfy { !$0.queueLabel.contains(".cooperative") })
                await client.waitForDeferredMaintenanceForTesting()
            }
        }

        @Test("Gateway cold launch runs at most 4 critical-path Keychain IPCs for 5 accounts")
        func gatewayMultiAccountColdLaunchIPCContract() async throws {
            try await withSerializedStorageOverrideTest {
                let recorder = InstrumentedAppleKeychain()
                let store = AppleKeychainStore(
                    operations: recorder.operations,
                    defaultAccessGroup: "test.startup.group"
                )
                KeychainManager._setStorageOverride(store)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.gateway.multi.\(UUID().uuidString)"
                let storage = KeychainStorage(namespace: namespace)
                let dids = (1 ... 5).map { "did:plc:multigateway00000000000\($0)" }
                for (index, did) in dids.enumerated() {
                    try await storage.saveAccount(
                        makeStartupTestAccount(did: did, handle: "user\(index).example"),
                        for: did
                    )
                    try await storage.saveGatewaySession("gw-session-\(index)", for: did)
                }
                try await storage.saveCurrentDID(dids[0])

                KeychainManager.clearCache()
                recorder.resetRecordedOps()

                let client = try await ATProtoClient(
                    oauthConfig: makeStartupTestOAuthConfig(),
                    namespace: namespace,
                    authMode: .gateway(makeStartupTestGatewayConfig())
                )
                let initOps = recorder.snapshot()
                #expect(initOps.count <= 4)
                #expect(initOps.allSatisfy { !($0.account?.contains("accountDIDs") ?? false) })
                #expect(initOps.allSatisfy { !$0.queueLabel.contains(".cooperative") })
                await client.waitForDeferredMaintenanceForTesting()
            }
        }

        @Test("Legacy cold launch skips gatewaySession and dpopKey lookups and runs no synchronous Security calls on cooperative threads")
        func legacyColdLaunchSkipsGatewayAndDPoPAndOffloadsSecurityCalls() async throws {
            try await withSerializedStorageOverrideTest {
                let recorder = InstrumentedAppleKeychain()
                let store = AppleKeychainStore(
                    operations: recorder.operations,
                    defaultAccessGroup: "test.startup.group"
                )
                KeychainManager._setStorageOverride(store)
                defer { KeychainManager._setStorageOverride(nil) }

                let namespace = "test.legacy.coldlaunch.\(UUID().uuidString)"
                let did = "did:plc:legacycoldlaunch00000000"
                let storage = KeychainStorage(namespace: namespace)
                try await storage.saveAccount(
                    makeStartupTestAccount(did: did, handle: "legacy.example"),
                    for: did
                )
                try await storage.saveSession(makeStartupTestFreshSession(did: did), for: did)
                try await storage.saveCurrentDID(did)

                KeychainManager.clearCache()
                recorder.resetRecordedOps()

                let client = try await ATProtoClient(
                    oauthConfig: makeStartupTestOAuthConfig(),
                    namespace: namespace,
                    authMode: .legacy
                )
                let initOps = recorder.snapshot()
                assertNoGatewayDPoPOrCooperativeOps(initOps)

                await client.waitForDeferredMaintenanceForTesting()
                assertNoGatewayDPoPOrCooperativeOps(recorder.snapshot())
            }
        }

        private func assertNoGatewayDPoPOrCooperativeOps(
            _ ops: [InstrumentedAppleKeychain.RecordedOp]
        ) {
            #expect(ops.allSatisfy { !($0.account?.contains("gatewaySession") ?? false) })
            #expect(ops.allSatisfy { !($0.account?.contains("dpopKey") ?? false) })
            #expect(ops.allSatisfy { !($0.tag?.contains("dpopKey") ?? false) })
            #expect(
                ops
                    .filter { $0.kind == .copyMatching || $0.kind == .delete }
                    .allSatisfy { !$0.queueLabel.contains(".cooperative") }
            )
        }
    }
#endif
