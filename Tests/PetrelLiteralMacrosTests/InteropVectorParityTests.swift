import Foundation
import Petrel
import PetrelCrypto
import PetrelMacrosPlugin
import PetrelOAuthScopes
import SwiftDiagnostics
import SwiftParser
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import SwiftSyntaxMacros
import Testing

/// Verifies 100% parity between compile-time macro expansion and Petrel's runtime
/// parsers across all 536 official ATProto syntax interop vectors, space-ref
/// vectors, upstream OAuth scope vectors, and service-auth DID vectors.
@Suite("Interop vector parity for Petrel literal macros")
struct InteropVectorParityTests {
    private static let allMacros: [String: any Macro.Type] = [
        "did": DIDLiteralMacro.self,
        "handle": HandleLiteralMacro.self,
        "atIdentifier": ATIdentifierLiteralMacro.self,
        "nsid": NSIDLiteralMacro.self,
        "rkey": RecordKeyLiteralMacro.self,
        "tid": TIDLiteralMacro.self,
        "atURI": ATURILiteralMacro.self,
        "spaceRef": SpaceRefLiteralMacro.self,
        "uri": URILiteralMacro.self,
        "cid": CIDLiteralMacro.self,
        "atDate": ATDateLiteralMacro.self,
        "languageTag": LanguageTagLiteralMacro.self,
        "scope": ScopeLiteralMacro.self,
        "scopeSet": ScopeSetLiteralMacro.self,
        "serviceRef": ServiceRefLiteralMacro.self,
        "url": URLLiteralMacro.self,
    ]

    private static var testsRootURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PetrelLiteralMacrosTests
            .deletingLastPathComponent() // Tests
    }

    private static func loadSyntaxVectors(_ name: String) throws -> [String] {
        let url = testsRootURL
            .appendingPathComponent("PetrelTests/Vectors/syntax/\(name).txt")
        let text = try String(decoding: Data(contentsOf: url), as: UTF8.self)
        return text.components(separatedBy: "\n").filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    private static func swiftLiteral(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\0": out += "\\0"
            default:
                let v = scalar.value
                if v < 0x20 || v == 0x7F {
                    out += "\\u{\(String(v, radix: 16, uppercase: true))}"
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }

    private static func expandMacro(_ name: String, value: String) -> (expanded: String, diagnostics: [Diagnostic]) {
        let source = "let _ = #\(name)(\(swiftLiteral(value)))"
        let sourceFile = Parser.parse(source: source)
        let context = BasicMacroExpansionContext(sourceFiles: [
            sourceFile: .init(moduleName: "TestModule", fullFilePath: "test.swift"),
        ])
        let expanded = sourceFile.expand(
            macros: allMacros,
            contextGenerator: { _ in context },
            indentationWidth: .spaces(4)
        )
        return (expanded.description, context.diagnostics)
    }

    @Test("all 536 official ATProto syntax vectors agree 100% between macros and runtime")
    func officialSyntaxVectorsParity() throws {
        let validPairs: [(file: String, macro: String, expectedCount: Int)] = [
            ("did_syntax_valid", "did", 24),
            ("handle_syntax_valid", "handle", 71),
            ("atidentifier_syntax_valid", "atIdentifier", 11),
            ("nsid_syntax_valid", "nsid", 25),
            ("recordkey_syntax_valid", "rkey", 16),
            ("tid_syntax_valid", "tid", 4),
            ("aturi_syntax_valid", "atURI", 23),
            ("uri_syntax_valid", "uri", 9),
            ("cid_syntax_valid", "cid", 8),
            ("datetime_syntax_valid", "atDate", 35),
            ("language_syntax_valid", "languageTag", 18),
        ]

        let invalidPairs: [(file: String, macro: String, expectedCount: Int)] = [
            ("did_syntax_invalid", "did", 18),
            ("handle_syntax_invalid", "handle", 48),
            ("atidentifier_syntax_invalid", "atIdentifier", 22),
            ("nsid_syntax_invalid", "nsid", 27),
            ("recordkey_syntax_invalid", "rkey", 11),
            ("tid_syntax_invalid", "tid", 9),
            ("aturi_syntax_invalid", "atURI", 72),
            ("uri_syntax_invalid", "uri", 12),
            ("cid_syntax_invalid", "cid", 10),
            ("datetime_syntax_invalid", "atDate", 45),
            ("datetime_parse_invalid", "atDate", 7),
            ("language_syntax_invalid", "languageTag", 7),
            ("language_parse_invalid", "languageTag", 4),
        ]

        var totalChecked = 0

        for entry in validPairs {
            let vectors = try Self.loadSyntaxVectors(entry.file)
            #expect(vectors.count == entry.expectedCount, "\(entry.file).txt count mismatch")
            for vector in vectors {
                let (expanded, diagnostics) = Self.expandMacro(entry.macro, value: vector)
                #expect(
                    diagnostics.isEmpty,
                    "#\(entry.macro) rejected valid vector \(vector.debugDescription) from \(entry.file): \(diagnostics.map(\.message))"
                )
                #expect(
                    !expanded.contains("#\(entry.macro)("),
                    "#\(entry.macro) did not expand valid vector \(vector.debugDescription)"
                )
                // Verify expanded code parses with zero Swift syntax errors.
                let parsed = Parser.parse(source: expanded)
                #expect(!parsed.hasError, "Expanded code for #\(entry.macro)(\(vector.debugDescription)) had syntax errors: \(expanded)")
                totalChecked += 1
            }
        }

        for entry in invalidPairs {
            let vectors = try Self.loadSyntaxVectors(entry.file)
            #expect(vectors.count == entry.expectedCount, "\(entry.file).txt count mismatch")
            for vector in vectors {
                let (_, diagnostics) = Self.expandMacro(entry.macro, value: vector)
                #expect(
                    !diagnostics.isEmpty,
                    "#\(entry.macro) accepted invalid vector \(vector.debugDescription) from \(entry.file)"
                )
                #expect(diagnostics.allSatisfy { $0.diagMessage.severity == .error })
                totalChecked += 1
            }
        }

        #expect(totalChecked == 536)
    }

    @Test("datetime_syntax_valid Double round-trips bit-identically in #atDate expansion")
    func datetimeBitExactRoundTrip() throws {
        let vectors = try Self.loadSyntaxVectors("datetime_syntax_valid")
        for vector in vectors {
            let runtime = try ATProtocolDate(datetimeString: vector)
            let serialized = String(runtime.date.timeIntervalSince1970)
            let reparsed = try #require(Double(serialized))
            #expect(
                reparsed.bitPattern == runtime.date.timeIntervalSince1970.bitPattern,
                "Bit-exact Double round-trip failed for \(vector)"
            )
            let (expanded, diagnostics) = Self.expandMacro("atDate", value: vector)
            #expect(diagnostics.isEmpty)
            #expect(expanded.contains(serialized))
        }
    }

    @Test("SpaceRef and space AT-URI valid/invalid vectors match runtime")
    func spaceVectorsParity() {
        let validSpaceRefs = [
            "at:space/did:m:v/com.example.group/default",
            "at:space/did:plc:asdf123/com.example.group/default",
            "at:space/did:plc:owner/blue.catbird.circle/3abc",
            "at:space/did:web:example.com/blue.catbird.circle/3abc",
            "at:space/did:plc:owner/com.atproto.simplespace.space/tid123",
            "at:space/did:plc:auth123/com.example.drive/self",
            "at:space/did:plc:asdf123/com.example.group/test-key_123",
            "at:space/did:plc:asdf123/com.example.group/2024-01-01",
            "at:space/did:plc:asdf123/com.example.group/rkey:~._-",
        ]
        for vector in validSpaceRefs {
            #expect((try? SpaceRef(uriString: vector)) != nil)
            let (_, spaceDiags) = Self.expandMacro("spaceRef", value: vector)
            #expect(spaceDiags.isEmpty, "#spaceRef rejected valid \(vector): \(spaceDiags.map(\.message))")
            let (_, atURIDiags) = Self.expandMacro("atURI", value: vector)
            #expect(atURIDiags.isEmpty, "#atURI rejected valid space \(vector): \(atURIDiags.map(\.message))")
        }

        let invalidSpaceRefs = [
            "at:space/did:plc:asdf123/com.example.group/default/did:plc:user1/com.atproto.feed.post/abc123",
            "at://did:plc:asdf123/com.atproto.feed.post/abc",
            "at://did:plc:asdf123/space/com.example.group/default",
            "at:space/did:plc:asdf123",
            "at:space/user.bsky.social/com.example.group/default",
            "at:space/did:plc:asdf123/short/default",
            "at:space/did:plc:asdf123/com.example.group/..",
            "at:space/did:plc:asdf123/com.example.group/",
        ]
        for vector in invalidSpaceRefs {
            #expect((try? SpaceRef(uriString: vector)) == nil)
            let (_, diags) = Self.expandMacro("spaceRef", value: vector)
            #expect(!diags.isEmpty, "#spaceRef accepted invalid \(vector)")
        }
    }

    @Test("upstream OAuth scopes corpus agrees 100% with #scope and #scopeSet")
    func upstreamOAuthScopesParity() throws {
        struct Fixture: Decodable {
            struct Entry: Decodable {
                let input: String
            }
            let values: [Entry]
        }

        let url = Self.testsRootURL
            .appendingPathComponent("PetrelOAuthScopesTests/Fixtures/upstream-oauth-scopes.json")
        let data = try Data(contentsOf: url)
        let fixture = try JSONDecoder().decode(Fixture.self, from: data)
        #expect(!fixture.values.isEmpty)

        for entry in fixture.values {
            let runtimeSucceeded = (try? ATProtoScope.parse(entry.input)) != nil
            let (expanded, diagnostics) = Self.expandMacro("scope", value: entry.input)
            #expect(
                diagnostics.isEmpty == runtimeSucceeded,
                "#scope parity mismatch for \(entry.input.debugDescription): runtime=\(runtimeSucceeded), diags=\(diagnostics.map(\.message))"
            )
            if runtimeSucceeded {
                let parsed = Parser.parse(source: expanded)
                #expect(!parsed.hasError, "Expanded #scope had syntax error: \(expanded)")
            }

            let setRuntimeSucceeded = (try? ATProtoScopeSet(strict: entry.input)) != nil
            let (setExpanded, setDiags) = Self.expandMacro("scopeSet", value: entry.input)
            #expect(
                setDiags.isEmpty == setRuntimeSucceeded,
                "#scopeSet parity mismatch for \(entry.input.debugDescription): runtime=\(setRuntimeSucceeded), diags=\(setDiags.map(\.message))"
            )
            if setRuntimeSucceeded {
                let parsed = Parser.parse(source: setExpanded)
                #expect(!parsed.hasError, "Expanded #scopeSet had syntax error: \(setExpanded)")
            }
        }
    }

    @Test("serviceRef macro agrees 100% with ATProtoServiceReference")
    func serviceRefParity() {
        let candidates = [
            "did:web:api.bsky.app#bsky_appview",
            "did:web:api.bsky.chat#bsky_chat",
            "did:plc:ar7c4by46qjdydhdevvrndac#atproto_labeler",
            "did:web:api.bsky.app",
            "did:web:localhost#svc",
            "did:web:localhost%3A3000#svc",
            "did:key:zQ3shokFTS3brHcDQrn82RUDfCZESWL1ZdCEJwekUDPQiYBme#atproto",
            "did:key:zDnaejgmAHMLkBPMBWnkBxyGxpXx8LgE4WJAYDhwZzyoRAddF#atproto",
            "did:other:foo#bar",
            // Invalid cases
            "",
            "not-a-did",
            "did:plc:short#svc",
            "did:plc:UPPERCASE000000000000000#svc",
            "did:web:example.com:path#svc",
            "did:web:example.com%3A8080#svc",
            "did:web:localhost%3A0#svc",
            "did:web:Example.COM#svc",
            "did:web:api.bsky.app#",
            "did:web:api.bsky.app#a#b",
            "did:web:api.bsky.app#bad frag",
            "did:key:z6MkiTBz1yXLP7QKgQDeq5DgxdBdXKvg8u3Yu1B7S5K6M2HTh#atproto",
            "did:key:zInvalid#atproto",
        ]

        for candidate in candidates {
            let runtimeOK = (try? ATProtoServiceReference(candidate)) != nil
            let (expanded, diagnostics) = Self.expandMacro("serviceRef", value: candidate)
            #expect(
                diagnostics.isEmpty == runtimeOK,
                "#serviceRef parity mismatch for \(candidate.debugDescription): runtime=\(runtimeOK), diags=\(diagnostics.map(\.message))"
            )
            if runtimeOK {
                let parsed = Parser.parse(source: expanded)
                #expect(!parsed.hasError, "Expanded #serviceRef had syntax error: \(expanded)")
            }
        }
    }
}
