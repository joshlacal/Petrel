import Foundation
@testable import Petrel
import PetrelCore
import Testing

/// `ATProtoDecoding.withGenericUnknownDecoding` builds every unknown slot as `ATProtoData` on the
/// `swift-serialization` backend. The reference is the Foundation backend in `.lazy` mode, which
/// has always materialized generic slots: both must give equal values, equal re-encoded JSON, and
/// the same accept/reject decision on malformed slot payloads.
@Suite("Generic unknown decoding: swift-serialization vs Foundation")
struct GenericUnknownDecodingTests {
    // MARK: Fixtures

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PetrelTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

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

    private static let cid = "bafyreidh754j3y7isnikzv2itrkywmhrfqcx646hl6w5r62wqecioychoi"
    private static let blobCID = "bafkreihwihm6kpd6zuwhhlro75p5qks5qtrcu55jp3gddbfjsieiv7wuka"
    private static let did = "did:plc:z72i7hdynmk6r22z27h6tvur"

    /// Post records covering `$bytes`, `$link`, blobs, a nested unknown `$type`, extension
    /// fields, and integers at the edge of the AT data model range.
    private static let records: [String] = [
        #"{"$type":"app.bsky.feed.post","text":"plain","createdAt":"2026-11-11T10:00:00.000Z"}"#,
        #"{"$type":"app.bsky.feed.post","text":"Hello é 😀 \"q\"","createdAt":"2026-11-11T10:00:00.000Z","langs":["en"],"embed":{"$type":"app.bsky.embed.images","images":[{"alt":"a","image":{"$type":"blob","ref":{"$link":"\#(blobCID)"},"mimeType":"image/jpeg","size":123456},"aspectRatio":{"width":800,"height":600}}]},"xFutureField":{"nested":[1,true,null,"ok",-9007199254740991]}}"#,
        #"{"$type":"com.example.future.thing","payload":{"n":9007199254740993,"neg":-9223372036854775808,"b":{"$bytes":"aGVsbG8"},"l":{"$link":"\#(cid)"},"inner":{"$type":"com.example.other#view","deep":[[{"k":"v"}]]}}}"#,
        #"{"$type":"app.bsky.feed.post","text":"quote","createdAt":"2026-11-11T10:00:00.000Z","embed":{"$type":"app.bsky.embed.record","record":{"uri":"at://\#(did)/app.bsky.feed.post/3lahs2x7c2c2a","cid":"\#(cid)"}},"z":{},"a":[]}"#,
    ]

    private static func timeline(_ records: [String]) -> Data {
        let author = #"{"did":"\#(did)","handle":"bsky.app","labels":[]}"#
        let items = records.enumerated().map { index, record in
            #"{"post":{"uri":"at://\#(did)/app.bsky.feed.post/3lahs2x7c2c\#(index)a","cid":"\#(cid)","author":\#(author),"record":\#(record),"indexedAt":"2026-11-11T10:00:01.123Z","labels":[]}}"#
        }
        return Data(#"{"cursor":"c","feed":[\#(items.joined(separator: ","))]}"#.utf8)
    }

    private static func getRecord(_ value: String) -> Data {
        Data(#"{"uri":"at://\#(did)/com.example.future.thing/3lahs2x7c2c2m","cid":"\#(cid)","value":\#(value)}"#.utf8)
    }

    // MARK: Helpers

    private static func genericNewCodable<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try ATProtoDecoding.withGenericUnknownDecoding {
            try PetrelJSON.decode(type, from: data)
        }
    }

    private static func genericFoundation<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try Differential.decodeFoundation(type, data)
        }
    }

    private static func isMaterialized(_ unknown: ATProtocolUnknown) -> Bool {
        if case .data = unknown._storage {
            return true
        }
        return false
    }

    /// `ATProtoData` objects are dictionaries, so JSON key order follows each dictionary's own
    /// storage order and is not a property of the value: two equal values may emit keys in a
    /// different order. JSON is therefore compared order-insensitively on every encoder pair,
    /// and the canonical DAG-CBOR encoding is compared byte for byte.
    private static func assertSameEncodings<T: Encodable & DAGCBOREncodable>(
        _ generic: T,
        _ reference: T,
        _ label: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let genericNC = try Differential.encodeNewCodable(generic)
        let referenceNC = try Differential.encodeNewCodable(reference)
        let genericFD = try Differential.encodeFoundation(generic)
        let referenceFD = try Differential.encodeFoundation(reference)
        #expect(try Differential.semanticallyEqual(genericNC, referenceNC), "\(label): NewCodable re-encode differs", sourceLocation: sourceLocation)
        #expect(try Differential.semanticallyEqual(genericFD, referenceFD), "\(label): Foundation re-encode differs", sourceLocation: sourceLocation)
        #expect(try Differential.semanticallyEqual(genericNC, referenceFD), "\(label): cross-backend JSON differs", sourceLocation: sourceLocation)
        // JSON accepts values DAG-CBOR cannot carry (floats, nesting past the CBOR limit): both
        // values must then fail the same way.
        switch (Result { try DAGCBOR.encode(generic) }, Result { try DAGCBOR.encode(reference) }) {
        case let (.success(g), .success(r)):
            #expect(g == r, "\(label): DAG-CBOR differs", sourceLocation: sourceLocation)
        case let (.failure(g), .failure(r)):
            #expect(String(describing: g) == String(describing: r), "\(label): DAG-CBOR errors differ", sourceLocation: sourceLocation)
        default:
            Issue.record("\(label): only one value encodes as DAG-CBOR", sourceLocation: sourceLocation)
        }
    }

    /// Decodes `data` both ways and checks values, storage and re-encoded JSON.
    private static func assertTimelineParity(
        _ data: Data,
        _ label: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let generic = try genericNewCodable(AppBskyFeedGetTimeline.Output.self, data)
        let reference = try genericFoundation(AppBskyFeedGetTimeline.Output.self, data)
        #expect(!generic.feed.isEmpty, "\(label): empty feed", sourceLocation: sourceLocation)
        for item in generic.feed {
            #expect(isMaterialized(item.post.record), "\(label): slot not materialized", sourceLocation: sourceLocation)
        }
        #expect(generic.feed == reference.feed, "\(label): values differ", sourceLocation: sourceLocation)

        try assertSameEncodings(generic, reference, label, sourceLocation: sourceLocation)
    }

    // MARK: Value parity

    @Test("Synthetic slots: bytes, link, blob, nested unknown $type, extension fields")
    func syntheticTimeline() throws {
        try Self.assertTimelineParity(Self.timeline(Self.records), "synthetic")
    }

    @Test("Benchmark fixtures", arguments: [
        "Benchmarks/SwiftSerialization/Sources/SerializationBench/Fixtures/timeline-valid-50.json",
        "Benchmarks/SwiftSerialization/Sources/SerializationBench/Fixtures/timeline-real.json",
        "kotlin/src/benchmark/resources/sample_timeline_50_posts.json",
    ])
    func benchmarkFixture(_ path: String) throws {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent(path))
        try Self.assertTimelineParity(data, path)
    }

    @Test("Recorded thread")
    func recordedThread() throws {
        let data = try Self.recorded("thread-bsky-announcement")
        let generic = try Self.genericNewCodable(AppBskyFeedGetPostThread.Output.self, data)
        let reference = try Self.genericFoundation(AppBskyFeedGetPostThread.Output.self, data)
        #expect(generic.thread == reference.thread)
        try Self.assertSameEncodings(generic, reference, "thread")
    }

    @Test("Recorded author feeds", arguments: ["author-feed-bsky", "author-feed-jp", "author-feed-arabic"])
    func recordedAuthorFeed(_ name: String) throws {
        let data = try Self.recorded(name)
        let generic = try Self.genericNewCodable(AppBskyFeedGetAuthorFeed.Output.self, data)
        let reference = try Self.genericFoundation(AppBskyFeedGetAuthorFeed.Output.self, data)
        for item in generic.feed {
            #expect(Self.isMaterialized(item.post.record), "\(name): slot not materialized")
        }
        #expect(generic.feed == reference.feed)
        try Self.assertSameEncodings(generic, reference, name)
    }

    @Test("Plain .lazy on swift-serialization still keeps raw JSON")
    func plainLazyUnchanged() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }
        let out = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try PetrelJSON.decode(AppBskyFeedGetTimeline.Output.self, from: Self.timeline(Self.records))
        }
        for item in out.feed {
            if case .rawJSON = item.post.record._storage {} else {
                Issue.record("lazy slot was not kept as raw JSON")
            }
        }
    }

    @Test("Scope ends with the closure")
    func scopeIsBounded() throws {
        let data = Self.timeline(Self.records)
        _ = try ATProtoDecoding.withGenericUnknownDecoding {
            try PetrelJSON.decode(AppBskyFeedGetTimeline.Output.self, from: data)
        }
        let eager = try PetrelJSON.decode(AppBskyFeedGetTimeline.Output.self, from: data)
        #expect(eager.feed[0].post.record.decoded(AppBskyFeedPost.self) != nil)
    }

    // MARK: Accept/reject parity

    /// Slot payloads covering CID link validity, `$bytes`, integer bounds, non-integer numbers,
    /// duplicate keys, malformed special objects and nesting depth.
    private static let slotPayloads: [String] = {
        var payloads = [
            #"{"l":{"$link":"not-a-cid"}}"#,
            #"{"l":{"$link":"\#(cid)","extra":1}}"#,
            #"{"l":{"$link":123}}"#,
            #"{"b":{"$bytes":"!!!"}}"#,
            #"{"b":{"$bytes":"aGVsbG8="}}"#,
            #"{"b":{"$bytes":"aGVsbG8","x":true}}"#,
            #"{"n":18446744073709551616}"#,
            #"{"n":9223372036854775808}"#,
            #"{"n":-9223372036854775809}"#,
            #"{"n":1.5}"#,
            #"{"n":1e3}"#,
            #"{"n":-0}"#,
            #"{"a":1,"a":2}"#,
            #"{"$type":"app.bsky.feed.post","$type":"x.y.z"}"#,
            #"{"$type":5}"#,
            #"{"blob":{"$type":"blob","ref":{"$link":"\#(blobCID)"},"mimeType":"image/png","size":-1}}"#,
            #"{"s":"\ud800"}"#,
            #"[1,2,3]"#,
            #""string""#,
            #"null"#,
        ]
        let depth = ATProtoData.maxDecodingDepth
        for levels in [depth - 2, depth - 1, depth, depth + 1, depth + 8] {
            payloads.append(String(repeating: #"{"a":"#, count: levels) + "1" + String(repeating: "}", count: levels))
        }
        return payloads
    }()

    @Test("Same accept/reject decision and value on malformed slots", arguments: Array(0 ..< 25))
    func slotParity(_ index: Int) throws {
        try #require(Self.slotPayloads.count == 25)
        let payload = Self.slotPayloads[index]
        let data = Self.getRecord(payload)
        let generic = Result { try Self.genericNewCodable(ComAtprotoRepoGetRecord.Output.self, data) }
        let reference = Result { try Self.genericFoundation(ComAtprotoRepoGetRecord.Output.self, data) }
        switch (generic, reference) {
        case let (.success(g), .success(r)):
            #expect(Self.isMaterialized(g.value), "payload \(index) not materialized")
            #expect(g.value == r.value, "payload \(index) values differ: \(payload)")
            #expect(g.value.decodingFailure == r.value.decodingFailure, "payload \(index) degradation differs")
            try Self.assertSameEncodings(g, r, "payload \(index)")
        case (.failure, .failure):
            break
        case let (.success, .failure(error)):
            Issue.record("payload \(index) accepted by generic path, rejected by Foundation (\(error)): \(payload)")
        case let (.failure(error), .success):
            Issue.record("payload \(index) rejected by generic path (\(error)), accepted by Foundation: \(payload)")
        }
    }

    /// Foundation's `JSONDecoder` tolerates a trailing comma; the `swift-serialization` backend
    /// rejects it in every mode (eager and `.lazy` alike). The generic path keeps that backend's
    /// rule rather than adopting Foundation's.
    @Test("Trailing comma: rejected as by the swift-serialization eager and lazy paths")
    func trailingComma() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }
        let data = Self.getRecord(#"{"t":[1,],"u":2}"#)
        #expect(throws: (any Error).self) { try PetrelJSON.decode(ComAtprotoRepoGetRecord.Output.self, from: data) }
        #expect(throws: (any Error).self) {
            try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
                try PetrelJSON.decode(ComAtprotoRepoGetRecord.Output.self, from: data)
            }
        }
        #expect(throws: (any Error).self) { try Self.genericNewCodable(ComAtprotoRepoGetRecord.Output.self, data) }
    }

    @Test("Strict decoding still rejects over-deep slots")
    func strictDepth() throws {
        let depth = ATProtoData.maxDecodingDepth + 1
        let payload = String(repeating: #"{"a":"#, count: depth) + "1" + String(repeating: "}", count: depth)
        let data = Self.getRecord(payload)
        #expect(throws: (any Error).self) {
            try ATProtoDecoding.withGenericUnknownDecoding {
                try ATProtoDecoding.decodeStrict(ComAtprotoRepoGetRecord.Output.self, from: data)
            }
        }
    }

    // MARK: DAG-CBOR

    @Test("DAG-CBOR slots materialize as ATProtoData with the same value")
    func dagCBORSlot() throws {
        let json = Self.getRecord(Self.records[2])
        let eager = try PetrelJSON.decode(ComAtprotoRepoGetRecord.Output.self, from: json)
        let cbor = try DAGCBOR.encode(eager)
        let generic = try ATProtoDecoding.withGenericUnknownDecoding {
            try ComAtprotoRepoGetRecord.Output.decodedFromDAGCBOR(cbor)
        }
        let reference = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try _PetrelSerializationBackendControl.withFoundationFallback {
                try ComAtprotoRepoGetRecord.Output.decodedFromDAGCBOR(cbor)
            }
        }
        #expect(Self.isMaterialized(generic.value))
        #expect(generic.value == reference.value)
        #expect(try DAGCBOR.encode(generic) == cbor)
        #expect(try DAGCBOR.encode(reference) == cbor)
    }
}
