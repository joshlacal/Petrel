#if DEBUG
    import Foundation
    @testable import Petrel
    import Testing

    /// Delegates to the in-memory test store, with injected read and write faults.
    private final class FaultingStorage: SecureStorage, @unchecked Sendable {
        enum Fault { case none, primaryWrite, secondPrimaryRead, primaryReads, sessionReads, allReads }

        let base = CountingSecureStorage()
        private let lock = NSLock()
        private var fault: Fault
        private let primaryKey: String

        init(fault: Fault, primaryKey: String) {
            self.fault = fault
            self.primaryKey = primaryKey
        }

        func clearFault() {
            lock.withLock { fault = .none }
        }

        private var activeFault: Fault {
            lock.withLock { fault }
        }

        func store(key: String, value: Data, namespace: String, accessGroup: String?) throws {
            if activeFault == .primaryWrite, key == primaryKey {
                throw KeychainError.itemStoreError(status: -34)
            }
            try base.store(key: key, value: value, namespace: namespace, accessGroup: accessGroup)
        }

        func retrieve(key: String, namespace: String, accessGroup: String?) throws -> Data {
            let data = Result { try base.retrieve(key: key, namespace: namespace, accessGroup: accessGroup) }
            let fails = switch activeFault {
            case .allReads: true
            case .primaryReads: key == primaryKey
            case .sessionReads: key.hasPrefix("session")
            case .secondPrimaryRead:
                key == primaryKey && base.retrievalCount(key: key, namespace: namespace) == 2
            case .none, .primaryWrite: false
            }
            // errSecInteractionNotAllowed, as before the first unlock after a restart.
            if fails { throw KeychainError.itemRetrievalError(status: -25308) }
            return try data.get()
        }

        func delete(key: String, namespace: String, accessGroup: String?) throws {
            try base.delete(key: key, namespace: namespace, accessGroup: accessGroup)
        }

        func deleteAll(namespace: String, accessGroup: String?) throws {
            try base.deleteAll(namespace: namespace, accessGroup: accessGroup)
        }

        func storeDPoPKeyRepresentation(_ representation: Data, keyTag: String, accessGroup: String?) throws {
            try base.storeDPoPKeyRepresentation(representation, keyTag: keyTag, accessGroup: accessGroup)
        }

        func retrieveDPoPKeyRepresentation(keyTag: String, accessGroup: String?) throws -> Data {
            try base.retrieveDPoPKeyRepresentation(keyTag: keyTag, accessGroup: accessGroup)
        }

        func deleteDPoPKey(keyTag: String, accessGroup: String?) throws {
            try base.deleteDPoPKey(keyTag: keyTag, accessGroup: accessGroup)
        }
    }

    @Suite("Session cleanup retention", .serialized)
    struct SessionCleanupRetentionTests {
        private let did = "did:plc:cleanupretention"

        private struct Fixture {
            let storage: KeychainStorage
            let backend: FaultingStorage
            let namespace: String
        }

        private func session(_ label: String, at date: Date) throws -> Data {
            try JSONEncoder().encode(Session(
                accessToken: "access-\(label)",
                refreshToken: "refresh-\(label)",
                createdAt: date,
                expiresIn: 3600,
                tokenType: .bearer,
                did: did
            ))
        }

        /// A listed account and no session copies.
        private func makeFixture(_ fault: FaultingStorage.Fault) throws -> Fixture {
            let namespace = "test.retention.\(UUID().uuidString)"
            let backend = FaultingStorage(fault: fault, primaryKey: "session.\(did)")
            let storage = try KeychainStorage(
                namespace: namespace,
                credentialStorage: CredentialStorageConfiguration(backend: backend, identifier: namespace)
            )
            let account = makeStartupTestAccount(did: did, handle: "retention.example")
            try backend.base.plant(key: "accountDIDs", value: JSONEncoder().encode([did]), namespace: namespace)
            try backend.base.plant(key: "account.\(did)", value: JSONEncoder().encode(account), namespace: namespace)
            return Fixture(storage: storage, backend: backend, namespace: namespace)
        }

        private func has(_ suffix: String, _ fixture: Fixture) -> Bool {
            fixture.backend.base.hasItem(key: "\(suffix).\(did)", namespace: fixture.namespace)
        }

        /// The state left by a first sign-in that stopped after the account write.
        @Test(
            "A copy that is the only session survives a faulty startup and is recovered later",
            arguments: ["temp", "backup"]
        )
        func onlyCopySurvives(source: String) async throws {
            for fault in [FaultingStorage.Fault.primaryWrite, .secondPrimaryRead, .primaryReads] {
                let fixture = try makeFixture(fault)
                try fixture.backend.base.plant(
                    key: "session.\(source).\(did)", value: session("only", at: Date()), namespace: fixture.namespace
                )

                _ = await fixture.storage.validateAndRepairAuthenticationState(authMode: .legacy)
                #expect(has("session.\(source)", fixture) || has("session", fixture), "\(fault)")

                fixture.backend.clearFault()
                _ = await fixture.storage.validateAndRepairAuthenticationState(authMode: .legacy)
                let recovered = try await fixture.storage.getSession(for: did)
                #expect(recovered?.refreshToken == "refresh-only", "\(fault)")
            }
        }

        /// With every read failing, validation stops at the account list. With only session
        /// reads failing it reaches cleanup, which must still keep the copies.
        @Test("A locked keychain at startup deletes nothing", arguments: ["all", "sessions"])
        func lockedKeychainDeletesNothing(locked: String) async throws {
            let fixture = try makeFixture(locked == "all" ? .allReads : .sessionReads)
            try fixture.backend.base.plant(
                key: "session.temp.\(did)", value: session("only", at: Date()), namespace: fixture.namespace
            )
            let result = await fixture.storage.validateAndRepairAuthenticationState(authMode: .legacy)
            #expect((result.validationError != nil) == (locked == "all"))
            #expect(has("session.temp", fixture))
        }

        @Test("Sign-out removes retained copies and a later startup does not restore them")
        func signOutRemovesRetainedCopies() async throws {
            let fixture = try makeFixture(.primaryWrite)
            for suffix in ["session.temp", "session.backup"] {
                try fixture.backend.base.plant(
                    key: "\(suffix).\(did)", value: session("old", at: Date()), namespace: fixture.namespace
                )
            }
            _ = await fixture.storage.validateAndRepairAuthenticationState(authMode: .legacy)
            #expect(has("session.temp", fixture))

            try await fixture.storage.deleteSession(for: did)
            fixture.backend.clearFault()
            _ = await fixture.storage.validateAndRepairAuthenticationState(authMode: .legacy)

            for suffix in ["session", "session.pending", "session.temp", "session.backup"] {
                #expect(!has(suffix, fixture), "\(suffix)")
            }
            #expect(try await fixture.storage.getSession(for: did) == nil)
        }

        @Test("A readable newer primary wins and the older copies are removed")
        func newerPrimaryRemovesOlderCopies() async throws {
            let fixture = try makeFixture(.none)
            let now = Date()
            let primary = try session("new", at: now)
            fixture.backend.base.plant(key: "session.\(did)", value: primary, namespace: fixture.namespace)
            for suffix in ["session.temp", "session.backup"] {
                try fixture.backend.base.plant(
                    key: "\(suffix).\(did)", value: session("old", at: now.addingTimeInterval(-60)),
                    namespace: fixture.namespace
                )
            }

            _ = await fixture.storage.validateAndRepairAuthenticationState(authMode: .legacy)

            #expect(!has("session.temp", fixture))
            #expect(!has("session.backup", fixture))
            #expect(
                try fixture.backend.base.retrieve(
                    key: "session.\(did)", namespace: fixture.namespace, accessGroup: nil
                ) == primary
            )
        }
    }
#endif
