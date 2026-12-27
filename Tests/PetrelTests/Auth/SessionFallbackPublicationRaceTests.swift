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

        @Test("Background validation cannot roll back a sign-in that completes during recovery", arguments: ["temp", "backup"])
        func signInDuringBackgroundRecovery(source: String) async throws {
            let fixture = try makeFixture("validation")
            let (storage, backend, namespace) = (fixture.storage, fixture.backend, fixture.namespace)
            let now = Date()
            let primaryKey = "session.\(did)"
            let fallbackKey = "session.\(source).\(did)"
            let old = try JSONEncoder().encode(session("old", at: now))
            let peer = try JSONEncoder().encode(session("peer", at: now.addingTimeInterval(10)))
            let account = makeStartupTestAccount(did: did, handle: "peer.example")
            try backend.plant(key: "accountDIDs", value: JSONEncoder().encode([did]), namespace: namespace)
            try backend.plant(key: "account.\(did)", value: JSONEncoder().encode(account), namespace: namespace)
            backend.plant(key: fallbackKey, value: old, namespace: namespace)
            backend.setRetrieveHook { [weak backend] key, _, count in
                guard key == fallbackKey, count == 1 else { return }
                backend?.plant(key: primaryKey, value: peer, namespace: namespace)
            }
            let result = await storage.validateAndRepairAuthenticationState(authMode: .legacy)
            #expect(result.requiresReauth.isEmpty)
            #expect(try backend.retrieve(key: primaryKey, namespace: namespace, accessGroup: nil) == peer)
        }
    }
#endif
