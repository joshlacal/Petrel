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
# `KeyedDecodingContainer<LexiconCodingKey>` helpers and the default `toCBORValue()` that
# generated Foundation decoding calls; split out of `LexiconDecoding.swift`.
_LEXICON_FOUNDATION_HELPER_SOURCES = [
    pathlib.Path(__file__).resolve().parents[2] / "Sources/Petrel/Core/Types" / name
    for name in (
        "ATProtocolCodable+DefaultCBORValue.swift",
        "KeyedDecodingContainer+Lexicon.swift",
        "KeyedDecodingContainer+LexiconLenient.swift",
    )
]

# Requires the prelude to declare `OrderedCBORMap` with `adding(key:value:)`.
CONTAINER_STUB = """
public indirect enum ATProtoData: Codable, Hashable {
    case null
    case bool(Bool)
    case integer(Int)
    case string(String)
    case array([ATProtoData])
    case object([String: ATProtoData])

    private struct Key: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init(_ stringValue: String) { self.stringValue = stringValue }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: Decoder) throws {
        if let keyed = try? decoder.container(keyedBy: Key.self) {
            var fields: [String: ATProtoData] = [:]
            for key in keyed.allKeys {
                fields[key.stringValue] = try keyed.decode(ATProtoData.self, forKey: key)
            }
            self = .object(fields)
            return
        }
        if var unkeyed = try? decoder.unkeyedContainer() {
            var items: [ATProtoData] = []
            while !unkeyed.isAtEnd { items.append(try unkeyed.decode(ATProtoData.self)) }
            self = .array(items)
            return
        }
        let single = try decoder.singleValueContainer()
        if single.decodeNil() {
            self = .null
        } else if let value = try? single.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? single.decode(Int.self) {
            self = .integer(value)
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
        case let .integer(value):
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
    ) throws -> [String: ATProtoData] {
        let keyed = try decoder.container(keyedBy: Key.self)
        var fields: [String: ATProtoData] = [:]
        for key in keyed.allKeys where !knownKeys.contains(key.stringValue) {
            fields[key.stringValue] = try keyed.decode(ATProtoData.self, forKey: key)
        }
        return fields
    }

    public static func encodeExtraFields(
        _ fields: [String: ATProtoData], to encoder: Encoder
    ) throws {
        guard !fields.isEmpty else { return }
        var keyed = encoder.container(keyedBy: Key.self)
        for (name, value) in fields { try keyed.encode(value, forKey: Key(name)) }
    }

    public static func addingExtraFields(
        _ fields: [String: ATProtoData], to map: OrderedCBORMap
    ) throws -> OrderedCBORMap {
        var result = map
        for (name, value) in fields { result = result.adding(key: name, value: value) }
        return result
    }

    public static func decodeExtraFields(
        from decoder: Decoder, knownKeys: Set<String>, keepingMalformed malformed: Set<String>
    ) throws -> [String: ATProtoData] {
        var fields = try decodeExtraFields(from: decoder, knownKeys: knownKeys)
        let keyed = try decoder.container(keyedBy: Key.self)
        for name in malformed {
            if let raw = try? keyed.decode(ATProtoData.self, forKey: Key(name)) { fields[name] = raw }
        }
        return fields
    }

    public static func encodeExtraFields(
        _ fields: [String: ATProtoData], to encoder: Encoder, unlessSet isSet: (String) -> Bool
    ) throws {
        try encodeExtraFields(fields.filter { !isSet($0.key) }, to: encoder)
    }

    public static func addingExtraFields(
        _ fields: [String: ATProtoData], to map: OrderedCBORMap, unlessSet isSet: (String) -> Bool
    ) throws -> OrderedCBORMap {
        try addingExtraFields(fields.filter { !isSet($0.key) }, to: map)
    }
}

public struct ATProtocolUnknown: Codable, Hashable {
    public let rawData: ATProtoData

    public init(data: ATProtoData) {
        self.rawData = data
    }

    public init(from decoder: Decoder) throws {
        self.rawData = try ATProtoData(from: decoder)
    }

    public func encode(to encoder: Encoder) throws {
        try rawData.encode(to: encoder)
    }

    public func toCBORValue() throws -> Any {
        try rawData.toCBORValue()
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
    @TaskLocal public static var current: Bool? = nil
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
""" + _UNION_MEMBER_DECODER_SOURCE.read_text().replace("import Foundation\n", "")

NEW_CODABLE_STUB = """
public protocol QueryParameterConvertible {
    func asQueryItem(name: String) -> URLQueryItem?
}

public extension QueryParameterConvertible where Self: RawRepresentable, RawValue == String {
    func asQueryItem(name: String) -> URLQueryItem? {
        URLQueryItem(name: name, value: rawValue)
    }
}

public protocol Parametrizable: Sendable {
    static var queryParameterNames: [String: String] { get }
    func asQueryItems() -> [URLQueryItem]
}

public extension Parametrizable {
    static var queryParameterNames: [String: String] { [:] }
    func asQueryItems() -> [URLQueryItem] { [] }
}

public enum QueryParameterEncoder {
    public static func append<T: QueryParameterConvertible>(_ value: T, name: String, to items: inout [URLQueryItem]) {
        if let item = value.asQueryItem(name: name) { items.append(item) }
    }
    public static func append<T: QueryParameterConvertible>(_ value: T?, name: String, to items: inout [URLQueryItem]) {
        if let value, let item = value.asQueryItem(name: name) { items.append(item) }
    }
    public static func append<T: QueryParameterConvertible>(_ values: [T], name: String, to items: inout [URLQueryItem]) {
        for element in values { if let item = element.asQueryItem(name: name) { items.append(item) } }
    }
    public static func append<T: QueryParameterConvertible>(_ values: [T]?, name: String, to items: inout [URLQueryItem]) {
        guard let values else { return }
        for element in values { if let item = element.asQueryItem(name: name) { items.append(item) } }
    }
}

extension String: QueryParameterConvertible {
    public func asQueryItem(name: String) -> URLQueryItem? { URLQueryItem(name: name, value: self) }
}
extension Int: QueryParameterConvertible {
    public func asQueryItem(name: String) -> URLQueryItem? { URLQueryItem(name: name, value: String(self)) }
}
extension Bool: QueryParameterConvertible {
    public func asQueryItem(name: String) -> URLQueryItem? { URLQueryItem(name: name, value: self ? "true" : "false") }
}

public struct NSID: Codable, Equatable, Hashable, Sendable, QueryParameterConvertible {
    public let value: String
    public let authority: String
    public let name: String
    public init(_validatedNSID originalString: String, authority: String, name: String) {
        self.value = originalString
        self.authority = authority
        self.name = name
    }
    public init(from decoder: Decoder) throws {
        let decoded = try decoder.singleValueContainer().decode(String.self)
        self.value = decoded
        if let dot = decoded.lastIndex(of: ".") {
            self.authority = String(decoded[..<dot])
            self.name = String(decoded[decoded.index(after: dot)...])
        } else {
            self.authority = ""
            self.name = decoded
        }
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
    public func toCBORValue() throws -> Any { value }
    public func asQueryItem(name: String) -> URLQueryItem? { URLQueryItem(name: name, value: value) }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension NSID: PetrelCBORCodable {}

public protocol _PetrelFastJSONDecodable: Decodable {
    static func _petrelFastDecodeJSON(from data: Data) throws -> Self?
}

public protocol _PetrelFastJSONEncodable: Encodable {
    func _petrelFastEncodeJSON() throws -> Data?
}

public typealias _PetrelFastJSONCodable = _PetrelFastJSONDecodable & _PetrelFastJSONEncodable

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol JSONDecodable {}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol JSONEncodable {
    func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding)
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension JSONEncodable {
    public func encode(to _: inout JSONDirectEncoder) throws(CodingError.Encoding) {}
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol PetrelJSONDecodable: JSONDecodable {}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol PetrelJSONEncodable: JSONEncodable {}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public typealias PetrelJSONCodable = PetrelJSONDecodable & PetrelJSONEncodable

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol _LexiconObjectNewCodable: PetrelJSONCodable {
    static func _decodeNewCodable(from decoder: inout JSONParserDecoder, hidingTypeTag: Bool) throws(CodingError.Decoding) -> Self
    static func _decodeNewCodable<D: JSONDecoderProtocol & ~Escapable>(from decoder: inout D, hidingTypeTag: Bool) throws(CodingError.Decoding) -> Self
    func _encodeNewCodable(to encoder: inout JSONDirectEncoder, withTypeTag typeTag: String?) throws(CodingError.Encoding)
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension _LexiconObjectNewCodable {
    static func _decodeNewCodable<D: JSONDecoderProtocol & ~Escapable>(from decoder: inout D, hidingTypeTag _: Bool) throws(CodingError.Decoding) -> Self {
        try decoder.decode(Self.self)
    }
    static func decode(from decoder: inout some JSONDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> Self {
        try _decodeNewCodable(from: &decoder, hidingTypeTag: false)
    }
    static func decode(from decoder: inout JSONParserDecoder) throws(CodingError.Decoding) -> Self {
        try _decodeNewCodable(from: &decoder, hidingTypeTag: false)
    }
    func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try _encodeNewCodable(to: &encoder, withTypeTag: nil)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension String: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Int: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Bool: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Double: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Array: PetrelJSONDecodable, JSONDecodable where Element: JSONDecodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Array: PetrelJSONEncodable, JSONEncodable where Element: JSONEncodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Optional: PetrelJSONDecodable, JSONDecodable where Wrapped: JSONDecodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Optional: PetrelJSONEncodable, JSONEncodable where Wrapped: JSONEncodable {}

public enum PetrelJSON {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        try JSONEncoder().encode(value)
    }
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    public static func decodeNewCodable<T: JSONDecodable>(_ type: T.Type, from _: Data) throws -> T {
        fatalError("stub")
    }
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    public static func encodeNewCodable<T: JSONEncodable>(_ _: T) throws -> Data {
        Data()
    }
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    public static func _fastDecodeHook<T: JSONDecodable>(_ type: T.Type, from _: Data) throws -> T {
        fatalError("stub")
    }
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    public static func _fastEncodeHook<T: JSONEncodable>(_ _: T) throws -> Data {
        Data()
    }
}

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
public protocol StaticStringCodingField {
    var staticString: StaticString { get }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol RawByteEquivalenceDecodingField {
    static func field(for key: UTF8Span) throws(CodingError.Decoding) -> Self
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol JSONOptimizedCodingField: StaticStringCodingField, RawByteEquivalenceDecodingField {}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol _JSONRawKeyDecodingField {
    static func _fieldRawBytes(_ base: UnsafePointer<UInt8>, count: Int) throws(CodingError.Decoding) -> Self
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension _JSONRawKeyDecodingField {
    static func field(for key: UTF8Span) throws(CodingError.Decoding) -> Self {
        try _fieldRawBytes(_NewCodableMacroSupport._emptyPtr, count: 0)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _NewCodableMacroSupport {
    public static var _emptyPtr: UnsafePointer<UInt8> { UnsafePointer<UInt8>(bitPattern: 1)! }
    public static func loadU16(_ _: UnsafePointer<UInt8>) -> UInt16 { 0 }
    public static func loadU24(_ _: UnsafePointer<UInt8>) -> UInt32 { 0 }
    public static func loadU32(_ _: UnsafePointer<UInt8>) -> UInt32 { 0 }
    public static func loadPacked5to7(_ _: UnsafePointer<UInt8>, count _: Int) -> UInt64 { 0 }
    public static func loadU64(_ _: UnsafePointer<UInt8>, offset _: Int = 0) -> UInt64 { 0 }
    public static func rawBytesEqual(_ _: UnsafePointer<UInt8>, _ _: StaticString, count _: Int) -> Bool { false }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct _JSONStructCursor {
    public var hasMore: Bool = false
    public init(hasMore: Bool = false) { self.hasMore = hasMore }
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
    mutating func _decodeStructCold<State, Field>(
        into state: inout State,
        fieldType: Field.Type,
        _ body: (inout State, Field, inout Self) throws(CodingError.Decoding) -> Void
    ) throws(CodingError.Decoding)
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
    public mutating func _decodeStructCold<State, Field>(
        into state: inout State,
        fieldType _: Field.Type,
        _ _: (inout State, Field, inout Self) throws(CodingError.Decoding) -> Void
    ) throws(CodingError.Decoding) {}
    public mutating func _decodeStructFast<T>(
        _ body: (inout StubJSONDecoder, inout _JSONStructCursor) throws(CodingError.Decoding) -> T
    ) throws(CodingError.Decoding) -> T {
        var d = StubJSONDecoder()
        var c = _JSONStructCursor()
        return try body(&d, &c)
    }
    public mutating func _readFieldKey<F: _JSONRawKeyDecodingField>(_: F.Type) throws(CodingError.Decoding) -> F {
        throw .stub("stub")
    }
    public mutating func _advanceObjectField(_ _: inout _JSONStructCursor) throws(CodingError.Decoding) -> Bool { false }
    public mutating func _skipUnknownValue(_ _: inout _JSONStructCursor) throws(CodingError.Decoding) {}
    public mutating func _tryMatchSpecKey(_ _: StaticString, cursor _: _JSONStructCursor) -> Bool { false }
    public mutating func _trySpecField<T>(
        _ _: StaticString,
        into _: inout T?,
        cursor _: inout _JSONStructCursor
    ) throws(CodingError.Decoding) -> Bool { false }
    public mutating func _trySpecOptionalField<T>(
        _ _: StaticString,
        into _: inout T?,
        cursor _: inout _JSONStructCursor
    ) throws(CodingError.Decoding) -> Bool { false }
    public mutating func _decodeField<T>(into _: inout T?) throws(CodingError.Decoding) {}
    public mutating func _decodeOptionalField<T>(into _: inout T?) throws(CodingError.Decoding) {}
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public typealias JSONParserDecoder = StubJSONDecoder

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
    public mutating func _decodeEachFieldCompact(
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
    public mutating func withWrappingDecoderSkippingPeekedField<T>(
        _ body: (inout StubJSONDecoder) throws(CodingError.Decoding) -> T
    ) throws(CodingError.Decoding) -> T {
        var d = StubJSONDecoder()
        return try body(&d)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct JSONDictionaryEncoder {
    public mutating func _reserveCompactCapacity(_ _: Int) {}
    public mutating func _encodePreformatted<V>(_ _: StaticString, value _: V) throws(CodingError.Encoding) {}
    public mutating func encode<F, V>(field _: F, value _: V) throws(CodingError.Encoding) {}
    public mutating func encode<V>(key _: String, value _: V) throws(CodingError.Encoding) {}
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct JSONDirectEncoder {
    public mutating func encodeNil() throws(CodingError.Encoding) {}
    public mutating func encode<T: CBOREncodable>(_ _: T) throws(CodingError.Encoding) {}
    public mutating func encodeString(_ _: String) throws(CodingError.Encoding) {}
    public mutating func encodeDictionary(
        _ body: (inout JSONDictionaryEncoder) throws(CodingError.Encoding) -> Void
    ) throws(CodingError.Encoding) {
        var d = JSONDictionaryEncoder()
        try body(&d)
    }
}

public enum _PetrelNewCodableStrictScope {
    public static var isStrict: Bool { false }
    public static func withoutStrict<R>(_ body: () throws -> R) rethrows -> R {
        try body()
    }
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
public struct _PetrelRawKeyField {
    public let key: String = ""
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconNewCodableHelpers {
    public static func decodeOptionalLenient<T, E, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout D,
        strict _: Bool,
        rejectingNull _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalLenientNoExtra<T, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout D,
        strict _: Bool,
        rejectingNull _: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalNullAware<T, E, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout D,
        strict _: Bool,
        rejectingNull _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalNullAwareNoExtra<T, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout D,
        strict _: Bool,
        rejectingNull _: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalTriState<T, E, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout D,
        strict _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalTriStateNoExtra<T, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout D,
        strict _: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalNonNullable<T, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout D,
        strict _: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeWireTypeTag<D: JSONDecoderProtocol & ~Escapable>(
        from _: inout D
    ) -> String? {
        nil
    }
    public static func throwMissingRequiredField(
        _ key: StaticString,
        at path: CodingPath
    ) throws(CodingError.Decoding) -> Never {
        throw CodingError.keyNotFound("\\(key)", at: path)
    }
    public static func throwMissingRequiredField(
        missingBit _: Int,
        nulSeparatedNames _: StaticString,
        at path: CodingPath
    ) throws(CodingError.Decoding) -> Never {
        throw CodingError.keyNotFound("", at: path)
    }
    public static func decodeUnknownExtraFieldFast<E>(
        from _: inout JSONParserDecoder,
        cursor _: inout _JSONStructCursor,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) {}
    public static func decodeWireTypeTagFast(
        from _: inout JSONParserDecoder,
        cursor _: inout _JSONStructCursor
    ) throws(CodingError.Decoding) -> String? {
        nil
    }
    public static func decodeOptionalLenientFast<T, E>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout JSONParserDecoder,
        cursor _: inout _JSONStructCursor,
        strict _: Bool,
        rejectingNull _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalLenientNoExtraFast<T>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout JSONParserDecoder,
        cursor _: inout _JSONStructCursor,
        strict _: Bool,
        rejectingNull _: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalNullAwareFast<T, E>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout JSONParserDecoder,
        cursor _: inout _JSONStructCursor,
        strict _: Bool,
        rejectingNull _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalNullAwareNoExtraFast<T>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout JSONParserDecoder,
        cursor _: inout _JSONStructCursor,
        strict _: Bool,
        rejectingNull _: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalTriStateFast<T, E>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout JSONParserDecoder,
        cursor _: inout _JSONStructCursor,
        strict _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalTriStateNoExtraFast<T>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout JSONParserDecoder,
        cursor _: inout _JSONStructCursor,
        strict _: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeRequiredDataFast(
        name _: StaticString,
        from _: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> Data {
        Data()
    }
    public static func decodeOptionalDataFast<E>(
        name _: StaticString,
        from _: inout JSONParserDecoder,
        cursor _: inout _JSONStructCursor,
        strict _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> Data? {
        nil
    }
    public static func decodeOptionalDataNoExtraFast(
        name _: StaticString,
        from _: inout JSONParserDecoder,
        cursor _: inout _JSONStructCursor,
        strict _: Bool
    ) throws(CodingError.Decoding) -> Data? {
        nil
    }
    public static func trySpecOptionalLenientFast<T, E>(
        _ _: StaticString,
        _ _: T.Type,
        name _: StaticString,
        into _: inout T?,
        from _: inout JSONParserDecoder,
        cursor _: inout _JSONStructCursor,
        strict _: Bool,
        rejectingNull _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> Bool {
        false
    }
    public static func trySpecOptionalLenientNoExtraFast<T>(
        _ _: StaticString,
        _ _: T.Type,
        name _: StaticString,
        into _: inout T?,
        from _: inout JSONParserDecoder,
        cursor _: inout _JSONStructCursor,
        strict _: Bool,
        rejectingNull _: Bool
    ) throws(CodingError.Decoding) -> Bool {
        false
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconUnionNewCoding {
    public static func decodeFromGeneric<U: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: U.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> U {
        try decoder.decode(type)
    }
    public static func decodeMember<T, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> T {
        try decoder.decode(type)
    }
    public static func decodeMember<T>(
        _ type: T.Type,
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> T {
        try decoder.decode(type)
    }
    public static func encodeMember<T>(
        _ _: T,
        typeTag _: String,
        to _: inout JSONDirectEncoder
    ) throws(CodingError.Encoding) {}
}

public protocol _PetrelFastDAGCBORDecodable: Decodable {
    static func _petrelFastDecodeDAGCBOR(from bytes: RawSpan) throws -> Self?
}

public protocol _PetrelFastDAGCBOREncodable: Encodable {
    func _petrelFastEncodeDAGCBOR() throws -> Data?
}

public typealias _PetrelFastDAGCBORCodable = _PetrelFastDAGCBORDecodable & _PetrelFastDAGCBOREncodable

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol CBORDecodable {}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol CBOREncodable {
    func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding)
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension CBOREncodable {
    public func encode(to _: inout CBORDirectEncoder) throws(CodingError.Encoding) {}
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol PetrelCBORDecodable: CBORDecodable {}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol PetrelCBOREncodable: CBOREncodable {}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public typealias PetrelCBORCodable = PetrelCBORDecodable & PetrelCBOREncodable

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol _LexiconObjectCBORCodable: PetrelCBORCodable {
    static func _decodeDAGCBOR<D: CBORDecoderProtocol & ~Escapable>(from decoder: inout D, hidingTypeTag: Bool) throws(CodingError.Decoding) -> Self
    static func _decodeDAGCBOR(from decoder: inout CBORParserDecoder, hidingTypeTag: Bool) throws(CodingError.Decoding) -> Self
    func _encodeDAGCBOR(to encoder: inout CBORDirectEncoder, withTypeTag typeTag: String?) throws(CodingError.Encoding)
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension _LexiconObjectCBORCodable {
    static func _decodeDAGCBOR<D: CBORDecoderProtocol & ~Escapable>(from decoder: inout D, hidingTypeTag _: Bool) throws(CodingError.Decoding) -> Self {
        try decoder.decode(Self.self)
    }
    static func decode(from decoder: inout some CBORDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> Self {
        try _decodeDAGCBOR(from: &decoder, hidingTypeTag: false)
    }
    static func decode(from decoder: inout CBORParserDecoder) throws(CodingError.Decoding) -> Self {
        try _decodeDAGCBOR(from: &decoder, hidingTypeTag: false)
    }
    func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try _encodeDAGCBOR(to: &encoder, withTypeTag: nil)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension String: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Int: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Int64: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Int32: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension UInt64: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension UInt32: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Bool: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Double: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Array: PetrelCBORDecodable, CBORDecodable where Element: CBORDecodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Array: PetrelCBOREncodable, CBOREncodable where Element: CBOREncodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Optional: PetrelCBORDecodable, CBORDecodable where Wrapped: CBORDecodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Optional: PetrelCBOREncodable, CBOREncodable where Wrapped: CBOREncodable {}

public enum PetrelDAGCBOR {
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    public static func decodeNewCodable<T: CBORDecodable>(_ type: T.Type, from _: RawSpan, strict _: Bool = false) throws -> T {
        fatalError("stub")
    }
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    public static func decodeNewCodable<T: CBORDecodable>(_ type: T.Type, from _: Data, strict _: Bool = false) throws -> T {
        fatalError("stub")
    }
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    public static func encodeNewCodable<T: CBOREncodable>(_ _: T) throws -> Data {
        Data()
    }
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    public static func _fastDecodeHook<T: CBORDecodable>(_ type: T.Type, from _: RawSpan) throws -> T {
        fatalError("stub")
    }
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    public static func _fastEncodeHook<T: CBOREncodable>(_ _: T) throws -> Data {
        Data()
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol _PetrelCBOREventStreamMessage {
    static func decodeEventStreamPayload(typeTag: UTF8Span, from decoder: inout CBORParserDecoder) throws(CodingError.Decoding) -> Self
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public typealias _CBORRawKeyDecodingField = _JSONRawKeyDecodingField

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct _CBORStructCursor {
    public var hasMore: Bool = false
    public init(hasMore: Bool = false) { self.hasMore = hasMore }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol CBORDecoderProtocol: ~Escapable {
    var codingPath: CodingPath { get }
    mutating func decode<T>(_: T.Type) throws(CodingError.Decoding) -> T
    mutating func decodeNil() throws(CodingError.Decoding) -> Bool
    mutating func decodeStruct<T>(
        _ body: (inout StubCBORStructDecoder) throws(CodingError.Decoding) -> T
    ) throws(CodingError.Decoding) -> T
    mutating func decodeString<V: DecodingStringVisitor>(_ visitor: V) throws(CodingError.Decoding) -> V.DecodedValue
    mutating func tryDecode<T>(
        _ body: (inout Self) throws(CodingError.Decoding) -> T
    ) -> Result<T, CodingError.Decoding>
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct StubCBORDecoder: CBORDecoderProtocol {
    public var codingPath: CodingPath { CodingPath() }
    public mutating func decode<T>(_: T.Type) throws(CodingError.Decoding) -> T {
        throw .stub("stub")
    }
    public mutating func decodeNil() throws(CodingError.Decoding) -> Bool { false }
    public mutating func decodeStruct<T>(
        _ body: (inout StubCBORStructDecoder) throws(CodingError.Decoding) -> T
    ) throws(CodingError.Decoding) -> T {
        var s = StubCBORStructDecoder()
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
    public mutating func _decodeStructFast<T>(
        _ body: (inout StubCBORDecoder, inout _CBORStructCursor) throws(CodingError.Decoding) -> T
    ) throws(CodingError.Decoding) -> T {
        var d = StubCBORDecoder()
        var c = _CBORStructCursor()
        return try body(&d, &c)
    }
    public mutating func _readFieldKey<F: _CBORRawKeyDecodingField>(_: F.Type, cursor _: inout _CBORStructCursor) throws(CodingError.Decoding) -> F {
        throw .stub("stub")
    }
    public mutating func _advanceObjectField(_ _: inout _CBORStructCursor) throws(CodingError.Decoding) -> Bool { false }
    public mutating func _skipUnknownValue(_ _: inout _CBORStructCursor) throws(CodingError.Decoding) {}
    public mutating func _tryMatchCanonicalCBORKey(_ _: StaticString, cursor _: inout _CBORStructCursor) -> Bool { false }
    public mutating func _trySpecField<T>(
        _ _: StaticString,
        into _: inout T?,
        cursor _: inout _CBORStructCursor
    ) throws(CodingError.Decoding) -> Bool { false }
    public mutating func _trySpecOptionalField<T>(
        _ _: StaticString,
        into _: inout T?,
        cursor _: inout _CBORStructCursor
    ) throws(CodingError.Decoding) -> Bool { false }
    public mutating func _decodeField<T>(into _: inout T?) throws(CodingError.Decoding) {}
    public mutating func _decodeOptionalField<T>(into _: inout T?) throws(CodingError.Decoding) {}
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public typealias CBORParserDecoder = StubCBORDecoder

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct StubCBORStructDecoder {
    public var codingPath: CodingPath { CodingPath() }
    public mutating func decodeEachField(
        _ field: (inout StubCBORDecoder) throws(CodingError.Decoding) -> Void,
        andValue value: (inout StubCBORDecoder) throws(CodingError.Decoding) -> Void
    ) throws(CodingError.Decoding) {
        var d = StubCBORDecoder()
        try field(&d)
        try value(&d)
    }
    public mutating func _decodeEachFieldCompact(
        _ field: (inout StubCBORDecoder) throws(CodingError.Decoding) -> Void,
        andValue value: (inout StubCBORDecoder) throws(CodingError.Decoding) -> Void
    ) throws(CodingError.Decoding) {
        var d = StubCBORDecoder()
        try field(&d)
        try value(&d)
    }
    public mutating func peekField<T>(
        key _: StaticString,
        decodeValue: (inout StubCBORDecoder) throws(CodingError.Decoding) -> T
    ) throws(CodingError.Decoding) -> T? {
        var d = StubCBORDecoder()
        return try decodeValue(&d)
    }
    public mutating func withWrappingDecoder<T>(
        _ body: (inout StubCBORDecoder) throws(CodingError.Decoding) -> T
    ) throws(CodingError.Decoding) -> T {
        var d = StubCBORDecoder()
        return try body(&d)
    }
    public mutating func withWrappingDecoderSkippingPeekedField<T>(
        _ body: (inout StubCBORDecoder) throws(CodingError.Decoding) -> T
    ) throws(CodingError.Decoding) -> T {
        var d = StubCBORDecoder()
        return try body(&d)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct CBORDictionaryEncoder {
    public mutating func encode<F, V>(field _: F, value _: V) throws(CodingError.Encoding) {}
    public mutating func encode<F>(field _: F, valueEncoder: (inout CBORDirectEncoder) throws(CodingError.Encoding) -> Void) throws(CodingError.Encoding) {
        var e = CBORDirectEncoder()
        try valueEncoder(&e)
    }
    public mutating func encode<V>(key _: String, value _: V) throws(CodingError.Encoding) {}
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct CBORDirectEncoder {
    public mutating func encodeNil() throws(CodingError.Encoding) {}
    public mutating func encode<T: CBOREncodable>(_ _: T) throws(CodingError.Encoding) {}
    public mutating func encodeString(_ _: String) throws(CodingError.Encoding) {}
    public mutating func encodeStructFields(
        count _: Int?,
        _ body: (inout CBORDictionaryEncoder) throws(CodingError.Encoding) -> Void
    ) throws(CodingError.Encoding) {
        var d = CBORDictionaryEncoder()
        try body(&d)
    }
    public mutating func _beginCanonicalMap(count _: Int, estimatedCapacity _: Int = 0) throws(CodingError.Encoding) {}
    public mutating func _endCanonicalMap() {}
    public mutating func _beginDynamicCanonicalMap(estimatedCapacity _: Int = 0) throws(CodingError.Encoding) -> Int { 0 }
    public mutating func _endDynamicCanonicalMap(headerOffset _: Int) throws(CodingError.Encoding) {}
    public mutating func _abortDynamicCanonicalMap(headerOffset _: Int) {}
    public mutating func _encodeDynamicMapEntry<T: CBOREncodable>(key _: borrowing String, value _: borrowing T) throws(CodingError.Encoding) {}
    public mutating func _appendPreformattedCBOR(_ _: StaticString) {}
    public mutating func _encodePreformattedCBOR<V>(_ _: StaticString, value _: V) throws(CodingError.Encoding) {}
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconStrictRefCBORCoding {
    public static func decodeStrictReference<T, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D,
        allowedKeys _: Set<String>,
        expectedTypeIdentifier _: String
    ) throws(CodingError.Decoding) -> T {
        try decoder.decode(type)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconCBORHelpers {
    public static func decodeOptionalLenient<T, E, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout D,
        strict _: Bool,
        rejectingNull _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalLenientNoExtra<T, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout D,
        strict _: Bool,
        rejectingNull _: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalNullAware<T, E, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout D,
        strict _: Bool,
        rejectingNull _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalNullAwareNoExtra<T, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout D,
        strict _: Bool,
        rejectingNull _: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalTriState<T, E, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout D,
        strict _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalTriStateNoExtra<T, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout D,
        strict _: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalNonNullable<T, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout D,
        strict _: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeWireTypeTag<D: CBORDecoderProtocol & ~Escapable>(
        from _: inout D
    ) -> String? {
        nil
    }
    public static func throwMissingRequiredField(
        _ key: StaticString,
        at _: CodingPath
    ) throws(CodingError.Decoding) -> Never {
        throw .stub("\\(key)")
    }
    public static func throwMissingRequiredField(
        missingBit _: Int,
        nulSeparatedNames _: StaticString,
        at _: CodingPath
    ) throws(CodingError.Decoding) -> Never {
        throw .stub("missing")
    }
    public static func decodeRequiredData<D: CBORDecoderProtocol & ~Escapable>(
        name _: StaticString,
        from _: inout D
    ) throws(CodingError.Decoding) -> Data {
        Data()
    }
    public static func decodeOptionalData<E, D: CBORDecoderProtocol & ~Escapable>(
        name _: StaticString,
        from _: inout D,
        strict _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> Data? {
        nil
    }
    public static func decodeOptionalDataNoExtra<D: CBORDecoderProtocol & ~Escapable>(
        name _: StaticString,
        from _: inout D,
        strict _: Bool
    ) throws(CodingError.Decoding) -> Data? {
        nil
    }
    public static func decodeWireTypeTagFast(
        from _: inout CBORParserDecoder,
        cursor _: inout _CBORStructCursor
    ) throws(CodingError.Decoding) -> String? {
        nil
    }
    public static func decodeUnknownExtraFieldFast<E>(
        from _: inout CBORParserDecoder,
        cursor _: inout _CBORStructCursor,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) {}
    public static func decodeOptionalLenientFast<T, E>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout CBORParserDecoder,
        cursor _: inout _CBORStructCursor,
        strict _: Bool,
        rejectingNull _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalLenientNoExtraFast<T>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout CBORParserDecoder,
        cursor _: inout _CBORStructCursor,
        strict _: Bool,
        rejectingNull _: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalNullAwareFast<T, E>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout CBORParserDecoder,
        cursor _: inout _CBORStructCursor,
        strict _: Bool,
        rejectingNull _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalNullAwareNoExtraFast<T>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout CBORParserDecoder,
        cursor _: inout _CBORStructCursor,
        strict _: Bool,
        rejectingNull _: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalTriStateFast<T, E>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout CBORParserDecoder,
        cursor _: inout _CBORStructCursor,
        strict _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeOptionalTriStateNoExtraFast<T>(
        _ type: T.Type,
        name _: StaticString,
        from decoder: inout CBORParserDecoder,
        cursor _: inout _CBORStructCursor,
        strict _: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decoder.decode(type)
    }
    public static func decodeRequiredDataFast(
        name _: StaticString,
        from _: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> Data {
        Data()
    }
    public static func decodeOptionalDataFast<E>(
        name _: StaticString,
        from _: inout CBORParserDecoder,
        cursor _: inout _CBORStructCursor,
        strict _: Bool,
        extraFields _: inout [String: E]
    ) throws(CodingError.Decoding) -> Data? {
        nil
    }
    public static func decodeOptionalDataNoExtraFast(
        name _: StaticString,
        from _: inout CBORParserDecoder,
        cursor _: inout _CBORStructCursor,
        strict _: Bool
    ) throws(CodingError.Decoding) -> Data? {
        nil
    }
    public static func encodeData(_ _: Data, to _: inout CBORDirectEncoder) throws(CodingError.Encoding) {}
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconUnionCBORCoding {
    public static func decodeFromGeneric<U: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: U.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> U {
        try decoder.decode(type)
    }
    public static func decodeMember<T, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> T {
        try decoder.decode(type)
    }
    public static func decodeMember<T>(
        _ type: T.Type,
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> T {
        try decoder.decode(type)
    }
    public static func encodeMember<T>(
        _ _: T,
        typeTag _: String,
        to _: inout CBORDirectEncoder
    ) throws(CodingError.Encoding) {}
}
"""

_LEXICON_DECODING_FOUNDATION_ONLY = _LEXICON_DECODING_SOURCE.read_text().split(
    "// MARK: - NewCodable Optional & Cold-Path Decoding Helpers"
)[0] + "\n".join(source.read_text() for source in _LEXICON_FOUNDATION_HELPER_SOURCES)

CONTAINER_STUB += NEW_CODABLE_STUB + """
public enum ATProtoNullable<Wrapped: Sendable>: Sendable {
    case null
    case value(Wrapped)

    public var value: Wrapped? {
        switch self {
        case .null: nil
        case let .value(value): value
        }
    }

    public init(_ value: Wrapped?) {
        self = value.map { .value($0) } ?? .null
    }
}

extension ATProtoNullable: Equatable where Wrapped: Equatable {}
extension ATProtoNullable: Hashable where Wrapped: Hashable {}

extension ATProtoNullable: Encodable where Wrapped: Encodable {
    public func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        case let .value(value):
            try value.encode(to: encoder)
        }
    }
}

extension ATProtoNullable: Decodable where Wrapped: Decodable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else {
            self = try .value(Wrapped(from: decoder))
        }
    }
}

extension ATProtoNullable where Wrapped: ATProtocolValue {
    public func toCBORValue() throws -> Any {
        switch self {
        case .null: NSNull()
        case let .value(value): try value.toCBORValue()
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtoNullable: PetrelJSONDecodable, JSONDecodable where Wrapped: JSONDecodable {
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtoNullable<Wrapped> {
        if try decoder.decodeNil() { return .null }
        return try .value(decoder.decode(Wrapped.self))
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtoNullable: PetrelJSONEncodable, JSONEncodable where Wrapped: JSONEncodable {
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        switch self {
        case .null: try encoder.encodeNil()
        case let .value(wrapped): try wrapped.encode(to: &encoder)
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtoNullable: PetrelCBORDecodable, CBORDecodable where Wrapped: CBORDecodable {
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtoNullable<Wrapped> {
        if try decoder.decodeNil() { return .null }
        return try .value(decoder.decode(Wrapped.self))
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtoNullable: PetrelCBOREncodable, CBOREncodable where Wrapped: CBOREncodable {
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        switch self {
        case .null: try encoder.encodeNil()
        case let .value(wrapped): try wrapped.encode(to: &encoder)
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtoData: PetrelJSONCodable, PetrelCBORCodable {
    public static func decode(
        from _: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtoData {
        .null
    }
    public static func _decodeExtraFieldValue<D: JSONDecoderProtocol & ~Escapable>(
        from _: inout D
    ) throws(CodingError.Decoding) -> ATProtoData {
        .null
    }
    public func encode(to _: inout JSONDirectEncoder) throws(CodingError.Encoding) {}
    public static func decode(
        from _: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtoData {
        .null
    }
    public static func _decodeExtraFieldValue<D: CBORDecoderProtocol & ~Escapable>(
        from _: inout D
    ) throws(CodingError.Decoding) -> ATProtoData {
        .null
    }
    public func encode(to _: inout CBORDirectEncoder) throws(CodingError.Encoding) {}
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtocolUnknown: PetrelJSONCodable, PetrelCBORCodable {
    public static func decode(
        from _: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        ATProtocolUnknown(data: .null)
    }
    public func encode(to _: inout JSONDirectEncoder) throws(CodingError.Encoding) {}
    public static func decode(
        from _: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        ATProtocolUnknown(data: .null)
    }
    public func encode(to _: inout CBORDirectEncoder) throws(CodingError.Encoding) {}
}
""" + "\n" + _LEXICON_DECODING_FOUNDATION_ONLY.replace("import Foundation\n", "").replace("import NewCodable\n", "").replace("import SIMDSerialization\n", "").replace("import PetrelCore\n", "")
