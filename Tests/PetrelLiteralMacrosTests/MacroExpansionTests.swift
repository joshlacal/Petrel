import PetrelMacrosPlugin
import SwiftSyntaxMacros
import SwiftSyntaxMacrosTestSupport
import XCTest

final class MacroExpansionTests: XCTestCase {
    private let testMacros: [String: any Macro.Type] = [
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

    // MARK: - #did

    func testDIDExpansions() {
        assertMacroExpansion(
            """
            let a = #did("did:plc:ewvi7nxzyoun6zhxrhs64oiz")
            let b = #did("did:web:api.bsky.app")
            let c = #did("did:example:a:b:c")
            let d = #did(#"did:plc:ar7c4by46qjdydhdevvrndac"#)
            """,
            expandedSource: """
            let a = Petrel.DID(_petrelMacroValidated: "did:plc:ewvi7nxzyoun6zhxrhs64oiz", methodEnd: 7, secondColon: -1)
            let b = Petrel.DID(_petrelMacroValidated: "did:web:api.bsky.app", methodEnd: 7, secondColon: -1)
            let c = Petrel.DID(_petrelMacroValidated: "did:example:a:b:c", methodEnd: 11, secondColon: 13)
            let d = Petrel.DID(_petrelMacroValidated: "did:plc:ar7c4by46qjdydhdevvrndac", methodEnd: 7, secondColon: -1)
            """,
            macros: testMacros
        )
    }

    func testDIDDiagnostics() {
        assertMacroExpansion(
            """
            let a = #did("DID:plc:abc")
            let b = #did("did:plc:abc:")
            let c = #did("did:plc:abc\\n")
            let d = #did("did:plc:\\(id)")
            let e = #did(dynamicDID)
            """,
            expandedSource: """
            let a = #did("DID:plc:abc")
            let b = #did("did:plc:abc:")
            let c = #did("did:plc:abc\\n")
            let d = #did("did:plc:\\(id)")
            let e = #did(dynamicDID)
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid DID: must start with lowercase \"did:\"", line: 1, column: 14),
                DiagnosticSpec(message: "Invalid DID: must not end in \":\" or \"%\"", line: 2, column: 14),
                DiagnosticSpec(
                    message: "Invalid DID: contains a character outside A-Z a-z 0-9 . _ : % -",
                    line: 3,
                    column: 14
                ),
                DiagnosticSpec(
                    message: "#did requires a static string literal without interpolation",
                    line: 4,
                    column: 14
                ),
                DiagnosticSpec(
                    message: "#did requires a static string literal without interpolation",
                    line: 5,
                    column: 14
                ),
            ],
            macros: testMacros
        )
    }

    // MARK: - #handle

    func testHandleExpansions() {
        assertMacroExpansion(
            """
            let lower = #handle("alice.bsky.social")
            let mixed = #handle("Alice.Bsky.Social")
            """,
            expandedSource: """
            let lower = Petrel.Handle(_petrelMacroValidated: "alice.bsky.social")
            let mixed = Petrel.Handle(_petrelMacroValidatedWire: "Alice.Bsky.Social", normalized: "alice.bsky.social")
            """,
            macros: testMacros
        )
    }

    func testHandleDiagnostics() {
        assertMacroExpansion(
            """
            let a = #handle("singlelabel")
            let b = #handle("alice.123")
            let c = #handle("-bad.example.com")
            let d = #handle("")
            """,
            expandedSource: """
            let a = #handle("singlelabel")
            let b = #handle("alice.123")
            let c = #handle("-bad.example.com")
            let d = #handle("")
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid handle: needs at least two labels", line: 1, column: 17),
                DiagnosticSpec(message: "Invalid handle: top-level domain must start with a letter", line: 2, column: 17),
                DiagnosticSpec(message: "Invalid handle: has a label that starts or ends with a hyphen", line: 3, column: 17),
                DiagnosticSpec(message: "Invalid handle: is empty", line: 4, column: 17),
            ],
            macros: testMacros
        )
    }

    // MARK: - #atIdentifier

    func testATIdentifierExpansions() {
        assertMacroExpansion(
            """
            let d = #atIdentifier("did:plc:ewvi7nxzyoun6zhxrhs64oiz")
            let h1 = #atIdentifier("atproto.com")
            let h2 = #atIdentifier("AtProto.COM")
            """,
            expandedSource: """
            let d = Petrel.ATIdentifier.did(Petrel.DID(_petrelMacroValidated: "did:plc:ewvi7nxzyoun6zhxrhs64oiz", methodEnd: 7, secondColon: -1))
            let h1 = Petrel.ATIdentifier.handle(Petrel.Handle(_petrelMacroValidated: "atproto.com"))
            let h2 = Petrel.ATIdentifier.handle(Petrel.Handle(_petrelMacroValidatedWire: "AtProto.COM", normalized: "atproto.com"))
            """,
            macros: testMacros
        )
    }

    func testATIdentifierDiagnostics() {
        assertMacroExpansion(
            """
            let badDID = #atIdentifier("did:PLC:abc")
            let badHandle = #atIdentifier("not_a_handle")
            """,
            expandedSource: """
            let badDID = #atIdentifier("did:PLC:abc")
            let badHandle = #atIdentifier("not_a_handle")
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid DID: method must be one or more lowercase letters", line: 1, column: 28),
                DiagnosticSpec(message: "Invalid handle: contains a character outside A-Z a-z 0-9 . -", line: 2, column: 31),
            ],
            macros: testMacros
        )
    }

    // MARK: - #nsid

    func testNSIDExpansions() {
        assertMacroExpansion(
            """
            let a = #nsid("app.bsky.feed.post")
            let b = #nsid("com.Example.recordType")
            """,
            expandedSource: """
            let a = Petrel.NSID(_petrelMacroValidated: "app.bsky.feed.post", authority: "app.bsky.feed", name: "post")
            let b = Petrel.NSID(_petrelMacroValidated: "com.Example.recordType", authority: "com.Example", name: "recordType")
            """,
            macros: testMacros
        )
    }

    func testNSIDDiagnostics() {
        assertMacroExpansion(
            """
            let a = #nsid("com.example")
            let b = #nsid("com.example.bad-name")
            let c = #nsid("1com.example.foo")
            """,
            expandedSource: """
            let a = #nsid("com.example")
            let b = #nsid("com.example.bad-name")
            let c = #nsid("1com.example.foo")
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid NSID: needs at least three segments", line: 1, column: 15),
                DiagnosticSpec(message: "Invalid NSID: name segment must contain only letters and digits", line: 2, column: 15),
                DiagnosticSpec(message: "Invalid NSID: first segment must start with a letter", line: 3, column: 15),
            ],
            macros: testMacros
        )
    }

    // MARK: - #rkey

    func testRecordKeyExpansionsAndDiagnostics() {
        assertMacroExpansion(
            """
            let ok = #rkey("self")
            let dot = #rkey(".")
            let dotdot = #rkey("..")
            let empty = #rkey("")
            """,
            expandedSource: """
            let ok = Petrel.RecordKey(_petrelMacroValidated: "self")
            let dot = #rkey(".")
            let dotdot = #rkey("..")
            let empty = #rkey("")
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid record key: must not be \".\" or \"..\"", line: 2, column: 17),
                DiagnosticSpec(message: "Invalid record key: must not be \".\" or \"..\"", line: 3, column: 20),
                DiagnosticSpec(message: "Invalid record key: is empty", line: 4, column: 19),
            ],
            macros: testMacros
        )
    }

    // MARK: - #tid

    func testTIDExpansionsAndDiagnostics() {
        assertMacroExpansion(
            """
            let ok = #tid("3jzfcijpj2z2a")
            let short = #tid("3jzfcijpj2z2")
            let badFirst = #tid("k222222222222")
            let badChar = #tid("3jzfcijpj2z21")
            """,
            expandedSource: """
            let ok = Petrel.TID(_petrelMacroValidatedValue: 1728652679052295174, originalString: "3jzfcijpj2z2a")
            let short = #tid("3jzfcijpj2z2")
            let badFirst = #tid("k222222222222")
            let badChar = #tid("3jzfcijpj2z21")
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid TID: must be exactly 13 characters", line: 2, column: 18),
                DiagnosticSpec(message: "Invalid TID: first character must be one of 234567abcdefghij", line: 3, column: 21),
                DiagnosticSpec(
                    message: "Invalid TID: contains a character outside 234567abcdefghijklmnopqrstuvwxyz",
                    line: 4,
                    column: 20
                ),
            ],
            macros: testMacros
        )
    }

    // MARK: - #atURI

    func testATURIExpansions() {
        assertMacroExpansion(
            """
            let pub = #atURI("at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3jzfcijpj2z2a")
            let handleAuth = #atURI("at://Alice.Bsky.Social")
            let space = #atURI("at:space/did:plc:asdf123/com.example.group/default")
            let spaceRec = #atURI("at:space/did:plc:asdf123/com.example.group/default/did:plc:user1/com.atproto.feed.post/abc123")
            """,
            expandedSource: """
            let pub = Petrel.ATProtocolURI(_petrelMacroValidated: "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3jzfcijpj2z2a", slash1: 37, slash2: 56, didMethodEnd: 7, didSecondColon: -1, flags: 7)
            let handleAuth = Petrel.ATProtocolURI(_petrelMacroValidated: "at://Alice.Bsky.Social", slash1: 22, slash2: 22, didMethodEnd: 0, didSecondColon: -1, flags: 8)
            let space = Petrel.ATProtocolURI(_petrelMacroValidatedSpace: "at:space/did:plc:asdf123/com.example.group/default", spaceDID: "did:plc:asdf123", spaceDIDMethodEnd: 7, spaceDIDSecondColon: -1, spaceType: "com.example.group", skey: "default", authorDID: nil, collection: nil, recordKey: nil)
            let spaceRec = Petrel.ATProtocolURI(_petrelMacroValidatedSpace: "at:space/did:plc:asdf123/com.example.group/default/did:plc:user1/com.atproto.feed.post/abc123", spaceDID: "did:plc:asdf123", spaceDIDMethodEnd: 7, spaceDIDSecondColon: -1, spaceType: "com.example.group", skey: "default", authorDID: "did:plc:user1", collection: "com.atproto.feed.post", recordKey: "abc123")
            """,
            macros: testMacros
        )
    }

    func testATURIDiagnostics() {
        assertMacroExpansion(
            """
            let legacy = #atURI("at://did:plc:asdf123/space/com.example.group/default")
            let badScheme = #atURI("https://example.com")
            let badCol = #atURI("at://did:plc:asdf123/bad")
            """,
            expandedSource: """
            let legacy = #atURI("at://did:plc:asdf123/space/com.example.group/default")
            let badScheme = #atURI("https://example.com")
            let badCol = #atURI("at://did:plc:asdf123/bad")
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid AT-URI: a space URI must start with \"at:space/\"", line: 1, column: 21),
                DiagnosticSpec(message: "Invalid AT-URI: must start with \"at://\" or \"at:space/\"", line: 2, column: 24),
                DiagnosticSpec(message: "Invalid AT-URI: collection is not an NSID (needs at least three segments)", line: 3, column: 21),
            ],
            macros: testMacros
        )
    }

    // MARK: - #spaceRef

    func testSpaceRefExpansionsAndDiagnostics() {
        assertMacroExpansion(
            """
            let ok = #spaceRef("at:space/did:plc:asdf123/com.example.group/default")
            let tooLong = #spaceRef("at:space/did:plc:asdf123/com.example.group/default/did:plc:user1/com.atproto.feed.post/abc123")
            let handleAuth = #spaceRef("at:space/user.bsky.social/com.example.group/default")
            """,
            expandedSource: """
            let ok = Petrel.SpaceRef(_petrelMacroValidatedSpaceDID: "did:plc:asdf123", spaceType: "com.example.group", skey: "default")
            let tooLong = #spaceRef("at:space/did:plc:asdf123/com.example.group/default/did:plc:user1/com.atproto.feed.post/abc123")
            let handleAuth = #spaceRef("at:space/user.bsky.social/com.example.group/default")
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Invalid space ref: must have format at:space/{spaceDid}/{spaceType}/{skey}",
                    line: 2,
                    column: 25
                ),
                DiagnosticSpec(
                    message: "Invalid space ref: space DID is not valid (must start with lowercase \"did:\")",
                    line: 3,
                    column: 28
                ),
            ],
            macros: testMacros
        )
    }

    // MARK: - #uri & #cid

    func testURIAndCIDExpansionsAndDiagnostics() {
        assertMacroExpansion(
            """
            let u = #uri("https://example.com/path?q=1#top")
            let badU = #uri("example.com")
            let c = #cid("bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku")
            let badC = #cid("QmYwAPJzv5CZsnA625s3Xf2nemtYgPpHdWEz79ojWnPbdG")
            """,
            expandedSource: """
            let u = Petrel.URI(_petrelMacroValidated: "https://example.com/path?q=1#top")
            let badU = #uri("example.com")
            let c = Petrel.CIDString(_petrelMacroValidated: "bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku")
            let badC = #cid("QmYwAPJzv5CZsnA625s3Xf2nemtYgPpHdWEz79ojWnPbdG")
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid URI: has no scheme", line: 2, column: 17),
                DiagnosticSpec(message: "Invalid CID: CIDv0 (\"Qm…\") is not supported", line: 4, column: 17),
            ],
            macros: testMacros
        )
    }

    // MARK: - #atDate

    func testATDateExpansionsAndDiagnostics() {
        assertMacroExpansion(
            """
            let millis = #atDate("1970-01-01T00:00:00.500Z")
            let secs = #atDate("1970-01-01T00:00:00Z")
            let offset = #atDate("1970-01-01T01:00:00+01:00")
            let badMinusZero = #atDate("1970-01-01T00:00:00-00:00")
            let badDay = #atDate("2023-02-29T00:00:00Z")
            """,
            expandedSource: """
            let millis = Petrel.ATProtocolDate(_petrelMacroValidatedCanonicalMillisZ: 0.5)
            let secs = Petrel.ATProtocolDate(_petrelMacroValidatedCanonicalSecondsZ: 0.0)
            let offset = Petrel.ATProtocolDate(_petrelMacroValidatedVerbatim: "1970-01-01T01:00:00+01:00", timeIntervalSince1970: 0.0)
            let badMinusZero = #atDate("1970-01-01T00:00:00-00:00")
            let badDay = #atDate("2023-02-29T00:00:00Z")
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Invalid datetime: \"-00:00\" is not allowed; use \"Z\" or \"+00:00\"",
                    line: 4,
                    column: 28
                ),
                DiagnosticSpec(
                    message: "Invalid datetime: day is not valid for the month",
                    line: 5,
                    column: 22
                ),
            ],
            macros: testMacros
        )
    }

    // MARK: - #languageTag

    func testLanguageTagExpansionsAndDiagnostics() {
        assertMacroExpansion(
            """
            let simple = #languageTag("en")
            let full = #languageTag("hy-Latn-IT-arevela")
            let grandfathered = #languageTag("i-klingon")
            let priv = #languageTag("x-private")
            let upperPrimary = #languageTag("JA")
            let dupVariant = #languageTag("de-CH-1996-1996")
            """,
            expandedSource: """
            let simple = Petrel.LanguageTag(_petrelMacroValidated: "en", language: "en")
            let full = Petrel.LanguageTag(_petrelMacroValidated: "hy-Latn-IT-arevela", language: "hy", script: "Latn", region: "IT", variants: ["arevela"])
            let grandfathered = Petrel.LanguageTag(_petrelMacroValidated: "i-klingon", isGrandfathered: true)
            let priv = Petrel.LanguageTag(_petrelMacroValidated: "x-private", privateUse: "x-private")
            let upperPrimary = #languageTag("JA")
            let dupVariant = #languageTag("de-CH-1996-1996")
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Invalid language tag: primary language subtag must be two or three lowercase letters",
                    line: 5,
                    column: 33
                ),
                DiagnosticSpec(
                    message: "Invalid language tag: a variant subtag is repeated",
                    line: 6,
                    column: 31
                ),
            ],
            macros: testMacros
        )
    }

    // MARK: - #scope & #scopeSet

    func testScopeExpansionsAndDiagnostics() {
        assertMacroExpansion(
            """
            let base = #scope("atproto")
            let repo = #scope("repo:app.bsky.feed.post")
            let rpc = #scope("rpc:app.bsky.feed.getFeed?aud=*")
            let bad = #scope("rpc:*?aud=*")
            let unknown = #scope("unknown:foo")
            """,
            expandedSource: """
            let base = Petrel.ATProtoScope.atproto
            let repo = Petrel.ATProtoScope.repo(Petrel.RepoPermission(_petrelMacroValidatedCollection: [.nsid("app.bsky.feed.post")], action: [.create, .update, .delete], parameters: Petrel.ScopeParameterValues(_petrelMacroEntries: [("action", ["create", "update", "delete"], .defaulted), ("collection", ["app.bsky.feed.post"], .stated)])))
            let rpc = Petrel.ATProtoScope.rpc(Petrel.RpcPermission(_petrelMacroValidatedAud: .any, lxm: [.nsid("app.bsky.feed.getFeed")], parameters: Petrel.ScopeParameterValues(_petrelMacroEntries: [("aud", ["*"], .stated), ("lxm", ["app.bsky.feed.getFeed"], .stated)])))
            let bad = #scope("rpc:*?aud=*")
            let unknown = #scope("unknown:foo")
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Invalid OAuth scope: forbidden parameter combination for \"rpc\": aud=* and lxm=* together",
                    line: 4,
                    column: 18
                ),
                DiagnosticSpec(
                    message: "Invalid OAuth scope: unknown scope prefix",
                    line: 5,
                    column: 22
                ),
            ],
            macros: testMacros
        )
    }

    func testScopeSetExpansionsAndDiagnostics() {
        assertMacroExpansion(
            """
            let ok = #scopeSet("atproto transition:generic")
            let bad = #scopeSet("atproto nope:bad")
            """,
            expandedSource: """
            let ok = Petrel.ATProtoScopeSet(_petrelMacroValidatedRawScopes: ["atproto", "transition:generic"], grants: [Petrel.ATProtoScope.atproto, Petrel.ATProtoScope.transitionGeneric])
            let bad = #scopeSet("atproto nope:bad")
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Invalid OAuth scope \"nope:bad\": unknown scope prefix",
                    line: 2,
                    column: 21
                ),
            ],
            macros: testMacros
        )
    }

    // MARK: - #serviceRef

    func testServiceRefExpansionsAndDiagnostics() {
        assertMacroExpansion(
            """
            let appView = #serviceRef("did:web:api.bsky.app#bsky_appview")
            let bare = #serviceRef("did:web:api.bsky.app")
            let key = #serviceRef("did:key:zQ3shokFTS3brHcDQrn82RUDfCZESWL1ZdCEJwekUDPQiYBme#atproto")
            let badPLC = #serviceRef("did:plc:short#svc")
            let badFrag = #serviceRef("did:web:api.bsky.app#")
            let badKey = #serviceRef("did:key:z6MkiTBz1yXLP7QKgQDeq5DgxdBdXKvg8u3Yu1B7S5K6M2HTh#atproto")
            """,
            expandedSource: """
            let appView = Petrel.ATProtoServiceReference(_petrelMacroValidatedDID: "did:web:api.bsky.app", serviceID: "bsky_appview")
            let bare = Petrel.ATProtoServiceReference(_petrelMacroValidatedDID: "did:web:api.bsky.app", serviceID: nil)
            let key = Petrel.ATProtoServiceReference(_petrelMacroValidatedDID: "did:key:zQ3shokFTS3brHcDQrn82RUDfCZESWL1ZdCEJwekUDPQiYBme", serviceID: "atproto")
            let badPLC = #serviceRef("did:plc:short#svc")
            let badFrag = #serviceRef("did:web:api.bsky.app#")
            let badKey = #serviceRef("did:key:z6MkiTBz1yXLP7QKgQDeq5DgxdBdXKvg8u3Yu1B7S5K6M2HTh#atproto")
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Invalid service reference: did:plc identifier must be 24 base32 characters (a-z, 2-7)",
                    line: 4,
                    column: 26
                ),
                DiagnosticSpec(
                    message: "Invalid service reference: service identifier after \"#\" is empty",
                    line: 5,
                    column: 27
                ),
                DiagnosticSpec(
                    message: "Invalid service reference: did:key identifier is not a valid P-256 or secp256k1 multikey",
                    line: 6,
                    column: 26
                ),
            ],
            macros: testMacros
        )
    }

    // MARK: - #url

    func testURLExpansionsAndDiagnostics() {
        assertMacroExpansion(
            """
            let a = #url("https://video.bsky.app")
            let b = #url("blue.catbird://oauth/callback")
            let c = #url("mailto:user@example.com")
            let noScheme = #url("example.com")
            let spaces = #url("https://example.com/hello world")
            let noHost = #url("https:///path")
            let empty = #url("")
            let interp = #url("https://\\(host)")
            """,
            expandedSource: """
            let a = Petrel._petrelMacroValidatedURL("https://video.bsky.app")
            let b = Petrel._petrelMacroValidatedURL("blue.catbird://oauth/callback")
            let c = Petrel._petrelMacroValidatedURL("mailto:user@example.com")
            let noScheme = #url("example.com")
            let spaces = #url("https://example.com/hello world")
            let noHost = #url("https:///path")
            let empty = #url("")
            let interp = #url("https://\\(host)")
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid URL: has no scheme", line: 4, column: 21),
                DiagnosticSpec(message: "Invalid URL: contains whitespace or a control character", line: 5, column: 19),
                DiagnosticSpec(message: "Invalid URL: URL with \"https\" scheme must include a host", line: 6, column: 19),
                DiagnosticSpec(message: "Invalid URL: is empty", line: 7, column: 18),
                DiagnosticSpec(message: "#url requires a static string literal without interpolation", line: 8, column: 19),
            ],
            macros: testMacros
        )
    }

    func testAdditionalEdgeCaseExpansionsAndDiagnostics() {
        assertMacroExpansion(
            """
            let escaped = #uri(#"https://example.com/a"b\\c"#)
            let badPort = #url("https://example.com:99999")
            let badIPv6 = #url("https://[::1")
            let missingArg = #did()
            let extraArgs = #nsid("app.bsky.feed.post", "extra")
            """,
            expandedSource: """
            let escaped = Petrel.URI(_petrelMacroValidated: "https://example.com/a\\"b\\\\c")
            let badPort = #url("https://example.com:99999")
            let badIPv6 = #url("https://[::1")
            let missingArg = #did()
            let extraArgs = #nsid("app.bsky.feed.post", "extra")
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid URL: port 99999 is out of range (1...65535)", line: 2, column: 20),
                DiagnosticSpec(message: "Invalid URL: is not a valid URL", line: 3, column: 20),
                DiagnosticSpec(message: "#did requires a single static string literal argument", line: 4, column: 18),
                DiagnosticSpec(message: "#nsid requires a single static string literal argument", line: 5, column: 17),
            ],
            macros: testMacros
        )
    }
}
