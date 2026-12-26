import Foundation
import PetrelCore
import SIMDSerialization

// MARK: - Concrete `JSONParserDecoder` Dispatch Adapters

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
struct LexiconConcreteJSONDispatchAdapter<T: _LexiconObjectNewCodable>: JSONDecodable {
    let value: T

    @inline(__always)
    init(_ value: T) {
        self.value = value
    }

    @inline(__always)
    static func decode(
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> Self {
        try Self(T._decodeNewCodable(from: &decoder, hidingTypeTag: false))
    }

    @inline(never)
    @_optimize(size)
    static func decode<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> Self {
        let primitive = try decoder.decodeJSONPrimitive()
        let bytes: GrowableEncodingBytes
        do {
            bytes = try NewJSONEncoder(options: .init(withoutEscapingSlashes: true)).encode(primitive)
        } catch {
            throw CodingError.dataCorrupted(
                at: decoder.codingPath,
                debugDescription: "Failed to bridge JSONPrimitive to JSONParserDecoder: \(error)"
            )
        }
        return try _petrelNewJSONDecoder().decode(LexiconConcreteJSONDispatchAdapter<T>.self, from: bytes.bytes)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
struct ConcreteJSONValueDispatchAdapter<U: JSONDecodable>: JSONDecodable {
    let value: U

    @inline(__always)
    init(_ value: U) {
        self.value = value
    }

    @inline(__always)
    static func decode(
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> Self {
        try Self(U.decode(from: &decoder))
    }

    @inline(never)
    @_optimize(size)
    static func decode<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> Self {
        let primitive = try decoder.decodeJSONPrimitive()
        let bytes: GrowableEncodingBytes
        do {
            bytes = try NewJSONEncoder(options: .init(withoutEscapingSlashes: true)).encode(primitive)
        } catch {
            throw CodingError.dataCorrupted(
                at: decoder.codingPath,
                debugDescription: "Failed to bridge JSONPrimitive to JSONParserDecoder: \(error)"
            )
        }
        return try _petrelNewJSONDecoder().decode(ConcreteJSONValueDispatchAdapter<U>.self, from: bytes.bytes)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension _LexiconObjectNewCodable {
    /// Backwards-compatibility fallback for unregenerated overlay types that still implement
    /// only generic `_decodeNewCodable<D>(from:hidingTypeTag:)`. Regenerated concrete-only types
    /// override `_decodeNewCodable(from: inout JSONParserDecoder, hidingTypeTag:)` directly.
    @inline(never)
    @_optimize(size)
    static func _decodeNewCodable(
        from decoder: inout JSONParserDecoder,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self {
        try _decodeNewCodableFromGeneric(from: &decoder, hidingTypeTag: hidingTypeTag)
    }

    @inline(never)
    @_optimize(size)
    internal static func _decodeNewCodableFromGeneric<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self {
        try _decodeNewCodable(from: &decoder, hidingTypeTag: hidingTypeTag)
    }

    @inline(never)
    @_optimize(size)
    static func _decodeNewCodable<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self {
        if hidingTypeTag {
            return try decoder.decode(_LexiconUnionMemberAdapter<Self>.self).value
        }
        return try decoder.decode(LexiconConcreteJSONDispatchAdapter<Self>.self).value
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension _LexiconUnionNewCoding {
    /// Generic `JSONDecoderProtocol` bridge for generated unions, enums, and subscription `Message`s
    /// that only emit a concrete `decode(from: inout JSONParserDecoder)`.
    @inline(never)
    @_optimize(size)
    static func decodeFromGeneric<U: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: U.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> U {
        try decoder.decode(ConcreteJSONValueDispatchAdapter<U>.self).value
    }
}
