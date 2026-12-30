import Foundation
import Petrel
@testable import PetrelLexicon
import Testing

/// Runs every line of the official `atproto-interop-tests/syntax` files
/// through the Lexicon string-format validators.
@Suite("String formats: official syntax vectors")
struct StringFormatVectorTests {
    /// format, file stem, expected number of valid lines, expected number of invalid lines.
    static let files: [(format: LexStringFormat, stem: String, valid: Int, invalid: Int)] = [
        (.atIdentifier, "atidentifier", 11, 22),
        (.atURI, "aturi", 23, 72),
        (.cid, "cid", 8, 10),
        (.datetime, "datetime", 35, 45),
        (.did, "did", 24, 18),
        (.handle, "handle", 71, 48),
        (.nsid, "nsid", 25, 27),
        (.recordKey, "recordkey", 16, 11),
        (.tid, "tid", 4, 9),
        (.uri, "uri", 9, 12),
        (.language, "language", 18, 7),
    ]

    @Test("every standard format has a vector file")
    func everyFormatIsCovered() {
        #expect(Set(Self.files.map(\.format)) == Set(LexStringFormat.standard))
        #expect(LexStringFormat.standard.count == 11)
    }

    @Test("*_syntax_valid.txt: every line is accepted")
    func validLinesAreAccepted() throws {
        for file in Self.files {
            let lines = try Vectors.lines("syntax/\(file.stem)_syntax_valid.txt")
            #expect(lines.count == file.valid, "\(file.stem)_syntax_valid.txt: expected \(file.valid) data lines, found \(lines.count)")
            for line in lines {
                #expect(file.format.isValid(line), "\(file.stem)_syntax_valid.txt: rejected \"\(line.prefix(120))\"")
            }
        }
    }

    @Test("*_syntax_invalid.txt: every line is rejected")
    func invalidLinesAreRejected() throws {
        for file in Self.files {
            let lines = try Vectors.lines("syntax/\(file.stem)_syntax_invalid.txt")
            #expect(lines.count == file.invalid, "\(file.stem)_syntax_invalid.txt: expected \(file.invalid) data lines, found \(lines.count)")
            for line in lines {
                #expect(!file.format.isValid(line), "\(file.stem)_syntax_invalid.txt: accepted \"\(line.prefix(120))\"")
            }
        }
    }

    @Test("datetime_parse_invalid.txt: syntactically plausible but impossible datetimes are rejected")
    func impossibleDatetimesAreRejected() throws {
        let lines = try Vectors.lines("syntax/datetime_parse_invalid.txt")
        #expect(lines.count == 7)
        for line in lines {
            #expect(!LexStringFormat.datetime.isValid(line), "datetime_parse_invalid.txt: accepted \"\(line)\"")
        }
    }

    @Test("language_parse_invalid.txt: well-formed tags pass the Lexicon format")
    func wellFormedButNotValidLanguageTagsPass() throws {
        // These repeat a variant or an extension singleton. RFC 5646 calls
        // them "well-formed" but not "valid"; the Lexicon specification only
        // requires well-formedness, and @atproto/syntax's isValidLanguage
        // accepts them for the same reason.
        let lines = try Vectors.lines("syntax/language_parse_invalid.txt")
        #expect(lines.count == 4)
        for line in lines {
            #expect(LexStringFormat.language.isValid(line), "language_parse_invalid.txt: rejected well-formed \"\(line)\"")
            #expect(!LanguageTag.isValid(line), "stricter LanguageTag.isValid unexpectedly accepted \"\(line)\"")
        }
    }

    @Test("Lexicon compatibility mode (datetime, cid, at-uri) preserves original behavior and contrasts with stricter consumer types")
    func lexiconCompatibilityDatetimeCIDAndATURI() {
        // 1. Datetime: Lexicon mode accepts leap second 60 and checks UTC 0000–9999 at minute resolution;
        //    stricter ATProtocolDate rejects leap seconds.
        #expect(LexStringFormat.datetime.isValid("2024-06-30T23:59:60Z"))
        #expect(LexStringFormat.datetime.isValid("2023-12-31T23:59:60.000Z"))
        #expect(LexStringFormat.datetime.isValid("9999-12-31T23:59:60Z"))
        #expect(!LexStringFormat.datetime.isValid("0000-01-01T00:59:60+01:00"))
        #expect(LexStringFormat.datetime.isValid("2024-06-30T23:59:59Z"))
        #expect(ATProtocolDate(iso8601String: "2024-06-30T23:59:60Z") == nil)
        #expect(ATProtocolDate(iso8601String: "2023-12-31T23:59:60.000Z") == nil)
        #expect(ATProtocolDate(iso8601String: "2024-06-30T23:59:59Z") != nil)

        // 2. CID string: Lexicon mode rejects any "Qm" prefix regardless of length;
        //    stricter CIDSyntax rejects "Qm" only at the 46-byte CIDv0 length.
        #expect(!LexStringFormat.cid.isValid("QmbWqxBEKC3P8tqsKc98xmWNzrzDtRLMiMPL8wBuTGsMnR")) // 46 bytes
        #expect(!LexStringFormat.cid.isValid("Qm123456")) // 8 bytes
        #expect(!LexStringFormat.cid.isValid("Qm" + String(repeating: "a", count: 43))) // 45 bytes
        #expect(!LexStringFormat.cid.isValid("Qm" + String(repeating: "a", count: 45))) // 47 bytes
        #expect(!CIDSyntax.isValid("QmbWqxBEKC3P8tqsKc98xmWNzrzDtRLMiMPL8wBuTGsMnR"))
        #expect(CIDSyntax.isValid("Qm123456"))
        #expect(CIDSyntax.isValid("Qm" + String(repeating: "a", count: 43)))
        #expect(CIDSyntax.isValid("Qm" + String(repeating: "a", count: 45)))

        // 3. AT-URI: #/json/pointer fragments remain rejected (matching existing ATProtocolURI intersection).
        #expect(!LexStringFormat.atURI.isValid("at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3k2yihcrp6f2c#/text"))
        #expect(!LexStringFormat.atURI.isValid("at://alice.bsky.social#/a/b"))
        #expect(LexStringFormat.atURI.isValid("at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3k2yihcrp6f2c"))
    }

    @Test("Lexicon compatibility mode (uri, language) preserves original behavior and contrasts with stricter consumer types")
    func lexiconCompatibilityURIAndLanguage() {
        // 1. URI: Lexicon mode accepts bare empty-authority schemes and non-whitespace U+FEFF / C1 controls;
        //    stricter URI rejects empty authorities after "://", U+FEFF BOM, and all Unicode control scalars.
        #expect(LexStringFormat.uri.isValid("https://"))
        #expect(LexStringFormat.uri.isValid("http://"))
        #expect(LexStringFormat.uri.isValid("https://example.com/\u{FEFF}"))
        #expect(LexStringFormat.uri.isValid("https://example.com/\u{0080}"))
        #expect(!LexStringFormat.uri.isValid("https://example.com/\u{0085}")) // Unicode whitespace (NEL)
        #expect(LexStringFormat.uri.isValid("https://example.com/path"))
        #expect(!URI.isValidURI("https://"))
        #expect(!URI.isValidURI("http://"))
        #expect(!URI.isValidURI("https://example.com/\u{FEFF}"))
        #expect(!URI.isValidURI("https://example.com/\u{0080}"))
        #expect(!URI.isValidURI("https://example.com/\u{0085}"))
        #expect(URI.isValidURI("https://example.com/path"))

        // 2. Language tag: Lexicon mode matches canonical-case grandfathered tags and accepts repeated
        //    variants/extension singletons; stricter LanguageTag matches grandfathered tags
        //    case-insensitively and rejects duplicate variants/singletons.
        #expect(LexStringFormat.language.isValid("en-GB-oed"))
        #expect(LexStringFormat.language.isValid("i-default"))
        #expect(LexStringFormat.language.isValid("zh-hakka"))
        #expect(LexStringFormat.language.isValid("sgn-BE-NL"))
        #expect(!LexStringFormat.language.isValid("EN-GB-OED"))
        #expect(!LexStringFormat.language.isValid("i-DEFAULT"))
        #expect(!LexStringFormat.language.isValid("ZH-HAKKA"))
        #expect(!LexStringFormat.language.isValid("SGN-be-nl"))
        #expect(LanguageTag.isValid("EN-GB-OED"))
        #expect(LanguageTag.isValid("i-DEFAULT"))
        #expect(LanguageTag.isValid("ZH-HAKKA"))
        #expect(LanguageTag.isValid("SGN-be-nl"))
        #expect(LexStringFormat.language.isValid("de-DE-1901-1901"))
        #expect(LexStringFormat.language.isValid("en-rozaj-ROZAJ"))
        #expect(LexStringFormat.language.isValid("en-a-foo-a-bar"))
        #expect(LexStringFormat.language.isValid("en-u-co-phonebk-U-ca-buddhist"))
        #expect(!LanguageTag.isValid("de-DE-1901-1901"))
        #expect(!LanguageTag.isValid("en-rozaj-ROZAJ"))
        #expect(!LanguageTag.isValid("en-a-foo-a-bar"))
        #expect(!LanguageTag.isValid("en-u-co-phonebk-U-ca-buddhist"))
    }

    @Test("an unknown format places no constraint on the string")
    func unknownFormatAcceptsAnything() {
        let format = LexStringFormat(rawValue: "space-ref")
        #expect(!format.isStandard)
        #expect(format.isValid("anything at all"))
    }

    @Test("uri: the 8 KiB limit is exact")
    func uriLengthLimit() {
        let prefix = "https://example.com/"
        let atLimit = prefix + String(repeating: "x", count: 8192 - prefix.utf8.count)
        #expect(atLimit.utf8.count == 8192)
        #expect(LexStringFormat.uri.isValid(atLimit))
        #expect(!LexStringFormat.uri.isValid(atLimit + "x"))
    }

    @Test("datetime: calendar and range edges")
    func datetimeEdges() {
        #expect(LexStringFormat.datetime.isValid("2024-02-29T00:00:00Z"))
        #expect(!LexStringFormat.datetime.isValid("2023-02-29T00:00:00Z"))
        #expect(!LexStringFormat.datetime.isValid("2024-04-31T00:00:00Z"))
        #expect(LexStringFormat.datetime.isValid("9999-12-31T23:59:59Z"))
        #expect(!LexStringFormat.datetime.isValid("9999-12-31T23:59:59-00:01"))
        #expect(LexStringFormat.datetime.isValid("0000-01-01T01:00:00+01:00"))
        #expect(!LexStringFormat.datetime.isValid("0000-01-01T00:59:59+01:00"))
    }

    /// `LexStringFormat.isValid` runs the spec-exact rule and then Petrel's
    /// own syntax type. That is only sound while the Petrel type accepts
    /// everything the specification accepts, which this test pins against
    /// every `*_syntax_valid.txt` line.
    ///
    /// The other direction is not pinned: where a Petrel type is more lenient
    /// than the specification (on the base this was written against,
    /// `ATProtocolURI` accepts trailing slashes and empty path segments), the
    /// spec-exact rule in front of it rejects the input, which
    /// `invalidLinesAreRejected` proves line by line.
    @Test("Petrel syntax types accept every spec-valid vector, so delegating to them never rejects valid data")
    func petrelSyntaxTypesAcceptValidVectors() throws {
        let checks: [(stem: String, accepts: @Sendable (String) -> Bool)] = [
            ("atidentifier", { (try? ATIdentifier(string: $0)) != nil }),
            ("aturi", { (try? ATProtocolURI(uriString: $0)) != nil }),
            ("did", { (try? DID(didString: $0)) != nil }),
            ("handle", { (try? Handle(handleString: $0)) != nil }),
            ("nsid", { (try? NSID(nsidString: $0)) != nil }),
            ("recordkey", { (try? RecordKey(keyString: $0)) != nil }),
            ("tid", { (try? TID(tidString: $0)) != nil }),
        ]
        for check in checks {
            let lines = try Vectors.lines("syntax/\(check.stem)_syntax_valid.txt")
            #expect(!lines.isEmpty)
            for line in lines {
                #expect(check.accepts(line), "Petrel's \(check.stem) type rejects the spec-valid \"\(line.prefix(80))\"")
            }
        }
    }
}
