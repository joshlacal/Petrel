"""Swift stand-ins for the Petrel runtime symbols generated declarations reference.

Tests that compile generated code without building Petrel splice these into their
Swift prelude. The container is a real (if small) JSON value, so a compiled test can
assert that undeclared wire fields survive a decode/encode round trip.
"""

import pathlib

_UNION_MEMBER_DECODER_SOURCE = (
    pathlib.Path(__file__).resolve().parents[2]
    / "Sources/Petrel/Core/Types/ATProtoUnionMemberDecoder.swift"
)
_LEXICON_DECODING_SOURCE = (
    pathlib.Path(__file__).resolve().parents[2]
    / "Sources/Petrel/Core/Types/LexiconDecoding.swift"
)

# Requires the prelude to declare `OrderedCBORMap` with `adding(key:value:)`.
CONTAINER_STUB = """
public indirect enum ATProtocolValueContainer: Codable, Hashable {
    case null
    case bool(Bool)
    case number(Int)
    case string(String)
    case array([ATProtocolValueContainer])
    case object([String: ATProtocolValueContainer])

    private struct Key: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init(_ stringValue: String) { self.stringValue = stringValue }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: Decoder) throws {
        if let keyed = try? decoder.container(keyedBy: Key.self) {
            var fields: [String: ATProtocolValueContainer] = [:]
            for key in keyed.allKeys {
                fields[key.stringValue] = try keyed.decode(ATProtocolValueContainer.self, forKey: key)
            }
            self = .object(fields)
            return
        }
        if var unkeyed = try? decoder.unkeyedContainer() {
            var items: [ATProtocolValueContainer] = []
            while !unkeyed.isAtEnd { items.append(try unkeyed.decode(ATProtocolValueContainer.self)) }
            self = .array(items)
            return
        }
        let single = try decoder.singleValueContainer()
        if single.decodeNil() {
            self = .null
        } else if let value = try? single.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? single.decode(Int.self) {
            self = .number(value)
        } else {
            self = .string(try single.decode(String.self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var single = encoder.singleValueContainer()
            try single.encodeNil()
        case let .bool(value):
            var single = encoder.singleValueContainer()
            try single.encode(value)
        case let .number(value):
            var single = encoder.singleValueContainer()
            try single.encode(value)
        case let .string(value):
            var single = encoder.singleValueContainer()
            try single.encode(value)
        case let .array(items):
            var unkeyed = encoder.unkeyedContainer()
            for item in items { try unkeyed.encode(item) }
        case let .object(fields):
            var keyed = encoder.container(keyedBy: Key.self)
            for (name, value) in fields { try keyed.encode(value, forKey: Key(name)) }
        }
    }

    public func toCBORValue() throws -> Any { self }

    public static func decodeExtraFields(
        from decoder: Decoder, knownKeys: Set<String>
    ) throws -> [String: ATProtocolValueContainer] {
        let keyed = try decoder.container(keyedBy: Key.self)
        var fields: [String: ATProtocolValueContainer] = [:]
        for key in keyed.allKeys where !knownKeys.contains(key.stringValue) {
            fields[key.stringValue] = try keyed.decode(ATProtocolValueContainer.self, forKey: key)
        }
        return fields
    }

    public static func encodeExtraFields(
        _ fields: [String: ATProtocolValueContainer], to encoder: Encoder
    ) throws {
        guard !fields.isEmpty else { return }
        var keyed = encoder.container(keyedBy: Key.self)
        for (name, value) in fields { try keyed.encode(value, forKey: Key(name)) }
    }

    public static func addingExtraFields(
        _ fields: [String: ATProtocolValueContainer], to map: OrderedCBORMap
    ) throws -> OrderedCBORMap {
        var result = map
        for (name, value) in fields { result = result.adding(key: name, value: value) }
        return result
    }

    public static func decodeExtraFields(
        from decoder: Decoder, knownKeys: Set<String>, keepingMalformed malformed: Set<String>
    ) throws -> [String: ATProtocolValueContainer] {
        var fields = try decodeExtraFields(from: decoder, knownKeys: knownKeys)
        let keyed = try decoder.container(keyedBy: Key.self)
        for name in malformed {
            if let raw = try? keyed.decode(ATProtocolValueContainer.self, forKey: Key(name)) { fields[name] = raw }
        }
        return fields
    }

    public static func encodeExtraFields(
        _ fields: [String: ATProtocolValueContainer], to encoder: Encoder, unlessSet isSet: (String) -> Bool
    ) throws {
        try encodeExtraFields(fields.filter { !isSet($0.key) }, to: encoder)
    }

    public static func addingExtraFields(
        _ fields: [String: ATProtocolValueContainer], to map: OrderedCBORMap, unlessSet isSet: (String) -> Bool
    ) throws -> OrderedCBORMap {
        try addingExtraFields(fields.filter { !isSet($0.key) }, to: map)
    }
}

extension CodingUserInfoKey {
    public static var atprotoStrictDecoding: CodingUserInfoKey {
        CodingUserInfoKey(rawValue: "blue.catbird.petrel.atprotoStrictDecoding")!
    }
}

extension Decoder {
    public var isATProtoStrictDecoding: Bool {
        userInfo[.atprotoStrictDecoding] as? Bool ?? false
    }
}

extension KeyedDecodingContainer {
    public func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key, rejectingNull: Bool) throws -> T? {
        if rejectingNull, contains(key), try decodeNil(forKey: key) {
            throw DecodingError.valueNotFound(
                type, DecodingError.Context(codingPath: codingPath + [key], debugDescription: "null")
            )
        }
        return try decodeIfPresent(type, forKey: key)
    }
}
"""

# The real nested-`$type` runtime (ATProtoUnionMemberDecoder plus the
# decodeTypeTag / encodeTypeTag / addingTypeTag helpers), spliced in verbatim so the
# compiled tests exercise the same tag handling Petrel ships.
CONTAINER_STUB += """
public enum _PetrelPureDecodeScope {
    @inline(__always)
    public static func markImpure() {}
}

extension OrderedCBORMap {
    public init(minimumCapacity _: Int) {
        self.init()
    }

    public mutating func append(key: String, value: Any) {
        self = adding(key: key, value: value)
    }

    public static func unionVariant(typeIdentifier: String, payload _: Any) -> OrderedCBORMap {
        OrderedCBORMap().adding(key: "$type", value: typeIdentifier)
    }
}

struct UndeclaredFieldKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil
    init(_ stringValue: String) { self.stringValue = stringValue }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue _: Int) { nil }
}
""" + _UNION_MEMBER_DECODER_SOURCE.read_text().replace("import Foundation\n", "") + "\n" + _LEXICON_DECODING_SOURCE.read_text().replace("import Foundation\n", "").replace("import PetrelCore\n", "")

NEW_CODABLE_STUB = """
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct CodingPath: Sendable {
    public init() {}
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum CodingError {
    public enum Decoding: Error, Sendable {
        case stub(String)
    }
    public enum Encoding: Error, Sendable {
        case stub(String)
    }
    public static func dataCorrupted(at _: CodingPath, debugDescription: String) -> Decoding {
        .stub(debugDescription)
    }
    public static func keyNotFound(_ key: String, at _: CodingPath) -> Decoding {
        .stub(key)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol JSONOptimizedCodingField {
    var staticString: StaticString { get }
    static func field(for key: UTF8Span) throws(CodingError.Decoding) -> Self
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct UTF8SpanComparator {
    public init(_ _: UTF8Span) {}
    public static func ~= (_: StaticString, _: borrowing UTF8SpanComparator) -> Bool { false }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct DecodingFieldUTF8SpanRawByteEquivalanceComparator {
    public init(_ _: UTF8Span) {}
    public static func ~= (_: StaticString, _: borrowing DecodingFieldUTF8SpanRawByteEquivalanceComparator) -> Bool { false }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol DecodingStringVisitor {
    associatedtype DecodedValue
    func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> DecodedValue
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum JSONPrimitive: Sendable {
    case null
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol JSONDecoderProtocol: ~Escapable {
    var codingPath: CodingPath { get }
    mutating func decode<T>(_: T.Type) throws(CodingError.Decoding) -> T
    mutating func decodeNil() throws(CodingError.Decoding) -> Bool
    mutating func decodeStruct<T>(
        _ body: (inout StubJSONStructDecoder) throws(CodingError.Decoding) -> T
    ) throws(CodingError.Decoding) -> T
    mutating func decodeString<V: DecodingStringVisitor>(_ visitor: V) throws(CodingError.Decoding) -> V.DecodedValue
    mutating func tryDecode<T>(
        _ body: (inout Self) throws(CodingError.Decoding) -> T
    ) -> Result<T, CodingError.Decoding>
    mutating func decodeJSONPrimitive() throws(CodingError.Decoding) -> JSONPrimitive
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct StubJSONDecoder: JSONDecoderProtocol {
    public var codingPath: CodingPath { CodingPath() }
    public mutating func decode<T>(_: T.Type) throws(CodingError.Decoding) -> T {
        throw .stub("stub")
    }
    public mutating func decodeNil() throws(CodingError.Decoding) -> Bool { false }
    public mutating func decodeStruct<T>(
        _ body: (inout StubJSONStructDecoder) throws(CodingError.Decoding) -> T
    ) throws(CodingError.Decoding) -> T {
        var s = StubJSONStructDecoder()
        return try body(&s)
    }
    public mutating func decodeString<V: DecodingStringVisitor>(_: V) throws(CodingError.Decoding) -> V.DecodedValue {
        throw .stub("stub")
    }
    public mutating func tryDecode<T>(
        _ body: (inout Self) throws(CodingError.Decoding) -> T
    ) -> Result<T, CodingError.Decoding> {
        do { return .success(try body(&self)) } catch { return .failure(error) }
    }
    public mutating func decodeJSONPrimitive() throws(CodingError.Decoding) -> JSONPrimitive { .null }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct StubJSONStructDecoder {
    public var codingPath: CodingPath { CodingPath() }
    public mutating func decodeEachField(
        _ field: (inout StubJSONDecoder) throws(CodingError.Decoding) -> Void,
        andValue value: (inout StubJSONDecoder) throws(CodingError.Decoding) -> Void
    ) throws(CodingError.Decoding) {
        var d = StubJSONDecoder()
        try field(&d)
        try value(&d)
    }
    public mutating func peekField<T>(
        key _: StaticString,
        decodeValue: (inout StubJSONDecoder) throws(CodingError.Decoding) -> T
    ) throws(CodingError.Decoding) -> T? {
        var d = StubJSONDecoder()
        return try decodeValue(&d)
    }
    public mutating func withWrappingDecoder<T>(
        _ body: (inout StubJSONDecoder) throws(CodingError.Decoding) -> T
    ) throws(CodingError.Decoding) -> T {
        var d = StubJSONDecoder()
        return try body(&d)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct JSONDictionaryEncoder {
    public mutating func encode<F, V>(field _: F, value _: V) throws(CodingError.Encoding) {}
    public mutating func encode<V>(key _: String, value _: V) throws(CodingError.Encoding) {}
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct JSONDirectEncoder {
    public mutating func encodeString(_ _: String) throws(CodingError.Encoding) {}
    public mutating func encodeDictionary(
        _ body: (inout JSONDictionaryEncoder) throws(CodingError.Encoding) -> Void
    ) throws(CodingError.Encoding) {
        var d = JSONDictionaryEncoder()
        try body(&d)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _PetrelNewCodableStrictScope {
    public static var isStrict: Bool { false }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconStrictRefNewCoding {
    public static func decodeStrictReference<T, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D,
        allowedKeys _: Set<String>,
        expectedTypeIdentifier _: String
    ) throws(CodingError.Decoding) -> T {
        try decoder.decode(type)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconUnionNewCoding {
    public static func decodeMember<T, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> T {
        try decoder.decode(type)
    }
    public static func encodeMember<T>(
        _ _: T,
        typeTag _: String,
        to _: inout JSONDirectEncoder
    ) throws(CodingError.Encoding) {}
}
"""

CONTAINER_STUB += NEW_CODABLE_STUB + """
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtocolValueContainer {
    public static func decode(
        from _: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtocolValueContainer {
        .null
    }
    public func encode(to _: inout JSONDirectEncoder) throws(CodingError.Encoding) {}
}
"""
