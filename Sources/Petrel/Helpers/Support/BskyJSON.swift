import Foundation

/// A lossless JSON tree used by the Bluesky helpers for read-modify-write
/// operations.
///
/// Preferences and records are rewritten through this type rather than through
/// the generated structs so that fields and union members this version of the
/// SDK does not know about survive a round trip unchanged.
indirect enum BskyJSON: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case integer(Int)
    case double(Double)
    case string(String)
    case array([BskyJSON])
    case object([String: BskyJSON])

    // MARK: Codable

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([BskyJSON].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: BskyJSON].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Value is not representable as JSON"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .integer(value): try container.encode(value)
        case let .double(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }

    // MARK: Conversions

    /// Parses JSON bytes into a tree.
    static func parse(_ data: Data) throws -> BskyJSON {
        try PetrelJSON.decode(BskyJSON.self, from: data)
    }

    /// Serializes the tree. Keys are sorted so output is deterministic.
    func serialized() throws -> Data {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            return try PetrelJSON.encodeNewCodable(self, options: .init(withoutEscapingSlashes: true))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Encodes any `Encodable` value (typically a generated lexicon type) into a tree.
    static func encoding<T: Encodable>(_ value: T) throws -> BskyJSON {
        try parse(PetrelJSON.encode(value))
    }

    /// Decodes the tree into a `Decodable` value (typically a generated lexicon type).
    func decoded<T: Decodable>(as type: T.Type = T.self) throws -> T {
        try PetrelJSON.decode(type, from: serialized())
    }

    // MARK: Accessors

    var objectValue: [String: BskyJSON]? {
        if case let .object(value) = self { return value }
        return nil
    }

    var arrayValue: [BskyJSON]? {
        if case let .array(value) = self { return value }
        return nil
    }

    var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    var intValue: Int? {
        if case let .integer(value) = self { return value }
        return nil
    }

    /// The `$type` discriminator of an object, if present.
    var typeIdentifier: String? {
        self["$type"]?.stringValue
    }

    subscript(key: String) -> BskyJSON? {
        get {
            objectValue?[key]
        }
        set {
            guard case var .object(object) = self else { return }
            object[key] = newValue
            self = .object(object)
        }
    }

    /// Returns a copy of this object with `overlay`'s keys written over it.
    /// Keys absent from `overlay` are kept, mirroring `{...existing, ...update}`.
    func merging(_ overlay: BskyJSON) -> BskyJSON {
        guard case var .object(base) = self, case let .object(update) = overlay else {
            return overlay
        }
        for (key, value) in update {
            base[key] = value
        }
        return .object(base)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension BskyJSON: PetrelJSONCodable {
    private struct _Visitor: JSONDecodingVisitor {
        typealias DecodedValue = BskyJSON
        var prefersArbitraryPrecisionNumbers: Bool { true }

        func visitNone() throws(CodingError.Decoding) -> BskyJSON { .null }
        func visit(_ bool: Bool) throws(CodingError.Decoding) -> BskyJSON { .bool(bool) }
        func visit(_ integer: Int) throws(CodingError.Decoding) -> BskyJSON { .integer(integer) }
        func visit(_ integer: Int64) throws(CodingError.Decoding) -> BskyJSON { .integer(Int(integer)) }
        func visit(_ integer: UInt64) throws(CodingError.Decoding) -> BskyJSON {
            if let exact = Int(exactly: integer) { return .integer(exact) }
            return .double(Double(integer))
        }

        func visit(_ double: Double) throws(CodingError.Decoding) -> BskyJSON {
            if double.isFinite, double == double.rounded(.towardZero), let exact = Int(exactly: double) {
                return .integer(exact)
            }
            return .double(double)
        }

        func visitArbitraryPrecisionNumber(_ span: UTF8Span) throws(CodingError.Decoding) -> BskyJSON {
            try Self._decodeNumber(String(copying: span))
        }

        func visitArbitraryPrecisionNumber(_ string: String) throws(CodingError.Decoding) -> BskyJSON {
            try Self._decodeNumber(string)
        }

        private static func _decodeNumber(_ s: String) throws(CodingError.Decoding) -> BskyJSON {
            if let i = Int(s) { return .integer(i) }
            if let d = Double(s), d.isFinite {
                if d == d.rounded(.towardZero), let exact = Int(exactly: d) {
                    return .integer(exact)
                }
                return .double(d)
            }
            throw CodingError.dataCorrupted(at: CodingPath([]), debugDescription: "Invalid JSON number: \(s)")
        }

        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> BskyJSON {
            .string(String(copying: buffer))
        }

        func visit(decoder: inout some JSONArrayDecoder & ~Escapable) throws(CodingError.Decoding) -> BskyJSON {
            var array: [BskyJSON] = []
            if let hint = decoder.sizeHint {
                array.reserveCapacity(hint)
            }
            try decoder.decodeEachElement { elemDecoder throws(CodingError.Decoding) in
                array.append(try elemDecoder.decodeAny(self))
            }
            return .array(array)
        }

        func visit(decoder: inout some JSONDictionaryDecoder & ~Escapable) throws(CodingError.Decoding) -> BskyJSON {
            var dict: [String: BskyJSON] = [:]
            if let hint = decoder.sizeHint {
                dict.reserveCapacity(hint)
            }
            try decoder.decodeEachKeyAndValue { key, valDecoder throws(CodingError.Decoding) in
                // First occurrence wins, matching the Foundation `init(from:)` path.
                ATProtoData._insertFirstWins(try valDecoder.decodeAny(self), forKey: key, into: &dict)
            }
            return .object(dict)
        }
    }

    static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> BskyJSON {
        try decoder.decodeAny(_Visitor())
    }

    func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        switch self {
        case .null:
            try encoder.encodeNil()
        case let .bool(value):
            try encoder.encode(value)
        case let .integer(value):
            try encoder.encode(value)
        case let .double(value):
            try encoder.encode(value)
        case let .string(value):
            try encoder.encodeString(value)
        case let .array(array):
            try encoder.encodeArray { a throws(CodingError.Encoding) in
                for item in array {
                    try a.encode(item)
                }
            }
        case let .object(dict):
            try encoder.encodeDictionary { d throws(CodingError.Encoding) in
                for key in dict.keys.sorted() {
                    if let val = dict[key] {
                        try d.encode(key: key, value: val)
                    }
                }
            }
        }
    }
}
