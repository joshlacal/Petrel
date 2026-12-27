import Foundation
@testable import Petrel
import PetrelCore
import SIMDSerialization

// MARK: - Concrete-Only Test Fixtures (Post-Regeneration Shape)

struct ConcreteOnlyTestObject: ATProtocolCodable, ATProtocolValue, _LexiconObjectCodable, Equatable, Hashable {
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

extension ConcreteOnlyTestObject: _PetrelFastJSONCodable, _PetrelFastDAGCBORCodable {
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
