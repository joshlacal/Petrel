import Foundation
import Petrel
@testable import PetrelCrypto
import PetrelOAuthScopes
import PetrelPLC
import PetrelSyntaxCore
import Testing

private struct WebDIDMatrixRow {
    let label: String
    let did: String
    let accountAllowLocalhost: Bool
    let accountDisallowLocalhost: Bool
    let serviceAuth: Bool
    let oauthScopeWHATWG: Bool
}

private let webDIDMatrix: [WebDIDMatrixRow] = [
    // Standard lowercase domain
    WebDIDMatrixRow(
        label: "standard domain",
        did: "did:web:example.com",
        accountAllowLocalhost: true,
        accountDisallowLocalhost: true,
        serviceAuth: true,
        oauthScopeWHATWG: true
    ),
    // Uppercase hostnames
    WebDIDMatrixRow(
        label: "uppercase hostname",
        did: "did:web:Example.COM",
        accountAllowLocalhost: true,
        accountDisallowLocalhost: true,
        serviceAuth: false,
        oauthScopeWHATWG: true
    ),
    // %3A vs %3a on localhost
    WebDIDMatrixRow(
        label: "localhost uppercase %3A port",
        did: "did:web:localhost%3A8080",
        accountAllowLocalhost: true,
        accountDisallowLocalhost: false,
        serviceAuth: true,
        oauthScopeWHATWG: true
    ),
    WebDIDMatrixRow(
        label: "localhost lowercase %3a port",
        did: "did:web:localhost%3a8080",
        accountAllowLocalhost: true,
        accountDisallowLocalhost: false,
        serviceAuth: false,
        oauthScopeWHATWG: false
    ),
    // Uppercase LOCALHOST
    WebDIDMatrixRow(
        label: "uppercase LOCALHOST with port",
        did: "did:web:LOCALHOST%3A8080",
        accountAllowLocalhost: true,
        accountDisallowLocalhost: false,
        serviceAuth: false,
        oauthScopeWHATWG: false
    ),
    WebDIDMatrixRow(
        label: "bare localhost",
        did: "did:web:localhost",
        accountAllowLocalhost: true,
        accountDisallowLocalhost: false,
        serviceAuth: true,
        oauthScopeWHATWG: true
    ),
    // Port 0 and empty port on localhost
    WebDIDMatrixRow(
        label: "localhost port 0",
        did: "did:web:localhost%3A0",
        accountAllowLocalhost: false,
        accountDisallowLocalhost: false,
        serviceAuth: false,
        oauthScopeWHATWG: true
    ),
    WebDIDMatrixRow(
        label: "localhost empty port",
        did: "did:web:localhost%3A",
        accountAllowLocalhost: false,
        accountDisallowLocalhost: false,
        serviceAuth: false,
        oauthScopeWHATWG: true
    ),
    // Leading-zero ports on localhost
    WebDIDMatrixRow(
        label: "localhost leading-zero port 08080",
        did: "did:web:localhost%3A08080",
        accountAllowLocalhost: true,
        accountDisallowLocalhost: false,
        serviceAuth: false,
        oauthScopeWHATWG: true
    ),
    WebDIDMatrixRow(
        label: "localhost leading-zero port 00",
        did: "did:web:localhost%3A00",
        accountAllowLocalhost: false,
        accountDisallowLocalhost: false,
        serviceAuth: false,
        oauthScopeWHATWG: true
    ),
    // Port on non-localhost
    WebDIDMatrixRow(
        label: "non-localhost port %3A",
        did: "did:web:example.com%3A8080",
        accountAllowLocalhost: false,
        accountDisallowLocalhost: false,
        serviceAuth: false,
        oauthScopeWHATWG: false
    ),
    WebDIDMatrixRow(
        label: "non-localhost port %3a",
        did: "did:web:example.com%3a8080",
        accountAllowLocalhost: false,
        accountDisallowLocalhost: false,
        serviceAuth: false,
        oauthScopeWHATWG: false
    ),
    // Path segments always rejected
    WebDIDMatrixRow(
        label: "path segment",
        did: "did:web:example.com:user:alice",
        accountAllowLocalhost: false,
        accountDisallowLocalhost: false,
        serviceAuth: false,
        oauthScopeWHATWG: false
    ),
    // IPv4 hosts
    WebDIDMatrixRow(
        label: "IPv4 host 127.0.0.1",
        did: "did:web:127.0.0.1",
        accountAllowLocalhost: false,
        accountDisallowLocalhost: false,
        serviceAuth: false,
        oauthScopeWHATWG: true
    ),
    WebDIDMatrixRow(
        label: "IPv4 host 1.2.3.4",
        did: "did:web:1.2.3.4",
        accountAllowLocalhost: false,
        accountDisallowLocalhost: false,
        serviceAuth: false,
        oauthScopeWHATWG: true
    ),
    // Punycode hosts
    WebDIDMatrixRow(
        label: "valid Punycode host",
        did: "did:web:xn--bcher-kva.example.org",
        accountAllowLocalhost: true,
        accountDisallowLocalhost: true,
        serviceAuth: true,
        oauthScopeWHATWG: true
    ),
    WebDIDMatrixRow(
        label: "ASCII-only Punycode label",
        did: "did:web:xn--ascii.example.org",
        accountAllowLocalhost: true,
        accountDisallowLocalhost: true,
        serviceAuth: true,
        oauthScopeWHATWG: false
    ),
    // Reserved TLDs
    WebDIDMatrixRow(
        label: "reserved TLD .local",
        did: "did:web:laptop.local",
        accountAllowLocalhost: false,
        accountDisallowLocalhost: false,
        serviceAuth: true,
        oauthScopeWHATWG: true
    ),
    WebDIDMatrixRow(
        label: "reserved TLD .LOCAL uppercase",
        did: "did:web:Example.LOCAL",
        accountAllowLocalhost: false,
        accountDisallowLocalhost: false,
        serviceAuth: false,
        oauthScopeWHATWG: true
    ),
    WebDIDMatrixRow(
        label: "reserved TLD .onion",
        did: "did:web:service.onion",
        accountAllowLocalhost: false,
        accountDisallowLocalhost: false,
        serviceAuth: true,
        oauthScopeWHATWG: true
    ),
    // Permitted .test TLD
    WebDIDMatrixRow(
        label: "allowed .test TLD",
        did: "did:web:pds.test",
        accountAllowLocalhost: true,
        accountDisallowLocalhost: true,
        serviceAuth: true,
        oauthScopeWHATWG: true
    ),
]

@Suite("Cross-module did:web policy matrix")
struct CrossModuleWebDIDPolicyMatrixTests {
    @Test("did:web edge-case policy matrix matches across Petrel, PetrelPLC, PetrelCrypto, PetrelOAuthScopes, and PetrelSyntaxCore")
    func didWebEdgeCasePolicyMatrix() {
        for row in webDIDMatrix {
            // Policy 1a: atprotoAccount(allowLocalhost: true) — Petrel + PetrelPLC + PetrelSyntaxCore
            #expect(
                BlessedDIDSyntax.isValidAtprotoDID(row.did, webPolicy: .atprotoAccount(allowLocalhost: true)) == row.accountAllowLocalhost,
                "[\(row.label)] BlessedDIDSyntax(.atprotoAccount(true)) mismatch for \(row.did)"
            )
            #expect(
                DID.isValidAtprotoDID(row.did, allowLocalhost: true) == row.accountAllowLocalhost,
                "[\(row.label)] Petrel DID.isValidAtprotoDID(true) mismatch for \(row.did)"
            )
            #expect(
                ((try? AccountIdentifiers.validateDID(row.did, allowLocalhost: true)) != nil) == row.accountAllowLocalhost,
                "[\(row.label)] PetrelPLC AccountIdentifiers.validateDID(true) mismatch for \(row.did)"
            )

            // Policy 1b: atprotoAccount(allowLocalhost: false) — Petrel + PetrelPLC + PetrelSyntaxCore
            #expect(
                BlessedDIDSyntax.isValidAtprotoDID(row.did, webPolicy: .atprotoAccount(allowLocalhost: false)) == row.accountDisallowLocalhost,
                "[\(row.label)] BlessedDIDSyntax(.atprotoAccount(false)) mismatch for \(row.did)"
            )
            #expect(
                DID.isValidAtprotoDID(row.did, allowLocalhost: false) == row.accountDisallowLocalhost,
                "[\(row.label)] Petrel DID.isValidAtprotoDID(false) mismatch for \(row.did)"
            )
            #expect(
                ((try? AccountIdentifiers.validateDID(row.did, allowLocalhost: false)) != nil) == row.accountDisallowLocalhost,
                "[\(row.label)] PetrelPLC AccountIdentifiers.validateDID(false) mismatch for \(row.did)"
            )

            // Policy 2: serviceAuth — PetrelCrypto + PetrelSyntaxCore
            #expect(
                BlessedDIDSyntax.isValidAtprotoDID(row.did, webPolicy: .serviceAuth) == row.serviceAuth,
                "[\(row.label)] BlessedDIDSyntax(.serviceAuth) mismatch for \(row.did)"
            )
            #expect(
                ServiceAuthSyntax.isDID(row.did) == row.serviceAuth,
                "[\(row.label)] PetrelCrypto ServiceAuthSyntax.isDID mismatch for \(row.did)"
            )

            // Policy 3: oauthScopeWHATWG — PetrelOAuthScopes + PetrelSyntaxCore
            #expect(
                BlessedDIDSyntax.isValidAtprotoDID(row.did, webPolicy: .oauthScopeWHATWG) == row.oauthScopeWHATWG,
                "[\(row.label)] BlessedDIDSyntax(.oauthScopeWHATWG) mismatch for \(row.did)"
            )
            #expect(
                AtprotoSyntax.isValidAtprotoDID(row.did) == row.oauthScopeWHATWG,
                "[\(row.label)] PetrelOAuthScopes AtprotoSyntax.isValidAtprotoDID mismatch for \(row.did)"
            )
        }
    }
}
