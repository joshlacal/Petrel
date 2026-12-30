import Foundation
import Petrel
@testable import PetrelCrypto
import PetrelLexicon
import PetrelOAuthScopes
import PetrelPLC
import PetrelSyntaxCore
import Testing

private struct FormatParityCase {
    let format: LexStringFormat
    let sample: String
    let expected: Bool
    let coreCheck: @Sendable (String) -> Bool
    let petrelCheck: @Sendable (String) -> Bool
}

private let elevenFormatCases: [FormatParityCase] = [
    // 1. at-identifier
    FormatParityCase(
        format: .atIdentifier,
        sample: "alice.bsky.social",
        expected: true,
        coreCheck: ATProtoSyntax.isValidATIdentifier,
        petrelCheck: { (try? ATIdentifier(string: $0)) != nil }
    ),
    FormatParityCase(
        format: .atIdentifier,
        sample: "did:plc:z72i7hdynmk6r22z27h6tvur",
        expected: true,
        coreCheck: ATProtoSyntax.isValidATIdentifier,
        petrelCheck: { (try? ATIdentifier(string: $0)) != nil }
    ),
    FormatParityCase(
        format: .atIdentifier,
        sample: "not_a_valid_id",
        expected: false,
        coreCheck: ATProtoSyntax.isValidATIdentifier,
        petrelCheck: { (try? ATIdentifier(string: $0)) != nil }
    ),

    // 2. at-uri
    FormatParityCase(
        format: .atURI,
        sample: "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3k2yihcrp6f2c",
        expected: true,
        coreCheck: { ATURISyntax.isValidATURI($0, grammar: .restricted) },
        petrelCheck: { ATProtocolURI.isValidATURI($0, grammar: .restricted) }
    ),
    FormatParityCase(
        format: .atURI,
        sample: "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3k2yihcrp6f2c#/text",
        expected: false,
        coreCheck: { ATURISyntax.isValidATURI($0, grammar: .restricted) },
        petrelCheck: { ATProtocolURI.isValidATURI($0, grammar: .restricted) }
    ),
    FormatParityCase(
        format: .atURI,
        sample: "at://alice.bsky.social/",
        expected: false,
        coreCheck: { ATURISyntax.isValidATURI($0, grammar: .restricted) },
        petrelCheck: { ATProtocolURI.isValidATURI($0, grammar: .restricted) }
    ),

    // 3. cid
    FormatParityCase(format: .cid, sample: "bafyreie5cvv4h45feadgeuwhbcutmh6t2ceseocckahdoe6uat64zmz454", expected: true, coreCheck: ATProtoSyntax.isValidCID, petrelCheck: CIDSyntax.isValid),
    FormatParityCase(format: .cid, sample: "QmbWqxBEKC3P8tqsKc98xmWNzrzDtRLMiMPL8wBuTGsMnR", expected: false, coreCheck: ATProtoSyntax.isValidCID, petrelCheck: CIDSyntax.isValid),

    // 4. datetime
    FormatParityCase(format: .datetime, sample: "2024-06-30T23:59:59.123Z", expected: true, coreCheck: DatetimeSyntax.isValidDatetime, petrelCheck: { ATProtocolDate(iso8601String: $0) != nil }),
    FormatParityCase(format: .datetime, sample: "2024-06-30T23:59:59-00:00", expected: false, coreCheck: DatetimeSyntax.isValidDatetime, petrelCheck: { ATProtocolDate(iso8601String: $0) != nil }),

    // 5. did
    FormatParityCase(format: .did, sample: "did:plc:z72i7hdynmk6r22z27h6tvur", expected: true, coreCheck: ATProtoSyntax.isValidDID, petrelCheck: DID.isValidDID),
    FormatParityCase(format: .did, sample: "did:example:123:", expected: false, coreCheck: ATProtoSyntax.isValidDID, petrelCheck: DID.isValidDID),

    // 6. handle
    FormatParityCase(format: .handle, sample: "Alice.Example.COM", expected: true, coreCheck: ATProtoSyntax.isValidHandle, petrelCheck: Handle.isValidHandle),
    FormatParityCase(format: .handle, sample: "alice.123", expected: false, coreCheck: ATProtoSyntax.isValidHandle, petrelCheck: Handle.isValidHandle),

    // 7. nsid
    FormatParityCase(format: .nsid, sample: "app.bsky.feed.post", expected: true, coreCheck: ATProtoSyntax.isValidNSID, petrelCheck: NSID.isValidNSID),
    FormatParityCase(format: .nsid, sample: "com.example.1post", expected: false, coreCheck: ATProtoSyntax.isValidNSID, petrelCheck: NSID.isValidNSID),

    // 8. tid
    FormatParityCase(format: .tid, sample: "3jzfcijpj2z2a", expected: true, coreCheck: ATProtoSyntax.isValidTID, petrelCheck: TID.isValidTID),
    FormatParityCase(format: .tid, sample: "cjzfcijpj2z2a", expected: false, coreCheck: ATProtoSyntax.isValidTID, petrelCheck: TID.isValidTID),

    // 9. record-key
    FormatParityCase(format: .recordKey, sample: "self", expected: true, coreCheck: ATProtoSyntax.isValidRecordKey, petrelCheck: RecordKey.isValidRecordKey),
    FormatParityCase(format: .recordKey, sample: "..", expected: false, coreCheck: ATProtoSyntax.isValidRecordKey, petrelCheck: RecordKey.isValidRecordKey),

    // 10. uri
    FormatParityCase(format: .uri, sample: "https://example.com/a/b?c=d#e", expected: true, coreCheck: ATProtoSyntax.isValidURI, petrelCheck: URI.isValidURI),
    FormatParityCase(format: .uri, sample: "https://example.com/\u{0085}", expected: false, coreCheck: ATProtoSyntax.isValidURI, petrelCheck: URI.isValidURI),

    // 11. language
    FormatParityCase(format: .language, sample: "en-GB-oed", expected: true, coreCheck: LanguageTagSyntax.isValid, petrelCheck: LanguageTag.isValid),
    FormatParityCase(format: .language, sample: "JA", expected: false, coreCheck: LanguageTagSyntax.isValid, petrelCheck: LanguageTag.isValid),
    FormatParityCase(format: .language, sample: "jaja", expected: false, coreCheck: LanguageTagSyntax.isValid, petrelCheck: LanguageTag.isValid),
]

private struct PolicyDifferenceCase {
    let format: LexStringFormat
    let sample: String
    let expectedLexicon: Bool
    let expectedStrict: Bool
    let coreLexicon: @Sendable (String) -> Bool
    let coreStrict: @Sendable (String) -> Bool
    let petrelStrict: @Sendable (String) -> Bool
}

private let lexiconVsStrictCases: [PolicyDifferenceCase] = [
    PolicyDifferenceCase(
        format: .cid,
        sample: "Qm123456",
        expectedLexicon: false,
        expectedStrict: true,
        coreLexicon: { ATProtoSyntax.isValidCID($0, policy: .lexicon) },
        coreStrict: { ATProtoSyntax.isValidCID($0, policy: .strict) },
        petrelStrict: CIDSyntax.isValid
    ),
    PolicyDifferenceCase(
        format: .datetime,
        sample: "2024-06-30T23:59:60Z",
        expectedLexicon: true,
        expectedStrict: false,
        coreLexicon: { DatetimeSyntax.isValidDatetime($0, policy: .lexicon) },
        coreStrict: { DatetimeSyntax.isValidDatetime($0, policy: .strict) },
        petrelStrict: { ATProtocolDate(iso8601String: $0) != nil }
    ),
    PolicyDifferenceCase(
        format: .datetime,
        sample: "9999-12-31T23:59:60Z",
        expectedLexicon: true,
        expectedStrict: false,
        coreLexicon: { DatetimeSyntax.isValidDatetime($0, policy: .lexicon) },
        coreStrict: { DatetimeSyntax.isValidDatetime($0, policy: .strict) },
        petrelStrict: { ATProtocolDate(iso8601String: $0) != nil }
    ),
    PolicyDifferenceCase(
        format: .uri,
        sample: "https://",
        expectedLexicon: true,
        expectedStrict: false,
        coreLexicon: { ATProtoSyntax.isValidURI($0, policy: .lexicon) },
        coreStrict: { ATProtoSyntax.isValidURI($0, policy: .strict) },
        petrelStrict: URI.isValidURI
    ),
    PolicyDifferenceCase(
        format: .uri,
        sample: "https://example.com/\u{FEFF}",
        expectedLexicon: true,
        expectedStrict: false,
        coreLexicon: { ATProtoSyntax.isValidURI($0, policy: .lexicon) },
        coreStrict: { ATProtoSyntax.isValidURI($0, policy: .strict) },
        petrelStrict: URI.isValidURI
    ),
    PolicyDifferenceCase(
        format: .uri,
        sample: "https://example.com/\u{0080}",
        expectedLexicon: true,
        expectedStrict: false,
        coreLexicon: { ATProtoSyntax.isValidURI($0, policy: .lexicon) },
        coreStrict: { ATProtoSyntax.isValidURI($0, policy: .strict) },
        petrelStrict: URI.isValidURI
    ),
    PolicyDifferenceCase(
        format: .language,
        sample: "EN-GB-OED",
        expectedLexicon: false,
        expectedStrict: true,
        coreLexicon: { LanguageTagSyntax.isValid($0, policy: .lexicon) },
        coreStrict: { LanguageTagSyntax.isValid($0, policy: .strict) },
        petrelStrict: LanguageTag.isValid
    ),
    PolicyDifferenceCase(
        format: .language,
        sample: "de-DE-1901-1901",
        expectedLexicon: true,
        expectedStrict: false,
        coreLexicon: { LanguageTagSyntax.isValid($0, policy: .lexicon) },
        coreStrict: { LanguageTagSyntax.isValid($0, policy: .strict) },
        petrelStrict: LanguageTag.isValid
    ),
    PolicyDifferenceCase(
        format: .language,
        sample: "en-a-foo-a-bar",
        expectedLexicon: true,
        expectedStrict: false,
        coreLexicon: { LanguageTagSyntax.isValid($0, policy: .lexicon) },
        coreStrict: { LanguageTagSyntax.isValid($0, policy: .strict) },
        petrelStrict: LanguageTag.isValid
    ),
]

/// Cross-module conformance tests verifying that `Petrel`, `PetrelLexicon`,
/// `PetrelPLC`, `PetrelCrypto`, and `PetrelOAuthScopes` all share
/// `PetrelSyntaxCore` as their single source of truth for ATProto syntax and
/// blessed-DID validation.
@Suite("Cross-module syntax and blessed-DID conformance")
struct CrossModuleSyntaxConformanceTests {
    // MARK: - All 11 Lexicon string formats

    @Test("all 11 Lexicon string formats agree between PetrelLexicon, PetrelSyntaxCore, and Petrel")
    func allElevenLexiconFormatsAgree() {
        #expect(Set(elevenFormatCases.map(\.format)) == Set(LexStringFormat.standard))

        for entry in elevenFormatCases {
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

    @Test("explicit .lexicon vs .strict policies diverge intentionally between LexStringFormat and Petrel consumer types")
    func lexiconVsStrictPolicyDifferences() {
        for entry in lexiconVsStrictCases {
            #expect(
                entry.format.isValid(entry.sample) == entry.expectedLexicon,
                "\(entry.format.rawValue) LexStringFormat mismatch for \(entry.sample)"
            )
            #expect(
                entry.coreLexicon(entry.sample) == entry.expectedLexicon,
                "\(entry.format.rawValue) PetrelSyntaxCore .lexicon mismatch for \(entry.sample)"
            )
            #expect(
                entry.coreStrict(entry.sample) == entry.expectedStrict,
                "\(entry.format.rawValue) PetrelSyntaxCore .strict mismatch for \(entry.sample)"
            )
            #expect(
                entry.petrelStrict(entry.sample) == entry.expectedStrict,
                "\(entry.format.rawValue) Petrel strict consumer mismatch for \(entry.sample)"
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
}
