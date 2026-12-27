#if DEBUG
    import Foundation
    @testable import Petrel
    import Testing

    @Suite("Session fallback publication races", .serialized)
    struct SessionFallbackPublicationRaceTests {
        private let did = "did:plc:publicationrace"

        private func session(_ label: String, at date: Date) -> Session {
            Session(
                accessToken: "access-\(label)",
                refreshToken: "refresh-\(label)",
                createdAt: date,
                expiresIn: 3600,
                tokenType: .bearer,
                did: did
            )
        }

        private struct Fixture {
            let storage: KeychainStorage
            let backend: CountingSecureStorage
            let namespace: String
        }

        private func makeFixture(_ label: String) throws -> Fixture {
            let namespace = "test.\(label).\(UUID().uuidString)"
            let backend = CountingSecureStorage()
            let storage = try KeychainStorage(
                namespace: namespace,
                credentialStorage: CredentialStorageConfiguration(backend: backend, identifier: namespace)
            )
            return Fixture(storage: storage, backend: backend, namespace: namespace)
        }

        @Test("A sign-in during fallback reads wins over all older copies", arguments: ["pending", "temp", "backup"])
        func signInDuringFallbackRead(source: String) async throws {
            let fixture = try makeFixture("fallback")
            let (storage, backend, namespace) = (fixture.storage, fixture.backend, fixture.namespace)
            let now = Date()
            let primaryKey = "session.\(did)"
            let fallbackKey = "session.\(source).\(did)"
            let old = try JSONEncoder().encode(session("old", at: now))
            let peer = session("peer", at: now.addingTimeInterval(10))
            let peerData = try JSONEncoder().encode(peer)
            backend.plant(key: fallbackKey, value: old, namespace: namespace)
            backend.setRetrieveHook { [weak backend] key, _, count in
                guard key == fallbackKey, count == 1 else { return }
                backend?.plant(key: primaryKey, value: peerData, namespace: namespace)
            }
            let observed = try await storage.getSession(for: did)
            #expect(observed?.accessToken == peer.accessToken)
            #expect(try backend.retrieve(key: primaryKey, namespace: namespace, accessGroup: nil) == peerData)
        }

        @Test("A copy removed during fallback reads is not written back", arguments: ["pending", "temp", "backup"])
        func signOutDuringFallbackRead(source: String) async throws {
            let fixture = try makeFixture("signout")
            let (storage, backend, namespace) = (fixture.storage, fixture.backend, fixture.namespace)
            let primaryKey = "session.\(did)"
            let fallbackKey = "session.\(source).\(did)"
            let old = try JSONEncoder().encode(session("old", at: Date()))
            backend.plant(key: fallbackKey, value: old, namespace: namespace)
            backend.setRetrieveHook { [weak backend] key, _, count in
                guard key == fallbackKey, count == 1 else { return }
                try? backend?.delete(key: fallbackKey, namespace: namespace, accessGroup: nil)
            }
            let observed = try await storage.getSession(for: did)
            #expect(observed == nil)
            #expect(throws: (any Error).self) {
                try backend.retrieve(key: primaryKey, namespace: namespace, accessGroup: nil)
            }
        }

        @Test(
            "A rotation saved as pending during a read is not discarded",
            arguments: [(1, 0.0, 10.0), (2, 0.0, 10.0), (1, 10.0, 0.0)]
        )
        func rotationSavedDuringPendingRead(readIndex: Int, primaryAge: Double, pendingAge: Double) async throws {
            let fixture = try makeFixture("rotation")
            let (storage, backend, namespace) = (fixture.storage, fixture.backend, fixture.namespace)
            let now = Date()
            let pendingKey = "session.pending.\(did)"
            let primary = try JSONEncoder().encode(session("primary", at: now.addingTimeInterval(primaryAge)))
            let pending = try JSONEncoder().encode(session("pending", at: now.addingTimeInterval(pendingAge)))
            let rotated = try JSONEncoder().encode(session("rotated", at: now.addingTimeInterval(20)))
            backend.plant(key: "session.\(did)", value: primary, namespace: namespace)
            backend.plant(key: pendingKey, value: pending, namespace: namespace)
            backend.setRetrieveHook { [weak backend] key, _, count in
                guard key == pendingKey, count == readIndex else { return }
                backend?.plant(key: pendingKey, value: rotated, namespace: namespace)
            }
            _ = try await storage.getSession(for: did)
            backend.setRetrieveHook(nil)
            let next = try await storage.getSession(for: did)
            #expect(next?.refreshToken == "refresh-rotated")
        }

        @Test("A pending copy that disappears does not hide the stored session")
        func pendingRemovedDuringRead() async throws {
            let fixture = try makeFixture("vanish")
            let (storage, backend, namespace) = (fixture.storage, fixture.backend, fixture.namespace)
            let now = Date()
            let pendingKey = "session.pending.\(did)"
            let primary = try JSONEncoder().encode(session("primary", at: now))
            let pending = try JSONEncoder().encode(session("pending", at: now.addingTimeInterval(10)))
            backend.plant(key: "session.\(did)", value: primary, namespace: namespace)
            backend.plant(key: pendingKey, value: pending, namespace: namespace)
            backend.setRetrieveHook { [weak backend] key, _, count in
                guard key == pendingKey, count == 1 else { return }
                try? backend?.delete(key: pendingKey, namespace: namespace, accessGroup: nil)
            }
            let observed = try await storage.getSession(for: did)
            #expect(observed?.accessToken == "access-primary")
        }

        @Test("Sign-out during a pending promotion removes the session for that account only")
        func signOutDuringPromotionLeavesOtherAccounts() async throws {
            let fixture = try makeFixture("accounts")
            let (storage, backend, namespace) = (fixture.storage, fixture.backend, fixture.namespace)
            let now = Date()
            let other = "did:plc:otheraccount"
            let pendingKey = "session.pending.\(did)"
            let primary = try JSONEncoder().encode(session("primary", at: now))
            let pending = try JSONEncoder().encode(session("pending", at: now.addingTimeInterval(10)))
            backend.plant(key: "session.\(did)", value: primary, namespace: namespace)
            backend.plant(key: pendingKey, value: pending, namespace: namespace)
            backend.plant(key: "session.\(other)", value: primary, namespace: namespace)
            backend.plant(key: "session.pending.\(other)", value: pending, namespace: namespace)
            backend.setRetrieveHook { [weak backend, did] key, _, count in
                guard key == pendingKey, count == 1 else { return }
                for suffix in ["session", "session.pending"] {
                    try? backend?.delete(key: "\(suffix).\(did)", namespace: namespace, accessGroup: nil)
                }
            }
            #expect(try await storage.getSession(for: did) == nil)
            #expect(!backend.hasItem(key: "session.\(did)", namespace: namespace))
            #expect(try await storage.getSession(for: other)?.accessToken == "access-pending")
        }

        /// The temporary copy appears only after validation's own presence check has
        /// found nothing, so this reaches the recovery step rather than that check.
        @Test("Background validation cannot roll back a sign-in that completes during recovery")
        func signInDuringBackgroundRecovery() async throws {
            let fixture = try makeFixture("validation")
            let (storage, backend, namespace) = (fixture.storage, fixture.backend, fixture.namespace)
            let now = Date()
            let primaryKey = "session.\(did)"
            let tempKey = "session.temp.\(did)"
            let backupKey = "session.backup.\(did)"
            let old = try JSONEncoder().encode(session("old", at: now))
            let peer = try JSONEncoder().encode(session("peer", at: now.addingTimeInterval(10)))
            let account = makeStartupTestAccount(did: did, handle: "peer.example")
            try backend.plant(key: "accountDIDs", value: JSONEncoder().encode([did]), namespace: namespace)
            try backend.plant(key: "account.\(did)", value: JSONEncoder().encode(account), namespace: namespace)
            backend.setRetrieveHook { [weak backend] key, _, count in
                if key == backupKey, count == 1 {
                    backend?.plant(key: tempKey, value: old, namespace: namespace)
                } else if key == tempKey, count == 2 {
                    backend?.plant(key: primaryKey, value: peer, namespace: namespace)
                }
            }
            let result = await storage.validateAndRepairAuthenticationState(authMode: .legacy)
            #expect(result.inconsistentStates == [did])
            #expect(result.requiresReauth.isEmpty)
            #expect(try backend.retrieve(key: primaryKey, namespace: namespace, accessGroup: nil) == peer)
        }
    }
#endif
