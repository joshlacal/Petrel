import Foundation
@testable import Petrel
import PetrelCore
import Testing

/// Edge cases asserted identically on the NewCodable and Foundation backends.
@Suite("NewCodable vs Foundation edge cases")
struct NewCodableBackendEdgeCaseTests {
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

        func encode<T: Encodable>(_ value: T) throws -> Data {
            switch self {
            case .newCodable: try Differential.encodeNewCodable(value)
            case .foundation: try Differential.encodeFoundation(value)
            }
        }
    }

    private static let cid = "bafyreidh754j3y7isnikzv2itrkywmhrfqcx646hl6w5r62wqecioychoi"

    // MARK: Escaped keys

    @Test("escaped \\u0024type key dispatches typed structs and unions", arguments: Backend.allCases)
    func escapedTypeKey(_ backend: Backend) throws {
        let json = Data(#"""
        {"$type":"app.bsky.feed.post","text":"escaped","createdAt":"2026-04-01T00:00:00Z",
         "embed":{"$type":"app.bsky.embed.external","external":{"uri":"https://catbird.blue","title":"t","description":"d"}},
         "facets":[{"index":{"byteStart":0,"byteEnd":1},"features":[{"$type":"app.bsky.richtext.facet#tag","tag":"x"}]}],
         "textExtra":1}
        """#.utf8)
        let post = try backend.decode(AppBskyFeedPost.self, json)
        #expect(post.text == "escaped")
        guard case let .appBskyEmbedExternal(external) = post.embed else {
            Issue.record("escaped $type did not dispatch the embed union: \(String(describing: post.embed))")
            return
        }
        #expect(external.external.title == "t")
        guard case .appBskyRichtextFacetTag = post.facets?.first?.features.first else {
            Issue.record("escaped $type did not dispatch the facet feature union")
            return
        }
        // An escaped non-$type key is an ordinary unknown field.
        #expect(post.extraFields["textExtra"] == .integer(1))
        #expect(post.extraFields["$type"] == nil)

        // ATProtocolUnknown routes on the unescaped type identifier in both modes.
        let unknown = try backend.decode(ATProtocolUnknown.self, json)
        #expect(unknown.typeIdentifier == AppBskyFeedPost.typeIdentifier)
        let lazyUnknown = try Differential.lazy { try backend.decode(ATProtocolUnknown.self, json) }
        #expect(lazyUnknown.typeIdentifier == AppBskyFeedPost.typeIdentifier)
        #expect(try lazyUnknown.decode(as: AppBskyFeedPost.self) == post)

        // Backends agree.
        #expect(try Differential.decodeNewCodable(AppBskyFeedPost.self, json) == Differential.decodeFoundation(AppBskyFeedPost.self, json))
    }

    @Test("escaped $type value is unescaped before dispatch", arguments: Backend.allCases)
    func escapedTypeValue(_ backend: Backend) throws {
        let json = Data(#"{"$type":"app.bsky.feed.post","text":"v","createdAt":"2026-04-01T00:00:00Z"}"#.utf8)
        let unknown = try backend.decode(ATProtocolUnknown.self, json)
        #expect(unknown.typeIdentifier == "app.bsky.feed.post")
        #expect(try unknown.decode(as: AppBskyFeedPost.self).text == "v")
    }

    // MARK: Depth limit

    private static func nestedArrays(_ depth: Int) -> Data {
        Data((String(repeating: "[", count: depth) + "1" + String(repeating: "]", count: depth)).utf8)
    }

    private static func nestedObjects(_ depth: Int) -> Data {
        Data((String(repeating: #"{"a":"#, count: depth) + "1" + String(repeating: "}", count: depth)).utf8)
    }

    /// Exact boundary: `maxDecodingDepth` (64) nested containers decode and
    /// `maxDecodingDepth + 1` throw, for arrays and objects, on both backends.
    /// An off-by-one in either backend's guard fails here.
    @Test("ATProtoData accepts exactly maxDecodingDepth containers and rejects one more", arguments: Backend.allCases)
    func depthLimit(_ backend: Backend) throws {
        let limit = ATProtoData.maxDecodingDepth
        #expect(limit == 64)
        for depth in [limit - 1, limit] {
            _ = try backend.decode(ATProtoData.self, Self.nestedArrays(depth))
            _ = try backend.decode(ATProtoData.self, Self.nestedObjects(depth))
        }
        for depth in [limit + 1, limit + 2] {
            #expect(throws: (any Error).self, "arrays depth \(depth)") {
                _ = try backend.decode(ATProtoData.self, Self.nestedArrays(depth))
            }
            #expect(throws: (any Error).self, "objects depth \(depth)") {
                _ = try backend.decode(ATProtoData.self, Self.nestedObjects(depth))
            }
        }
    }

    @Test("backends agree on accept/reject at every depth around the limit")
    func depthLimitDifferential() throws {
        let limit = ATProtoData.maxDecodingDepth
        for depth in (limit - 2) ... (limit + 2) {
            for (shape, data) in [("arrays", Self.nestedArrays(depth)), ("objects", Self.nestedObjects(depth))] {
                let nc = Result { try Differential.decodeNewCodable(ATProtoData.self, data) }
                let fd = Result { try Differential.decodeFoundation(ATProtoData.self, data) }
                switch (nc, fd) {
                case let (.success(a), .success(b)):
                    #expect(a == b, "\(shape) depth \(depth): decoded values differ")
                case (.failure, .failure):
                    break
                default:
                    Issue.record("\(shape) depth \(depth): NewCodable \(nc) vs Foundation \(fd)")
                }
            }
        }
    }

    @Test("pathologically deep input (10,000 levels) is rejected, not recursed through", arguments: Backend.allCases)
    func pathologicalDepth(_ backend: Backend) throws {
        #expect(throws: (any Error).self) { _ = try backend.decode(ATProtoData.self, Self.nestedArrays(10000)) }
        // Same bound for unknown-field capture inside a typed record.
        let deepExtra = Data((#"{"$type":"app.bsky.feed.post","text":"d","createdAt":"2026-04-01T00:00:00Z","x":"# + String(decoding: Self.nestedArrays(10000), as: UTF8.self) + "}").utf8)
        #expect(throws: (any Error).self) { _ = try backend.decode(AppBskyFeedPost.self, deepExtra) }
    }

    @Test("NewCodable decodes depth-64 ATProtoData on a 512 KiB thread stack")
    func depthLimitOnDefaultStack() throws {
        let limit = ATProtoData.maxDecodingDepth
        _ = try Differential.decodeNewCodable(ATProtoData.self, Self.nestedArrays(limit - 1))
        _ = try Differential.decodeNewCodable(ATProtoData.self, Self.nestedArrays(limit))
        _ = try Differential.decodeNewCodable(ATProtoData.self, Self.nestedObjects(limit))
    }

    @Test("depth limit holds for lazily captured unknowns", arguments: Backend.allCases)
    func lazyDepthLimit(_ backend: Backend) throws {
        let deep = Data((#"{"$type":"com.example.deep","v":"# + String(decoding: Self.nestedArrays(10000), as: UTF8.self) + "}").utf8)
        // Lazy capture may defer the error, but the value must never materialise.
        do {
            let slot = try Differential.lazy { try backend.decode(ATProtocolUnknown.self, deep) }
            #expect(throws: (any Error).self) { _ = try slot.decode(as: ATProtoData.self) }
        } catch {
            // Rejected at capture time: acceptable.
        }
    }

    // MARK: Malformed lazy capture

    @Test("malformed JSON is rejected under .lazy capture", arguments: Backend.allCases)
    func malformedLazyCapture(_ backend: Backend) {
        let cases = [
            #"{"$type":"com.example.x","a":[1,2}"#,
            #"{"$type":"com.example.x","a":"unterminated}"#,
            #"{"$type":"com.example.x","a":tru}"#,
            #"{"$type":"com.example.x","a":01}"#,
            #"{"$type":"com.example.x","a":"\x"}"#,
            #"{"$type":"com.example.x","a":1"#,
            #"{"$type":"com.example.x" "a":1}"#,
        ]
        for text in cases {
            let data = Data(text.utf8)
            #expect(throws: (any Error).self, "\(backend): \(text)") {
                _ = try Differential.lazy { try backend.decode(ATProtocolUnknown.self, data) }
            }
            let wrapped = Data((#"{"$type":"app.bsky.notification.listNotifications#notification","uri":"at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3lahs2x7c2c2a","cid":"\#(Self.cid)","author":{"did":"did:plc:z72i7hdynmk6r22z27h6tvur","handle":"bsky.app"},"reason":"like","isRead":false,"indexedAt":"2026-04-01T00:00:00Z","record":"# + text + "}").utf8)
            #expect(throws: (any Error).self, "\(backend) nested: \(text)") {
                _ = try Differential.lazy { try backend.decode(AppBskyNotificationListNotifications.Notification.self, wrapped) }
            }
        }
    }

    /// Intentional backend policy contrast: NewCodable plain `ATProtoData` and
    /// unregistered/fallback or `.lazy` `ATProtocolUnknown` paths uniformly enforce strict
    /// RFC 8259 JSON (rejecting trailing commas at every nesting depth `0..64`), whereas
    /// registered-`$type` typed records (without `extraFields`) remain lenient on the hot
    /// typed path (matching Apple Foundation's pre-OS-26 `JSONDecoder` fallback).
    @Test("trailing comma: NewCodable strictly rejects ATProtoData and unregistered/lazy ATProtocolUnknown; registered typed hot path and Foundation accept")
    func trailingCommaDivergence() throws {
        let objData = Data(#"{"$type":"com.example.x","a":1,}"#.utf8)
        let arrData = Data(#"[1,]"#.utf8)
        let registeredData = Data(#"{"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-04-01T00:00:00Z",}"#.utf8)

        // NewCodable strictly rejects on ATProtoData and unregistered/lazy ATProtocolUnknown.
        #expect(throws: (any Error).self) {
            _ = try Differential.decodeNewCodable(ATProtoData.self, objData)
        }
        #expect(throws: (any Error).self) {
            _ = try Differential.decodeNewCodable(ATProtoData.self, arrData)
        }
        #expect(throws: (any Error).self) {
            _ = try Differential.decodeNewCodable(ATProtocolUnknown.self, objData)
        }
        #expect(throws: (any Error).self) {
            _ = try Differential.decodeNewCodable(ATProtocolUnknown.self, arrData)
        }
        #expect(throws: (any Error).self) {
            _ = try Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, objData) }
        }
        #expect(throws: (any Error).self) {
            _ = try Differential.lazy { try ATProtoDecoding.decodeStrict(ATProtocolUnknown.self, from: objData) }
        }

        // Registered `$type` eager typed hot path accepts a single trailing comma on both backends;
        // `.lazy` raw-slice capture still strictly rejects on NewCodable.
        let ncRegistered = try Differential.eager { try Differential.decodeNewCodable(ATProtocolUnknown.self, registeredData) }
        let fdRegistered = try Differential.eager { try Differential.decodeFoundation(ATProtocolUnknown.self, registeredData) }
        #expect(ncRegistered == fdRegistered)
        #expect(ncRegistered.decoded(AppBskyFeedPost.self)?.text == "hi")
        #expect(throws: (any Error).self) {
            _ = try Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, registeredData) }
        }

        // Foundation fallback accepts single trailing commas and decodes the payload.
        let fdObj = try Differential.decodeFoundation(ATProtoData.self, objData)
        #expect(fdObj == .object(["$type": .string("com.example.x"), "a": .integer(1)]))
        let fdArr = try Differential.decodeFoundation(ATProtoData.self, arrData)
        #expect(fdArr == .array([.integer(1)]))
        let fdLazy = try Differential.lazy { try Differential.decodeFoundation(ATProtocolUnknown.self, objData) }
        #expect(try fdLazy.toData() == fdObj)
    }

    // MARK: Lazy unknown nested in a typed parent

    @Test("lazy unknown nested inside a typed parent round-trips", arguments: Backend.allCases)
    func lazyUnknownInTypedParent(_ backend: Backend) throws {
        let json = Data(#"""
        {"uri":"at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3lahs2x7c2c2a","cid":"\#(Self.cid)",
         "author":{"did":"did:plc:z72i7hdynmk6r22z27h6tvur","handle":"bsky.app"},
         "record":{"text":"inner","$type":"app.bsky.feed.post","createdAt":"2026-04-01T00:00:00Z","future":{"n":9007199254740993}},
         "embed":{"$type":"com.example.future#view","payload":[1,{"$link":"\#(Self.cid)"},null]},
         "indexedAt":"2026-04-01T00:00:01Z"}
        """#.utf8)
        let eager = try Differential.eager { try backend.decode(AppBskyFeedDefs.PostView.self, json) }
        let lazy = try Differential.lazy { try backend.decode(AppBskyFeedDefs.PostView.self, json) }
        // A lazily captured record never `==` an eagerly typed one by design (see
        // `ATProtocolUnknownDecodingMode.lazy`); compare data-model values instead.
        #expect(try lazy.record.toData() == eager.record.toData())
        #expect(try Differential.semanticallyEqual(Differential.encodeFoundation(lazy), Differential.encodeFoundation(eager)))
        #expect(lazy.record.typeIdentifier == AppBskyFeedPost.typeIdentifier)
        #expect(try lazy.record.decode(as: AppBskyFeedPost.self).text == "inner")
        #expect(try lazy.record.decode(as: AppBskyFeedPost.self).extraFields["future"] == .object(["n": .integer(9_007_199_254_740_993)]))
        guard case let .unexpected(unknownEmbed) = lazy.embed else {
            Issue.record("unknown embed did not land in .unexpected")
            return
        }
        #expect(unknownEmbed.typeIdentifier == "com.example.future#view")

        for encoder in Backend.allCases {
            let encoded = try encoder.encode(lazy)
            #expect(try Differential.semanticallyEqual(encoded, json), "\(backend) decode → \(encoder) encode")
            #expect(try Differential.semanticallyEqual(Differential.encodeFoundation(backend.decode(AppBskyFeedDefs.PostView.self, encoded)), json))
        }
    }

    // MARK: Integers

    @Test("int64 values beyond 2^53 decode and re-encode exactly", arguments: Backend.allCases)
    func largeIntegers(_ backend: Backend) throws {
        let values: [Int] = [9_007_199_254_740_993, Int.max, Int.min, -9_007_199_254_740_993]
        for value in values {
            let data = Data(#"{"v":\#(value)}"#.utf8)
            let decoded = try backend.decode(ATProtoData.self, data)
            #expect(decoded == .object(["v": .integer(value)]), "\(backend) \(value)")
            let encoded = try String(decoding: backend.encode(decoded), as: UTF8.self)
            #expect(encoded.contains("\(value)"), "\(backend) re-encode \(value): \(encoded)")
        }
        // Typed Int field.
        let view = Data(#"{"uri":"at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3lahs2x7c2c2a","cid":"\#(Self.cid)","author":{"did":"did:plc:z72i7hdynmk6r22z27h6tvur","handle":"bsky.app"},"record":{"$type":"com.example.x"},"likeCount":9007199254740993,"indexedAt":"2026-04-01T00:00:01Z"}"#.utf8)
        let post = try backend.decode(AppBskyFeedDefs.PostView.self, view)
        #expect(post.likeCount == 9_007_199_254_740_993)
        // One past Int64 is rejected rather than rounded.
        #expect(throws: (any Error).self) { _ = try backend.decode(ATProtoData.self, Data(#"{"v":9223372036854775808}"#.utf8)) }
    }

    /// Intentional backend parity contrast on non-exact float-to-integer edge cases:
    /// 1. Sub-ULP fractions (`1.00000000000000001`, `9007199254740992.5`, `1e-9999`):
    ///    Foundation's `JSONDecoder` coerces all three to `Int` (`1`, `9007199254740992`, `0`)
    ///    even under `ATProtoDecoding.decodeStrict`, whereas NewCodable's exact decimal
    ///    decomposition in `ATProtoData` keeps them fractional (`.float` lenient, rejected in
    ///    `decodeStrict`).
    /// 2. Typed `Int` fields with decimal-notation numbers at or above `2^53`
    ///    (`9007199254740993.0`, `-9007199254740993.0`, `9007199254740992.5`):
    ///    NewCodable (`ParserState._slowpath_decodeIntegerFromFloat`) strictly rejects
    ///    precision-losing float-to-integer conversions (`magnitude >= 2^53`), while Foundation
    ///    coerces them (silently dropping `.5` on `9007199254740992.5`). Plain integer syntax
    ///    (`9007199254740993`) and exact decimal `ATProtoData` (`9007199254740993.0`) remain exact.
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("non-exact float-to-integer edge cases: NewCodable strictly rejects precision-losing floats while Foundation coerces them")
    func nonExactFloatToIntegerEdgeCases() throws {
        // 3 sub-ULP fractional literals on ATProtoData: NewCodable rejects in strict mode
        // (and preserves `.float` in lenient mode); Foundation coerces to `.integer` in both.
        let subULPFractions: [(literal: String, expectedFloat: Double, foundationCoercedInt: Int)] = [
            ("1.00000000000000001", 1.0, 1),
            ("9007199254740992.5", 9_007_199_254_740_992.0, 9_007_199_254_740_992),
            ("1e-9999", 0.0, 0),
        ]
        for entry in subULPFractions {
            let data = Data(#"{"v":\#(entry.literal)}"#.utf8)
            #expect(
                try Differential.decodeNewCodable(ATProtoData.self, data) == .object(["v": .float(entry.expectedFloat)]),
                "NewCodable lenient \(entry.literal)"
            )
            #expect(throws: (any Error).self, "NewCodable strict must reject \(entry.literal)") {
                _ = try Differential.decodeStrictNewCodable(ATProtoData.self, data)
            }
            #expect(
                try Differential.decodeFoundation(ATProtoData.self, data) == .object(["v": .integer(entry.foundationCoercedInt)]),
                "Foundation lenient coerces \(entry.literal)"
            )
            #expect(
                try Differential.decodeStrictFoundation(ATProtoData.self, data) == .object(["v": .integer(entry.foundationCoercedInt)]),
                "Foundation strict coerces \(entry.literal)"
            )
        }

        // Typed required `Int` field (`AppBskyRichtextFacet.ByteSlice.byteStart`) with float-syntax
        // numbers >= 2^53: NewCodable rejects precision-losing float-to-Int coercion, whereas
        // Foundation coerces them.
        let typedFloatToIntCases: [(literal: String, foundationCoercedInt: Int)] = [
            ("9007199254740993.0", 9_007_199_254_740_993),
            ("-9007199254740993.0", -9_007_199_254_740_993),
            ("9007199254740992.5", 9_007_199_254_740_992),
        ]
        for entry in typedFloatToIntCases {
            let sliceJSON = Data(#"{"byteStart":\#(entry.literal),"byteEnd":1}"#.utf8)
            #expect(throws: (any Error).self, "NewCodable typed Int must reject \(entry.literal)") {
                _ = try Differential.decodeNewCodable(AppBskyRichtextFacet.ByteSlice.self, sliceJSON)
            }
            let fdSlice = try Differential.decodeFoundation(AppBskyRichtextFacet.ByteSlice.self, sliceJSON)
            #expect(fdSlice.byteStart == entry.foundationCoercedInt, "Foundation typed Int coerces \(entry.literal)")
        }

        // Exact mathematical integer `9007199254740993.0` on ATProtoData stays exact on both backends.
        let exactAbove2Pow53 = Data(#"{"v":9007199254740993.0}"#.utf8)
        #expect(try Differential.decodeStrictNewCodable(ATProtoData.self, exactAbove2Pow53) == .object(["v": .integer(9_007_199_254_740_993)]))
        #expect(try Differential.decodeStrictFoundation(ATProtoData.self, exactAbove2Pow53) == .object(["v": .integer(9_007_199_254_740_993)]))
    }

    // MARK: $bytes / $link

    @Test("$bytes and $link objects decode to bytes/link on both backends", arguments: Backend.allCases)
    func bytesAndLink(_ backend: Backend) throws {
        let data = Data(#"{"b":{"$bytes":"aGVsbG8"},"l":{"$link":"\#(Self.cid)"},"blob":{"$type":"blob","ref":{"$link":"\#(Self.cid)"},"mimeType":"image/png","size":5}}"#.utf8)
        let value = try backend.decode(ATProtoData.self, data)
        guard case let .object(fields) = value else {
            Issue.record("not an object")
            return
        }
        #expect(fields["b"]?.bytesValue?.data == Data("hello".utf8))
        #expect(fields["l"]?.linkValue?.cid.string == Self.cid)
        #expect(try Differential.decodeNewCodable(ATProtoData.self, data) == Differential.decodeFoundation(ATProtoData.self, data))
        let encoded = try backend.encode(value)
        #expect(try backend.decode(ATProtoData.self, encoded) == value)
        #expect(try Differential.semanticallyEqual(encoded, data))

        let blob = try backend.decode(Blob.self, Data(#"{"$type":"blob","ref":{"$link":"\#(Self.cid)"},"mimeType":"image/png","size":5}"#.utf8))
        #expect(blob.ref?.cid.string == Self.cid)
        #expect(blob.size == 5)

        // Malformed $link / $bytes payloads are rejected on both backends.
        #expect(throws: (any Error).self) { _ = try backend.decode(ATProtoLink.self, Data(#"{"$link":"not-a-cid"}"#.utf8)) }
        #expect(throws: (any Error).self) { _ = try backend.decode(Bytes.self, Data(#"{"$bytes":"!!!"}"#.utf8)) }
    }

    // MARK: Nullable required fields

    @Test("nullable required field: null accepted, absence rejected", arguments: Backend.allCases)
    func nullableRequired(_ backend: Backend) throws {
        typealias RepoOp = ComAtprotoSyncSubscribeRepos.RepoOp
        let explicitNull = try backend.decode(RepoOp.self, Data(#"{"action":"delete","path":"app.bsky.feed.post/3lahs2x7c2c2a","cid":null}"#.utf8))
        #expect(explicitNull.cid == nil)
        #expect(explicitNull.action == "delete")

        let present = try backend.decode(RepoOp.self, Data(#"{"action":"create","path":"app.bsky.feed.post/3lahs2x7c2c2a","cid":{"$link":"\#(Self.cid)"}}"#.utf8))
        #expect(present.cid?.cid.string == Self.cid)

        #expect(throws: (any Error).self) {
            _ = try backend.decode(RepoOp.self, Data(#"{"action":"delete","path":"app.bsky.feed.post/3lahs2x7c2c2a"}"#.utf8))
        }

        // Re-encoding keeps the explicit null so the field stays present.
        let encoded = try String(decoding: backend.encode(explicitNull), as: UTF8.self)
        #expect(encoded.contains(#""cid":null"#), "\(backend): \(encoded)")
        #expect(try backend.decode(RepoOp.self, Data(encoded.utf8)) == explicitNull)
    }
}
