import Foundation
import PetrelCore
import SIMDSerialization

// MARK: - Concrete `CBORParserDecoder` Dispatch Adapters

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@inline(never)
@_optimize(size)
func _petrelBridgeCBORPrimitiveToConcrete<R: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
    _ adapterType: R.Type,
    from decoder: inout D
) throws(CodingError.Decoding) -> R {
    let primitive = try decoder.decodeCBORPrimitive()
    let isDAG = decoder.rawCBORBytesAreCanonicalDAGCBOR
    let encOptions: NewCBOREncoder.Options = isDAG ? .dagCBOR : .rfc8949
    let decOptions: NewCBORDecoder.Options = isDAG ? .dagCBOR : .rfc8949
    let bytes: GrowableEncodingBytes
    do {
        bytes = try NewCBOREncoder(options: encOptions).encode(primitive)
    } catch {
        throw CodingError.dataCorrupted(
            at: decoder.codingPath,
            debugDescription: "Failed to bridge CBORPrimitive to CBORParserDecoder: \(error)"
        )
    }
    return try NewCBORDecoder(options: decOptions).decode(adapterType, from: bytes.bytes)
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
struct LexiconConcreteCBORDispatchAdapter<T: _LexiconObjectCBORCodable>: CBORDecodable {
    let value: T

    @inline(__always)
    init(_ value: T) {
        self.value = value
    }

    @inline(__always)
    static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> Self {
        try Self(T._decodeDAGCBOR(from: &decoder, hidingTypeTag: false))
    }

    @inline(never)
    @_optimize(size)
    static func decode<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> Self {
        try _petrelBridgeCBORPrimitiveToConcrete(Self.self, from: &decoder)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
struct ConcreteCBORValueDispatchAdapter<U: CBORDecodable>: CBORDecodable {
    let value: U

    @inline(__always)
    init(_ value: U) {
        self.value = value
    }

    @inline(__always)
    static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> Self {
        try Self(U.decode(from: &decoder))
    }

    @inline(never)
    @_optimize(size)
    static func decode<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> Self {
        try _petrelBridgeCBORPrimitiveToConcrete(Self.self, from: &decoder)
    }
}

/// Re-encodes a validated strict reference so it can be decoded by the concrete `CBORParserDecoder`.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@inline(never)
@_optimize(size)
func petrelEncodeStrictReference<D: CBORDecoderProtocol & ~Escapable>(
    _ primitive: CBORPrimitive,
    from decoder: inout D
) throws(CodingError.Decoding) -> GrowableEncodingBytes {
    do {
        return try NewCBOREncoder(options: .rfc8949).encode(primitive)
    } catch {
        throw CodingError.dataCorrupted(
            at: decoder.codingPath,
            debugDescription: "Failed to encode strict reference CBORPrimitive: \(error)"
        )
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension _LexiconObjectCBORCodable {
    @inline(never)
    @_optimize(size)
    static func _decodeDAGCBOR(
        from decoder: inout CBORParserDecoder,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self {
        try _decodeDAGCBORFromGeneric(from: &decoder, hidingTypeTag: hidingTypeTag)
    }

    @inline(never)
    @_optimize(size)
    internal static func _decodeDAGCBORFromGeneric<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self {
        try _decodeDAGCBOR(from: &decoder, hidingTypeTag: hidingTypeTag)
    }

    @inline(never)
    @_optimize(size)
    static func _decodeDAGCBOR<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self {
        if hidingTypeTag {
            return try decoder.decode(_LexiconUnionMemberCBORAdapter<Self>.self).value
        }
        return try decoder.decode(LexiconConcreteCBORDispatchAdapter<Self>.self).value
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension _LexiconUnionCBORCoding {
    /// Generic `CBORDecoderProtocol` bridge for generated unions, enums, and subscription `Message`s
    /// that only emit a concrete `decode(from: inout CBORParserDecoder)`.
    @inline(never)
    @_optimize(size)
    static func decodeFromGeneric<U: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: U.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> U {
        try decoder.decode(ConcreteCBORValueDispatchAdapter<U>.self).value
    }
}
