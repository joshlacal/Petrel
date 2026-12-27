import Foundation
@testable import Petrel
import PetrelCore
import SIMDSerialization

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ConcreteOnlyTestObject: _LexiconObjectNewCodable, _LexiconObjectCBORCodable {
    enum Fields: JSONOptimizedCodingField, _JSONRawKeyDecodingField {
        case title, tags, counts, reqNullable, tri, link, rawBytes, bigInt, dollarType, unknown

        var staticString: StaticString {
            switch self {
            case .title: "title"
            case .tags: "tags"
            case .counts: "counts"
            case .reqNullable: "reqNullable"
            case .tri: "tri"
            case .link: "link"
            case .rawBytes: "rawBytes"
            case .bigInt: "bigInt"
            case .dollarType: "$type"
            case .unknown: "$petrelUnknownField"
            }
        }

        static func _fieldRawBytes(_ base: UnsafePointer<UInt8>, count: Int) throws(CodingError.Decoding) -> Fields {
            let name = String(bytes: UnsafeBufferPointer(start: base, count: count), encoding: .utf8)
            return switch name {
            case "title": .title
            case "tags": .tags
            case "counts": .counts
            case "reqNullable": .reqNullable
            case "tri": .tri
            case "link": .link
            case "rawBytes": .rawBytes
            case "bigInt": .bigInt
            case "$type": .dollarType
            default: .unknown
            }
        }
    }

    /// ONLY concrete `JSONParserDecoder` implemented (generic `<D>` omitted!)
    static func _decodeNewCodable(
        from decoder: inout JSONParserDecoder,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self {
        let strict = _PetrelNewCodableStrictScope.isStrict
        return try decoder._decodeStructFast { _d, _c throws(CodingError.Decoding) in
            var partial = ConcreteOnlyTestObjectPartial()
            while _c.hasMore {
                let field = try _d._readFieldKey(Fields.self)
                if field == .unknown {
                    try _LexiconNewCodableHelpers.decodeUnknownExtraFieldFast(from: &_d, cursor: &_c, extraFields: &partial.extra)
                } else if partial.claim(field, hidingTypeTag: hidingTypeTag) {
                    try partial.decode(field, from: &_d, cursor: &_c, strict: strict)
                } else {
                    try _d._skipUnknownValue(&_c)
                }
                _c.hasMore = try _d._advanceObjectField(&_c)
            }
            guard let title = partial.title else {
                try _LexiconNewCodableHelpers.throwMissingRequiredField("title", at: _d.codingPath)
            }
            guard partial.seen.contains(.reqNullable) else {
                try _LexiconNewCodableHelpers.throwMissingRequiredField("reqNullable", at: _d.codingPath)
            }
            return partial.finish(title: title)
        }
    }

    func _encodeNewCodable(
        to encoder: inout JSONDirectEncoder,
        withTypeTag typeTag: String?
    ) throws(CodingError.Encoding) {
        try encoder.encodeDictionary { d throws(CodingError.Encoding) in
            try d.encode(field: Fields.title, value: title)
            if let tags { try d.encode(field: Fields.tags, value: tags) }
            if let counts { try d.encode(field: Fields.counts, value: counts) }
            try d.encode(field: Fields.reqNullable, value: reqNullable)
            if let tri { try d.encode(field: Fields.tri, value: tri) }
            if let link { try d.encode(field: Fields.link, value: link) }
            if let rawBytes { try d.encode(field: Fields.rawBytes, value: rawBytes) }
            if let bigInt { try d.encode(field: Fields.bigInt, value: bigInt) }
            for (k, v) in extraFields where !hasValue(forField: k) {
                try d.encode(key: k, value: v)
            }
            if let tag = typeTag ?? wireTypeTag {
                try d.encode(field: Fields.dollarType, value: tag)
            }
        }
    }

    /// ONLY concrete `CBORParserDecoder` implemented (generic `<D>` omitted!)
    static func _decodeDAGCBOR(
        from decoder: inout CBORParserDecoder,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self {
        let strict = _PetrelNewCodableStrictScope.isStrict
        return try decoder._decodeStructFast { _d, _c throws(CodingError.Decoding) in
            var partial = ConcreteOnlyTestObjectPartial()
            while _c.hasMore {
                let field = try _d._readFieldKey(Fields.self, cursor: &_c)
                if field == .unknown {
                    try _LexiconCBORHelpers.decodeUnknownExtraFieldFast(from: &_d, cursor: &_c, extraFields: &partial.extra)
                } else if partial.claim(field, hidingTypeTag: hidingTypeTag) {
                    try partial.decode(field, from: &_d, cursor: &_c, strict: strict)
                } else {
                    try _d._skipUnknownValue(&_c)
                }
                _c.hasMore = try _d._advanceObjectField(&_c)
            }
            guard let title = partial.title else {
                try _LexiconCBORHelpers.throwMissingRequiredField("title", at: _d.codingPath)
            }
            guard partial.seen.contains(.reqNullable) else {
                try _LexiconCBORHelpers.throwMissingRequiredField("reqNullable", at: _d.codingPath)
            }
            return partial.finish(title: title)
        }
    }

    func _encodeDAGCBOR(
        to encoder: inout CBORDirectEncoder,
        withTypeTag typeTag: String?
    ) throws(CodingError.Encoding) {
        try encoder.encodeStructFields(count: nil) { d throws(CodingError.Encoding) in
            try d.encode(field: Fields.title, value: title)
            if let tags { try d.encode(field: Fields.tags, value: tags) }
            if let counts { try d.encode(field: Fields.counts, value: counts) }
            try d.encode(field: Fields.reqNullable, value: reqNullable)
            if let tri { try d.encode(field: Fields.tri, value: tri) }
            if let link { try d.encode(field: Fields.link, value: link) }
            if let rawBytes { try d.encode(field: Fields.rawBytes, value: rawBytes) }
            if let bigInt { try d.encode(field: Fields.bigInt, value: bigInt) }
            for (k, v) in extraFields where !hasValue(forField: k) {
                try d.encode(key: k, value: v)
            }
            if let tag = typeTag ?? wireTypeTag {
                try d.encode(field: Fields.dollarType, value: tag)
            }
        }
    }
}
