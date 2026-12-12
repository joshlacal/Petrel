import Foundation
import Petrel
import Testing

@Suite("Runtime parity of compile-time literal macros")
struct RuntimeLiteralMacroTests {
    @Test("#did matches runtime DID(didString:) across plc, web, and multi-colon DIDs")
    func didParity() throws {
        let pairs: [(DID, String)] = [
            (#did("did:plc:ewvi7nxzyoun6zhxrhs64oiz"), "did:plc:ewvi7nxzyoun6zhxrhs64oiz"),
            (#did("did:web:api.bsky.app"), "did:web:api.bsky.app"),
            (#did("did:example:a:b:c"), "did:example:a:b:c"),
            (#did("did:web:localhost%3A3000"), "did:web:localhost%3A3000"),
        ]
        for (macroValue, raw) in pairs {
            let runtime = try DID(didString: raw)
            #expect(macroValue == runtime)
            #expect(macroValue.hashValue == runtime.hashValue)
            #expect(macroValue.didString() == runtime.didString())
            #expect(macroValue.method == runtime.method)
            #expect(macroValue.authority == runtime.authority)
            #expect(macroValue.segments == runtime.segments)
            #expect(macroValue.atprotoMethod == runtime.atprotoMethod)
            #expect(try JSONEncoder().encode(macroValue) == JSONEncoder().encode(runtime))
        }
    }

    @Test("#handle matches runtime Handle(handleString:) for lowercase and mixed-case handles")
    func handleParity() throws {
        let pairs: [(Handle, String)] = [
            (#handle("alice.bsky.social"), "alice.bsky.social"),
            (#handle("Alice.Bsky.Social"), "Alice.Bsky.Social"),
            (#handle("handle.invalid"), "handle.invalid"),
        ]
        for (macroValue, raw) in pairs {
            let runtime = try Handle(handleString: raw)
            #expect(macroValue == runtime)
            #expect(macroValue.hashValue == runtime.hashValue)
            #expect(macroValue.value == runtime.value)
            #expect(macroValue.wireValue == runtime.wireValue)
            #expect(macroValue.description == runtime.description)
            #expect(try JSONEncoder().encode(macroValue) == JSONEncoder().encode(runtime))
        }
    }

    @Test("#atIdentifier matches runtime ATIdentifier(string:) for DIDs and handles")
    func atIdentifierParity() throws {
        let pairs: [(ATIdentifier, String)] = [
            (#atIdentifier("did:plc:ewvi7nxzyoun6zhxrhs64oiz"), "did:plc:ewvi7nxzyoun6zhxrhs64oiz"),
            (#atIdentifier("atproto.com"), "atproto.com"),
            (#atIdentifier("AtProto.COM"), "AtProto.COM"),
        ]
        for (macroValue, raw) in pairs {
            let runtime = try ATIdentifier(string: raw)
            #expect(macroValue == runtime)
            #expect(macroValue.hashValue == runtime.hashValue)
            #expect(macroValue.wireValue == runtime.wireValue)
            #expect(macroValue.stringValue() == runtime.stringValue())
            #expect(try JSONEncoder().encode(macroValue) == JSONEncoder().encode(runtime))
        }
    }

    @Test("#nsid, #rkey, #tid match runtime initializers")
    func nsidRkeyTIDParity() throws {
        let nsidMacro = #nsid("com.Example.feed.post")
        let nsidRuntime = try NSID(nsidString: "com.Example.feed.post")
        #expect(nsidMacro == nsidRuntime)
        #expect(nsidMacro.authority == nsidRuntime.authority)
        #expect(nsidMacro.name == nsidRuntime.name)
        #expect(nsidMacro.normalized == nsidRuntime.normalized)

        let rkeyMacro = #rkey("rkey:~._-")
        let rkeyRuntime = try RecordKey(keyString: "rkey:~._-")
        #expect(rkeyMacro == rkeyRuntime)
        #expect(rkeyMacro.value == rkeyRuntime.value)

        let tidPairs: [(TID, String)] = [
            (#tid("3jzfcijpj2z2a"), "3jzfcijpj2z2a"),
            (#tid("2222222222222"), "2222222222222"),
            (#tid("b777777777777"), "b777777777777"),
        ]
        for (macroValue, raw) in tidPairs {
            let runtime = try TID(tidString: raw)
            #expect(macroValue == runtime)
            #expect(macroValue.hashValue == runtime.hashValue)
            #expect(macroValue.timestampMicros == runtime.timestampMicros)
            #expect(macroValue.clockID == runtime.clockID)
            #expect(macroValue.hasHighBitSet == runtime.hasHighBitSet)
            #expect(macroValue.toString() == runtime.toString())
        }
    }

    @Test("#atURI and #spaceRef match runtime initializers for public and space forms")
    func atURIAndSpaceRefParity() throws {
        let uris: [(ATProtocolURI, String)] = [
            (#atURI("at://did:plc:ewvi7nxzyoun6zhxrhs64oiz"), "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz"),
            (#atURI("at://Alice.Bsky.Social"), "at://Alice.Bsky.Social"),
            (#atURI("at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post"), "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post"),
            (#atURI("at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3jzfcijpj2z2a"), "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3jzfcijpj2z2a"),
            (#atURI("at:space/did:plc:asdf123/com.example.group/default"), "at:space/did:plc:asdf123/com.example.group/default"),
            (#atURI("at:space/did:plc:asdf123/com.example.group/default/did:plc:user1/com.atproto.feed.post/abc123"), "at:space/did:plc:asdf123/com.example.group/default/did:plc:user1/com.atproto.feed.post/abc123"),
        ]
        for (macroValue, raw) in uris {
            let runtime = try ATProtocolURI(uriString: raw)
            #expect(macroValue == runtime)
            #expect(macroValue.uriString() == runtime.uriString())
            #expect(macroValue.authority == runtime.authority)
            #expect(macroValue.authorityIdentifier == runtime.authorityIdentifier)
            #expect(macroValue.collection == runtime.collection)
            #expect(macroValue.recordKey == runtime.recordKey)
            #expect(macroValue.isSpace == runtime.isSpace)
            #expect(macroValue.spaceDID == runtime.spaceDID)
            #expect(macroValue.spaceType == runtime.spaceType)
            #expect(macroValue.skey == runtime.skey)
            #expect(macroValue.authorDID == runtime.authorDID)
            #expect(macroValue.spaceRef == runtime.spaceRef)
            #expect(macroValue.normalized() == runtime.normalized())
        }

        let spaceMacro = #spaceRef("at:space/did:plc:asdf123/com.example.group/default")
        let spaceRuntime = try SpaceRef(uriString: "at:space/did:plc:asdf123/com.example.group/default")
        #expect(spaceMacro == spaceRuntime)
        #expect(spaceMacro.spaceDID == spaceRuntime.spaceDID)
        #expect(spaceMacro.spaceType == spaceRuntime.spaceType)
        #expect(spaceMacro.skey == spaceRuntime.skey)
    }

    @Test("#uri and #cid match runtime initializers including escaping and Unicode")
    func uriAndCIDParity() throws {
        let uriPairs: [(URI, String)] = [
            (#uri("https://example.com/path?q=1#top"), "https://example.com/path?q=1#top"),
            (#uri("https://example.com/日本語"), "https://example.com/日本語"),
            (#uri(#"https://example.com/a"b\c"#), #"https://example.com/a"b\c"#),
            (#uri("did:plc:ewvi7nxzyoun6zhxrhs64oiz"), "did:plc:ewvi7nxzyoun6zhxrhs64oiz"),
        ]
        for (macroValue, raw) in uriPairs {
            let runtime = try URI(validating: raw)
            #expect(macroValue == runtime)
            #expect(macroValue.isValid())
            #expect(macroValue.uriString() == runtime.uriString())
            #expect(macroValue.scheme == runtime.scheme)
            #expect(macroValue.authority == runtime.authority)
            #expect(try JSONEncoder().encode(macroValue) == JSONEncoder().encode(runtime))
        }

        let cidMacro = #cid("bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku")
        let cidRuntime = try CIDString(cidString: "bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku")
        #expect(cidMacro == cidRuntime)
        #expect(cidMacro.string == cidRuntime.string)
    }

    @Test("#atDate matches runtime ATProtocolDate bit-for-bit across all storage variants")
    func atDateParity() throws {
        let pairs: [(ATProtocolDate, String)] = [
            (#atDate("2024-06-15T12:30:45.123Z"), "2024-06-15T12:30:45.123Z"),
            (#atDate("2024-06-15T12:30:45Z"), "2024-06-15T12:30:45Z"),
            (#atDate("1985-04-12T23:20:50.123456Z"), "1985-04-12T23:20:50.123456Z"),
            (#atDate("1985-04-12T19:20:50.52-04:00"), "1985-04-12T19:20:50.52-04:00"),
            (#atDate("0000-01-01T00:00:00Z"), "0000-01-01T00:00:00Z"),
            (#atDate("9999-12-31T23:59:59.999Z"), "9999-12-31T23:59:59.999Z"),
        ]
        for (macroValue, raw) in pairs {
            let runtime = try ATProtocolDate(datetimeString: raw)
            #expect(macroValue == runtime)
            #expect(macroValue.date.timeIntervalSince1970.bitPattern == runtime.date.timeIntervalSince1970.bitPattern)
            #expect(macroValue.iso8601String == runtime.iso8601String)
            #expect(macroValue.isRepresentable == runtime.isRepresentable)
            #expect(try JSONEncoder().encode(macroValue) == JSONEncoder().encode(runtime))
        }
    }

    @Test("#languageTag matches runtime LanguageTag across all subtag structures")
    func languageTagParity() throws {
        let pairs: [(LanguageTag, String)] = [
            (#languageTag("en"), "en"),
            (#languageTag("pt-BR"), "pt-BR"),
            (#languageTag("hy-Latn-IT-arevela"), "hy-Latn-IT-arevela"),
            (#languageTag("zh-cmn-Hans-CN-u-co-phonebk-x-private"), "zh-cmn-Hans-CN-u-co-phonebk-x-private"),
            (#languageTag("x-private"), "x-private"),
            (#languageTag("i-klingon"), "i-klingon"),
        ]
        for (macroValue, raw) in pairs {
            let runtime = try LanguageTag(raw)
            #expect(macroValue == runtime)
            #expect(macroValue.hashValue == runtime.hashValue)
            #expect(macroValue.rawValue == runtime.rawValue)
            #expect(macroValue.language == runtime.language)
            #expect(macroValue.extendedLanguages == runtime.extendedLanguages)
            #expect(macroValue.script == runtime.script)
            #expect(macroValue.region == runtime.region)
            #expect(macroValue.variants == runtime.variants)
            #expect(macroValue.extensions == runtime.extensions)
            #expect(macroValue.privateUse == runtime.privateUse)
            #expect(macroValue.isGrandfathered == runtime.isGrandfathered)
        }
    }

    @Test("#scope and #scopeSet match runtime OAuth scope parsing including provenance")
    func scopeAndScopeSetParity() throws {
        let scopes: [(ATProtoScope, String)] = [
            (#scope("atproto"), "atproto"),
            (#scope("transition:email"), "transition:email"),
            (#scope("transition:generic"), "transition:generic"),
            (#scope("transition:chat.bsky"), "transition:chat.bsky"),
            (#scope("repo:app.bsky.feed.post"), "repo:app.bsky.feed.post"),
            (#scope("repo:app.bsky.feed.post?action=create&action=delete"), "repo:app.bsky.feed.post?action=create&action=delete"),
            (#scope("repo:*"), "repo:*"),
            (#scope("rpc:app.bsky.feed.getFeed?aud=*"), "rpc:app.bsky.feed.getFeed?aud=*"),
            (#scope("rpc:*?aud=did:web:api.bsky.app%23bsky_appview"), "rpc:*?aud=did:web:api.bsky.app%23bsky_appview"),
            (#scope("blob:IMAGE/PNG"), "blob:IMAGE/PNG"),
            (#scope("blob?accept=image/*&accept=video/mp4"), "blob?accept=image/*&accept=video/mp4"),
            (#scope("account:email"), "account:email"),
            (#scope("account:repo?action=manage"), "account:repo?action=manage"),
            (#scope("identity:handle"), "identity:handle"),
            (#scope("identity:*"), "identity:*"),
            (#scope("include:com.example.authBasic"), "include:com.example.authBasic"),
            (#scope("include:com.example.authBasic?aud=did:web:api.example.com%23svc"), "include:com.example.authBasic?aud=did:web:api.example.com%23svc"),
        ]
        for (macroValue, raw) in scopes {
            let runtime = try ATProtoScope.parse(raw)
            #expect(macroValue == runtime)
            #expect(macroValue.hashValue == runtime.hashValue)
            #expect(try macroValue.canonicalScopeString() == runtime.canonicalScopeString())
            #expect(macroValue.scopeString == runtime.scopeString)
        }

        // Verify defaulted vs stated provenance is preserved accurately.
        if case let .repo(defaultedRepo) = #scope("repo:app.bsky.feed.post"),
           case let .repo(statedRepo) = #scope("repo:app.bsky.feed.post?action=create&action=update&action=delete")
        {
            #expect(!defaultedRepo.scopeParameters.wasStated("action"))
            #expect(statedRepo.scopeParameters.wasStated("action"))
        } else {
            Issue.record("Expected .repo scopes")
        }

        let setPairs: [(ATProtoScopeSet, String)] = [
            (#scopeSet(""), ""),
            (#scopeSet("atproto transition:generic"), "atproto transition:generic"),
            (#scopeSet("atproto repo:app.bsky.feed.post?action=create blob:image/* account:email"), "atproto repo:app.bsky.feed.post?action=create blob:image/* account:email"),
            (#scopeSet("atproto atproto transition:email"), "atproto atproto transition:email"),
        ]
        for (macroValue, raw) in setPairs {
            let runtime = try ATProtoScopeSet(strict: raw)
            #expect(macroValue == runtime)
            #expect(macroValue.rawScopes == runtime.rawScopes)
            #expect(macroValue.scopes == runtime.scopes)
            #expect(macroValue.rejected.isEmpty)
            #expect(macroValue.scopeString == runtime.scopeString)
            #expect(macroValue.normalizedScopeString == runtime.normalizedScopeString)
        }
    }

    @Test("#serviceRef and #url match runtime initializers and adopted Petrel constants")
    func serviceRefURLAndAdoptedConstants() throws {
        let refs: [(ATProtoServiceReference, String)] = [
            (#serviceRef("did:web:api.bsky.app#bsky_appview"), "did:web:api.bsky.app#bsky_appview"),
            (#serviceRef("did:plc:ar7c4by46qjdydhdevvrndac#atproto_labeler"), "did:plc:ar7c4by46qjdydhdevvrndac#atproto_labeler"),
            (#serviceRef("did:web:api.bsky.app"), "did:web:api.bsky.app"),
            (#serviceRef("did:web:localhost%3A3000#svc"), "did:web:localhost%3A3000#svc"),
            (#serviceRef("did:key:zDnaejgmAHMLkBPMBWnkBxyGxpXx8LgE4WJAYDhwZzyoRAddF#atproto"), "did:key:zDnaejgmAHMLkBPMBWnkBxyGxpXx8LgE4WJAYDhwZzyoRAddF#atproto"),
        ]
        for (macroValue, raw) in refs {
            let runtime = try ATProtoServiceReference(raw)
            #expect(macroValue == runtime)
            #expect(macroValue.did == runtime.did)
            #expect(macroValue.serviceID == runtime.serviceID)
            #expect(macroValue.description == runtime.description)
        }

        let u = #url("https://video.bsky.app")
        #expect(u == URL(string: "https://video.bsky.app")!)
        #expect(BskyAgent.bskyLabelerDID == (try DID(didString: "did:plc:ar7c4by46qjdydhdevvrndac")))
        #expect(ServiceProxy.bskyChat.headerValue == "did:web:api.bsky.chat#bsky_chat")
        #expect(ServiceProxy.bskyAppView.headerValue == "did:web:api.bsky.app#bsky_appview")
        #expect(BskyAgent.videoServiceURL == URL(string: "https://video.bsky.app")!)
        #expect(IdentityResolver.Options.defaultPLCDirectoryURL == URL(string: "https://plc.directory")!)
    }
}
