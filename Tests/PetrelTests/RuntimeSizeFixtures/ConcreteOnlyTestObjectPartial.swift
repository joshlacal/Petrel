import Foundation
@testable import Petrel
import PetrelCore
import SIMDSerialization

/// Field accumulator shared by the fixture's concrete JSON and CBOR decode loops.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
struct ConcreteOnlyTestObjectPartial {
    var title: String?
    var tags: [String]?
    var counts: [Int]?
    var reqNullable: String?
    var tri: ATProtoNullable<Int>?
    var link: ATProtoLink?
    var rawBytes: Bytes?
    var bigInt: Int?
    var extra: [String: ATProtoData] = [:]
    var wireTag: String?
    var seen: Set<ConcreteOnlyTestObject.Fields> = []

    /// Marks `field` as seen. Returns `false` when its value must be skipped: a repeated key,
    /// or a `$type` the enclosing union already consumed.
    mutating func claim(_ field: ConcreteOnlyTestObject.Fields, hidingTypeTag: Bool) -> Bool {
        if field == .dollarType, hidingTypeTag {
            return false
        }
        return seen.insert(field).inserted
    }

    mutating func decode(
        _ field: ConcreteOnlyTestObject.Fields,
        from decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor,
        strict: Bool
    ) throws(CodingError.Decoding) {
        switch field {
        case .title:
            title = try decoder.decode(String.self)
        case .tags:
            tags = try _LexiconNewCodableHelpers.decodeOptionalLenientFast(
                [String].self, name: "tags", from: &decoder, cursor: &cursor,
                strict: strict, rejectingNull: true, extraFields: &extra
            )
        case .counts:
            counts = try _LexiconNewCodableHelpers.decodeOptionalLenientFast(
                [Int].self, name: "counts", from: &decoder, cursor: &cursor,
                strict: strict, rejectingNull: false, extraFields: &extra
            )
        case .reqNullable:
            reqNullable = try decoder.decode(String?.self)
        case .tri:
            tri = try _LexiconNewCodableHelpers.decodeOptionalTriStateFast(
                ATProtoNullable<Int>.self, name: "tri", from: &decoder, cursor: &cursor,
                strict: strict, extraFields: &extra
            )
        case .link:
            link = try _LexiconNewCodableHelpers.decodeOptionalLenientFast(
                ATProtoLink.self, name: "link", from: &decoder, cursor: &cursor,
                strict: strict, rejectingNull: true, extraFields: &extra
            )
        case .rawBytes:
            rawBytes = try _LexiconNewCodableHelpers.decodeOptionalLenientFast(
                Bytes.self, name: "rawBytes", from: &decoder, cursor: &cursor,
                strict: strict, rejectingNull: true, extraFields: &extra
            )
        case .bigInt:
            bigInt = try _LexiconNewCodableHelpers.decodeOptionalLenientFast(
                Int.self, name: "bigInt", from: &decoder, cursor: &cursor,
                strict: strict, rejectingNull: true, extraFields: &extra
            )
        case .dollarType:
            wireTag = try _LexiconNewCodableHelpers.decodeWireTypeTagFast(from: &decoder, cursor: &cursor)
        case .unknown:
            break // The decode loop routes unknown keys to `decodeUnknownExtraFieldFast`.
        }
    }

    mutating func decode(
        _ field: ConcreteOnlyTestObject.Fields,
        from decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor,
        strict: Bool
    ) throws(CodingError.Decoding) {
        switch field {
        case .title:
            title = try decoder.decode(String.self)
        case .tags:
            tags = try _LexiconCBORHelpers.decodeOptionalLenientFast(
                [String].self, name: "tags", from: &decoder, cursor: &cursor,
                strict: strict, rejectingNull: true, extraFields: &extra
            )
        case .counts:
            counts = try _LexiconCBORHelpers.decodeOptionalLenientFast(
                [Int].self, name: "counts", from: &decoder, cursor: &cursor,
                strict: strict, rejectingNull: false, extraFields: &extra
            )
        case .reqNullable:
            reqNullable = try decoder.decode(String?.self)
        case .tri:
            tri = try _LexiconCBORHelpers.decodeOptionalTriStateFast(
                ATProtoNullable<Int>.self, name: "tri", from: &decoder, cursor: &cursor,
                strict: strict, extraFields: &extra
            )
        case .link:
            link = try _LexiconCBORHelpers.decodeOptionalLenientFast(
                ATProtoLink.self, name: "link", from: &decoder, cursor: &cursor,
                strict: strict, rejectingNull: true, extraFields: &extra
            )
        case .rawBytes:
            rawBytes = try _LexiconCBORHelpers.decodeOptionalLenientFast(
                Bytes.self, name: "rawBytes", from: &decoder, cursor: &cursor,
                strict: strict, rejectingNull: true, extraFields: &extra
            )
        case .bigInt:
            bigInt = try _LexiconCBORHelpers.decodeOptionalLenientFast(
                Int.self, name: "bigInt", from: &decoder, cursor: &cursor,
                strict: strict, rejectingNull: true, extraFields: &extra
            )
        case .dollarType:
            wireTag = try _LexiconCBORHelpers.decodeWireTypeTagFast(from: &decoder, cursor: &cursor)
        case .unknown:
            break // The decode loop routes unknown keys to `decodeUnknownExtraFieldFast`.
        }
    }

    func finish(title: String) -> ConcreteOnlyTestObject {
        ConcreteOnlyTestObject(
            title: title,
            tags: tags,
            counts: counts,
            reqNullable: reqNullable,
            tri: tri,
            link: link,
            rawBytes: rawBytes,
            bigInt: bigInt,
            extraFields: extra,
            wireTypeTag: wireTag
        )
    }
}
