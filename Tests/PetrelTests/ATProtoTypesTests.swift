import Foundation
@testable import Petrel
import Testing

@Suite("ATProto Types Tests")
struct ATProtoTypesTests {
    @Suite("DID Tests")
    struct DIDTests {
        @Test("Valid DID creation")
        func validDIDCreation() throws {
            #expect(try DID(didString: "did:plc:abcd1234").description == "did:plc:abcd1234")
            #expect(try DID(didString: "did:web:example.com").description == "did:web:example.com")
            let keyDID = try DID(didString: "did:key:z6MkhaXgBZDvotDkL5257faiztiGiC2QtKLGpbnnEGta2doK")
            #expect(!keyDID.description.isEmpty)
        }

        @Test("Invalid DID creation")
        func invalidDIDCreation() {
            #expect(throws: (any Error).self) {
                try DID(didString: "")
            }
            #expect(throws: (any Error).self) {
                try DID(didString: "invalid")
            }
            #expect(throws: (any Error).self) {
                try DID(didString: "did:")
            }
            #expect(throws: (any Error).self) {
                try DID(didString: "di:plc:test")
            }
            #expect(throws: (any Error).self) {
                try DID(didString: "did::test")
            }
        }

        @Test("DID bounds checking")
        func dIDBoundsChecking() {
            #expect(throws: (any Error).self) {
                try DID(didString: "did") // Too short for dropFirst(4)
            }
            #expect(throws: (any Error).self) {
                try DID(didString: "di")
            }
            #expect(throws: (any Error).self) {
                try DID(didString: "d")
            }
        }
    }

    @Suite("ATProtocolURI Tests")
    struct ATProtocolURITests {
        @Test("Valid URI creation")
        func validURICreation() throws {
            let uri = try ATProtocolURI(uriString: "at://did:plc:test12345/app.bsky.feed.post/abc123")
            #expect(uri.authority == "did:plc:test12345")
            #expect(uri.collection == "app.bsky.feed.post")
            #expect(uri.recordKey == "abc123")

            let handleURI = try ATProtocolURI(uriString: "at://alice.bsky.social/app.bsky.feed.post/abc123")
            #expect(handleURI.authority == "alice.bsky.social")
            #expect(handleURI.collection == "app.bsky.feed.post")
            #expect(handleURI.recordKey == "abc123")

            let localURI = try ATProtocolURI(uriString: "at://laptop.local/app.bsky.feed.post/abc123")
            #expect(localURI.authority == "laptop.local")
            #expect(localURI.collection == "app.bsky.feed.post")
            #expect(localURI.recordKey == "abc123")

            let testURI = try ATProtocolURI(uriString: "at://john.test/app.bsky.feed.post/abc123")
            #expect(testURI.authority == "john.test")
            #expect(testURI.collection == "app.bsky.feed.post")
            #expect(testURI.recordKey == "abc123")
        }

        @Test("URI without rkey")
        func uRIWithoutRkey() throws {
            let uri = try ATProtocolURI(uriString: "at://did:plc:test12345/app.bsky.feed.post")
            #expect(uri.authority == "did:plc:test12345")
            #expect(uri.collection == "app.bsky.feed.post")
            #expect(uri.recordKey == nil)
        }

        @Test("Invalid URI creation")
        func invalidURICreation() {
            #expect(throws: (any Error).self) {
                try ATProtocolURI(uriString: "")
            }
            #expect(throws: (any Error).self) {
                try ATProtocolURI(uriString: "invalid")
            }
            #expect(throws: (any Error).self) {
                try ATProtocolURI(uriString: "at://") // Too short
            }
            #expect(throws: (any Error).self) {
                try ATProtocolURI(uriString: "at://not_a_valid_authority/app.bsky.feed.post/abc123")
            }
            #expect(throws: (any Error).self) {
                try ATProtocolURI(uriString: "at://did:plc:test12345/invalidcollection/abc123")
            }
            #expect(throws: (any Error).self) {
                try ATProtocolURI(uriString: "at://did:plc:test12345/app.bsky.feed.post/.")
            }
            #expect(throws: (any Error).self) {
                try ATProtocolURI(uriString: "at://did:plc:test12345/app.bsky.feed.post/..")
            }
            #expect(throws: (any Error).self) {
                try ATProtocolURI(uriString: "at://did:plc:test12345/app.bsky.feed.post/abc/extra/segment")
            }
        }

        @Test("URI bounds checking")
        func uRIBoundsChecking() {
            #expect(throws: (any Error).self) {
                try ATProtocolURI(uriString: "at://") // Too short for dropFirst(5)
            }
            #expect(throws: (any Error).self) {
                try ATProtocolURI(uriString: "at:/") // Too short
            }
        }
    }

    @Suite("Handle Tests")
    struct HandleTests {
        @Test("Valid handle creation and lowercasing")
        func validHandleCreation() throws {
            let handle1 = try Handle(handleString: "Alice.Bsky.Social")
            #expect(handle1.value == "alice.bsky.social")
            #expect(handle1.description == "alice.bsky.social")

            let handle2 = try Handle(handleString: "test.example-domain.com")
            #expect(handle2.value == "test.example-domain.com")
            #expect(handle2.description == "test.example-domain.com")

            // Handles with special/dev TLDs are syntactically valid per upstream @atproto/syntax
            let testHandles = [
                "john.test",
                "laptop.local",
                "service.arpa",
                "hidden.onion",
                "node.internal",
                "host.localhost",
                "sample.invalid",
                "demo.example",
                "peer.alt",
            ]
            for handleString in testHandles {
                let handle = try Handle(handleString: handleString)
                #expect(handle.value == handleString.lowercased())
            }
        }

        @Test("Invalid handle syntax creation")
        func invalidHandleCreation() {
            #expect(throws: (any Error).self) {
                try Handle(handleString: "")
            }
            #expect(throws: (any Error).self) {
                try Handle(handleString: ".invalid")
            }
            #expect(throws: (any Error).self) {
                try Handle(handleString: "invalid.")
            }
            #expect(throws: (any Error).self) {
                try Handle(handleString: "no-dots")
            }
            #expect(throws: (any Error).self) {
                try Handle(handleString: "has spaces.com")
            }
            #expect(throws: (any Error).self) {
                try Handle(handleString: "john-.com")
            }
            #expect(throws: (any Error).self) {
                try Handle(handleString: "-john.com")
            }
            #expect(throws: (any Error).self) {
                try Handle(handleString: "john..com")
            }
            #expect(throws: (any Error).self) {
                try Handle(handleString: "john.0")
            }
            #expect(throws: (any Error).self) {
                try Handle(handleString: "127.0.0.1")
            }
        }

        @Test("Registration-time TLD policy checks")
        func registrationTimeTLDChecks() throws {
            // Disallowed TLD set must match upstream @atproto/syntax exactly (8 entries, .test excluded)
            let expectedDisallowed: Set<String> = [
                ".alt", ".arpa", ".example", ".internal", ".invalid", ".local", ".localhost", ".onion",
            ]
            #expect(Handle.disallowedTLDs == expectedDisallowed)
            #expect(!Handle.disallowedTLDs.contains(".test"))

            // isValidTLD and isValidTld checks
            #expect(Handle.isValidTLD("onion"))
            #expect(!Handle.isValidTLD(".onion"))
            #expect(Handle.isValidTLD("local"))
            #expect(!Handle.isValidTLD(".local"))
            #expect(Handle.isValidTld("arpa"))
            #expect(!Handle.isValidTld(".arpa"))
            #expect(Handle.isValidTLD("test"))
            #expect(Handle.isValidTLD(".test"))
            #expect(Handle.isValidTLD("com"))
            #expect(Handle.isValidTLD(".social"))
            #expect(Handle.isValidTld("app"))
            // isValidTLD and isValidTld with full handle string
            #expect(!Handle.isValidTld("alice.onion"))
            #expect(!Handle.isValidTLD("alice.onion"))
            #expect(!Handle.isValidTld("friend.expyuzz4wqqyqhjn.onion"))
            #expect(!Handle.isValidTld("laptop.local"))
            #expect(Handle.isValidTld("SRI-NIC.ARPA"))
            #expect(Handle.isValidTld("alice.bsky.social"))
            #expect(Handle.isValidTld("john.test"))
            #expect(Handle.isValidTld("jan.test"))

            // Instance hasDisallowedTLD checks
            let onionHandle = try Handle(handleString: "hidden.onion")
            #expect(onionHandle.hasDisallowedTLD)
            #expect(onionHandle.hasDisallowedTld)

            let localHandle = try Handle(handleString: "laptop.local")
            #expect(localHandle.hasDisallowedTLD)

            let testHandle = try Handle(handleString: "john.test")
            #expect(!testHandle.hasDisallowedTLD)
            #expect(!testHandle.hasDisallowedTld)

            let normalHandle = try Handle(handleString: "alice.bsky.social")
            #expect(!normalHandle.hasDisallowedTLD)
            #expect(!normalHandle.hasDisallowedTld)
        }

        @Test("Handle length limits")
        func handleLengthLimits() {
            let longHandle = String(repeating: "a", count: 254) + ".com"
            #expect(throws: (any Error).self) {
                try Handle(handleString: longHandle)
            }

            // Individual DNS labels are limited to 63 characters; build a long-but-valid handle
            let validLengthHandle = (0 ..< 4).map { _ in String(repeating: "a", count: 60) }.joined(separator: ".") + ".com"
            #expect(throws: Never.self) {
                try Handle(handleString: validLengthHandle)
            }
        }
    }

    @Suite("NSID Tests")
    struct NSIDTests {
        @Test("Valid NSID creation")
        func validNSIDCreation() throws {
            #expect(try NSID(nsidString: "app.bsky.feed.post").description == "app.bsky.feed.post")
            #expect(try NSID(nsidString: "com.example.test").description == "com.example.test")
        }

        @Test("Invalid NSID creation")
        func invalidNSIDCreation() {
            #expect(throws: (any Error).self) {
                try NSID(nsidString: "")
            }
            #expect(throws: (any Error).self) {
                try NSID(nsidString: "invalid")
            }
            #expect(throws: (any Error).self) {
                try NSID(nsidString: "app.bsky.")
            }
            #expect(throws: (any Error).self) {
                try NSID(nsidString: ".invalid")
            }
        }

        @Test("NSID length limits")
        func nSIDLengthLimits() {
            let longNSID = String(repeating: "a", count: 585)
            #expect(throws: (any Error).self) {
                try NSID(nsidString: longNSID)
            }

            // NSID segments are limited to 63 characters; build a long-but-valid NSID
            let validLengthNSID = "app.bsky." + String(repeating: "a", count: 63)
            #expect(throws: Never.self) {
                try NSID(nsidString: validLengthNSID)
            }
        }
    }

    @Suite("RecordKey Tests")
    struct RecordKeyTests {
        @Test("Valid RecordKey creation")
        func validRecordKeyCreation() throws {
            #expect(try RecordKey(keyString: "abc123").description == "abc123")
            #expect(try RecordKey(keyString: "test-key_123").description == "test-key_123")
            #expect(try RecordKey(keyString: "2024-01-01").description == "2024-01-01")
        }

        @Test("Invalid RecordKey creation")
        func invalidRecordKeyCreation() {
            #expect(throws: (any Error).self) {
                try RecordKey(keyString: "")
            }
            #expect(throws: (any Error).self) {
                try RecordKey(keyString: ".")
            }
            #expect(throws: (any Error).self) {
                try RecordKey(keyString: "..")
            }
            #expect(throws: Never.self) {
                try RecordKey(keyString: "...")
            }
            #expect(throws: (any Error).self) {
                try RecordKey(keyString: "has spaces")
            }
            #expect(throws: (any Error).self) {
                try RecordKey(keyString: "has/slash")
            }
        }
        @Test("RecordKey length limits")
        func recordKeyLengthLimits() {
            let longKey = String(repeating: "a", count: 513)
            #expect(throws: (any Error).self) {
                try RecordKey(keyString: longKey)
            }

            let validLengthKey = String(repeating: "a", count: 512)
            #expect(throws: Never.self) {
                try RecordKey(keyString: validLengthKey)
            }
        }

        @Test("RecordKey accepts ordinary keys")
        func recordKeyOrdinaryKeys() {
            #expect(throws: Never.self) {
                try RecordKey(keyString: "valid123")
            }
            #expect(throws: Never.self) {
                try RecordKey(keyString: "test_key")
            }
            #expect(throws: Never.self) {
                try RecordKey(keyString: "2024-01-01")
            }
        }
    }

    @Suite("ATProtoLink Equality Tests")
    struct ATProtoLinkEqualityTests {
        @Test("ATProtoLink isEqual to ATProtocolCodable and ATProtocolValue")
        func linkIsEqualOverloads() throws {
            let link1 = try ATProtoLink(cidString: "bafyreidfayvfuwqa7qgahxgn2xrq2xrq2xrq2xrq2xrq2xrq2xrq2xrq2y")
            let link2 = try ATProtoLink(cidString: "bafyreidfayvfuwqa7qgahxgn2xrq2xrq2xrq2xrq2xrq2xrq2xrq2xrq2y")
            let link3 = try ATProtoLink(cidString: "bafkreibm6jg3ux5qumhcn2b3flc3avznodquxdakgg5eafxf72bonstpxm")

            let codableLink2: any ATProtocolCodable = link2
            let codableLink3: any ATProtocolCodable = link3
            let valueLink2: any ATProtocolValue = link2
            let valueLink3: any ATProtocolValue = link3

            #expect(link1.isEqual(to: codableLink2))
            #expect(!link1.isEqual(to: codableLink3))
            #expect(link1.isEqual(to: valueLink2))
            #expect(!link1.isEqual(to: valueLink3))
        }
    }

    @Suite("URI Tests")
    struct URITests {
        @Test("at:// URI with DID authority and collection/rkey round-trip")
        func atURIRoundTrip() throws {
            let atString = "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3kabc123"
            let uri = URI(uriString: atString)
            #expect(uri.scheme == "at")
            #expect(uri.authority == "did:plc:z72i7hdynmk6r22z27h6tvur")
            #expect(uri.path == "/app.bsky.feed.post/3kabc123")
            #expect(uri.isDID == false)
            #expect(uri.isValid())
            #expect(uri.uriString() == atString)
            #expect(uri.description == atString)

            // JSON round-trip
            let jsonData = try JSONEncoder().encode(uri)
            let decodedURI = try JSONDecoder().decode(URI.self, from: jsonData)
            #expect(decodedURI.scheme == "at")
            #expect(decodedURI.authority == "did:plc:z72i7hdynmk6r22z27h6tvur")
            #expect(decodedURI.path == "/app.bsky.feed.post/3kabc123")
            #expect(decodedURI.isValid())
            #expect(decodedURI.uriString() == atString)
            #expect(decodedURI == uri)
        }

        @Test("did: URI round-trip")
        func didURIRoundTrip() throws {
            let didString = "did:plc:z72i7hdynmk6r22z27h6tvur"
            let uri = URI(uriString: didString)
            #expect(uri.scheme == "did")
            #expect(uri.authority == "plc")
            #expect(uri.path == "z72i7hdynmk6r22z27h6tvur")
            #expect(uri.isDID == true)
            #expect(uri.isValid())
            #expect(uri.uriString() == didString)
            #expect(uri.description == didString)

            // JSON round-trip
            let jsonData = try JSONEncoder().encode(uri)
            let decodedURI = try JSONDecoder().decode(URI.self, from: jsonData)
            #expect(decodedURI.isDID == true)
            #expect(decodedURI.scheme == "did")
            #expect(decodedURI.authority == "plc")
            #expect(decodedURI.path == "z72i7hdynmk6r22z27h6tvur")
            #expect(decodedURI.isValid())
            #expect(decodedURI.uriString() == didString)
            #expect(decodedURI == uri)
        }

        @Test("https:// URI round-trip")
        func httpsURIRoundTrip() throws {
            let httpsString = "https://bsky.app/profile/alice.bsky.social/post/3kabc123"
            let uri = URI(uriString: httpsString)
            #expect(uri.scheme == "https")
            #expect(uri.authority == "bsky.app")
            #expect(uri.path == "/profile/alice.bsky.social/post/3kabc123")
            #expect(uri.isDID == false)
            #expect(uri.isValid())
            #expect(uri.uriString() == httpsString)
            #expect(uri.description == httpsString)

            // JSON round-trip
            let jsonData = try JSONEncoder().encode(uri)
            let decodedURI = try JSONDecoder().decode(URI.self, from: jsonData)
            #expect(decodedURI.scheme == "https")
            #expect(decodedURI.authority == "bsky.app")
            #expect(decodedURI.path == "/profile/alice.bsky.social/post/3kabc123")
            #expect(decodedURI.isValid())
            #expect(decodedURI.uriString() == httpsString)
            #expect(decodedURI == uri)
        }

        @Test("Label decoding and round-trip for label-style URIs")
        func labelURIRoundTrip() throws {
            let targetATURI = "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3kabc123"
            let labelJSON = """
            {
                "src": "did:plc:ar7c4by46qjdydhhy6tlvdgn",
                "uri": "\(targetATURI)",
                "val": "spam",
                "cts": "2024-01-01T00:00:00.000Z"
            }
            """
            let labelData = Data(labelJSON.utf8)
            let label = try JSONDecoder().decode(ComAtprotoLabelDefs.Label.self, from: labelData)
            #expect(label.uri.scheme == "at")
            #expect(label.uri.authority == "did:plc:z72i7hdynmk6r22z27h6tvur")
            #expect(label.uri.path == "/app.bsky.feed.post/3kabc123")
            #expect(label.uri.uriString() == targetATURI)
            #expect(label.uri.isValid())

            let reencodedData = try JSONEncoder().encode(label)
            let redecodedLabel = try JSONDecoder().decode(ComAtprotoLabelDefs.Label.self, from: reencodedData)
            #expect(redecodedLabel.uri.uriString() == targetATURI)
            #expect(redecodedLabel.uri == label.uri)

            // Label with DID URI
            let targetDIDURI = "did:plc:z72i7hdynmk6r22z27h6tvur"
            let didLabelJSON = """
            {
                "src": "did:plc:ar7c4by46qjdydhhy6tlvdgn",
                "uri": "\(targetDIDURI)",
                "val": "!hide",
                "cts": "2024-01-01T00:00:00.000Z"
            }
            """
            let didLabel = try JSONDecoder().decode(ComAtprotoLabelDefs.Label.self, from: Data(didLabelJSON.utf8))
            #expect(didLabel.uri.uriString() == targetDIDURI)
            #expect(didLabel.uri.isValid())
        }
    }

    @Suite("RecordKey.selfKey and generated typeNSID")
    struct StaticIdentifiersTests {
        @Test("RecordKey.selfKey matches parsed 'self' key")
        func recordKeySelfKey() throws {
            let parsed = try RecordKey(keyString: "self")
            #expect(RecordKey.selfKey == parsed)
            #expect(RecordKey.selfKey.value == "self")
            #expect(RecordKey.selfKey.description == "self")
            #expect(RecordKey.selfKey.asQueryItem(name: "rkey") == URLQueryItem(name: "rkey", value: "self"))
            #expect(try String(decoding: JSONEncoder().encode(RecordKey.selfKey), as: UTF8.self) == "\"self\"")
        }

        @Test("Generated lexicon structs expose pre-validated typeNSID matching typeIdentifier")
        func generatedTypeNSID() throws {
            let pairs: [(NSID, String, String, String)] = [
                (AppBskyFeedPost.typeNSID, AppBskyFeedPost.typeIdentifier, "app.bsky.feed", "post"),
                (AppBskyFeedLike.typeNSID, AppBskyFeedLike.typeIdentifier, "app.bsky.feed", "like"),
                (AppBskyActorProfile.typeNSID, AppBskyActorProfile.typeIdentifier, "app.bsky.actor", "profile"),
                (AppBskyFeedDefs.typeNSID, AppBskyFeedDefs.typeIdentifier, "app.bsky.feed", "defs"),
                (ComAtprotoRepoCreateRecord.typeNSID, ComAtprotoRepoCreateRecord.typeIdentifier, "com.atproto.repo", "createRecord"),
                (ComAtprotoSyncSubscribeRepos.typeNSID, ComAtprotoSyncSubscribeRepos.typeIdentifier, "com.atproto.sync", "subscribeRepos"),
            ]

            for (nsid, typeIdentifier, authority, name) in pairs {
                #expect(nsid.nsidString() == typeIdentifier)
                #expect(nsid.authority == authority)
                #expect(nsid.name == name)
                #expect(try nsid == NSID(nsidString: typeIdentifier))
            }
        }
    }

    @Suite("ATProtocolValue default isEqual(to:) and preserved custom overrides")
    struct ATProtocolValueIsEqualTests {
        struct CustomValue: ATProtocolValue {
            let label: String
            func toCBORValue() throws -> Any { label }
        }

        @Test("Custom ATProtocolValue gets default isEqual(to:) from protocol extension")
        func defaultIsEqualForCustomConformer() {
            let a = CustomValue(label: "alpha")
            let b = CustomValue(label: "alpha")
            let c = CustomValue(label: "beta")
            let otherType: any ATProtocolValue = ATProtoData.string("alpha")

            #expect(a.isEqual(to: b))
            #expect(!a.isEqual(to: c))
            #expect(!a.isEqual(to: otherType))
            #expect((a as any ATProtocolValue).isEqual(to: b))
        }

        @Test("Core value types preserve equality semantics via default isEqual(to:)")
        func coreValueTypesDefaultIsEqual() throws {
            let cidText = "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
            let cid = try CID.parse(cidText)
            let cidString = try CIDString(cidString: cidText)
            let did = try DID(didString: "did:plc:asdf123")
            let handleUpper = try Handle(handleString: "Alice.Bsky.Social")
            let handleLower = try Handle(handleString: "alice.bsky.social")
            let atId1 = try ATIdentifier(string: "Alice.Bsky.Social")
            let atId2 = try ATIdentifier(string: "alice.bsky.social")
            let atURI = try ATProtocolURI(uriString: "at://did:plc:asdf123/app.bsky.feed.post/3jzfcijpj2z2a")
            let spaceRef = try SpaceRef(uriString: "at:space/did:plc:asdf123/com.example.group/default")
            let tid = try TID(tidString: "3jzfcijpj2z2a")
            let date1 = try ATProtocolDate(datetimeString: "2026-10-01T12:34:56.000Z")
            let date2 = try ATProtocolDate(datetimeString: "2026-10-01T12:34:56Z")
            let dataVal: ATProtoData = ["k": "v"]
            let unknown = ATProtocolUnknown(data: dataVal)
            let service = Service(id: "#atproto_pds", type: "AtprotoPersonalDataServer", serviceEndpoint: "https://pds.example")
            let vm = VerificationMethod(id: "did:plc:asdf123#atproto", type: "Multikey", controller: "did:plc:asdf123", publicKeyMultibase: "zQ3sh")

            #expect(CIDCodec.dagCBOR.isEqual(to: CIDCodec.dagCBOR))
            #expect(!CIDCodec.dagCBOR.isEqual(to: CIDCodec.raw))
            #expect(cid.multihash.isEqual(to: cid.multihash))
            #expect(cid.isEqual(to: try CID.parse(cidText)))
            #expect(cidString.isEqual(to: CIDString(cid)))
            #expect(!cidString.isEqual(to: cid))
            #expect(did.isEqual(to: try DID(didString: "did:plc:asdf123")))
            #expect(!did.isEqual(to: try DID(didString: "did:plc:other")))
            #expect(handleUpper.isEqual(to: handleLower))
            #expect(atId1.isEqual(to: atId2))
            #expect(!atId1.isEqual(to: try ATIdentifier(string: "did:plc:asdf123")))
            #expect(atURI.isEqual(to: try ATProtocolURI(uriString: "at://did:plc:asdf123/app.bsky.feed.post/3jzfcijpj2z2a")))
            #expect(spaceRef.isEqual(to: try SpaceRef(uriString: "at:space/did:plc:asdf123/com.example.group/default")))
            #expect(RecordKey.selfKey.isEqual(to: try RecordKey(keyString: "self")))
            #expect(tid.isEqual(to: try TID(tidString: "3jzfcijpj2z2a")))
            #expect(date1.isEqual(to: date2))
            #expect(dataVal.isEqual(to: ATProtoData.object(["k": .string("v")])))
            #expect(unknown.isEqual(to: ATProtocolUnknown(data: dataVal)))
            #expect(service.isEqual(to: Service(id: "#atproto_pds", type: "AtprotoPersonalDataServer", serviceEndpoint: "https://pds.example")))
            #expect(vm.isEqual(to: VerificationMethod(id: "did:plc:asdf123#atproto", type: "Multikey", controller: "did:plc:asdf123", publicKeyMultibase: "zQ3sh")))
        }

        @Test("NSID.isEqual(to:) preserves case-insensitive authority comparison while == stays exact")
        func nsidCustomIsEqualPreserved() throws {
            let mixed = try NSID(nsidString: "APP.BSKY.feed.post")
            let lower = try NSID(nsidString: "app.bsky.feed.post")
            let differentNameCase = try NSID(nsidString: "app.bsky.feed.Post")

            #expect(mixed != lower)
            #expect(mixed.isEqual(to: lower))
            #expect((mixed as any ATProtocolValue).isEqual(to: lower))
            #expect(!lower.isEqual(to: differentNameCase))
            #expect(!(lower as any ATProtocolValue).isEqual(to: differentNameCase))
        }

        @Test("DIDDocument.isEqual(to:) preserves ignoring unreadableServices while == compares them")
        func didDocumentCustomIsEqualPreserved() throws {
            let json = Data("""
            {
              "@context": ["https://www.w3.org/ns/did/v1"],
              "id": "did:plc:ewvi7nxzyoun6zhxrhs64oiz",
              "alsoKnownAs": ["at://alice.bsky.social"],
              "verificationMethod": [
                {
                  "id": "did:plc:ewvi7nxzyoun6zhxrhs64oiz#atproto",
                  "type": "Multikey",
                  "controller": "did:plc:ewvi7nxzyoun6zhxrhs64oiz",
                  "publicKeyMultibase": "zQ3shXjHeiBuRCKmM36cuYnm7YNXXuvqpKhHgDvC1hm3d6b2n"
                }
              ],
              "service": [
                {
                  "id": "#custom_map_service",
                  "type": "CustomService",
                  "serviceEndpoint": {"nested": "map"}
                },
                {
                  "id": "#atproto_pds",
                  "type": "AtprotoPersonalDataServer",
                  "serviceEndpoint": "https://pds.example.com"
                }
              ]
            }
            """.utf8)

            let decoded = try JSONDecoder().decode(DIDDocument.self, from: json)
            let constructed = DIDDocument(
                context: ["https://www.w3.org/ns/did/v1"],
                id: "did:plc:ewvi7nxzyoun6zhxrhs64oiz",
                alsoKnownAs: ["at://alice.bsky.social"],
                verificationMethod: [
                    VerificationMethod(
                        id: "did:plc:ewvi7nxzyoun6zhxrhs64oiz#atproto",
                        type: "Multikey",
                        controller: "did:plc:ewvi7nxzyoun6zhxrhs64oiz",
                        publicKeyMultibase: "zQ3shXjHeiBuRCKmM36cuYnm7YNXXuvqpKhHgDvC1hm3d6b2n"
                    ),
                ],
                service: [
                    Service(
                        id: "#atproto_pds",
                        type: "AtprotoPersonalDataServer",
                        serviceEndpoint: "https://pds.example.com"
                    ),
                ]
            )

            #expect(!decoded.unreadableServices.isEmpty)
            #expect(decoded != constructed)
            #expect(decoded.isEqual(to: constructed))
            #expect((decoded as any ATProtocolValue).isEqual(to: constructed))

            let differentID = DIDDocument(id: "did:plc:other")
            #expect(!decoded.isEqual(to: differentID))
        }

        @Test("URI.isEqual(to:) preserves parsedComponents fallback when original strings differ")
        func uriCustomIsEqualPreserved() {
            let withPort = URI(uriString: "https://example.com:443/path")
            let withoutPort = URI(uriString: "https://example.com/path")

            #expect(withPort != withoutPort)
            #expect(withPort.isEqual(to: withoutPort))
            #expect((withPort as any ATProtocolValue).isEqual(to: withoutPort))
        }
    }
}
