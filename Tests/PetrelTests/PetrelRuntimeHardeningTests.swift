import Foundation
import SIMDSerialization
@testable import Petrel
import PetrelCore
import Testing

/// Duplicate `$type` resolution, union-member encoding, eager number grammar, and lazy
/// `ATProtocolUnknown` re-encoding / equality.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
private struct MemberWrapper<Member: JSONEncodable>: JSONEncodable {
    let member: Member

    func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try _LexiconUnionNewCoding.encodeMember(member, typeTag: "com.example.member", to: &encoder)
    }
}

@Suite("Petrel runtime hardening")
struct PetrelRuntimeHardeningTests {
    private static let unregisteredFirst = Data(#"""
    {"$type":"com.example.hardening.first","$type":"app.bsky.feed.post","text":"dup","createdAt":"2026-04-01T00:00:00Z"}
    """#.utf8)

    private static let registeredFirst = Data(#"""
    {"$type":"app.bsky.feed.post","text":"dup","$type":"com.example.hardening.second","createdAt":"2026-04-01T00:00:00Z"}
    """#.utf8)

    private static func decodeAllPaths(_ data: Data) throws -> [String: ATProtocolUnknown] {
        var results: [String: ATProtocolUnknown] = [:]
        results["eager"] = try PetrelJSON.decode(ATProtocolUnknown.self, from: data)
        results["lazy"] = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try PetrelJSON.decode(ATProtocolUnknown.self, from: data)
        }
        results["foundationEager"] = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(ATProtocolUnknown.self, from: data)
        }
        results["foundationLazy"] = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try _PetrelSerializationBackendControl.withFoundationFallback {
                try PetrelJSON.decode(ATProtocolUnknown.self, from: data)
            }
        }
        return results
    }

    // MARK: - Duplicate `$type`

    @Test("Duplicate $type: first occurrence wins on eager, lazy and Foundation paths")
    func duplicateTypeFirstWins() throws {
        for (label, value) in try Self.decodeAllPaths(Self.unregisteredFirst) {
            #expect(value.typeIdentifier == "com.example.hardening.first", "path \(label)")
            #expect(!value.isTyped, "path \(label)")
            #expect(try value.toData().typeIdentifier == "com.example.hardening.first", "path \(label)")
        }
        for (label, value) in try Self.decodeAllPaths(Self.registeredFirst) {
            #expect(value.typeIdentifier == AppBskyFeedPost.typeIdentifier, "path \(label)")
            #expect(try value.decode(as: AppBskyFeedPost.self).text == "dup", "path \(label)")
        }
    }

    @Test("Duplicate $type: ATProtoData keeps the first value on both backends")
    func duplicateTypeATProtoData() throws {
        let nc = try PetrelJSON.decode(ATProtoData.self, from: Self.unregisteredFirst)
        let foundation = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(ATProtoData.self, from: Self.unregisteredFirst)
        }
        #expect(nc.typeIdentifier == "com.example.hardening.first")
        #expect(nc == foundation)

        let dupField = Data(#"{"a":1,"a":2}"#.utf8)
        let ncField = try PetrelJSON.decode(ATProtoData.self, from: dupField)
        let fField = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(ATProtoData.self, from: dupField)
        }
        #expect(ncField == .object(["a": .integer(1)]))
        #expect(ncField == fField)
    }

    @Test("Duplicate keys: BskyJSON keeps the first value on both backends")
    func duplicateKeysBskyJSON() throws {
        let data = Data(#"{"$type":"a","$type":"b","n":{"x":1,"x":2}}"#.utf8)
        let nc = try BskyJSON.parse(data)
        let foundation = try _PetrelSerializationBackendControl.withFoundationFallback {
            try BskyJSON.parse(data)
        }
        #expect(nc == .object(["$type": .string("a"), "n": .object(["x": .integer(1)])]))
        #expect(nc == foundation)
    }

    // MARK: - Union member encoding

    @Test("encodeMember writes $type first for object members")
    func encodeMemberObject() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }
        let value = MemberWrapper(member: ATProtoData.object([
            "$type": .string("stale.tag"),
            "a": .integer(1),
        ]))
        let bytes = try NewJSONEncoder().encodeToData(value)
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(text.hasPrefix(#"{"$type":"com.example.member""#))
        #expect(!text.contains("stale.tag"))
    }

    @Test("encodeMember throws instead of emitting an untagged non-object member")
    func encodeMemberNonObjectThrows() {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }
        #expect(throws: CodingError.Encoding.self) {
            _ = try NewJSONEncoder().encodeToData(MemberWrapper(member: ATProtoData.string("not an object")))
        }
        #expect(throws: CodingError.Encoding.self) {
            _ = try NewJSONEncoder().encodeToData(MemberWrapper(member: ATProtoData.array([.integer(1)])))
        }
    }

    // MARK: - Eager number / array grammar

    @Test(
        "Eager ATProtocolUnknown rejects malformed numbers and arrays inside a record",
        arguments: ["--45", "012", "[1,]"]
    )
    func eagerRejectsMalformedValues(_ bad: String) {
        for type in [AppBskyFeedPost.typeIdentifier, "com.example.hardening.unregistered"] {
            let json = Data(#"{"$type":"\#(type)","text":"x","createdAt":"2026-04-01T00:00:00Z","extra":\#(bad)}"#.utf8)
            // On OS 26+ (NewCodable), `ATProtoData` and `ATProtocolUnknown` fallback objects
            // enforce strict RFC 8259 trailing-comma rejection at every depth 0..64.
            // On the Foundation fallback backend, `Foundation.JSONDecoder` still accepts
            // a single trailing comma.
            if bad == "[1,]", !PetrelJSON.isUsingNewCodable {
                withKnownIssue("Foundation JSONDecoder accepts a single trailing comma", isIntermittent: false) {
                    #expect(throws: (any Error).self, "\(type) with \(bad)") {
                        _ = try PetrelJSON.decode(ATProtocolUnknown.self, from: json)
                    }
                }
            } else {
                #expect(throws: (any Error).self, "\(type) with \(bad)") {
                    _ = try PetrelJSON.decode(ATProtocolUnknown.self, from: json)
                }
            }
        }
    }

    // MARK: - Lazy re-encoding and equality

    private static let prettyUnregistered = Data("""
    {
      "$type" : "com.example.hardening.lazy",
      "text" :   "pretty",
      "n" : 1.0e1
    }
    """.utf8)

    private static let prettyPost = Data("""
    {
      "text" : "pretty",
      "$type" : "app.bsky.feed.post",
      "createdAt" : "2026-04-01T00:00:00Z"
    }
    """.utf8)

    @Test("Lazy values re-encode verbatim and equal their eager twin semantically")
    func lazyVerbatimAndSemanticEquality() throws {
        guard PetrelJSON.isUsingNewCodable else { return }
        for input in [Self.prettyUnregistered, Self.prettyPost] {
            let lazy = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
                try PetrelJSON.decode(ATProtocolUnknown.self, from: input)
            }
            let eager = try PetrelJSON.decode(ATProtocolUnknown.self, from: input)
            #expect(try PetrelJSON.encode(lazy) == input)
            #expect(try lazy.toData() == eager.toData())
            #expect(lazy.typeIdentifier == eager.typeIdentifier)
        }

        // Unregistered `$type`: the eager twin is raw data, so `==`/hash agree across modes.
        let lazy = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try PetrelJSON.decode(ATProtocolUnknown.self, from: Self.prettyUnregistered)
        }
        let eager = try PetrelJSON.decode(ATProtocolUnknown.self, from: Self.prettyUnregistered)
        #expect(!eager.isTyped)
        #expect(lazy == eager)
        #expect(eager == lazy)
        #expect(lazy.hashValue == eager.hashValue)
    }

    @Test("Lazy bytes that fail data-model conversion are equal only to identical bytes")
    func lazyConversionFailureIsNotSwallowed() throws {
        guard PetrelJSON.isUsingNewCodable else { return }
        let compact = Data(#"{"$link":"not-a-cid"}"#.utf8)
        let spaced = Data(#"{"$link" : "not-a-cid"}"#.utf8)
        func lazy(_ data: Data) throws -> ATProtocolUnknown {
            try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
                try PetrelJSON.decode(ATProtocolUnknown.self, from: data)
            }
        }
        let a = try lazy(compact)
        let a2 = try lazy(compact)
        let b = try lazy(spaced)

        #expect(a.rawData == nil)
        #expect(throws: (any Error).self) { _ = try a.toData() }
        #expect(a == a2)
        #expect(a.hashValue == a2.hashValue)
        #expect(a != b)
        #expect(a != ATProtocolUnknown(data: .object(["$link": .string("not-a-cid")])))
    }

    // MARK: - IndirectBox

    @Test("IndirectBox returns its value")
    func indirectBoxValue() {
        #expect(IndirectBox(42).value == 42)
    }
}
