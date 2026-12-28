import Foundation
import Petrel
@testable import PetrelCrypto
import PetrelLexicon
import PetrelOAuthScopes
import PetrelPLC
import PetrelSyntaxCore
import Testing

/// Cross-module conformance tests verifying that `Petrel`, `PetrelLexicon`,
/// `PetrelPLC`, `PetrelCrypto`, and `PetrelOAuthScopes` all share
/// `PetrelSyntaxCore` as their single source of truth for ATProto syntax and
/// blessed-DID policy validation.
@Suite("Cross-module syntax and blessed-DID conformance")
struct CrossModuleSyntaxConformanceTests {
    // MARK: - All 11 Lexicon string formats

    @Test("all 11 Lexicon string formats agree between PetrelLexicon, PetrelSyntaxCore, and Petrel")
    func allElevenLexiconFormatsAgree() {
        let cases: [(format: LexStringFormat, sample: String, expected: Bool, coreCheck: @Sendable (String) -> Bool, petrelCheck: @Sendable (String) -> Bool)] = [
            // 1. at-identifier
            (.atIdentifier, "alice.bsky.social", true, ATProtoSyntax.isValidATIdentifier, { (try? ATIdentifier(string: $0)) != nil }),
            (.atIdentifier, "did:plc:z72i7hdynmk6r22z27h6tvur", true, ATProtoSyntax.isValidATIdentifier, { (try? ATIdentifier(string: $0)) != nil }),
            (.atIdentifier, "not_a_valid_id", false, ATProtoSyntax.isValidATIdentifier, { (try? ATIdentifier(string: $0)) != nil }),

            // 2. at-uri
            (.atURI, "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3k2yihcrp6f2c", true, { ATURISyntax.isValidATURI($0, grammar: .restricted) }, { ATProtocolURI.isValidATURI($0, grammar: .restricted) }),
            (.atURI, "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3k2yihcrp6f2c#/text", false, { ATURISyntax.isValidATURI($0, grammar: .restricted) }, { ATProtocolURI.isValidATURI($0, grammar: .restricted) }),
            (.atURI, "at://alice.bsky.social/", false, { ATURISyntax.isValidATURI($0, grammar: .restricted) }, { ATProtocolURI.isValidATURI($0, grammar: .restricted) }),

            // 3. cid
            (.cid, "bafyreie5cvv4h45feadgeuwhbcutmh6t2ceseocckahdoe6uat64zmz454", true, ATProtoSyntax.isValidCID, CIDSyntax.isValid),
            (.cid, "Qm123456", true, ATProtoSyntax.isValidCID, CIDSyntax.isValid),
            (.cid, "QmbWqxBEKC3P8tqsKc98xmWNzrzDtRLMiMPL8wBuTGsMnR", false, ATProtoSyntax.isValidCID, CIDSyntax.isValid),

            // 4. datetime
            (.datetime, "2024-06-30T23:59:59.123Z", true, DatetimeSyntax.isValidDatetime, { ATProtocolDate(iso8601String: $0) != nil }),
            (.datetime, "2024-06-30T23:59:60Z", false, DatetimeSyntax.isValidDatetime, { ATProtocolDate(iso8601String: $0) != nil }),
            (.datetime, "2024-06-30T23:59:59-00:00", false, DatetimeSyntax.isValidDatetime, { ATProtocolDate(iso8601String: $0) != nil }),

            // 5. did
            (.did, "did:plc:z72i7hdynmk6r22z27h6tvur", true, ATProtoSyntax.isValidDID, DID.isValidDID),
            (.did, "did:example:123:", false, ATProtoSyntax.isValidDID, DID.isValidDID),

            // 6. handle
            (.handle, "Alice.Example.COM", true, ATProtoSyntax.isValidHandle, Handle.isValidHandle),
            (.handle, "alice.123", false, ATProtoSyntax.isValidHandle, Handle.isValidHandle),

            // 7. nsid
            (.nsid, "app.bsky.feed.post", true, ATProtoSyntax.isValidNSID, NSID.isValidNSID),
            (.nsid, "com.example.1post", false, ATProtoSyntax.isValidNSID, NSID.isValidNSID),

            // 8. tid
            (.tid, "3jzfcijpj2z2a", true, ATProtoSyntax.isValidTID, TID.isValidTID),
            (.tid, "cjzfcijpj2z2a", false, ATProtoSyntax.isValidTID, TID.isValidTID),

            // 9. record-key
            (.recordKey, "self", true, ATProtoSyntax.isValidRecordKey, RecordKey.isValidRecordKey),
            (.recordKey, "..", false, ATProtoSyntax.isValidRecordKey, RecordKey.isValidRecordKey),

            // 10. uri
            (.uri, "https://example.com/a/b?c=d#e", true, ATProtoSyntax.isValidURI, URI.isValidURI),
            (.uri, "https://", false, ATProtoSyntax.isValidURI, URI.isValidURI),
            (.uri, "https://example.com/\u{FEFF}", false, ATProtoSyntax.isValidURI, URI.isValidURI),

            // 11. language
            (.language, "EN-GB-OED", true, LanguageTagSyntax.isValid, LanguageTag.isValid),
            (.language, "de-DE-1901-1901", false, LanguageTagSyntax.isValid, LanguageTag.isValid),
            (.language, "en-a-foo-a-bar", false, LanguageTagSyntax.isValid, LanguageTag.isValid),
        ]

        #expect(Set(cases.map(\.format)) == Set(LexStringFormat.standard))

        for entry in cases {
            #expect(
                entry.format.isValid(entry.sample) == entry.expected,
                "\(entry.format.rawValue) LexStringFormat mismatch for \(entry.sample)"
            )
            #expect(
                entry.coreCheck(entry.sample) == entry.expected,
                "\(entry.format.rawValue) PetrelSyntaxCore mismatch for \(entry.sample)"
            )
            #expect(
                entry.petrelCheck(entry.sample) == entry.expected,
                "\(entry.format.rawValue) Petrel mismatch for \(entry.sample)"
            )
        }
    }

    // MARK: - Generic DID / NSID / RecordKey parity across all modules

    @Test("generic DID, NSID, and record key checks agree across Petrel, PetrelCrypto, PetrelOAuthScopes, PetrelLexicon, and PetrelSyntaxCore")
    func genericIdentifierParityAcrossModules() {
        let dids: [(String, Bool)] = [
            ("did:plc:z72i7hdynmk6r22z27h6tvur", true),
            ("did:web:example.com", true),
            ("did:example:a_b-c.d:e%20f", true),
            ("did:example:trailing:", false),
            ("did:example:trailing%", false),
            ("DID:plc:z72i7hdynmk6r22z27h6tvur", false),
            ("did:", false),
        ]
        for (did, expected) in dids {
            #expect(ATProtoSyntax.isValidDID(did) == expected, "core DID: \(did)")
            #expect(DID.isValidDID(did) == expected, "Petrel DID: \(did)")
            #expect(LexStringFormat.did.isValid(did) == expected, "PetrelLexicon DID: \(did)")
            #expect(ServiceAuthSyntax.isGenericDID(did) == expected, "PetrelCrypto DID: \(did)")
            #expect(AtprotoSyntax.isValidDID(did) == expected, "PetrelOAuthScopes DID: \(did)")
        }

        let nsids: [(String, Bool)] = [
            ("com.atproto.repo.createRecord", true),
            ("com.9example.foo", true),
            ("com.example.1foo", false),
            ("9com.example.foo", false),
            ("com.example", false),
        ]
        for (nsid, expected) in nsids {
            #expect(ATProtoSyntax.isValidNSID(nsid) == expected, "core NSID: \(nsid)")
            #expect(NSID.isValidNSID(nsid) == expected, "Petrel NSID: \(nsid)")
            #expect(LexStringFormat.nsid.isValid(nsid) == expected, "PetrelLexicon NSID: \(nsid)")
            #expect(ServiceAuthSyntax.isNSID(nsid) == expected, "PetrelCrypto NSID: \(nsid)")
            #expect(AtprotoSyntax.isValidNSID(nsid) == expected, "PetrelOAuthScopes NSID: \(nsid)")
        }

        let rkeys: [(String, Bool)] = [
            ("self", true),
            ("3jzfcijpj2z2a", true),
            ("a_b-c.d:e~f", true),
            (".", false),
            ("..", false),
            ("", false),
            ("a/b", false),
        ]
        for (rkey, expected) in rkeys {
            #expect(ATProtoSyntax.isValidRecordKey(rkey) == expected, "core rkey: \(rkey)")
            #expect(RecordKey.isValidRecordKey(rkey) == expected, "Petrel rkey: \(rkey)")
            #expect(LexStringFormat.recordKey.isValid(rkey) == expected, "PetrelLexicon rkey: \(rkey)")
            #expect(AtprotoSyntax.isValidRecordKey(rkey) == expected, "PetrelOAuthScopes rkey: \(rkey)")
        }
    }

    // MARK: - did:plc and reserved-TLD parity

    @Test("did:plc validation and canonical disallowedTLDs agree across all modules")
    func didPlcAndDisallowedTLDsParity() {
        #expect(Handle.disallowedTLDs == BlessedDIDSyntax.disallowedTLDs)
        #expect(AccountIdentifiers.disallowedTLDs == BlessedDIDSyntax.disallowedTLDs)
        #expect(BlessedDIDSyntax.disallowedTLDs == [
            ".alt", ".arpa", ".example", ".internal", ".invalid", ".local", ".localhost", ".onion",
        ])

        // Upstream Handle.isValidTLD quirk: case-sensitive suffix check on lowercase list.
        #expect(!Handle.isValidTLD("sri-nic.arpa"))
        #expect(Handle.isValidTLD("SRI-NIC.ARPA"))

        let plcCases: [(String, Bool)] = [
            ("did:plc:z72i7hdynmk6r22z27h6tvur", true),
            ("did:plc:z72i7hdynmk6r22z27h6tvu", false), // 23 chars
            ("did:plc:z72i7hdynmk6r22z27h6tvurr", false), // 25 chars
            ("did:plc:Z72I7HDYNMK6R22Z27H6TVUR", false), // uppercase
            ("did:plc:z72i7hdynmk6r22z27h6tv01", false), // invalid base32 digits 0/1
        ]
        for (did, expected) in plcCases {
            #expect(BlessedDIDSyntax.isValidDIDPlc(did) == expected, "core plc: \(did)")
            #expect(DID.isValidAtprotoDID(did) == expected, "Petrel plc: \(did)")
            #expect(((try? AccountIdentifiers.validateDID(did)) != nil) == expected, "PetrelPLC plc: \(did)")
            #expect(ServiceAuthSyntax.isDID(did) == expected, "PetrelCrypto plc: \(did)")
            #expect(AtprotoSyntax.isValidAtprotoDID(did) == expected, "PetrelOAuthScopes plc: \(did)")
        }
    }

    // MARK: - Unified did:web edge-case policy matrix

    struct WebDIDMatrixRow: Sendable {
        let label: String
        let did: String
        let accountAllowLocalhost: Bool
        let accountDisallowLocalhost: Bool
        let serviceAuth: Bool
        let oauthScopeWHATWG: Bool
    }

    static let webDIDMatrix: [WebDIDMatrixRow] = [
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

    @Test("did:web edge-case policy matrix matches across Petrel, PetrelPLC, PetrelCrypto, PetrelOAuthScopes, and PetrelSyntaxCore")
    func didWebEdgeCasePolicyMatrix() {
        for row in Self.webDIDMatrix {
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
