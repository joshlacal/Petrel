import Foundation
@testable import Petrel
import PetrelCore
import SIMDSerialization
import Testing

// MARK: - Concrete-Only Test Fixtures (Post-Regeneration Shape)

private struct _ConcreteOnlyTestObject: ATProtocolCodable, ATProtocolValue, _LexiconObjectCodable, Equatable, Hashable {
    static let typeIdentifier = "com.example.runtime.concreteObj"

    let title: String
    let tags: [String]?
    let counts: [Int]?
    let reqNullable: String?
    let tri: ATProtoNullable<Int>?
    let link: ATProtoLink?
    let rawBytes: Bytes?
    let bigInt: Int?
    let extraFields: [String: ATProtoData]
    var wireTypeTag: String?

    init(
        title: String,
        tags: [String]? = nil,
        counts: [Int]? = nil,
        reqNullable: String? = nil,
        tri: ATProtoNullable<Int>? = nil,
        link: ATProtoLink? = nil,
        rawBytes: Bytes? = nil,
        bigInt: Int? = nil,
        extraFields: [String: ATProtoData] = [:],
        wireTypeTag: String? = nil
    ) {
        self.title = title
        self.tags = tags
        self.counts = counts
        self.reqNullable = reqNullable
        self.tri = tri
        self.link = link
        self.rawBytes = rawBytes
        self.bigInt = bigInt
        self.extraFields = extraFields
        self.wireTypeTag = wireTypeTag
    }

    private static let knownFieldKeys: Set<String> = [
        "$type", "title", "tags", "counts", "reqNullable", "tri", "link", "rawBytes", "bigInt",
    ]

    func hasValue(forField name: String) -> Bool {
        switch name {
        case "title", "reqNullable": true
        case "tags": tags != nil
        case "counts": counts != nil
        case "tri": tri != nil
        case "link": link != nil
        case "rawBytes": rawBytes != nil
        case "bigInt": bigInt != nil
        default: false
        }
    }

    /// Compact iOS 18 Foundation decoder using the new KeyedDecodingContainer<LexiconCodingKey> helpers
    init(from decoder: Decoder) throws {
        let strict = decoder.isATProtoStrictDecoding
        if let unionDecoder = decoder as? ATProtoUnionMemberDecoder {
            self = try .init(
                _lexiconContainer: unionDecoder._baseContainer(keyedBy: LexiconCodingKey.self),
                strict: strict,
                hidingTypeTag: true
            )
        } else {
            self = try .init(
                _lexiconContainer: decoder.container(keyedBy: LexiconCodingKey.self),
                strict: strict,
                hidingTypeTag: false
            )
        }
    }

    @_optimize(size)
    init(
        _lexiconContainer container: KeyedDecodingContainer<LexiconCodingKey>,
        strict: Bool,
        hidingTypeTag: Bool
    ) throws {
        var malformed: Set<String> = []
        title = try container.decode(String.self, forKey: "title")
        tags = try container.decodeOptionalStringArrayLenient(
            forKey: "tags",
            strict: strict,
            rejectingNull: true,
            malformedFields: &malformed
        )
        counts = try container.decodeOptionalIntArrayLenient(
            forKey: "counts",
            strict: strict,
            rejectingNull: false,
            malformedFields: &malformed
        )
        reqNullable = try container.decodeRequiredNullable(String.self, forKey: "reqNullable")
        tri = try container.decodeOptionalTriStateLenient(
            ATProtoNullable<Int>.self,
            forKey: "tri",
            strict: strict,
            malformedFields: &malformed
        )
        link = try container.decodeOptionalLenient(
            ATProtoLink.self,
            forKey: "link",
            strict: strict,
            rejectingNull: true,
            malformedFields: &malformed
        )
        rawBytes = try container.decodeOptionalLenient(
            Bytes.self,
            forKey: "rawBytes",
            strict: strict,
            rejectingNull: true,
            malformedFields: &malformed
        )
        bigInt = try container.decodeOptionalLenient(
            Int.self,
            forKey: "bigInt",
            strict: strict,
            rejectingNull: true,
            malformedFields: &malformed
        )
        extraFields = try ATProtoData._decodeExtraFields(
            from: container,
            knownKeys: Self.knownFieldKeys,
            keepingMalformed: malformed
        )
        wireTypeTag = ATProtoData._decodeTypeTag(from: container, hidingTypeTag: hidingTypeTag)
    }

    func encode(to encoder: Encoder) throws {
        try _encode(to: encoder, withTypeTag: nil)
    }

    func _encode(to encoder: Encoder, withTypeTag typeTag: String?) throws {
        var container = encoder.container(keyedBy: LexiconCodingKey.self)
        try container.encode(title, forKey: "title")
        if let tags { try container.encode(tags, forKey: "tags") }
        if let counts { try container.encode(counts, forKey: "counts") }
        try container.encode(reqNullable, forKey: "reqNullable")
        if let tri { try container.encode(tri, forKey: "tri") }
        if let link { try container.encode(link, forKey: "link") }
        if let rawBytes { try container.encode(rawBytes, forKey: "rawBytes") }
        if let bigInt { try container.encode(bigInt, forKey: "bigInt") }
        if !extraFields.isEmpty {
            try ATProtoData.encodeExtraFields(extraFields, to: encoder, unlessSet: hasValue(forField:))
        }
        if let tag = typeTag ?? wireTypeTag {
            try container.encode(tag, forKey: "$type")
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title
            && lhs.tags == rhs.tags
            && lhs.counts == rhs.counts
            && lhs.reqNullable == rhs.reqNullable
            && lhs.tri == rhs.tri
            && lhs.link == rhs.link
            && lhs.rawBytes == rhs.rawBytes
            && lhs.bigInt == rhs.bigInt
            && lhs.extraFields == rhs.extraFields
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(title)
        hasher.combine(tags)
        hasher.combine(counts)
        hasher.combine(reqNullable)
        hasher.combine(tri)
        hasher.combine(link)
        hasher.combine(rawBytes)
        hasher.combine(bigInt)
        hasher.combine(extraFields)
    }

    // Intentionally OMIT `toCBORValue()` to test default `ATProtocolCodable.toCBORValue()` fallback!
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension _ConcreteOnlyTestObject: _LexiconObjectNewCodable, _LexiconObjectCBORCodable {
    enum _Fields: JSONOptimizedCodingField, _JSONRawKeyDecodingField {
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

        static func _fieldRawBytes(_ base: UnsafePointer<UInt8>, count: Int) throws(CodingError.Decoding) -> _Fields {
            let s = String(decoding: UnsafeBufferPointer(start: base, count: count), as: UTF8.self)
            return switch s {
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
            var seen: UInt32 = 0

            while _c.hasMore {
                switch try _d._readFieldKey(_Fields.self) {
                case .title:
                    if (seen & (1 << 0)) == 0 {
                        seen |= 1 << 0
                        title = try _d.decode(String.self)
                    } else { try _d._skipUnknownValue(&_c) }
                case .tags:
                    if (seen & (1 << 1)) == 0 {
                        seen |= 1 << 1
                        tags = try _LexiconNewCodableHelpers.decodeOptionalLenientFast([String].self, name: "tags", from: &_d, cursor: &_c, strict: strict, rejectingNull: true, extraFields: &extra)
                    } else { try _d._skipUnknownValue(&_c) }
                case .counts:
                    if (seen & (1 << 2)) == 0 {
                        seen |= 1 << 2
                        counts = try _LexiconNewCodableHelpers.decodeOptionalLenientFast([Int].self, name: "counts", from: &_d, cursor: &_c, strict: strict, rejectingNull: false, extraFields: &extra)
                    } else { try _d._skipUnknownValue(&_c) }
                case .reqNullable:
                    if (seen & (1 << 3)) == 0 {
                        seen |= 1 << 3
                        reqNullable = try _d.decode(String?.self)
                    } else { try _d._skipUnknownValue(&_c) }
                case .tri:
                    if (seen & (1 << 4)) == 0 {
                        seen |= 1 << 4
                        tri = try _LexiconNewCodableHelpers.decodeOptionalTriStateFast(ATProtoNullable<Int>.self, name: "tri", from: &_d, cursor: &_c, strict: strict, extraFields: &extra)
                    } else { try _d._skipUnknownValue(&_c) }
                case .link:
                    if (seen & (1 << 5)) == 0 {
                        seen |= 1 << 5
                        link = try _LexiconNewCodableHelpers.decodeOptionalLenientFast(ATProtoLink.self, name: "link", from: &_d, cursor: &_c, strict: strict, rejectingNull: true, extraFields: &extra)
                    } else { try _d._skipUnknownValue(&_c) }
                case .rawBytes:
                    if (seen & (1 << 6)) == 0 {
                        seen |= 1 << 6
                        rawBytes = try _LexiconNewCodableHelpers.decodeOptionalLenientFast(Bytes.self, name: "rawBytes", from: &_d, cursor: &_c, strict: strict, rejectingNull: true, extraFields: &extra)
                    } else { try _d._skipUnknownValue(&_c) }
                case .bigInt:
                    if (seen & (1 << 7)) == 0 {
                        seen |= 1 << 7
                        bigInt = try _LexiconNewCodableHelpers.decodeOptionalLenientFast(Int.self, name: "bigInt", from: &_d, cursor: &_c, strict: strict, rejectingNull: true, extraFields: &extra)
                    } else { try _d._skipUnknownValue(&_c) }
                case .dollarType:
                    if !hidingTypeTag && (seen & (1 << 8)) == 0 {
                        seen |= 1 << 8
                        wireTag = try _LexiconNewCodableHelpers.decodeWireTypeTagFast(from: &_d, cursor: &_c)
                    } else { try _d._skipUnknownValue(&_c) }
                case .unknown:
                    try _LexiconNewCodableHelpers.decodeUnknownExtraFieldFast(from: &_d, cursor: &_c, extraFields: &extra)
                }
                _c.hasMore = try _d._advanceObjectField(&_c)
            }
            guard let title else {
                try _LexiconNewCodableHelpers.throwMissingRequiredField("title", at: _d.codingPath)
            }
            guard (seen & (1 << 3)) != 0 else {
                try _LexiconNewCodableHelpers.throwMissingRequiredField("reqNullable", at: _d.codingPath)
            }
            return Self(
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

    func _encodeNewCodable(
        to encoder: inout JSONDirectEncoder,
        withTypeTag typeTag: String?
    ) throws(CodingError.Encoding) {
        try encoder.encodeDictionary { d throws(CodingError.Encoding) in
            try d.encode(field: _Fields.title, value: title)
            if let tags { try d.encode(field: _Fields.tags, value: tags) }
            if let counts { try d.encode(field: _Fields.counts, value: counts) }
            try d.encode(field: _Fields.reqNullable, value: reqNullable)
            if let tri { try d.encode(field: _Fields.tri, value: tri) }
            if let link { try d.encode(field: _Fields.link, value: link) }
            if let rawBytes { try d.encode(field: _Fields.rawBytes, value: rawBytes) }
            if let bigInt { try d.encode(field: _Fields.bigInt, value: bigInt) }
            for (k, v) in extraFields where !hasValue(forField: k) {
                try d.encode(key: k, value: v)
            }
            if let tag = typeTag ?? wireTypeTag {
                try d.encode(field: _Fields.dollarType, value: tag)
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
            var seen: UInt32 = 0

            while _c.hasMore {
                switch try _d._readFieldKey(_Fields.self, cursor: &_c) {
                case .title:
                    if (seen & (1 << 0)) == 0 {
                        seen |= 1 << 0
                        title = try _d.decode(String.self)
                    } else { try _d._skipUnknownValue(&_c) }
                case .tags:
                    if (seen & (1 << 1)) == 0 {
                        seen |= 1 << 1
                        tags = try _LexiconCBORHelpers.decodeOptionalLenientFast([String].self, name: "tags", from: &_d, cursor: &_c, strict: strict, rejectingNull: true, extraFields: &extra)
                    } else { try _d._skipUnknownValue(&_c) }
                case .counts:
                    if (seen & (1 << 2)) == 0 {
                        seen |= 1 << 2
                        counts = try _LexiconCBORHelpers.decodeOptionalLenientFast([Int].self, name: "counts", from: &_d, cursor: &_c, strict: strict, rejectingNull: false, extraFields: &extra)
                    } else { try _d._skipUnknownValue(&_c) }
                case .reqNullable:
                    if (seen & (1 << 3)) == 0 {
                        seen |= 1 << 3
                        reqNullable = try _d.decode(String?.self)
                    } else { try _d._skipUnknownValue(&_c) }
                case .tri:
                    if (seen & (1 << 4)) == 0 {
                        seen |= 1 << 4
                        tri = try _LexiconCBORHelpers.decodeOptionalTriStateFast(ATProtoNullable<Int>.self, name: "tri", from: &_d, cursor: &_c, strict: strict, extraFields: &extra)
                    } else { try _d._skipUnknownValue(&_c) }
                case .link:
                    if (seen & (1 << 5)) == 0 {
                        seen |= 1 << 5
                        link = try _LexiconCBORHelpers.decodeOptionalLenientFast(ATProtoLink.self, name: "link", from: &_d, cursor: &_c, strict: strict, rejectingNull: true, extraFields: &extra)
                    } else { try _d._skipUnknownValue(&_c) }
                case .rawBytes:
                    if (seen & (1 << 6)) == 0 {
                        seen |= 1 << 6
                        rawBytes = try _LexiconCBORHelpers.decodeOptionalLenientFast(Bytes.self, name: "rawBytes", from: &_d, cursor: &_c, strict: strict, rejectingNull: true, extraFields: &extra)
                    } else { try _d._skipUnknownValue(&_c) }
                case .bigInt:
                    if (seen & (1 << 7)) == 0 {
                        seen |= 1 << 7
                        bigInt = try _LexiconCBORHelpers.decodeOptionalLenientFast(Int.self, name: "bigInt", from: &_d, cursor: &_c, strict: strict, rejectingNull: true, extraFields: &extra)
                    } else { try _d._skipUnknownValue(&_c) }
                case .dollarType:
                    if !hidingTypeTag && (seen & (1 << 8)) == 0 {
                        seen |= 1 << 8
                        wireTag = try _LexiconCBORHelpers.decodeWireTypeTagFast(from: &_d, cursor: &_c)
                    } else { try _d._skipUnknownValue(&_c) }
                case .unknown:
                    try _LexiconCBORHelpers.decodeUnknownExtraFieldFast(from: &_d, cursor: &_c, extraFields: &extra)
                }
                _c.hasMore = try _d._advanceObjectField(&_c)
            }
            guard let title else {
                try _LexiconCBORHelpers.throwMissingRequiredField("title", at: _d.codingPath)
            }
            guard (seen & (1 << 3)) != 0 else {
                try _LexiconCBORHelpers.throwMissingRequiredField("reqNullable", at: _d.codingPath)
            }
            return Self(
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

    func _encodeDAGCBOR(
        to encoder: inout CBORDirectEncoder,
        withTypeTag typeTag: String?
    ) throws(CodingError.Encoding) {
        try encoder.encodeStructFields(count: nil) { d throws(CodingError.Encoding) in
            try d.encode(field: _Fields.title, value: title)
            if let tags { try d.encode(field: _Fields.tags, value: tags) }
            if let counts { try d.encode(field: _Fields.counts, value: counts) }
            try d.encode(field: _Fields.reqNullable, value: reqNullable)
            if let tri { try d.encode(field: _Fields.tri, value: tri) }
            if let link { try d.encode(field: _Fields.link, value: link) }
            if let rawBytes { try d.encode(field: _Fields.rawBytes, value: rawBytes) }
            if let bigInt { try d.encode(field: _Fields.bigInt, value: bigInt) }
            for (k, v) in extraFields where !hasValue(forField: k) {
                try d.encode(key: k, value: v)
            }
            if let tag = typeTag ?? wireTypeTag {
                try d.encode(field: _Fields.dollarType, value: tag)
            }
        }
    }
}

extension _ConcreteOnlyTestObject: _PetrelFastJSONCodable, _PetrelFastDAGCBORCodable {
    static func _petrelFastDecodeJSON(from data: Data) throws -> Self? {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            return try PetrelJSON._fastDecodeHook(Self.self, from: data)
        }
        return nil
    }

    func _petrelFastEncodeJSON() throws -> Data? {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            return try PetrelJSON._fastEncodeHook(self)
        }
        return nil
    }

    static func _petrelFastDecodeDAGCBOR(from bytes: RawSpan) throws -> Self? {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            return try PetrelDAGCBOR._fastDecodeHook(Self.self, from: bytes)
        }
        return nil
    }

    func _petrelFastEncodeDAGCBOR() throws -> Data? {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            return try PetrelDAGCBOR._fastEncodeHook(self)
        }
        return nil
    }
}

private enum _ConcreteOnlyTestUnion: Codable, ATProtocolCodable, ATProtocolValue, Equatable {
    case obj(_ConcreteOnlyTestObject)

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: LexiconCodingKey.self)
        let typeValue = try container.decode(String.self, forKey: "$type")
        guard typeValue == _ConcreteOnlyTestObject.typeIdentifier else {
            throw DecodingError.dataCorruptedError(forKey: "$type", in: container, debugDescription: "Unknown variant")
        }
        self = try .obj(_LexiconUnionCoding.decodeMember(_ConcreteOnlyTestObject.self, from: container, decoder: decoder))
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case let .obj(val):
            try _LexiconUnionCoding.encodeMember(val, typeTag: _ConcreteOnlyTestObject.typeIdentifier, to: encoder)
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension _ConcreteOnlyTestUnion: PetrelJSONCodable, PetrelCBORCodable {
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
            }), tag == _ConcreteOnlyTestObject.typeIdentifier else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Missing/invalid $type")
            }
            return try structDecoder.withWrappingDecoderSkippingPeekedField { d throws(CodingError.Decoding) in
                try .obj(_LexiconUnionNewCoding.decodeMember(_ConcreteOnlyTestObject.self, from: &d))
            }
        }
    }

    func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        switch self {
        case let .obj(val):
            try _LexiconUnionNewCoding.encodeMember(val, typeTag: _ConcreteOnlyTestObject.typeIdentifier, to: &encoder)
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
            }), tag == _ConcreteOnlyTestObject.typeIdentifier else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Missing/invalid $type")
            }
            return try structDecoder.withWrappingDecoderSkippingPeekedField { d throws(CodingError.Decoding) in
                try .obj(_LexiconUnionCBORCoding.decodeMember(_ConcreteOnlyTestObject.self, from: &d))
            }
        }
    }

    func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        switch self {
        case let .obj(val):
            try _LexiconUnionCBORCoding.encodeMember(val, typeTag: _ConcreteOnlyTestObject.typeIdentifier, to: &encoder)
        }
    }
}

@Suite("Runtime Binary-Size Helpers & Concrete-Only Protocol Bridges")
struct RuntimeSizeHelpersTests {
    private static let sampleCID = "bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inline(never)
    private static func _invokeGenericJSONDecode<T: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> T {
        try T.decode(from: &decoder)
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inline(never)
    private static func _invokeGenericCBORDecode<T: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> T {
        try T.decode(from: &decoder)
    }

    @Test("Concrete-only _LexiconObjectNewCodable & _LexiconObjectCBORCodable bridge across Parser, Generic, Primitive, and StrictRef")
    func concreteOnlyObjectAndUnionBridges() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }

        let json = Data(#"""
        {
          "$type": "com.example.runtime.concreteObj",
          "title": "hello",
          "tags": ["a", "b"],
          "counts": [1, 2, 3],
          "reqNullable": null,
          "tri": 7,
          "link": {"$link": "\#(Self.sampleCID)"},
          "rawBytes": {"$bytes": "YWJj"},
          "bigInt": 9007199254740993,
          "extraOne": "kept"
        }
        """#.utf8)

        // 1. Direct `_fastDecodeHook` / `_fastEncodeHook`
        let direct = try PetrelJSON.decode(_ConcreteOnlyTestObject.self, from: json)
        let foundation = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(_ConcreteOnlyTestObject.self, from: json)
        }
        #expect(direct == foundation)
        #expect(direct.wireTypeTag == "com.example.runtime.concreteObj")
        #expect(direct.bigInt == 9_007_199_254_740_993)
        #expect(direct.tri == .value(7))
        #expect(direct.extraFields["extraOne"] == .string("kept"))

        // 2. JSONPrimitiveDecoder bridge on object & union (verifying hidingTypeTag: true hides $type)
        let prim = try _petrelNewJSONDecoder().decode(JSONPrimitive.self, fromData: json)
        var objPrimDec = JSONPrimitiveDecoder(value: prim)
        let fromPrimObj = try _ConcreteOnlyTestObject.decode(from: &objPrimDec)
        #expect(fromPrimObj == direct)
        #expect(fromPrimObj.wireTypeTag == "com.example.runtime.concreteObj")

        let unionDirect = try _petrelNewJSONDecoder().decode(_ConcreteOnlyTestUnion.self, fromData: json)
        var unionPrimDec = JSONPrimitiveDecoder(value: prim)
        let unionFromPrim = try _ConcreteOnlyTestUnion.decode(from: &unionPrimDec)
        #expect(unionDirect == unionFromPrim)
        if case let .obj(inner) = unionFromPrim {
            #expect(inner.wireTypeTag == nil)
            #expect(inner.extraFields["$type"] == nil)
            #expect(inner.extraFields["extraOne"] == .string("kept"))
        }

        // 3. Duplicate unknown key purity preserved when `D == JSONParserDecoder` in generic `<D>` context
        let dupJSON = Data(#"{"title":"dup","reqNullable":"ok","u":1,"u":2}"#.utf8)
        let dupBox = _PetrelPureDecodeScope.Box()
        struct _GenBox: JSONDecodable {
            let val: _ConcreteOnlyTestObject
            static func decode(from decoder: inout some JSONDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> Self {
                try Self(val: RuntimeSizeHelpersTests._invokeGenericJSONDecode(_ConcreteOnlyTestObject.self, from: &decoder))
            }
        }
        let dupDecoded = try _PetrelPureDecodeScope.$current.withValue(dupBox) {
            try _petrelNewJSONDecoder().decode(_GenBox.self, fromData: dupJSON).val
        }
        #expect(dupBox.isPure == false)
        #expect(dupDecoded.extraFields["u"] == .integer(1))

        // 4. DAG-CBOR `_fastEncodeHook` / `_fastDecodeHook` + `CBORPrimitiveDecoder` object & union bridges
        let cborData = try unionDirect.encodedDAGCBOR()
        let cborUnionDirect = try NewCBORDecoder(options: .dagCBOR).decode(_ConcreteOnlyTestUnion.self, fromData: cborData)
        #expect(cborUnionDirect == unionDirect)

        let cborPrim = try NewCBORDecoder(options: .dagCBOR).decode(CBORPrimitive.self, fromData: cborData)
        var cborPrimDec = CBORPrimitiveDecoder(value: cborPrim)
        let cborUnionFromPrim = try Self._invokeGenericCBORDecode(_ConcreteOnlyTestUnion.self, from: &cborPrimDec)
        #expect(cborUnionFromPrim == unionDirect)
    }

    @Test("Default ATProtocolCodable.toCBORValue() fallback preserves Tag 42 links, $bytes, >53-bit Int, and float rejection")
    func defaultToCBORValueFallbackFidelity() throws {
        let link = try ATProtoLink(cidString: Self.sampleCID)
        let obj = _ConcreteOnlyTestObject(
            title: "fallback-cbor",
            tags: ["x"],
            counts: [10, -20],
            reqNullable: nil,
            tri: .null,
            link: link,
            rawBytes: Bytes(data: Data([0xDE, 0xAD, 0xBE, 0xEF])),
            bigInt: 9_007_199_254_740_993,
            extraFields: ["nested": .object(["flag": .bool(true)])]
        )

        // Ensure ambient purity and strict scopes do not interfere with `toCBORValue()`
        let pureBox = _PetrelPureDecodeScope.Box()
        let cborVal = try _PetrelPureDecodeScope.$current.withValue(pureBox) {
            try _PetrelNewCodableStrictScope.withStrict {
                try obj.toCBORValue()
            }
        }
        #expect(pureBox.isPure == true)

        // Encode via legacy `DAGCBOR.encodeValue(cborVal)` and compare against SIMD `NewCBOREncoder`!
        let legacyBytes = try DAGCBOR.encodeValue(cborVal)
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            let simdBytes = try PetrelDAGCBOR._fastEncodeHook(obj)
            #expect(legacyBytes == simdBytes)
            let roundTripped = try PetrelDAGCBOR._fastDecodeHook(_ConcreteOnlyTestObject.self, from: legacyBytes.bytes)
            #expect(roundTripped == obj)
        }

        // Float in extraFields throws `DAGCBORError.floatingPointNotAllowed` even under `withStrict`
        let floatObj = _ConcreteOnlyTestObject(
            title: "float",
            reqNullable: "ok",
            extraFields: ["bad": .float(1.5)]
        )
        #expect(throws: DAGCBORError.floatingPointNotAllowed) {
            try _PetrelNewCodableStrictScope.withStrict {
                _ = try floatObj.toCBORValue()
            }
        }
    }

    @Test("Compact iOS 18 KeyedDecodingContainer<LexiconCodingKey> helpers match lenient, strict, server-input, and strict-ref semantics")
    func compactFoundationContainerHelpers() throws {
        // Lenient degradation + malformed capture on Foundation fallback
        let malformedJSON = Data(#"""
        {
          "title": "lenient",
          "tags": "not-an-array",
          "counts": [1, "bad"],
          "reqNullable": "present",
          "tri": "not-an-int",
          "bigInt": "nan"
        }
        """#.utf8)

        let lenientObj = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(_ConcreteOnlyTestObject.self, from: malformedJSON)
        }
        #expect(lenientObj.tags == nil)
        #expect(lenientObj.counts == nil)
        #expect(lenientObj.tri == nil)
        #expect(lenientObj.bigInt == nil)
        #expect(lenientObj.extraFields["tags"] == .string("not-an-array"))
        #expect(lenientObj.extraFields["tri"] == .string("not-an-int"))
        #expect(lenientObj.extraFields["bigInt"] == .string("nan"))

        // Strict mode rejects degraded optionals and non-nullable explicit nulls
        #expect(throws: (any Error).self) {
            try _PetrelSerializationBackendControl.withFoundationFallback {
                _ = try PetrelJSON.decodeStrict(_ConcreteOnlyTestObject.self, from: malformedJSON)
            }
        }
        let nullNonNullableJSON = Data(#"{"title":"strict-null","tags":null,"reqNullable":null}"#.utf8)
        let lenientNull = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(_ConcreteOnlyTestObject.self, from: nullNonNullableJSON)
        }
        #expect(lenientNull.tags == nil)
        #expect(lenientNull.extraFields["tags"] == nil)
        #expect(throws: (any Error).self) {
            try _PetrelSerializationBackendControl.withFoundationFallback {
                _ = try PetrelJSON.decodeStrict(_ConcreteOnlyTestObject.self, from: nullNonNullableJSON)
            }
        }

        // Missing `required_nullable` key throws `keyNotFound`
        let missingReqNullable = Data(#"{"title":"missing-rn"}"#.utf8)
        #expect(throws: DecodingError.self) {
            try _PetrelSerializationBackendControl.withFoundationFallback {
                _ = try PetrelJSON.decode(_ConcreteOnlyTestObject.self, from: missingReqNullable)
            }
        }
    }
}
