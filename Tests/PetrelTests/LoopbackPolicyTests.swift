import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
@testable import Petrel
import Testing

@Suite("Loopback Policy Enforcement", .serialized)
struct LoopbackPolicyTests {
    private let did = "did:plc:ewvi7nxzyoun6zhxrhs64oiz"

    private func expectSecurityViolation(_ body: () throws -> Void) {
        do {
            try body()
            Issue.record("Expected NetworkError.securityViolation")
        } catch NetworkError.securityViolation {
            // Expected
        } catch {
            Issue.record("Expected NetworkError.securityViolation, got \(error)")
        }
    }

    private func expectSecurityViolation(_ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("Expected NetworkError.securityViolation")
        } catch NetworkError.securityViolation {
            // Expected
        } catch {
            Issue.record("Expected NetworkError.securityViolation, got \(error)")
        }
    }

    // MARK: - DIDDocument and IdentityResolver loopback gating

    @Test(
        "DIDDocument.validatedServiceEndpoint rejects loopback endpoints when allowLoopback is false",
        arguments: [
            "http://localhost",
            "http://localhost:2583",
            "https://localhost",
            "http://127.0.0.1",
            "http://127.0.0.1:2583",
            "https://127.0.0.1",
            "http://::1",
            "http://[::1]",
            "http://[::1]:2583",
            "https://[::1]",
        ]
    )
    func validatedServiceEndpointRejectsLoopbackByDefault(_ endpoint: String) {
        #expect(DIDDocument.validatedServiceEndpoint(endpoint) == nil)
        #expect(DIDDocument.validatedServiceEndpoint(endpoint, allowLoopback: false) == nil)
    }

    @Test(
        "DIDDocument.validatedServiceEndpoint accepts valid loopback endpoints when allowLoopback is true",
        arguments: [
            "http://localhost",
            "http://localhost:2583",
            "https://localhost:8443",
            "http://127.0.0.1",
            "http://127.0.0.1:2583",
            "https://127.0.0.1:8443",
            "http://[::1]",
            "http://[::1]:2583",
            "https://[::1]:8443",
        ]
    )
    func validatedServiceEndpointAcceptsLoopbackWhenEnabled(_ endpoint: String) {
        #expect(DIDDocument.validatedServiceEndpoint(endpoint, allowLoopback: true)?.absoluteString == endpoint)
    }

    @Test(
        "IdentityResolver rejects loopback PDS endpoints when allowsDevelopmentIdentifiers is false",
        arguments: [
            "http://localhost",
            "http://127.0.0.1",
            "http://::1",
            "http://[::1]",
            "https://localhost",
            "https://127.0.0.1",
        ]
    )
    func identityResolverRejectsLoopbackPDSWhenDevelopmentDisabled(_ endpoint: String) async throws {
        let http = MockIdentityHTTP()
        http.on(
            "plc.directory/\(did)",
            body: IdentityFixtures.document(did: did, handles: ["alice.example.com"], pds: endpoint)
        )
        let resolver = IdentityResolver.forTesting(
            http: http,
            dns: MockIdentityDNS(),
            options: .init(allowsDevelopmentIdentifiers: false)
        )

        await #expect(throws: IdentityError.invalidServiceEndpoint(did: did, id: "#atproto_pds")) {
            _ = try await resolver.resolveDIDToPDSURL(did: did)
        }
        await #expect(throws: IdentityError.invalidServiceEndpoint(did: did, id: "#atproto_pds")) {
            _ = try await resolver.resolveServiceEndpoint(for: did, service: .pds)
        }
        await #expect(throws: IdentityError.invalidServiceEndpoint(did: did, id: "#atproto_pds")) {
            _ = try await resolver.resolveDIDToHandleAndPDSURL(did: did)
        }
        let identity = try await resolver.resolveIdentity(did)
        #expect(identity.pdsEndpoint == nil)
    }

    @Test("IdentityResolver and ResolvedIdentity accept a localhost DID document PDS when enabled")
    func identityResolverAcceptsLocalhostDIDDocumentPDS() async throws {
        let localhostDID = "did:web:localhost%3A2583"
        let endpoint = "http://localhost:2583"
        let http = MockIdentityHTTP()
        http.on(
            "localhost:2583/.well-known/did.json",
            body: IdentityFixtures.document(did: localhostDID, handles: ["alice.test"], pds: endpoint)
        )
        let resolver = IdentityResolver.forTesting(
            http: http,
            dns: MockIdentityDNS(),
            options: .init(allowsDevelopmentIdentifiers: true)
        )

        let resolvedURL = try await resolver.resolveDIDToPDSURL(did: localhostDID)
        #expect(resolvedURL.absoluteString == endpoint)

        let identity = try await resolver.resolveIdentity(localhostDID)
        #expect(identity.pdsEndpoint?.absoluteString == endpoint)
        #expect(identity.document.pdsEndpoint == nil)
        #expect(identity.document.pdsEndpoint(allowLoopback: true)?.absoluteString == endpoint)
        #expect(identity.pdsEndpoint(allowLoopback: false) == nil)
    }

    // MARK: - NetworkService loopback blocking

    @Test(
        "NetworkService URL and IP validators throw securityViolation for loopback hosts when disabled",
        arguments: [
            "http://localhost:2583/xrpc/test",
            "https://localhost:8443/xrpc/test",
            "http://127.0.0.1:2583/xrpc/test",
            "https://127.0.0.1:8443/xrpc/test",
            "http://[::1]:2583/xrpc/test",
            "https://[::1]:8443/xrpc/test",
        ]
    )
    func networkServiceRejectsLoopbackWhenDisabled(_ urlString: String) async throws {
        let url = try #require(URL(string: urlString))
        let host = try #require(url.host)

        expectSecurityViolation {
            _ = try NetworkService.validateURLSchemeHostAndLiteralIP(url, allowLoopback: false)
        }
        await expectSecurityViolation {
            _ = try await NetworkService.validateURL(url, allowLoopback: false)
        }
        await expectSecurityViolation {
            _ = try await NetworkService.validateAndResolveURL(url, allowLoopback: false)
        }
        await expectSecurityViolation {
            _ = try await NetworkService.resolveApprovedAddresses(
                host: host,
                isLocal: true,
                allowLoopback: false
            )
        }
        await expectSecurityViolation {
            _ = try await NetworkService.resolveApprovedAddresses(
                host: host,
                isLocal: false,
                allowLoopback: false
            )
        }
    }

    @Test("NetworkService.executeDataTask rejects loopback URLs when delegate.allowsLoopback is false")
    func executeDataTaskRejectsLoopbackWhenDisabled() async throws {
        let delegate = HardenedURLSessionDelegate(allowsLoopback: false)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let request = try URLRequest(url: #require(URL(string: "http://127.0.0.1:2583/xrpc/test")))
        await expectSecurityViolation {
            _ = try await NetworkService.executeDataTask(
                request,
                using: session,
                delegate: delegate
            )
        }
    }

    @Test(
        "Non-canonical loopback spellings are rejected across DIDDocument, SpaceHostResolver, SpaceCredentialManager, and NetworkService",
        arguments: [
            "https://127.0.0.2",
            "http://127.0.0.2:2583",
            "https://[::ffff:127.0.0.1]",
            "https://[::ffff:7f00:1]",
            "https://[0:0:0:0:0:0:0:1]",
            "https://localhost.",
            "http://localhost.:2583",
            "https://sub.localhost",
        ]
    )
    func nonCanonicalLoopbackRejectedEverywhere(_ endpoint: String) throws {
        #expect(DIDDocument.validatedServiceEndpoint(endpoint, allowLoopback: false) == nil)
        #expect(DIDDocument.validatedServiceEndpoint(endpoint, allowLoopback: true) == nil)
        let url = try #require(URL(string: endpoint))
        #expect(SpaceAuthorityEndpoints.isSecureOrLoopback(url, allowLoopback: false) == false)
        #expect(SpaceAuthorityEndpoints.isSecureOrLoopback(url, allowLoopback: true) == false)
        #expect(SpaceCredentialManager.isSecureOrLoopback(url, allowLoopback: false) == false)
        #expect(SpaceCredentialManager.isSecureOrLoopback(url, allowLoopback: true) == false)
        expectSecurityViolation {
            _ = try NetworkService.validateURLSchemeHostAndLiteralIP(url, allowLoopback: false)
        }
        expectSecurityViolation {
            _ = try NetworkService.validateURLSchemeHostAndLiteralIP(url, allowLoopback: true)
        }
    }

    @Test("SpaceCredentialManager.isSecureOrLoopback honors allowLoopback and handles bracketed IPv6")
    func spaceCredentialManagerLoopbackGating() throws {
        let urls = try [
            #require(URL(string: "http://127.0.0.1:8080")),
            #require(URL(string: "https://127.0.0.1:8443")),
            #require(URL(string: "http://localhost:3000")),
            #require(URL(string: "https://localhost:8443")),
            #require(URL(string: "http://[::1]:8080")),
            #require(URL(string: "https://[::1]:8443")),
        ]
        for url in urls {
            #expect(SpaceCredentialManager.isSecureOrLoopback(url, allowLoopback: false) == false)
            #expect(SpaceCredentialManager.isSecureOrLoopback(url, allowLoopback: true) == true)
        }
    }
}
