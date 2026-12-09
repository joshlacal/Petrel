// Intentionally imports ONLY `Petrel` and `Testing` — no `Foundation`,
// no `PetrelCrypto`, no `PetrelOAuthScopes`, no `@testable`, no `@_spi` —
// to prove every literal macro expands cleanly for external consumers.

import Petrel
import Testing

@Suite("External consumer literal macro compilation (import Petrel only)")
struct ExternalConsumerMacroCompilationTests {
    @Test("all 16 literal macros compile and evaluate with only `import Petrel`")
    func allSixteenMacrosCompileWithOnlyImportPetrel() {
        let did = #did("did:plc:ewvi7nxzyoun6zhxrhs64oiz")
        let handle = #handle("Alice.Bsky.Social")
        let id = #atIdentifier("did:web:api.bsky.app")
        let nsid = #nsid("app.bsky.feed.post")
        let rkey = #rkey("self")
        let tid = #tid("3jzfcijpj2z2a")
        let atURI = #atURI("at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3jzfcijpj2z2a")
        let space = #spaceRef("at:space/did:plc:asdf123/com.example.group/default")
        let uri = #uri("https://example.com/path?q=1#top")
        let cid = #cid("bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku")
        let date = #atDate("2024-06-15T12:30:45.123Z")
        let lang = #languageTag("hy-Latn-IT-arevela")
        let scope = #scope("repo:app.bsky.feed.post?action=create")
        let scopeSet = #scopeSet("atproto transition:generic")
        let service = #serviceRef("did:web:api.bsky.app#bsky_appview")
        let url = #url("https://video.bsky.app")

        #expect(did.didString() == "did:plc:ewvi7nxzyoun6zhxrhs64oiz")
        #expect(handle.value == "alice.bsky.social")
        #expect(handle.wireValue == "Alice.Bsky.Social")
        #expect(id.wireValue == "did:web:api.bsky.app")
        #expect(nsid.authority == "app.bsky.feed")
        #expect(nsid.name == "post")
        #expect(rkey.value == "self")
        #expect(tid.toString() == "3jzfcijpj2z2a")
        #expect(atURI.collection == "app.bsky.feed.post")
        #expect(space.skey == "default")
        #expect(uri.isValid())
        #expect(cid.string == "bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku")
        #expect(date.iso8601String == "2024-06-15T12:30:45.123Z")
        #expect(lang.variants == ["arevela"])
        #expect(scope.scopeString == "repo:app.bsky.feed.post?action=create")
        #expect(scopeSet.hasBaseATProtocolScope && scopeSet.hasTransitionGeneric)
        #expect(service.description == "did:web:api.bsky.app#bsky_appview")
        #expect(url.absoluteString == "https://video.bsky.app")
    }
}
