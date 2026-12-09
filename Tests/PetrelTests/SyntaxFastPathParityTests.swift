import Foundation
@testable import Petrel
import Testing

/// Exhaustive parity tests verifying every allocation-free `Bool` fast path in
/// `PetrelSyntaxCore` and `Petrel` agrees 100% with the diagnostic-producing
/// parsers across official ATProto interop vectors, SIMD16 block boundaries,
/// space URIs, calendar/UTC year boundaries, grandfathered BCP 47 tags,
/// non-ASCII URI scalar fallback, and bridged `NSString` inputs.
@Suite("Syntax fast-path parity")
struct SyntaxFastPathParityTests {
    private static func loadVectors(_ name: String) throws -> [String] {
        guard let url = Bundle.module.url(
            forResource: name,
            withExtension: "txt",
            subdirectory: "Vectors/syntax"
        ) else {
            throw NSError(domain: "SyntaxFastPathParityTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Missing vector file \(name).txt",
            ])
        }
        return try String(decoding: Data(contentsOf: url), as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    @Test("all 24 official syntax vector files agree across Bool fast path, Span fast path, and diagnostic parser")
    func officialVectorsParity() throws {
        // DID
        for name in ["did_syntax_valid", "did_syntax_invalid"] {
            for v in try Self.loadVectors(name) {
                let diag = ATProtoSyntax.didFailure(v) == nil
                let fast = ATProtoSyntax.isValidDID(v)
                let pub = DID.isValidDID(v)
                let span = withSyntaxSpan(v, ATProtoSyntax.isValidDIDBytes)
                let parsed = (try? DID(didString: v)) != nil
                #expect(fast == diag, "DID fast != diag for \(v.debugDescription)")
                #expect(pub == diag, "DID pub != diag for \(v.debugDescription)")
                #expect(span == diag, "DID span != diag for \(v.debugDescription)")
                #expect(parsed == diag, "DID init != diag for \(v.debugDescription)")
            }
        }

        // Handle
        for name in ["handle_syntax_valid", "handle_syntax_invalid"] {
            for v in try Self.loadVectors(name) {
                let diag = ATProtoSyntax.handleFailure(v) == nil
                let fast = ATProtoSyntax.isValidHandle(v)
                let pub = Handle.isValidHandle(v)
                let span = withSyntaxSpan(v, ATProtoSyntax.isValidHandleBytes)
                let parsed = (try? Handle(handleString: v)) != nil
                #expect(fast == diag, "Handle fast != diag for \(v.debugDescription)")
                #expect(pub == diag, "Handle pub != diag for \(v.debugDescription)")
                #expect(span == diag, "Handle span != diag for \(v.debugDescription)")
                #expect(parsed == diag, "Handle init != diag for \(v.debugDescription)")
            }
        }

        // ATIdentifier
        for name in ["atidentifier_syntax_valid", "atidentifier_syntax_invalid"] {
            for v in try Self.loadVectors(name) {
                let parsed = (try? ATIdentifier(string: v)) != nil
                let expected = DID.isValidDID(v) || Handle.isValidHandle(v)
                #expect(parsed == expected, "ATIdentifier init != DID||Handle for \(v.debugDescription)")
            }
        }

        // NSID
        for name in ["nsid_syntax_valid", "nsid_syntax_invalid"] {
            for v in try Self.loadVectors(name) {
                let diag = ATProtoSyntax.nsidFailure(v) == nil
                let fast = ATProtoSyntax.isValidNSID(v)
                let pub = NSID.isValidNSID(v)
                let span = withSyntaxSpan(v, ATProtoSyntax.isValidNSIDBytes)
                let parsed = (try? NSID(nsidString: v)) != nil
                #expect(fast == diag, "NSID fast != diag for \(v.debugDescription)")
                #expect(pub == diag, "NSID pub != diag for \(v.debugDescription)")
                #expect(span == diag, "NSID span != diag for \(v.debugDescription)")
                #expect(parsed == diag, "NSID init != diag for \(v.debugDescription)")
            }
        }

        // RecordKey
        for name in ["recordkey_syntax_valid", "recordkey_syntax_invalid"] {
            for v in try Self.loadVectors(name) {
                let diag = ATProtoSyntax.recordKeyFailure(v) == nil
                let fast = ATProtoSyntax.isValidRecordKey(v)
                let pub = RecordKey.isValidRecordKey(v)
                let span = withSyntaxSpan(v, ATProtoSyntax.isValidRecordKeyBytes)
                let parsed = (try? RecordKey(keyString: v)) != nil
                #expect(fast == diag, "RecordKey fast != diag for \(v.debugDescription)")
                #expect(pub == diag, "RecordKey pub != diag for \(v.debugDescription)")
                #expect(span == diag, "RecordKey span != diag for \(v.debugDescription)")
                #expect(parsed == diag, "RecordKey init != diag for \(v.debugDescription)")
            }
        }

        // TID
        for name in ["tid_syntax_valid", "tid_syntax_invalid"] {
            for v in try Self.loadVectors(name) {
                let diag: Bool = if case .success = ATProtoSyntax.tidValue(v) { true } else { false }
                let fast = ATProtoSyntax.isValidTID(v)
                let pub1 = TID.isValid(v)
                let pub2 = TID.isValidTID(v)
                let span = withSyntaxSpan(v, ATProtoSyntax.isValidTIDBytes)
                let parsed = (try? TID(tidString: v)) != nil
                #expect(fast == diag, "TID fast != diag for \(v.debugDescription)")
                #expect(pub1 == diag, "TID isValid != diag for \(v.debugDescription)")
                #expect(pub2 == diag, "TID isValidTID != diag for \(v.debugDescription)")
                #expect(span == diag, "TID span != diag for \(v.debugDescription)")
                #expect(parsed == diag, "TID init != diag for \(v.debugDescription)")
            }
        }

        // CID
        for name in ["cid_syntax_valid", "cid_syntax_invalid"] {
            for v in try Self.loadVectors(name) {
                let diag = ATProtoSyntax.cidFailure(v) == nil
                let fast = ATProtoSyntax.isValidCID(v)
                let pub = CIDSyntax.isValid(v)
                let span = withSyntaxSpan(v, ATProtoSyntax.isValidCIDBytes)
                let validated = (try? CIDSyntax.validate(v)) != nil
                #expect(fast == diag, "CID fast != diag for \(v.debugDescription)")
                #expect(pub == diag, "CID pub != diag for \(v.debugDescription)")
                #expect(span == diag, "CID span != diag for \(v.debugDescription)")
                #expect(validated == diag, "CID validate != diag for \(v.debugDescription)")
            }
        }

        // URI
        for name in ["uri_syntax_valid", "uri_syntax_invalid"] {
            for v in try Self.loadVectors(name) {
                let diag = ATProtoSyntax.uriFailure(v) == nil
                let fast = ATProtoSyntax.isValidURI(v)
                let pub = URI.isValidURI(v)
                let span = withSyntaxSpan(v, ATProtoSyntax.isValidURIBytes)
                let validated = (try? URI(validating: v)) != nil
                #expect(fast == diag, "URI fast != diag for \(v.debugDescription)")
                #expect(pub == diag, "URI pub != diag for \(v.debugDescription)")
                #expect(span == diag, "URI span != diag for \(v.debugDescription)")
                #expect(validated == diag, "URI init(validating:) != diag for \(v.debugDescription)")
            }
        }

        // AT-URI
        for name in ["aturi_syntax_valid", "aturi_syntax_invalid"] {
            for v in try Self.loadVectors(name) {
                let restrictedFast = ATProtocolURI.isValidATURI(v, grammar: .restricted)
                let restrictedInit = (try? ATProtocolURI(uriString: v, grammar: .restricted)) != nil
                let spaceFast = ATProtocolURI.isValidATURI(v, grammar: .restrictedOrSpace)
                let spaceInit = (try? ATProtocolURI(uriString: v, grammar: .restrictedOrSpace)) != nil
                #expect(restrictedFast == restrictedInit, "AT-URI restricted mismatch for \(v.debugDescription)")
                #expect(spaceFast == spaceInit, "AT-URI restrictedOrSpace mismatch for \(v.debugDescription)")
            }
        }

        // Datetime
        for name in ["datetime_syntax_valid", "datetime_syntax_invalid", "datetime_parse_invalid"] {
            for v in try Self.loadVectors(name) {
                let diag: Bool = if case .success = DatetimeSyntax.parseClassified(v) { true } else { false }
                let fast = DatetimeSyntax.isValidDatetime(v)
                let pub = ATProtocolDate.isValidDatetime(v)
                let span = withSyntaxSpan(v, DatetimeSyntax.isValidDatetimeBytes)
                let parsed = ATProtocolDate(iso8601String: v) != nil
                #expect(fast == diag, "Datetime fast != diag for \(v.debugDescription)")
                #expect(pub == diag, "Datetime pub != diag for \(v.debugDescription)")
                #expect(span == diag, "Datetime span != diag for \(v.debugDescription)")
                #expect(parsed == diag, "Datetime init != diag for \(v.debugDescription)")
            }
        }

        // Language tags
        for name in ["language_syntax_valid", "language_syntax_invalid", "language_parse_invalid"] {
            for v in try Self.loadVectors(name) {
                let strictInit = (try? LanguageTag(v)) != nil
                let strictFast = LanguageTag.isValid(v)
                let strictSpan = withSyntaxSpan(v, LanguageTag.isValidBytes)
                let containerFast = LanguageCodeContainer.isValidLanguageTag(v)
                let wellFormedFast = LanguageTag.isWellFormed(v)
                let wellFormedSpan = withSyntaxSpan(v, LanguageTag.isWellFormedBytes)
                #expect(strictFast == strictInit, "LanguageTag isValid != init for \(v.debugDescription)")
                #expect(strictSpan == strictInit, "LanguageTag isValidBytes != init for \(v.debugDescription)")
                #expect(containerFast == strictInit, "LanguageCodeContainer != init for \(v.debugDescription)")
                #expect(wellFormedFast == wellFormedSpan, "LanguageTag isWellFormed != bytes for \(v.debugDescription)")
                if strictFast {
                    #expect(wellFormedFast, "Strict valid language tag must be well-formed: \(v.debugDescription)")
                }
            }
        }
    }

    @Test("SIMD16 handle and NSID boundary mutations match diagnostic scanners")
    func simdHandleAndNSIDBoundaries() {
        let handles = [
            "a.b",
            "jay.bsky.social",
            "alice.example.com",
            "Alice.Example.COM",
            "catbird-appstore.bsky.social",
            String(repeating: "a", count: 63) + ".test",
            String(repeating: "a", count: 64) + ".test",
            "a12345678901234.b12345678901234.c",
            "a123456789012345.b123456789012345.c",
            "a1234567890123456.b1234567890123456.c",
            "a12345678901234.-bad.com",
            "a123456789012345.bad-.com",
            "a123456789012345..com",
            "a123456789012345.123",
            "A123456789012345.B123456789012345.COM",
        ]
        for h in handles {
            let expected = ATProtoSyntax.handleFailure(h) == nil
            #expect(ATProtoSyntax.isValidHandle(h) == expected, "Handle mismatch: \(h)")
            #expect(Handle.isValidHandle(h) == expected, "Handle.isValidHandle mismatch: \(h)")
        }

        let nsids = [
            "a.b.c",
            "app.bsky.feed.post",
            "app.bsky.feed.getAuthorFeed",
            "com.atproto.sync.subscribeRepos",
            "com.example-1.sub-2.recordName99",
            "com.example.sub.bad-name",
            "com.example.-sub.name",
            "com.example.sub-.name",
            "1com.example.name",
            "com.example.1name",
            "a12345678901234.b12345678901234.cName",
            "a123456789012345.b123456789012345.cName",
            "a1234567890123456.b1234567890123456.cName",
            "a123456789012345..cName",
            String(repeating: "a", count: 63) + ".b.c",
            String(repeating: "a", count: 64) + ".b.c",
        ]
        for n in nsids {
            let expected = ATProtoSyntax.nsidFailure(n) == nil
            #expect(ATProtoSyntax.isValidNSID(n) == expected, "NSID mismatch: \(n)")
            #expect(NSID.isValidNSID(n) == expected, "NSID.isValidNSID mismatch: \(n)")
        }
    }

    @Test("AT-URI space, legacy space, and did:plc:24 boundary parity")
    func atURISpaceAndPLCBoundaries() {
        let cases: [String] = [
            // did:plc: 24-char fast-path & boundaries (len 36, 37, 38)
            "at://did:plc:ewvi7nxzyoun6zhxrhs64oi",
            "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz",
            "at://did:plc:ewvi7nxzyoun6zhxrhs64oiza",
            "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/",
            "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post",
            "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/",
            "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3jzfcijpj2z2a",
            "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3jzfcijpj2z2a/extra",
            "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz//3jzfcijpj2z2a",
            "at://did:plc:EWVI7NXZYOUN6ZHXRHS64OIZ/app.bsky.feed.post/self",
            "at://did:plc:ewvi7nxzyoun6zhxrhs64o:/app.bsky.feed.post/self",
            "at://did:plc:ewvi7nxzyoun6zhxrhs64o%/app.bsky.feed.post/self",
            "at://did:web:example.com/app.bsky.feed.post/3jzfcijpj2z2a",
            "at://alice.bsky.social/app.bsky.feed.post/3jzfcijpj2z2a",
            "at://Alice.Bsky.Social/app.bsky.feed.post/self",
            // Space URIs (3-segment and 6-segment, valid & invalid)
            "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/com.example.space/self",
            "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/com.example.space/self/did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3jzfcijpj2z2a",
            "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/com.example.space/self/",
            "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/com.example.space",
            "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/com.example.space/self/extra",
            "at:space/alice.bsky.social/com.example.space/self",
            "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/com.example.space/self/alice.bsky.social/app.bsky.feed.post/3jzfcijpj2z2a",
            "at:space/",
            "at:space//com.example.space/self",
            // Legacy alpha space forms (rejected by isValidATURI, accepted only when acceptingLegacySpaceForm: true)
            "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/space/com.example.space/self",
            "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/space/com.example.space/self/did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3jzfcijpj2z2a",
            "at://did:plc:bad!/space/com.example.space/self",
            "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz?q=1/space/com.example.space/self",
        ]

        for uri in cases {
            for grammar in [ATProtocolURI.Grammar.restricted, .restrictedOrSpace] {
                let fast = ATProtocolURI.isValidATURI(uri, grammar: grammar)
                let parsed = (try? ATProtocolURI(uriString: uri, grammar: grammar)) != nil
                #expect(fast == parsed, "AT-URI mismatch (\(grammar)): \(uri)")
            }
        }

        // Verify legacy space form decoding parity
        let legacyValid = "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/space/com.example.space/self"
        #expect(!ATProtocolURI.isValidATURI(legacyValid, grammar: .restricted))
        #expect(!ATProtocolURI.isValidATURI(legacyValid, grammar: .restrictedOrSpace))
        #expect(ATProtocolURI.fromLegacySpaceURI(legacyValid) == "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/com.example.space/self")
        #expect((try? ATProtocolURI(uriString: legacyValid, grammar: .restrictedOrSpace, acceptingLegacySpaceForm: true)) != nil)
    }

    @Test("datetime calendar, leap year, fractional seconds, and UTC year 0000/9999 overflow parity")
    func datetimeBoundariesParity() {
        let cases: [(String, Bool)] = [
            // Leap years & month lengths
            ("2024-02-29T12:00:00Z", true),
            ("2024-02-29T12:00:00.123Z", true),
            ("2025-02-29T12:00:00Z", false),
            ("1900-02-29T12:00:00Z", false),
            ("2000-02-29T12:00:00Z", true),
            ("0000-02-29T12:00:00Z", true),
            ("2024-04-31T12:00:00Z", false),
            ("2024-06-31T12:00:00Z", false),
            ("2024-09-31T12:00:00Z", false),
            ("2024-11-31T12:00:00Z", false),
            ("2024-01-31T12:00:00Z", true),
            ("2024-00-10T12:00:00Z", false),
            ("2024-13-10T12:00:00Z", false),
            ("2024-01-00T12:00:00Z", false),
            // Time limits
            ("2024-01-01T00:00:00Z", true),
            ("2024-01-01T23:59:59Z", true),
            ("2024-01-01T24:00:00Z", false),
            ("2024-01-01T23:60:00Z", false),
            ("2024-01-01T23:59:60Z", false),
            // Offsets & -00:00
            ("2024-01-01T00:00:00+00:00", true),
            ("2024-01-01T00:00:00-00:00", false),
            ("2024-01-01T00:00:00+23:59", true),
            ("2024-01-01T00:00:00-23:59", true),
            ("2024-01-01T00:00:00+24:00", false),
            ("2024-01-01T00:00:00+00:60", false),
            ("2024-01-01T00:00:00+05:30extra", false),
            ("2024-01-01T00:00:00Zextra", false),
            ("2024-01-01T00:00:00.Z", false),
            ("2024-01-01T00:00:00.1Z", true),
            ("2024-01-01T00:00:00." + String(repeating: "9", count: 43) + "Z", true),
            ("2024-01-01T00:00:00." + String(repeating: "9", count: 44) + "Z", false),
            // UTC year 0000/9999 boundary underflow/overflow
            ("0000-01-01T00:00:00Z", true),
            ("0000-01-01T00:00:00+00:00", true),
            ("0000-01-01T00:00:00+00:01", false),
            ("0000-01-01T00:59:59+01:00", false),
            ("0000-01-01T01:00:00+01:00", true),
            ("0000-01-01T00:00:00-01:00", true),
            ("9999-12-31T23:59:59Z", true),
            ("9999-12-31T23:59:59+00:00", true),
            ("9999-12-31T23:59:59-00:01", false),
            ("9999-12-31T23:00:00-01:00", false),
            ("9999-12-31T22:59:59-01:00", true),
            ("9999-12-31T23:59:59+01:00", true),
        ]

        for (dt, expected) in cases {
            let parsed: Bool = if case .success = DatetimeSyntax.parseClassified(dt) { true } else { false }
            let fast = ATProtocolDate.isValidDatetime(dt)
            let span = withSyntaxSpan(dt, DatetimeSyntax.isValidDatetimeBytes)
            #expect(parsed == expected, "Datetime parseClassified unexpected for \(dt)")
            #expect(fast == expected, "Datetime isValidDatetime unexpected for \(dt)")
            #expect(span == expected, "Datetime isValidDatetimeBytes unexpected for \(dt)")
        }
    }

    @Test("language tag grandfathered, repeated subtags, and >32 subtag fallback parity")
    func languageTagEdgeCasesParity() {
        let grandfathered = [
            "en-gb-oed", "EN-GB-OED", "i-ami", "i-bnn", "i-default", "I-Default",
            "i-enochian", "i-hak", "i-klingon", "i-lux", "i-mingo", "i-navajo",
            "i-pwn", "i-tao", "i-tay", "i-tsu", "sgn-be-fr", "sgn-BE-NL",
            "sgn-ch-de", "art-lojban", "cel-gaulish", "no-bok", "no-nyn",
            "zh-guoyu", "zh-hakka", "zh-min", "zh-min-nan", "zh-xiang",
        ]
        for tag in grandfathered {
            #expect(LanguageTag.isValid(tag), "Grandfathered should be valid: \(tag)")
            #expect(LanguageTag.isWellFormed(tag), "Grandfathered should be well-formed: \(tag)")
            #expect((try? LanguageTag(tag)) != nil, "Grandfathered init should succeed: \(tag)")
        }

        let extra: [String] = [
            "", "e", "en", "EN", "eng", "ENG", "en-US", "en-us", "zh-Hans", "es-419",
            "zh-cmn-Hans-CN", "hy-Latn-IT-arevela",
            "de-CH-1996-1996", // repeated variant
            "de-CH-rozaj-ROZAJ", // case-insensitive repeated variant
            "en-u-ca-gregory-U-nu-latn", // repeated singleton
            "x-private", "X-private-1", "x", "en-x",
            "i-invalid", "zh-min-foo",
            // >32 subtags to exercise the overflow fallback in validateFullRFC5646
            "en-x" + String(repeating: "-a1", count: 35),
        ]
        for tag in extra {
            let initValid = (try? LanguageTag(tag)) != nil
            #expect(LanguageTag.isValid(tag) == initValid, "LanguageTag.isValid mismatch for \(tag)")
            #expect(withSyntaxSpan(tag, LanguageTag.isValidBytes) == initValid, "isValidBytes mismatch for \(tag)")
        }
    }

    @Test("non-ASCII URI scalar fallback and bridged NSString parity")
    func nonASCIIURIAndBridgedNSStringParity() {
        let uris: [(String, Bool)] = [
            ("https://example.com/café", true),
            ("https://example.com/日本語/path?q=1", true),
            ("https://example.com/a\u{00A0}b", false),
            ("https://example.com/a\u{FEFF}b", false),
            ("https://example.com/a\u{0085}b", false),
            ("https://example.com/a\u{0000}b", false),
            ("https://", false),
            ("mailto:user@example.com", true),
            ("a:b", true),
            ("a:", false),
        ]
        for (u, expected) in uris {
            #expect((ATProtoSyntax.uriFailure(u) == nil) == expected, "uriFailure mismatch: \(u.debugDescription)")
            #expect(URI.isValidURI(u) == expected, "URI.isValidURI mismatch: \(u.debugDescription)")
            #expect(withSyntaxSpan(u, ATProtoSyntax.isValidURIBytes) == expected, "isValidURIBytes mismatch: \(u.debugDescription)")
        }

        // Exercise non-contiguous bridged NSString fallback in withSyntaxSpan
        let nsDID = NSString(string: "did:plc:ewvi7nxzyoun6zhxrhs64oiz") as String
        let nsHandle = NSString(string: "catbird-appstore.bsky.social") as String
        let nsURI = NSString(string: "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3jzfcijpj2z2a") as String
        let nsDate = NSString(string: "2026-07-19T09:45:04.774Z") as String
        #expect(DID.isValidDID(nsDID))
        #expect(Handle.isValidHandle(nsHandle))
        #expect(ATProtocolURI.isValidATURI(nsURI))
        #expect(ATProtocolDate.isValidDatetime(nsDate))
    }
}
