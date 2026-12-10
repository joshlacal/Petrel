import Foundation
import SIMDSerialization
import Petrel
import PetrelCore

// MARK: - W5 Attached & Freestanding Macro Benchmark Models

@ATProtoObject(typeIdentifier: "com.example.bench.defs#embedCard")
public struct BenchMacroEmbedCard {
    public let alt: String
    public let width: Int?
    public let height: Int?
    public let thumb: String?
}

@ATProtoObject(typeIdentifier: "com.example.bench.defs#embedLink", preserveExtraFields: false)
public struct BenchMacroEmbedLink {
    public let url: String
    public let title: String
    public let description: String?
}

@ATProtoUnion
public enum BenchMacroEmbedUnion {
    @UnionCase("com.example.bench.defs#embedCard")
    case card(BenchMacroEmbedCard)

    @UnionCase("com.example.bench.defs#embedLink")
    case link(BenchMacroEmbedLink)
}

@ATProtoRecord("com.example.bench.plainPost", key: .tid)
public struct BenchMacroRecord {
    public let uri: String
    public let cid: String
    public let authorDid: String
    public let handle: String
    public let text: String
    public let createdAt: String
    public let replyCount: Int?
    public let repostCount: Int?
    public let likeCount: Int?
    public let langs: [String]?
}

@ATProtoRecord("com.example.bench.plainPostNoExtra", key: .tid, preserveExtraFields: false)
public struct BenchMacroRecordNoExtra {
    public let uri: String
    public let cid: String
    public let authorDid: String
    public let handle: String
    public let text: String
    public let createdAt: String
    public let replyCount: Int?
    public let repostCount: Int?
    public let likeCount: Int?
    public let langs: [String]?
}

@ATProtoRecord("com.example.bench.typedUnionPost", key: .tid)
public struct BenchMacroTypedUnionRecord {
    public let uri: ATProtocolURI
    public let cid: CIDString
    public let authorDid: DID
    public let handle: Handle
    public let text: String
    public let createdAt: ATProtocolDate
    public let replyCount: Int?
    public let repostCount: Int?
    public let likeCount: Int?
    public let langs: [LanguageCodeContainer]?
    public let embed: BenchMacroEmbedUnion?
}

@PetrelWireCodable
public struct BenchMacroWireDoc: Codable, Equatable, Sendable {
    public let uri: String
    public let cid: String
    public let authorDid: String
    public let handle: String
    public let text: String
    public let createdAt: String
    public let replyCount: Int?
    public let repostCount: Int?
    public let likeCount: Int?
    public let langs: [String]?
}

@JSONCodable
public struct BenchMacroJSONCodableRef: Equatable, Sendable {
    public let uri: String
    public let cid: String
    public let authorDid: String
    public let handle: String
    public let text: String
    public let createdAt: String
    public let replyCount: Int?
    public let repostCount: Int?
    public let likeCount: Int?
    public let langs: [String]?
}

@Parametrizable
public struct BenchMacroSearchParams {
    public let q: String
    public let actor: ATIdentifier?
    public let limit: Int?
    public let since: ATProtocolDate?
    public let tags: [String]?
    @QueryName("max-age")
    public let maxAge: Int?
}

enum MacroBenchPayloads {
    /// Freestanding literal macros — compile-time validated, zero runtime parsing.
    @inline(never)
    static func constructLiteralMacros() -> (DID, Handle, NSID, TID, RecordKey, ATProtocolURI, ATProtocolDate, LanguageTag) {
        (
            #did("did:plc:z72i7hdynmk6r22z27h6tvur"),
            #handle("jay.bsky.team"),
            #nsid("app.bsky.feed.post"),
            #tid("3k2yihcrp6f2c"),
            #rkey("self"),
            #atURI("at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3k2yihcrp6f2c"),
            #atDate("2026-12-09T09:15:32.123Z"),
            #languageTag("en-US")
        )
    }

    @inline(never)
    static func constructRuntimeParsed() throws -> (DID, Handle, NSID, TID, RecordKey, ATProtocolURI, ATProtocolDate, LanguageTag) {
        (
            try DID(didString: "did:plc:z72i7hdynmk6r22z27h6tvur"),
            try Handle(handleString: "jay.bsky.team"),
            try NSID(nsidString: "app.bsky.feed.post"),
            try TID(tidString: "3k2yihcrp6f2c"),
            try RecordKey(keyString: "self"),
            try ATProtocolURI(uriString: "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3k2yihcrp6f2c"),
            try ATProtocolDate(datetimeString: "2026-12-09T09:15:32.123Z"),
            try LanguageTag("en-US")
        )
    }

    static func makeBatch50JSON(withUnion: Bool) -> Data {
        var parts: [String] = []
        parts.reserveCapacity(50)
        let handles = [
            "jay.bsky.team",
            "pfrazee.com",
            "alice-dev.bsky.social",
            "catbird.blue",
            "MixedCase.Bsky.Social",
        ]
        let dids = [
            "did:plc:z72i7hdynmk6r22z27h6tvur",
            "did:plc:ewvi7nxzyoun6zhxrhs64oiz",
            "did:plc:ragtjsm2j2vknwkz3zp4oxrd",
            "did:web:bsky.app",
            "did:plc:l3rouwludahu3ui3bt66mfvj",
        ]
        let tids = [
            "3l5a7b6c2d4e6",
            "3k2yihcrp6f2c",
            "3jzfcijpj2z2a",
            "3l6b4c4d5e7f2",
            "3l7c3d5e6f2g3",
        ]
        let langSets = [
            "[\"en\"]",
            "[\"en-US\",\"ja\"]",
            "[\"pt-BR\"]",
            "[\"zh-Hans\"]",
            "[\"en\",\"es-419\"]",
        ]
        let validCID = "bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"
        for i in 0 ..< 50 {
            let d = dids[i % dids.count]
            let h = handles[i % handles.count]
            let tid = tids[i % tids.count]
            let langs = langSets[i % langSets.count]
            let sec = String(format: "%02d", i % 60)
            let ms = String(format: "%03d", (i * 37) % 1000)
            let createdAt = (i % 5 == 0)
                ? "2026-12-09T09:15:\(sec)Z"
                : "2026-12-09T09:15:\(sec).\(ms)Z"
            let uri = "at://\(d)/app.bsky.feed.post/\(tid)"
            let text = "Benchmark post #\(i) discussing ATProto serialization, SIMD scanning, and Swift 6.4 performance."
            var obj = """
            {"uri":"\(uri)","cid":"\(validCID)","authorDid":"\(d)","handle":"\(h)","text":"\(text)","createdAt":"\(createdAt)","replyCount":\(i % 19),"repostCount":\((i * 3) % 41),"likeCount":\((i * 11) % 300),"langs":\(langs)
            """
            if withUnion {
                if i % 3 == 0 {
                    obj += ",\"embed\":{\"$type\":\"com.example.bench.defs#embedCard\",\"alt\":\"Alt text #\(i)\",\"width\":1200,\"height\":800,\"thumb\":\"https://cdn.bsky.app/img/thumb/\(i).jpeg\"}"
                } else if i % 3 == 1 {
                    obj += ",\"embed\":{\"url\":\"https://catbird.blue/post/\(i)\",\"title\":\"Catbird Release #\(i)\",\"description\":\"ATProto + MLS client\",\"$type\":\"com.example.bench.defs#embedLink\"}"
                }
            }
            obj += "}"
            parts.append(obj)
        }
        return Data(("[" + parts.joined(separator: ",") + "]").utf8)
    }
}
