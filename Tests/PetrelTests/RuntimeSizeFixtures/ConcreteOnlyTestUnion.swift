import Foundation
@testable import Petrel
import PetrelCore
import SIMDSerialization

enum ConcreteOnlyTestUnion: Codable, ATProtocolCodable, ATProtocolValue, Equatable {
    case obj(ConcreteOnlyTestObject)

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: LexiconCodingKey.self)
        let typeValue = try container.decode(String.self, forKey: "$type")
        guard typeValue == ConcreteOnlyTestObject.typeIdentifier else {
            throw DecodingError.dataCorruptedError(forKey: "$type", in: container, debugDescription: "Unknown variant")
        }
        self = try .obj(_LexiconUnionCoding.decodeMember(ConcreteOnlyTestObject.self, from: container, decoder: decoder))
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case let .obj(val):
            try _LexiconUnionCoding.encodeMember(val, typeTag: ConcreteOnlyTestObject.typeIdentifier, to: encoder)
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ConcreteOnlyTestUnion: PetrelJSONCodable, PetrelCBORCodable {
    /// 1-line generic delegation to concrete `JSONParserDecoder`
    static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Self {
        try _LexiconUnionNewCoding.decodeFromGeneric(Self.self, from: &decoder)
    }

    static func decode(
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> Self {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            guard let tag = try structDecoder.peekField(key: "$type", decodeValue: { d throws(CodingError.Decoding) in
                try d.decode(String.self)
            }), tag == ConcreteOnlyTestObject.typeIdentifier else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Missing/invalid $type")
            }
            return try structDecoder.withWrappingDecoderSkippingPeekedField { d throws(CodingError.Decoding) in
                try .obj(_LexiconUnionNewCoding.decodeMember(ConcreteOnlyTestObject.self, from: &d))
            }
        }
    }

    func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        switch self {
        case let .obj(val):
            try _LexiconUnionNewCoding.encodeMember(val, typeTag: ConcreteOnlyTestObject.typeIdentifier, to: &encoder)
        }
    }

    /// 1-line generic delegation to concrete `CBORParserDecoder`
    static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Self {
        try _LexiconUnionCBORCoding.decodeFromGeneric(Self.self, from: &decoder)
    }

    static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> Self {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            guard let tag = try structDecoder.peekField(key: "$type", decodeValue: { d throws(CodingError.Decoding) in
                try d.decode(String.self)
            }), tag == ConcreteOnlyTestObject.typeIdentifier else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Missing/invalid $type")
            }
            return try structDecoder.withWrappingDecoderSkippingPeekedField { d throws(CodingError.Decoding) in
                try .obj(_LexiconUnionCBORCoding.decodeMember(ConcreteOnlyTestObject.self, from: &d))
            }
        }
    }

    func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        switch self {
        case let .obj(val):
            try _LexiconUnionCBORCoding.encodeMember(val, typeTag: ConcreteOnlyTestObject.typeIdentifier, to: &encoder)
        }
    }
}
