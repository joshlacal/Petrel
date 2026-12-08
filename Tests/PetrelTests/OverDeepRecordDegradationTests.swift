import Foundation
@testable import Petrel
import PetrelCore
import Testing

/// A record nested deeper than `ATProtoData.maxDecodingDepth` must degrade to a per-record
/// placeholder instead of failing the response that carries it.
///
/// Anyone can publish such a record, so a thrown error here would break a whole
/// `app.bsky.feed.getTimeline` page for every viewer of that one post.
@Suite("Over-deep record degradation")
struct OverDeepRecordDegradationTests {
    enum Backend: String, CaseIterable, CustomTestStringConvertible {
        case newCodable
        case foundation

        var testDescription: String {
            rawValue
        }

        func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
            switch self {
            case .newCodable: try Differential.decodeNewCodable(type, data)
            case .foundation: try Differential.decodeFoundation(type, data)
            }
        }

        func decodeStrict<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
            switch self {
            case .newCodable: try Differential.decodeStrictNewCodable(type, data)
            case .foundation: try Differential.decodeStrictFoundation(type, data)
            }
        }

        func encode(_ value: some Encodable) throws -> Data {
            switch self {
            case .newCodable: try Differential.encodeNewCodable(value)
            case .foundation: try Differential.encodeFoundation(value)
            }
        }
    }

    /// Which part of the record carries the nesting.
    enum Shape: String, CaseIterable, CustomTestStringConvertible {
        /// A well-formed `app.bsky.feed.post` with an undeclared field holding nested objects.
        case unknownFieldInTypedPost
        /// A record whose `$type` Petrel has no model for, holding nested objects.
        case unregisteredType
        /// The same unregistered record, nested through arrays.
        case unregisteredTypeArrays

        var testDescription: String {
            rawValue
        }

        var typeIdentifier: String {
            switch self {
            case .unknownFieldInTypedPost: "app.bsky.feed.post"
            case .unregisteredType, .unregisteredTypeArrays: "com.example.deep"
            }
        }

        /// A record whose JSON value contains exactly `depth` nested containers, counting the
        /// record object itself.
        func record(depth: Int) -> String {
            let inner = depth - 1
            let nested = switch self {
            case .unknownFieldInTypedPost, .unregisteredType:
                String(repeating: #"{"a":"#, count: inner) + "1" + String(repeating: "}", count: inner)
            case .unregisteredTypeArrays:
                String(repeating: "[", count: inner) + "1" + String(repeating: "]", count: inner)
            }
            switch self {
            case .unknownFieldInTypedPost:
                return #"{"$type":"app.bsky.feed.post","text":"deep","createdAt":"2026-04-01T00:00:00Z","x":"# + nested + "}"
            case .unregisteredType, .unregisteredTypeArrays:
                return #"{"$type":"com.example.deep","v":"# + nested + "}"
            }
        }
    }

    static let limit = ATProtoData.maxDecodingDepth

    static func normalRecord(_ text: String) -> String {
        #"{"$type":"app.bsky.feed.post","text":"\#(text)","createdAt":"2026-04-01T00:00:00Z"}"#
    }

    static func feedItem(_ rkey: String, record: String) -> String {
        """
        {"post":{"uri":"at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/app.bsky.feed.post/\(rkey)",\
        "cid":"bafyreidfayvfuwqa7qlnopdjiqrxzs6blmoeu4rujcjtnci5beludirz2a",\
        "author":{"did":"did:plc:aaaaaaaaaaaaaaaaaaaaaaaa","handle":"alice.test"},\
        "record":\(record),"indexedAt":"2026-04-01T00:00:01Z"}}
        """
    }

    /// A `getTimeline` page: a normal post, the post under test, a normal post.
    static func timeline(middleRecord: String) -> Data {
        let items = [
            feedItem("before", record: normalRecord("before")),
            feedItem("deep", record: middleRecord),
            feedItem("after", record: normalRecord("after")),
        ]
        return Data((#"{"cursor":"c1","feed":["# + items.joined(separator: ",") + "]}").utf8)
    }

    // MARK: - The regression

    @Test(
        "one over-deep record does not fail the timeline page",
        arguments: Backend.allCases, Shape.allCases
    )
    func timelinePageSurvives(_ backend: Backend, _ shape: Shape) throws {
        let data = Self.timeline(middleRecord: shape.record(depth: 70))
        let output = try backend.decode(AppBskyFeedGetTimeline.Output.self, data)

        #expect(output.cursor == "c1")
        try #require(output.feed.count == 3)

        // The posts on either side are untouched.
        #expect(output.feed[0].post.record.decoded(AppBskyFeedPost.self)?.text == "before")
        #expect(output.feed[2].post.record.decoded(AppBskyFeedPost.self)?.text == "after")

        // The view around the over-deep record is intact.
        let post = output.feed[1].post
        #expect(post.uri.uriString() == "at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/app.bsky.feed.post/deep")
        #expect(post.author.handle.description == "alice.test")

        // The record itself is reported as undecodable, never accepted as a post.
        let record = post.record
        #expect(!record.isTyped)
        #expect(record.decoded(AppBskyFeedPost.self) == nil)
        #expect(throws: (any Error).self) { _ = try record.decode(as: AppBskyFeedPost.self) }
        let failure = try #require(record.decodingFailure)
        #expect(failure.reason == .nestingDepthExceeded)
        #expect(failure.originalTypeIdentifier == shape.typeIdentifier)
    }

    @Test("both decoders produce the same placeholder", arguments: Shape.allCases)
    func backendsAgree(_ shape: Shape) throws {
        let data = Self.timeline(middleRecord: shape.record(depth: 70))
        let nc = try Differential.decodeNewCodable(AppBskyFeedGetTimeline.Output.self, data)
        let fd = try Differential.decodeFoundation(AppBskyFeedGetTimeline.Output.self, data)
        #expect(nc.feed[1].post.record == fd.feed[1].post.record)
        #expect(nc.feed == fd.feed)
    }

    // MARK: - Boundary

    @Test(
        "a record at exactly the depth limit still decodes in full",
        arguments: Backend.allCases, Shape.allCases
    )
    func recordAtLimitDecodesFully(_ backend: Backend, _ shape: Shape) throws {
        let recordJSON = shape.record(depth: Self.limit)
        let output = try backend.decode(
            AppBskyFeedGetTimeline.Output.self,
            Self.timeline(middleRecord: recordJSON)
        )
        let record = output.feed[1].post.record
        #expect(record.decodingFailure == nil)

        // Nothing was dropped: the slot projects to the same data as the record decoded alone.
        let expected = try backend.decode(ATProtoData.self, Data(recordJSON.utf8))
        #expect(try record.toData() == expected)
        #expect(record.typeIdentifier == shape.typeIdentifier)

        switch shape {
        case .unknownFieldInTypedPost:
            let typed = try #require(record.decoded(AppBskyFeedPost.self))
            #expect(typed.text == "deep")
            #expect(typed.extraFields["x"] != nil)
        case .unregisteredType, .unregisteredTypeArrays:
            #expect(!record.isTyped)
            #expect(record.rawData == expected)
        }
    }

    @Test(
        "one container past the limit degrades",
        arguments: Backend.allCases, Shape.allCases
    )
    func recordOnePastLimitDegrades(_ backend: Backend, _ shape: Shape) throws {
        let output = try backend.decode(
            AppBskyFeedGetTimeline.Output.self,
            Self.timeline(middleRecord: shape.record(depth: Self.limit + 1))
        )
        let record = output.feed[1].post.record
        #expect(record.decodingFailure?.reason == .nestingDepthExceeded)
        #expect(record.decoded(AppBskyFeedPost.self) == nil)
    }

    // MARK: - Strict mode

    @Test(
        "strict decoding still rejects the response",
        arguments: Backend.allCases, Shape.allCases
    )
    func strictStillRejects(_ backend: Backend, _ shape: Shape) throws {
        let data = Self.timeline(middleRecord: shape.record(depth: 70))
        #expect(throws: (any Error).self) {
            _ = try backend.decodeStrict(AppBskyFeedGetTimeline.Output.self, data)
        }
        let recordData = Data(shape.record(depth: 70).utf8)
        #expect(throws: (any Error).self) {
            _ = try backend.decodeStrict(ATProtocolUnknown.self, recordData)
        }
        // Strict mode accepts the same record at the limit.
        _ = try backend.decodeStrict(
            AppBskyFeedGetTimeline.Output.self,
            Self.timeline(middleRecord: shape.record(depth: Self.limit))
        )
    }

    // MARK: - The limit itself is unchanged

    @Test("untyped data decoded directly still throws past the limit", arguments: Backend.allCases)
    func directDataDecodeStillThrows(_ backend: Backend) throws {
        let tooDeep = Data(Shape.unregisteredType.record(depth: Self.limit + 1).utf8)
        #expect(throws: (any Error).self) { _ = try backend.decode(ATProtoData.self, tooDeep) }
        // A typed record decoded directly (no enclosing unknown slot) also still throws.
        let deepPost = Data(Shape.unknownFieldInTypedPost.record(depth: Self.limit + 2).utf8)
        #expect(throws: (any Error).self) { _ = try backend.decode(AppBskyFeedPost.self, deepPost) }
    }

    @Test("nesting beyond the JSON parser's own limit still fails the response", arguments: Backend.allCases)
    func parserLimitStillApplies(_ backend: Backend) {
        // Both JSON parsers refuse input nested deeper than 512 levels before Petrel sees it.
        // `main` rejects this input too; it is recorded here so a change is noticed.
        let data = Self.timeline(middleRecord: Shape.unregisteredType.record(depth: 10000))
        #expect(throws: (any Error).self) {
            _ = try backend.decode(AppBskyFeedGetTimeline.Output.self, data)
        }
    }

    // MARK: - The placeholder survives re-encoding

    @Test(
        "the placeholder round-trips through both encoders",
        arguments: Backend.allCases, Shape.allCases
    )
    func placeholderRoundTrips(_ backend: Backend, _ shape: Shape) throws {
        let output = try backend.decode(
            AppBskyFeedGetTimeline.Output.self,
            Self.timeline(middleRecord: shape.record(depth: 70))
        )
        let encoded = try backend.encode(output)
        let again = try backend.decode(AppBskyFeedGetTimeline.Output.self, encoded)
        #expect(again.feed == output.feed)
        #expect(again.feed[1].post.record.decodingFailure == output.feed[1].post.record.decodingFailure)
    }

    /// Catbird stores each feed entry with a plain `JSONEncoder` and reads it back with a plain
    /// `JSONDecoder`, and drops the entry when encoding throws.
    @Test(
        "a feed entry holding the placeholder survives a plain JSONEncoder/JSONDecoder cache",
        arguments: Backend.allCases, Shape.allCases
    )
    func placeholderSurvivesPlainFoundationCache(_ backend: Backend, _ shape: Shape) throws {
        let output = try backend.decode(
            AppBskyFeedGetTimeline.Output.self,
            Self.timeline(middleRecord: shape.record(depth: 70))
        )
        let entry = output.feed[1]
        let cached = try JSONEncoder().encode(entry)
        let restored = try JSONDecoder().decode(AppBskyFeedDefs.FeedViewPost.self, from: cached)
        #expect(restored == entry)
        let failure = try #require(restored.post.record.decodingFailure)
        #expect(failure.reason == .nestingDepthExceeded)
        #expect(failure.originalTypeIdentifier == shape.typeIdentifier)
        #expect(restored.post.record.decoded(AppBskyFeedPost.self) == nil)
    }

    @Test("the placeholder is ordinary shallow data")
    func placeholderIsShallowData() throws {
        let output = try Differential.decodeNewCodable(
            AppBskyFeedGetTimeline.Output.self,
            Self.timeline(middleRecord: Shape.unknownFieldInTypedPost.record(depth: 70))
        )
        let record = output.feed[1].post.record
        let data = try #require(record.rawData)
        #expect(data.decodingFailure == record.decodingFailure)
        // It carries no `$type`, so it can never hydrate as a typed record.
        #expect(record.typeIdentifier == nil)
        #expect(data.objectValue.map { Array($0.keys) } == [ATProtocolDecodingFailure.placeholderKey])
        #expect(ATProtocolUnknown(data: data).decodingFailure != nil)
        _ = try record.toCBORValue()
    }

    @Test("ordinary data is not mistaken for a placeholder")
    func ordinaryDataHasNoFailure() throws {
        let post = try Differential.decodeNewCodable(
            ATProtocolUnknown.self,
            Data(Self.normalRecord("hi").utf8)
        )
        #expect(post.decodingFailure == nil)
        #expect(ATProtocolUnknown(data: .object(["$type": .string("com.example.thing")])).decodingFailure == nil)
        #expect(ATProtoData.string("x").decodingFailure == nil)
        // A record that merely has a field named like the placeholder key is not a placeholder.
        let lookalike = ATProtoData.object([
            "$type": .string("com.example.thing"),
            ATProtocolDecodingFailure.placeholderKey: .object(["reason": .string("nestingDepthExceeded")]),
        ])
        #expect(lookalike.decodingFailure == nil)
    }

    // MARK: - Lazy mode

    @Test("lazy mode does not fail the page either", arguments: Backend.allCases, Shape.allCases)
    func lazyModeDoesNotFailThePage(_ backend: Backend, _ shape: Shape) throws {
        let data = Self.timeline(middleRecord: shape.record(depth: 70))
        let output = try Differential.lazy { try backend.decode(AppBskyFeedGetTimeline.Output.self, data) }
        try #require(output.feed.count == 3)
        let record = output.feed[1].post.record
        #expect(record.decoded(AppBskyFeedPost.self) == nil)
        #expect(throws: (any Error).self) { _ = try record.decode(as: AppBskyFeedPost.self) }
        #expect(record.decodingFailure?.reason == .nestingDepthExceeded)
        // The neighbours still decode on demand and report no failure.
        #expect(output.feed[0].post.record.decodingFailure == nil)
        #expect(try output.feed[0].post.record.decode(as: AppBskyFeedPost.self).text == "before")
    }

    // MARK: - Other unknown slots

    @Test("an over-deep quoted record degrades inside its embed", arguments: Backend.allCases)
    func quotedRecordDegradesInsideEmbed(_ backend: Backend) throws {
        let quoted = Shape.unregisteredType.record(depth: 70)
        let embed = """
        {"$type":"app.bsky.embed.record#view","record":{"$type":"app.bsky.embed.record#viewRecord",\
        "uri":"at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/app.bsky.feed.post/quoted",\
        "cid":"bafyreidfayvfuwqa7qlnopdjiqrxzs6blmoeu4rujcjtnci5beludirz2a",\
        "author":{"did":"did:plc:aaaaaaaaaaaaaaaaaaaaaaaa","handle":"alice.test"},\
        "value":\(quoted),"indexedAt":"2026-04-01T00:00:01Z"}}
        """
        let item = """
        {"post":{"uri":"at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/app.bsky.feed.post/quoting",\
        "cid":"bafyreidfayvfuwqa7qlnopdjiqrxzs6blmoeu4rujcjtnci5beludirz2a",\
        "author":{"did":"did:plc:aaaaaaaaaaaaaaaaaaaaaaaa","handle":"alice.test"},\
        "record":\(Self.normalRecord("quoting")),"embed":\(embed),"indexedAt":"2026-04-01T00:00:01Z"}}
        """
        let data = Data((#"{"feed":["# + item + "]}").utf8)
        let output = try backend.decode(AppBskyFeedGetTimeline.Output.self, data)
        let post = output.feed[0].post

        // The quoting post is still a normal post.
        #expect(post.record.decoded(AppBskyFeedPost.self)?.text == "quoting")

        guard case let .appBskyEmbedRecordView(view)? = post.embed,
              case let .appBskyEmbedRecordViewRecord(viewRecord) = view.record
        else {
            Issue.record("Expected a record embed view, got \(String(describing: post.embed))")
            return
        }
        #expect(viewRecord.value.decodingFailure?.reason == .nestingDepthExceeded)
    }
}
