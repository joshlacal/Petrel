import Foundation
@testable import Petrel
import Testing

/// A DAG-CBOR map with a non-ASCII key gets an extra check for keys that differ in bytes but
/// compare equal as Swift strings. The first candidate of the 0.2 serializer repeated that check
/// for every enclosing map, so the cost doubled with each nesting level: about 100 bytes holding
/// 26 nested maps took seconds. These tests feed that input to each Petrel entry point that reads
/// DAG-CBOR from the network and require it to finish quickly.
@Suite("DAG-CBOR: nested maps with non-ASCII keys decode in linear time")
struct DAGCBORNestedNonASCIIKeyCostTests {
    /// Deep enough that the doubling validator needed seconds; a linear one needs microseconds.
    static let depth = 26
    static let timeLimit: Duration = .seconds(1)

    /// "é" as two UTF-8 bytes.
    static let nonASCIIKey: [UInt8] = [0xC3, 0xA9]

    private static func text(_ utf8: [UInt8]) -> [UInt8] {
        precondition(utf8.count < 24)
        return [0x60 | UInt8(utf8.count)] + utf8
    }

    /// `depth` single-key maps nested inside each other; the innermost value is unsigned 0.
    static func chain(depth: Int = depth) -> [UInt8] {
        var out: [UInt8] = []
        for _ in 0 ..< depth {
            out.append(0xA1)
            out += text(nonASCIIKey)
        }
        out.append(0x00)
        return out
    }

    /// A post record whose unknown field "é" holds the chain. Keys are in DAG-CBOR order
    /// (shorter first): "é", "text", "$type", "createdAt".
    static func postWithNestedUnknownField() -> Data {
        var out: [UInt8] = [0xA4]
        out += text(nonASCIIKey) + chain()
        out += text(Array("text".utf8)) + text(Array("hi".utf8))
        out += text(Array("$type".utf8)) + text(Array("app.bsky.feed.post".utf8))
        let createdAt = Array("2026-12-10T12:34:56.000Z".utf8)
        out += text(Array("createdAt".utf8)) + [0x78, UInt8(createdAt.count)] + createdAt
        return Data(out)
    }

    @Test("preflight validates the nested chain quickly")
    func preflight() throws {
        let bytes = Data(Self.chain())
        let elapsed = try ContinuousClock().measure {
            try DAGCBOR.decodeCBORPreflight(bytes)
        }
        #expect(elapsed < Self.timeLimit, "preflight of \(bytes.count) bytes took \(elapsed)")
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("untyped decoding reads the nested chain quickly")
    func untypedDecode() throws {
        let bytes = Data(Self.chain())
        let elapsed = try ContinuousClock().measure {
            _ = try PetrelDAGCBOR.decodeNewCodable(ATProtocolUnknown.self, from: bytes)
        }
        #expect(elapsed < Self.timeLimit, "decoding \(bytes.count) bytes took \(elapsed)")
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("a typed post record with the chain in an unknown field decodes quickly")
    func typedPostDecode() throws {
        let bytes = Self.postWithNestedUnknownField()
        var text: String?
        let elapsed = try ContinuousClock().measure {
            text = try PetrelDAGCBOR.decodeNewCodable(AppBskyFeedPost.self, from: bytes).text
        }
        #expect(text == "hi")
        #expect(elapsed < Self.timeLimit, "decoding \(bytes.count) bytes took \(elapsed)")
    }

    @Test("repository record decoding reads the post record quickly")
    func repositoryRecordDecode() throws {
        let bytes = Self.postWithNestedUnknownField()
        let elapsed = try ContinuousClock().measure {
            _ = try CARRepository.decodeRecordCBOR(bytes)
        }
        #expect(elapsed < Self.timeLimit, "decoding \(bytes.count) bytes took \(elapsed)")
    }
}
