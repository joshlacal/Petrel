import Foundation
import PetrelCore

// Support types for generated Lexicon model decoding and encoding.
//
// Generated `init(from:)` / `encode(to:)` implementations (`objectMembers.jinja`),
// union enums (`unionEnum.jinja`, `unionArray.jinja`), and endpoint models use these
// helpers. They are public because overlay packages (for example `PetrelOzone`) are
// generated from the same templates into separate modules.

// MARK: - Shared coding key

/// A string-only coding key shared by generated Lexicon object models.
///
/// Generated objects decode through `init(_lexiconContainer:strict:hidingTypeTag:)`,
/// which takes a `KeyedDecodingContainer<LexiconCodingKey>`. A union can therefore read
/// `$type` and pass the same container to the selected variant so Foundation materializes
/// the object's keys once instead of re-scanning the object per container open.
///
/// `description` and `debugDescription` match the synthesized `CodingKey` description of
/// the per-type `CodingKeys` enums (`CodingKeys(stringValue: "text", intValue: nil)`), so
/// decoding-error messages and logged coding paths remain text-identical. At 16 bytes,
/// `LexiconCodingKey` fits inline in `any CodingKey` existentials without heap boxing.
public struct LexiconCodingKey: CodingKey, Sendable, Hashable, ExpressibleByStringLiteral,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let stringValue: String

    @inlinable
    public var intValue: Int? {
        nil
    }

    @inlinable
    @inline(__always)
    public init(stringValue: String) {
        self.stringValue = stringValue
    }

    @inlinable
    public init?(intValue _: Int) {
        nil
    }

    @inlinable
    @inline(__always)
    public init(stringLiteral value: String) {
        stringValue = value
    }

    @inlinable
    @inline(__always)
    public init(_ stringValue: String) {
        self.stringValue = stringValue
    }

    public var description: String {
        "CodingKeys(stringValue: \"\(stringValue)\", intValue: nil)"
    }

    public var debugDescription: String {
        description
    }
}

// MARK: - Shared object container contract

/// Protocol adopted by generated Lexicon object, record, input, and output structs so
/// union enums and `ATProtocolValueContainer` can share a single keyed container on both
/// decode and encode without opening redundant containers or existential wrappers.
public protocol _LexiconObjectCodable: Decodable, Encodable {
    init(
        _lexiconContainer container: KeyedDecodingContainer<LexiconCodingKey>,
        strict: Bool,
        hidingTypeTag: Bool
    ) throws

    func _encode(to encoder: Encoder, withTypeTag typeTag: String?) throws
}

/// Static overload-resolved helpers used by generated union enums.
///
/// When a union variant conforms to `_LexiconObjectCodable` (all generated object and
/// record structs), Swift resolves the specialized overload at compile time and passes
/// the already-open `KeyedDecodingContainer<LexiconCodingKey>` directly. Non-object
/// variants (nested unions or custom types) fall back to `ATProtoUnionMemberDecoder`.
public enum _LexiconUnionCoding {
    @inlinable
    @inline(__always)
    public static func decodeMember<T: _LexiconObjectCodable>(
        _ type: T.Type,
        from container: KeyedDecodingContainer<LexiconCodingKey>,
        decoder: Decoder
    ) throws -> T {
        try T(
            _lexiconContainer: container,
            strict: decoder.isATProtoStrictDecoding,
            hidingTypeTag: true
        )
    }

    @inlinable
    public static func decodeMember<T: Decodable>(
        _ type: T.Type,
        from _: KeyedDecodingContainer<LexiconCodingKey>,
        decoder: Decoder
    ) throws -> T {
        _PetrelPureDecodeScope.markImpure()
        return try T(from: ATProtoUnionMemberDecoder(decoder))
    }

    @inlinable
    @inline(__always)
    public static func encodeMember<T: _LexiconObjectCodable>(
        _ value: T,
        typeTag: String,
        to encoder: Encoder
    ) throws {
        try value._encode(to: encoder, withTypeTag: typeTag)
    }

    @inlinable
    public static func encodeMember<T: Encodable>(
        _ value: T,
        typeTag: String,
        to encoder: Encoder
    ) throws {
        try value.encode(to: encoder)
        var container = encoder.container(keyedBy: LexiconCodingKey.self)
        try container.encode(typeTag, forKey: "$type")
    }
}

// MARK: - Primitive arrays

/// Decodes a JSON array of strings through the unkeyed container's concrete
/// `decode(String.self)` requirement instead of `Array<String>.init(from:)`.
public struct _LexiconStringArray: Decodable, Sendable {
    public let values: [String]

    @inlinable
    public init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var values: [String] = []
        if let count = container.count {
            values.reserveCapacity(count)
        }
        while !container.isAtEnd {
            try values.append(container.decode(String.self))
        }
        self.values = values
    }
}

/// `Int` counterpart of `_LexiconStringArray`.
public struct _LexiconIntArray: Decodable, Sendable {
    public let values: [Int]

    @inlinable
    public init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var values: [Int] = []
        if let count = container.count {
            values.reserveCapacity(count)
        }
        while !container.isAtEnd {
            try values.append(container.decode(Int.self))
        }
        self.values = values
    }
}

// MARK: - Cold-path diagnostics

/// Out-of-line logging for generated decoders so every property decode avoids carrying
/// its own inline `@autoclosure` string interpolation on cold error paths.
public enum _LexiconDecodeDiagnostics {
    @inline(never)
    public static func optionalPropertyDegraded(_ property: StaticString, _ error: any Error) {
        _PetrelPureDecodeScope.markImpure()
        LogManager.logWarning(optionalPropertyDegradedMessage(property, error))
    }

    static func optionalPropertyDegradedMessage(_ property: StaticString, _ error: any Error) -> String {
        "Decoding error for optional property '\(property)' — degrading to nil: \(error)"
    }
}

// MARK: - Single-container extra-fields & wireTypeTag helpers

public extension ATProtocolValueContainer {
    /// Decodes undeclared wire fields from an already-open `KeyedDecodingContainer<LexiconCodingKey>`
    /// without opening a second container on `decoder`.
    @inlinable
    static func _decodeExtraFields(
        from container: KeyedDecodingContainer<LexiconCodingKey>,
        knownKeys: Set<String>
    ) throws -> [String: ATProtocolValueContainer] {
        let keys = container.allKeys
        if keys.isEmpty { return [:] }
        var fields: [String: ATProtocolValueContainer] = [:]
        for key in keys {
            let name = key.stringValue
            if !knownKeys.contains(name) {
                if try container.decodeNil(forKey: key) {
                    fields[name] = .null
                } else {
                    fields[name] = try container.decode(ATProtocolValueContainer.self, forKey: key)
                }
            }
        }
        if !fields.isEmpty {
            _PetrelPureDecodeScope.markImpure()
        }
        return fields
    }

    /// Decodes undeclared wire fields plus leniently degraded malformed optional fields
    /// from an already-open `KeyedDecodingContainer<LexiconCodingKey>`.
    @inlinable
    static func _decodeExtraFields(
        from container: KeyedDecodingContainer<LexiconCodingKey>,
        knownKeys: Set<String>,
        keepingMalformed malformed: Set<String>
    ) throws -> [String: ATProtocolValueContainer] {
        if malformed.isEmpty {
            return try _decodeExtraFields(from: container, knownKeys: knownKeys)
        }
        _PetrelPureDecodeScope.markImpure()
        let keys = container.allKeys
        var fields: [String: ATProtocolValueContainer] = [:]
        for key in keys {
            let name = key.stringValue
            if !knownKeys.contains(name) {
                if try container.decodeNil(forKey: key) {
                    fields[name] = .null
                } else {
                    fields[name] = try container.decode(ATProtocolValueContainer.self, forKey: key)
                }
            }
        }
        for name in malformed {
            let key = LexiconCodingKey(name)
            if let raw = try? container.decode(ATProtocolValueContainer.self, forKey: key) {
                fields[name] = raw
            }
        }
        return fields
    }

    /// Reads the optional `$type` tag from an already-open container unless hidden by a union.
    @inlinable
    @inline(__always)
    static func _decodeTypeTag(
        from container: KeyedDecodingContainer<LexiconCodingKey>,
        hidingTypeTag: Bool
    ) -> String? {
        guard !hidingTypeTag else { return nil }
        let key = LexiconCodingKey("$type")
        guard container.contains(key) else { return nil }
        if let tag = try? container.decode(String.self, forKey: key) {
            return tag
        }
        _PetrelPureDecodeScope.markImpure()
        return nil
    }
}
