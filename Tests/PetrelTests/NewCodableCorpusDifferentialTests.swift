import Foundation
@testable import Petrel
import PetrelCore
import Testing

/// Real-corpus NewCodable-vs-Foundation differential.
///
/// For every JSON fixture in this target's resources that decodes as a known
/// output type (the recorded AppView responses in `Vectors/bsky-recorded`), plus
/// the timeline / thread / notification / record payloads below (shaped like
/// AppView responses), this suite asserts:
/// - NewCodable decode == Foundation decode;
/// - `.lazy` unknown decoding == `.eager` on both backends;
/// - NewCodable encode re-decodes (on both backends) to an equal value;
/// - the same holds when every object is re-serialised `$type`-first and `$type`-last.
@Suite("NewCodable vs Foundation real-corpus differential")
struct NewCodableCorpusDifferentialTests {
    // MARK: Fixtures

    private static func recorded(_ name: String) throws -> Data {
        guard let url = Bundle.module.url(
            forResource: name,
            withExtension: "json",
            subdirectory: "Vectors/bsky-recorded"
        ) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try Data(contentsOf: url)
    }

    private static let did = "did:plc:z72i7hdynmk6r22z27h6tvur"
    private static let cid = "bafyreidh754j3y7isnikzv2itrkywmhrfqcx646hl6w5r62wqecioychoi"
    private static let blobCID = "bafkreihwihm6kpd6zuwhhlro75p5qks5qtrcu55jp3gddbfjsieiv7wuka"

    private static let authorJSON = #"""
    {"did":"\#(did)","handle":"bsky.app","displayName":"Bluesky","avatar":"https://cdn.bsky.app/img/avatar/plain/\#(did)/\#(blobCID)","labels":[],"createdAt":"2023-04-12T04:53:57.057Z","associated":{"chat":{"allowIncoming":"none"}},"viewer":{"muted":false,"blockedBy":false}}
    """#

    private static let postRecordJSON = #"""
    {"$type":"app.bsky.feed.post","text":"Hello — #atproto https://catbird.blue/docs","createdAt":"2026-11-11T10:00:00.000Z","langs":["en"],"facets":[{"index":{"byteStart":10,"byteEnd":18},"features":[{"$type":"app.bsky.richtext.facet#tag","tag":"atproto"}]},{"index":{"byteStart":19,"byteEnd":45},"features":[{"uri":"https://catbird.blue/docs","$type":"app.bsky.richtext.facet#link"}]}],"embed":{"$type":"app.bsky.embed.images","images":[{"alt":"a catbird","image":{"$type":"blob","ref":{"$link":"\#(blobCID)"},"mimeType":"image/jpeg","size":123456},"aspectRatio":{"width":800,"height":600}}]},"xFutureField":{"nested":[1,true,null,"ok"]}}
    """#

    private static func postViewJSON(rkey: String) -> String {
        #"""
        {"uri":"at://\#(did)/app.bsky.feed.post/\#(rkey)","cid":"\#(cid)","author":\#(authorJSON),"record":\#(postRecordJSON),"embed":{"$type":"app.bsky.embed.images#view","images":[{"thumb":"https://cdn.bsky.app/img/feed_thumbnail/plain/\#(did)/\#(blobCID)","fullsize":"https://cdn.bsky.app/img/feed_fullsize/plain/\#(did)/\#(blobCID)","alt":"a catbird","aspectRatio":{"width":800,"height":600}}]},"replyCount":3,"repostCount":9007199254740993,"likeCount":42,"quoteCount":0,"indexedAt":"2026-11-11T10:00:01.123Z","viewer":{"threadMuted":false,"embeddingDisabled":false},"labels":[]}
        """#
    }

    private static let timelineJSON = Data(#"""
    {"cursor":"1731319201123::\#(cid)","feed":[{"post":\#(postViewJSON(rkey: "3lahs2x7c2c2a")),"reason":{"$type":"app.bsky.feed.defs#reasonRepost","by":\#(authorJSON),"indexedAt":"2026-11-11T10:05:00.000Z"},"feedContext":"ctx"},{"post":\#(postViewJSON(rkey: "3lahs2x7c2c2b")),"reply":{"root":{"$type":"app.bsky.feed.defs#postView",\#(postViewJSON(rkey: "3lahs2x7c2c2c").dropFirst()),"parent":{"$type":"app.bsky.feed.defs#notFoundPost","uri":"at://\#(did)/app.bsky.feed.post/3lahs2x7c2c2d","notFound":true}}},{"post":\#(postViewJSON(rkey: "3lahs2x7c2c2e")),"reason":{"$type":"app.bsky.feed.defs#reasonFromTheFuture","weight":7}}]}
    """#.utf8)

    private static let threadJSON = Data(#"""
    {"thread":{"$type":"app.bsky.feed.defs#threadViewPost","post":\#(postViewJSON(rkey: "3lahs2x7c2c2f")),"replies":[{"$type":"app.bsky.feed.defs#threadViewPost","post":\#(postViewJSON(rkey: "3lahs2x7c2c2g")),"replies":[]},{"$type":"app.bsky.feed.defs#blockedPost","uri":"at://\#(did)/app.bsky.feed.post/3lahs2x7c2c2h","blocked":true,"author":{"did":"\#(did)","viewer":{"blocking":"at://\#(did)/app.bsky.graph.block/3lahs2x7c2c2i"}}},{"$type":"app.bsky.feed.defs#notFoundPost","uri":"at://\#(did)/app.bsky.feed.post/3lahs2x7c2c2j","notFound":true}]}}
    """#.utf8)

    private static let notificationsJSON = Data(#"""
    {"cursor":"2026-11-11T10:00:00.000Z","priority":false,"seenAt":"2026-11-11T09:00:00.000Z","notifications":[{"uri":"at://\#(did)/app.bsky.feed.like/3lahs2x7c2c2k","cid":"\#(cid)","author":\#(authorJSON),"reason":"like","reasonSubject":"at://\#(did)/app.bsky.feed.post/3lahs2x7c2c2a","record":{"$type":"app.bsky.feed.like","subject":{"uri":"at://\#(did)/app.bsky.feed.post/3lahs2x7c2c2a","cid":"\#(cid)"},"createdAt":"2026-11-11T10:00:00.000Z"},"isRead":false,"indexedAt":"2026-11-11T10:00:00.500Z","labels":[]},{"uri":"at://\#(did)/app.bsky.feed.post/3lahs2x7c2c2l","cid":"\#(cid)","author":\#(authorJSON),"reason":"reply","record":\#(postRecordJSON),"isRead":true,"indexedAt":"2026-11-11T10:00:00Z"},{"uri":"at://\#(did)/com.example.future.thing/3lahs2x7c2c2m","cid":"\#(cid)","author":\#(authorJSON),"reason":"future-reason","record":{"$type":"com.example.future.thing","payload":{"n":9007199254740993,"b":{"$bytes":"aGVsbG8"},"l":{"$link":"\#(cid)"}}},"isRead":true,"indexedAt":"2026-11-11T10:00:00Z"}]}
    """#.utf8)

    // MARK: Engine

    /// Runs every differential assertion for `type` on `data`, comparing values
    /// by their order-insensitive JSON encoding (the generated `Output` types are
    /// not `Equatable`).
    private static func assertDifferential<T: Codable>(
        _ type: T.Type,
        _ data: Data,
        _ label: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            #expect(PetrelJSON.isUsingNewCodable, "\(label): NewCodable backend inactive", sourceLocation: sourceLocation)
            #expect(type is any PetrelJSONDecodable.Type, "\(label): \(type) does not adopt NewCodable", sourceLocation: sourceLocation)
        }

        let nc = try Differential.decodeNewCodable(type, data)
        let foundation = try Differential.decodeFoundation(type, data)
        let reference = try Differential.encodeFoundation(foundation)

        func same(_ value: T, _ what: String) throws {
            let viaFoundation = try Differential.encodeFoundation(value)
            let viaNewCodable = try Differential.encodeNewCodable(value)
            #expect(try Differential.semanticallyEqual(viaFoundation, reference), "\(label): \(what) (Foundation encode) differs", sourceLocation: sourceLocation)
            #expect(try Differential.semanticallyEqual(viaNewCodable, reference), "\(label): \(what) (NewCodable encode) differs", sourceLocation: sourceLocation)
        }

        // NewCodable decode == Foundation decode; both encoders agree.
        try same(nc, "NewCodable decode")

        // Encoded output preserves every field of the source fixture.
        #expect(try Differential.semanticallyEqual(reference, data), "\(label): encode drops or alters source fields", sourceLocation: sourceLocation)

        // encode(NewCodable) re-decodes to an equal value on both backends.
        let ncEncoded = try Differential.encodeNewCodable(nc)
        try same(Differential.decodeNewCodable(type, ncEncoded), "NewCodable round-trip")
        try same(Differential.decodeFoundation(type, ncEncoded), "NewCodable→Foundation round-trip")

        // .lazy == .eager on both backends.
        try same(Differential.lazy { try Differential.decodeNewCodable(type, data) }, "lazy NewCodable decode")
        try same(Differential.lazy { try Differential.decodeFoundation(type, data) }, "lazy Foundation decode")
        try same(Differential.eager { try Differential.decodeNewCodable(type, data) }, "eager NewCodable decode")
        let lazyEncoded = try Differential.lazy {
            try Differential.encodeNewCodable(Differential.decodeNewCodable(type, data))
        }
        try same(Differential.decodeNewCodable(type, lazyEncoded), "lazy encode round-trip")

        // $type-first / $type-last key orders.
        for placement in [Differential.TypeKeyPlacement.first, .last] {
            let reordered = try Differential.reserialize(data, typeKey: placement)
            try same(Differential.decodeNewCodable(type, reordered), "\(placement) NewCodable decode")
            try same(Differential.decodeFoundation(type, reordered), "\(placement) Foundation decode")
            try same(Differential.lazy { try Differential.decodeNewCodable(type, reordered) }, "\(placement) lazy NewCodable decode")
            try same(Differential.lazy { try Differential.decodeFoundation(type, reordered) }, "\(placement) lazy Foundation decode")
        }
    }

    /// `Equatable` overload: additionally compares values directly.
    private static func assertDifferential<T: Codable & Equatable>(
        _ type: T.Type,
        _ data: Data,
        _ label: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        try assertDifferential(type as T.Type, data, label, codableOnly: (), sourceLocation: sourceLocation)
        let nc = try Differential.decodeNewCodable(type, data)
        #expect(try nc == Differential.decodeFoundation(type, data), "\(label): NewCodable != Foundation", sourceLocation: sourceLocation)
        #expect(try nc == Differential.decodeNewCodable(type, Differential.encodeNewCodable(nc)), "\(label): NewCodable round-trip !=", sourceLocation: sourceLocation)
        #expect(try nc == Differential.decodeFoundation(type, Differential.encodeNewCodable(nc)), "\(label): cross round-trip !=", sourceLocation: sourceLocation)
        // `.lazy` vs `.eager` is compared through encodings in the `Codable` overload:
        // a lazily captured `ATProtocolUnknown` never `==` an eagerly typed one by design
        // (see `ATProtocolUnknownDecodingMode.lazy`).
        for placement in [Differential.TypeKeyPlacement.first, .last] {
            let reordered = try Differential.reserialize(data, typeKey: placement)
            #expect(try Differential.decodeNewCodable(type, reordered) == nc, "\(label): \(placement) NewCodable !=", sourceLocation: sourceLocation)
            #expect(try Differential.decodeFoundation(type, reordered) == nc, "\(label): \(placement) Foundation !=", sourceLocation: sourceLocation)
        }
    }

    private static func assertDifferential<T: Codable>(
        _ type: T.Type,
        _ data: Data,
        _ label: String,
        codableOnly _: Void,
        sourceLocation: SourceLocation
    ) throws {
        try assertDifferential(type, data, label, sourceLocation: sourceLocation)
    }

    // MARK: Tests

    @Test("recorded app.bsky.actor.getProfile response")
    func recordedProfile() throws {
        try Self.assertDifferential(AppBskyActorDefs.ProfileViewDetailed.self, Self.recorded("profile"), "profile")
    }

    @Test("recorded app.bsky.labeler.getServices response")
    func recordedLabelerServices() throws {
        try Self.assertDifferential(AppBskyLabelerGetServices.Output.self, Self.recorded("labeler-services"), "labeler-services")
    }

    @Test("timeline (feed view posts, repost reason, reply refs, unknown reason)")
    func timeline() throws {
        try Self.assertDifferential(AppBskyFeedGetTimeline.Output.self, Self.timelineJSON, "timeline")
    }

    @Test("post thread (thread view, blocked and not-found replies)")
    func thread() throws {
        try Self.assertDifferential(AppBskyFeedGetPostThread.Output.self, Self.threadJSON, "thread")
    }

    @Test("notifications (known, post and unregistered records)")
    func notifications() throws {
        try Self.assertDifferential(AppBskyNotificationListNotifications.Output.self, Self.notificationsJSON, "notifications")
    }

    @Test("records: post, post view, and an open-union unknown")
    func records() throws {
        try Self.assertDifferential(AppBskyFeedPost.self, Data(Self.postRecordJSON.utf8), "post record")
        try Self.assertDifferential(AppBskyFeedDefs.PostView.self, Data(Self.postViewJSON(rkey: "3lahs2x7c2c2a").utf8), "post view")
        try Self.assertDifferential(ATProtocolUnknown.self, Data(Self.postRecordJSON.utf8), "post as unknown")
        let record = Data(Self.postRecordJSON.utf8)
        let eagerUnknown = try Differential.decodeNewCodable(ATProtocolUnknown.self, record)
        for lazyUnknown in try [
            Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, record) },
            Differential.lazy { try Differential.decodeFoundation(ATProtocolUnknown.self, record) },
        ] {
            #expect(try lazyUnknown.toData() == eagerUnknown.toData())
            #expect(try lazyUnknown.decode(as: AppBskyFeedPost.self) == eagerUnknown.decode(as: AppBskyFeedPost.self))
        }
    }

    @Test("$type re-serialisation helper really moves $type")
    func reserializeHelper() throws {
        let source = Data(#"{"b":1,"$type":"x.y.z","a":{"$type":"q.r.s","z":true}}"#.utf8)
        let first = try String(decoding: Differential.reserialize(source, typeKey: .first), as: UTF8.self)
        let last = try String(decoding: Differential.reserialize(source, typeKey: .last), as: UTF8.self)
        #expect(first == #"{"$type":"x.y.z","a":{"$type":"q.r.s","z":true},"b":1}"#)
        #expect(last == #"{"a":{"z":true,"$type":"q.r.s"},"b":1,"$type":"x.y.z"}"#)
        let big = try String(decoding: Differential.reserialize(Data(#"{"n":9007199254740993}"#.utf8), typeKey: .first), as: UTF8.self)
        #expect(big == #"{"n":9007199254740993}"#)
    }
}
