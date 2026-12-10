import Foundation
import SIMDSerialization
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

public extension ATProtoData {
    /// Decodes undeclared wire fields from an already-open `KeyedDecodingContainer<LexiconCodingKey>`
    /// without opening a second container on `decoder`.
    @inlinable
    static func _decodeExtraFields(
        from container: KeyedDecodingContainer<LexiconCodingKey>,
        knownKeys: Set<String>
    ) throws -> [String: ATProtoData] {
        let keys = container.allKeys
        if keys.isEmpty { return [:] }
        var fields: [String: ATProtoData] = [:]
        for key in keys {
            let name = key.stringValue
            if !knownKeys.contains(name) {
                if try container.decodeNil(forKey: key) {
                    fields[name] = .null
                } else {
                    fields[name] = try container.decode(ATProtoData.self, forKey: key)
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
    ) throws -> [String: ATProtoData] {
        if malformed.isEmpty {
            return try _decodeExtraFields(from: container, knownKeys: knownKeys)
        }
        _PetrelPureDecodeScope.markImpure()
        let keys = container.allKeys
        var fields: [String: ATProtoData] = [:]
        for key in keys {
            let name = key.stringValue
            if !knownKeys.contains(name) {
                if try container.decodeNil(forKey: key) {
                    fields[name] = .null
                } else {
                    fields[name] = try container.decode(ATProtoData.self, forKey: key)
                }
            }
        }
        for name in malformed {
            let key = LexiconCodingKey(name)
            if let raw = try? container.decode(ATProtoData.self, forKey: key) {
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

// MARK: - NewCodable Optional & Cold-Path Decoding Helpers

/// Cold-path `DecodingField` adapter that materializes the raw key `String` only when
/// `_NewCodableFields` classifies a key as `._petrelUnknown`. Keeping `_NewCodableFields`
/// payload-free makes it a 1-byte trivial enum (eliminating ARC traffic on every JSON key).
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public struct _PetrelRawKeyField: DecodingField {
    public let key: String

    @inlinable
    public init(_ key: String) {
        self.key = key
    }

    @inlinable
    public static func field(for key: UTF8Span) throws(CodingError.Decoding) -> Self {
        Self(String(copying: key))
    }

    @inlinable
    public static func field(for key: String) throws(CodingError.Decoding) -> Self {
        Self(key)
    }

    @inlinable
    public func withUTF8Span<T: ~Copyable, E>(_ closure: (UTF8Span) throws(E) -> T) throws(E) -> T {
        try closure(key.utf8Span)
    }
}

/// Compact `@inlinable` fast-path + `@inline(never)` cold-degradation helpers for
/// generated Lexicon `_decodeNewCodable` methods.
///
/// Factoring null checks, lenient error degradation, and malformed-field capture out of
/// line keeps generated `_decodeNewCodable` functions ~5x smaller so Swift's optimizer
/// specializes and inlines hot Lexicon models across `JSONParserDecoder` without blowing
/// inliner budgets, avoids eager `decodeNil()` peeks on non-null fields, and guards
/// `extraFields.removeValue(forKey:)` behind an `isEmpty` check.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconNewCodableHelpers {
    @inline(never)
    @usableFromInline
    internal static func _handleOptionalFailure<D: JSONDecoderProtocol & ~Escapable>(
        name: StaticString,
        error: CodingError.Decoding,
        strict: Bool,
        decoder: inout D,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) {
        if strict { throw error }
        _LexiconDecodeDiagnostics.optionalPropertyDegraded(name, error)
        if case let .success(raw) = decoder.tryDecode({ d throws(CodingError.Decoding) in
            try ATProtoData.decode(from: &d)
        }) {
            extraFields[name.description] = raw
        } else {
            _ = try? decoder.decodeJSONPrimitive()
        }
    }

    @inline(never)
    @usableFromInline
    internal static func _handleOptionalFailureNoExtra(
        name: StaticString,
        error: CodingError.Decoding,
        strict: Bool
    ) throws(CodingError.Decoding) {
        if strict { throw error }
        _LexiconDecodeDiagnostics.optionalPropertyDegraded(name, error)
    }

    @inline(never)
    @usableFromInline
    internal static func _throwNonNullableNull<D: JSONDecoderProtocol & ~Escapable>(
        name: StaticString,
        decoder: borrowing D
    ) throws(CodingError.Decoding) -> Never {
        throw CodingError.dataCorrupted(
            at: decoder.codingPath,
            debugDescription: "Property '\(name)' must not be null"
        )
    }

    /// Lenient/strict decode for an optional property, keeping malformed values in `extraFields`.
    @inlinable
    @inline(never)
    public static func decodeOptionalLenient<T: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout D,
        strict: Bool,
        rejectingNull: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> T? {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            if !extraFields.isEmpty {
                extraFields.removeValue(forKey: name.description)
            }
            return val
        case let .failure(err):
            try _handleOptionalFailure(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                extraFields: &extraFields
            )
            return nil
        }
    }

    /// Lenient/strict decode for an optional property on structs without `extraFields`
    /// (e.g. XRPC outputs).
    @inlinable
    @inline(never)
    public static func decodeOptionalLenientNoExtra<T: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout D,
        strict: Bool,
        rejectingNull: Bool
    ) throws(CodingError.Decoding) -> T? {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureNoExtra(
                name: name,
                error: err,
                strict: strict
            )
            return nil
        }
    }

    /// Lenient/strict decode for an optional property whose type `T` itself accepts JSON `null`
    /// (`ATProtocolUnknown`, `ATProtoData`).
    @inlinable
    @inline(never)
    public static func decodeOptionalNullAware<T: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout D,
        strict: Bool,
        rejectingNull: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> T? {
        try decodeOptionalLenient(
            type,
            name: name,
            from: &decoder,
            strict: strict,
            rejectingNull: rejectingNull,
            extraFields: &extraFields
        )
    }

    /// Lenient/strict decode for an optional null-accepting property on structs without `extraFields`.
    @inlinable
    @inline(never)
    public static func decodeOptionalNullAwareNoExtra<T: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout D,
        strict: Bool,
        rejectingNull: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decodeOptionalLenientNoExtra(
            type,
            name: name,
            from: &decoder,
            strict: strict,
            rejectingNull: rejectingNull
        )
    }

    /// Lenient/strict decode for a tri-state `ATProtoNullable<Wrapped>` optional property.
    @inlinable
    @inline(never)
    public static func decodeOptionalTriState<T: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout D,
        strict: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> T? {
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            if !extraFields.isEmpty {
                extraFields.removeValue(forKey: name.description)
            }
            return val
        case let .failure(err):
            try _handleOptionalFailure(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                extraFields: &extraFields
            )
            return nil
        }
    }

    /// Lenient/strict decode for a tri-state `ATProtoNullable<Wrapped>` optional property without `extraFields`.
    @inlinable
    @inline(never)
    public static func decodeOptionalTriStateNoExtra<T: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout D,
        strict: Bool
    ) throws(CodingError.Decoding) -> T? {
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureNoExtra(name: name, error: err, strict: strict)
            return nil
        }
    }

    /// Non-lenient optional non-nullable property decode (rejects null in strict mode).
    @inlinable
    @inline(__always)
    public static func decodeOptionalNonNullable<T: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout D,
        strict: Bool
    ) throws(CodingError.Decoding) -> T? {
        if try decoder.decodeNil() {
            if strict {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        return try decoder.decode(type)
    }

    /// Out-of-line helper for capturing `$type` on non-record structs when not hidden by a union.
    @inline(never)
    @inlinable
    public static func decodeWireTypeTag<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) -> String? {
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(String.self)
        }) {
        case let .success(tag):
            return tag
        case .failure:
            _PetrelPureDecodeScope.markImpure()
            return nil
        }
    }

    // MARK: - Concrete JSONParserDecoder Fast-Path Helpers (Wave 2M–5E)

    /// Outlined cold throw for a single missing required property, preserving
    /// `CodingError.keyNotFound` parity with Foundation `DecodingError.keyNotFound`.
    @inline(never)
    @_optimize(size)
    public static func throwMissingRequiredField(
        _ key: StaticString,
        at path: CodingPath
    ) throws(CodingError.Decoding) -> Never {
        throw CodingError.keyNotFound(key.description, at: path)
    }

    /// Outlined cold throw for a missing required property identified by `missingBit` in a
    /// NUL-delimited `StaticString` name table, preserving `CodingError.keyNotFound` parity.
    @inline(never)
    @_optimize(size)
    public static func throwMissingRequiredField(
        missingBit: Int,
        nulSeparatedNames: StaticString,
        at path: CodingPath
    ) throws(CodingError.Decoding) -> Never {
        let name: String
        if nulSeparatedNames.hasPointerRepresentation {
            let ptr = nulSeparatedNames.utf8Start
            let len = nulSeparatedNames.utf8CodeUnitCount
            var start = 0
            var current = 0
            var i = 0
            while i < len {
                if ptr[i] == 0 {
                    if current == missingBit { break }
                    current &+= 1
                    start = i &+ 1
                }
                i &+= 1
            }
            let buf = UnsafeBufferPointer(start: ptr.advanced(by: start), count: i &- start)
            name = String(decoding: buf, as: UTF8.self)
        } else {
            name = nulSeparatedNames.description
        }
        throw CodingError.keyNotFound(name, at: path)
    }

    /// Outlined cold path for capturing an undeclared wire field into `extraFields`
    /// during `_decodeStructFast`, preserving first-key-wins semantics and advancing past
    /// duplicate unknown values via `_skipUnknownValue`.
    @inline(never)
    @_optimize(size)
    public static func decodeUnknownExtraFieldFast(
        from decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) {
        let pathComponents = decoder.codingPath.components
        guard case let .stringKey(key) = pathComponents.last else {
            throw CodingError.dataCorrupted(
                at: decoder.codingPath,
                debugDescription: "Unknown field value arrived without its key"
            )
        }
        if extraFields.index(forKey: key) == nil {
            extraFields[key] = try ATProtoData._decodeExtraFieldValue(
                from: &decoder,
                codingPathDepth: pathComponents.count
            )
        } else {
            _PetrelPureDecodeScope.markImpure()
            try decoder._skipUnknownValue(&cursor)
        }
    }

    /// Outlined helper for capturing `$type` on non-record structs during `_decodeStructFast`.
    /// On non-string `$type`, skips the value so the struct cursor remains aligned.
    @inline(never)
    @_optimize(size)
    public static func decodeWireTypeTagFast(
        from decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor
    ) throws(CodingError.Decoding) -> String? {
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(String.self)
        }) {
        case let .success(tag):
            return tag
        case .failure:
            _PetrelPureDecodeScope.markImpure()
            try decoder._skipUnknownValue(&cursor)
            return nil
        }
    }

    @inline(never)
    @_optimize(size)
    @usableFromInline
    internal static func _handleOptionalFailureFast(
        name: StaticString,
        error: CodingError.Decoding,
        strict: Bool,
        decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) {
        if strict { throw error }
        _LexiconDecodeDiagnostics.optionalPropertyDegraded(name, error)
        if case let .success(raw) = decoder.tryDecode({ d throws(CodingError.Decoding) in
            try ATProtoData.decode(from: &d)
        }) {
            extraFields[name.description] = raw
        } else {
            try decoder._skipUnknownValue(&cursor)
        }
    }

    @inline(never)
    @_optimize(size)
    @usableFromInline
    internal static func _handleOptionalFailureNoExtraFast(
        name: StaticString,
        error: CodingError.Decoding,
        strict: Bool,
        decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor
    ) throws(CodingError.Decoding) {
        if strict { throw error }
        _LexiconDecodeDiagnostics.optionalPropertyDegraded(name, error)
        try decoder._skipUnknownValue(&cursor)
    }

    @inline(never)
    @_optimize(size)
    @usableFromInline
    internal static func _handleOptionalFailureOrNullFast(
        name: StaticString,
        error: CodingError.Decoding,
        strict: Bool,
        rejectingNull: Bool,
        decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return
        }
        try _handleOptionalFailureFast(
            name: name,
            error: error,
            strict: strict,
            decoder: &decoder,
            cursor: &cursor,
            extraFields: &extraFields
        )
    }

    @inline(never)
    @_optimize(size)
    @usableFromInline
    internal static func _handleOptionalFailureOrNullNoExtraFast(
        name: StaticString,
        error: CodingError.Decoding,
        strict: Bool,
        rejectingNull: Bool,
        decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor
    ) throws(CodingError.Decoding) {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return
        }
        try _handleOptionalFailureNoExtraFast(
            name: name,
            error: error,
            strict: strict,
            decoder: &decoder,
            cursor: &cursor
        )
    }

    /// Concrete `JSONParserDecoder` lenient/strict optional decode for non-null-accepting types
    /// (with `extraFields` capture). Outlined (`@inline(never)`) so each `T` specialization is
    /// shared across all structs instead of duplicating `tryDecode` state saves at every call site.
    /// Checks `decodeNil()` upfront (1-byte `'n'` peek) so JSON `null` values never throw.
    @inlinable
    @inline(never)
    public static func decodeOptionalLenientFast<T: JSONDecodable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor,
        strict: Bool,
        rejectingNull: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> T? {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor,
                extraFields: &extraFields
            )
            return nil
        }
    }

    /// Concrete `JSONParserDecoder` lenient/strict optional decode for non-null-accepting types
    /// on structs without `extraFields`. Outlined to share one specialization per `T`.
    /// Checks `decodeNil()` upfront (1-byte `'n'` peek) so JSON `null` values never throw.
    @inlinable
    @inline(never)
    public static func decodeOptionalLenientNoExtraFast<T: JSONDecodable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor,
        strict: Bool,
        rejectingNull: Bool
    ) throws(CodingError.Decoding) -> T? {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureNoExtraFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor
            )
            return nil
        }
    }

    /// Concrete `JSONParserDecoder` lenient/strict optional decode for null-accepting types
    /// (`ATProtocolUnknown`, `ATProtoData`) with `extraFields`.
    @inlinable
    @inline(never)
    public static func decodeOptionalNullAwareFast<T: JSONDecodable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor,
        strict: Bool,
        rejectingNull: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> T? {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor,
                extraFields: &extraFields
            )
            return nil
        }
    }

    /// Concrete `JSONParserDecoder` lenient/strict optional decode for null-accepting types
    /// (`ATProtocolUnknown`, `ATProtoData`) without `extraFields`.
    @inlinable
    @inline(never)
    public static func decodeOptionalNullAwareNoExtraFast<T: JSONDecodable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor,
        strict: Bool,
        rejectingNull: Bool
    ) throws(CodingError.Decoding) -> T? {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureNoExtraFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor
            )
            return nil
        }
    }

    /// Concrete `JSONParserDecoder` lenient/strict optional decode for `ATProtoNullable<Wrapped>`
    /// with `extraFields`.
    @inlinable
    @inline(never)
    public static func decodeOptionalTriStateFast<T: JSONDecodable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor,
        strict: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> T? {
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor,
                extraFields: &extraFields
            )
            return nil
        }
    }

    /// Concrete `JSONParserDecoder` lenient/strict optional decode for `ATProtoNullable<Wrapped>`
    /// without `extraFields`.
    @inlinable
    @inline(never)
    public static func decodeOptionalTriStateNoExtraFast<T: JSONDecodable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor,
        strict: Bool
    ) throws(CodingError.Decoding) -> T? {
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureNoExtraFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor
            )
            return nil
        }
    }

    /// Concrete `JSONParserDecoder` base64 `Data` decoder for required properties.
    @inline(never)
    @_optimize(size)
    public static func decodeRequiredDataFast(
        name: StaticString,
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> Data {
        let b64 = try decoder.decode(String.self)
        guard let rawData = Data(base64Encoded: b64) else {
            throw CodingError.dataCorrupted(
                at: decoder.codingPath,
                debugDescription: "Invalid base64 data for '\(name)'"
            )
        }
        return rawData
    }

    /// Concrete `JSONParserDecoder` lenient/strict optional base64 `Data` decoder with `extraFields`.
    @inline(never)
    @_optimize(size)
    public static func decodeOptionalDataFast(
        name: StaticString,
        from decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor,
        strict: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> Data? {
        if try decoder.decodeNil() {
            if strict {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) -> Data in
            let b64 = try d.decode(String.self)
            guard let rawData = Data(base64Encoded: b64) else {
                throw CodingError.dataCorrupted(
                    at: d.codingPath,
                    debugDescription: "Invalid base64 data for '\(name)'"
                )
            }
            return rawData
        }) {
        case let .success(rawData):
            return rawData
        case let .failure(err):
            try _handleOptionalFailureFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor,
                extraFields: &extraFields
            )
            return nil
        }
    }

    /// Concrete `JSONParserDecoder` lenient/strict optional base64 `Data` decoder without `extraFields`.
    @inline(never)
    @_optimize(size)
    public static func decodeOptionalDataNoExtraFast(
        name: StaticString,
        from decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor,
        strict: Bool
    ) throws(CodingError.Decoding) -> Data? {
        if try decoder.decodeNil() {
            if strict {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) -> Data in
            let b64 = try d.decode(String.self)
            guard let rawData = Data(base64Encoded: b64) else {
                throw CodingError.dataCorrupted(
                    at: d.codingPath,
                    debugDescription: "Invalid base64 data for '\(name)'"
                )
            }
            return rawData
        }) {
        case let .success(rawData):
            return rawData
        case let .failure(err):
            try _handleOptionalFailureNoExtraFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor
            )
            return nil
        }
    }

    /// Combined speculative key-match + lenient optional decode + cursor advance (with `extraFields`).
    /// Keeps every optional speculative arm in generated/macro decoders to a single call instruction.
    @inlinable
    @inline(never)
    public static func trySpecOptionalLenientFast<T: JSONDecodable>(
        _ keyWithQuotesColon: StaticString,
        _ type: T.Type,
        name: StaticString,
        into out: inout T?,
        from decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor,
        strict: Bool,
        rejectingNull: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> Bool {
        guard decoder._tryMatchSpecKey(keyWithQuotesColon, cursor: cursor) else {
            return false
        }
        out = try decodeOptionalLenientFast(
            type,
            name: name,
            from: &decoder,
            cursor: &cursor,
            strict: strict,
            rejectingNull: rejectingNull,
            extraFields: &extraFields
        )
        cursor.hasMore = try decoder._advanceObjectField(&cursor)
        return true
    }

    /// Combined speculative key-match + lenient optional decode + cursor advance (without `extraFields`).
    @inlinable
    @inline(never)
    public static func trySpecOptionalLenientNoExtraFast<T: JSONDecodable>(
        _ keyWithQuotesColon: StaticString,
        _ type: T.Type,
        name: StaticString,
        into out: inout T?,
        from decoder: inout JSONParserDecoder,
        cursor: inout _JSONStructCursor,
        strict: Bool,
        rejectingNull: Bool
    ) throws(CodingError.Decoding) -> Bool {
        guard decoder._tryMatchSpecKey(keyWithQuotesColon, cursor: cursor) else {
            return false
        }
        out = try decodeOptionalLenientNoExtraFast(
            type,
            name: name,
            from: &decoder,
            cursor: &cursor,
            strict: strict,
            rejectingNull: rejectingNull
        )
        cursor.hasMore = try decoder._advanceObjectField(&cursor)
        return true
    }
}

// MARK: - CBOR Optional & Cold-Path Decoding Helpers

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconCBORHelpers {
    @usableFromInline
    struct _RawDataVisitor: DecodingBytesVisitor {
        @usableFromInline typealias DecodedValue = Data

        @inlinable init() {}

        @inlinable
        func visitBytes(_ span: RawSpan) throws(CodingError.Decoding) -> Data {
            span.withUnsafeBytes { Data($0) }
        }

        @inlinable
        func visitBytes(_ bytes: [UInt8]) throws(CodingError.Decoding) -> Data {
            Data(bytes)
        }
    }

    @inline(never)
    @usableFromInline
    static func _handleOptionalFailure<D: CBORDecoderProtocol & ~Escapable>(
        name: StaticString,
        error: CodingError.Decoding,
        strict: Bool,
        decoder: inout D,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) {
        if strict { throw error }
        _LexiconDecodeDiagnostics.optionalPropertyDegraded(name, error)
        if case let .success(raw) = decoder.tryDecode({ d throws(CodingError.Decoding) in
            try ATProtoData.decode(from: &d)
        }) {
            extraFields[name.description] = raw
        } else {
            _ = try? decoder.decodeCBORPrimitive()
        }
    }

    @inline(never)
    @usableFromInline
    static func _handleOptionalFailureNoExtra(
        name: StaticString,
        error: CodingError.Decoding,
        strict: Bool
    ) throws(CodingError.Decoding) {
        if strict { throw error }
        _LexiconDecodeDiagnostics.optionalPropertyDegraded(name, error)
    }

    @inline(never)
    @usableFromInline
    static func _throwNonNullableNull<D: CBORDecoderProtocol & ~Escapable>(
        name: StaticString,
        decoder: borrowing D
    ) throws(CodingError.Decoding) -> Never {
        throw CodingError.dataCorrupted(
            at: decoder.codingPath,
            debugDescription: "Property '\(name)' must not be null"
        )
    }

    @inlinable
    @inline(never)
    public static func decodeOptionalLenient<T: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout D,
        strict: Bool,
        rejectingNull: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> T? {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            if !extraFields.isEmpty {
                extraFields.removeValue(forKey: name.description)
            }
            return val
        case let .failure(err):
            try _handleOptionalFailure(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                extraFields: &extraFields
            )
            return nil
        }
    }

    @inlinable
    @inline(never)
    public static func decodeOptionalLenientNoExtra<T: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout D,
        strict: Bool,
        rejectingNull: Bool
    ) throws(CodingError.Decoding) -> T? {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureNoExtra(name: name, error: err, strict: strict)
            return nil
        }
    }

    @inlinable
    @inline(never)
    public static func decodeOptionalNullAware<T: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout D,
        strict: Bool,
        rejectingNull: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> T? {
        try decodeOptionalLenient(
            type,
            name: name,
            from: &decoder,
            strict: strict,
            rejectingNull: rejectingNull,
            extraFields: &extraFields
        )
    }

    @inlinable
    @inline(never)
    public static func decodeOptionalNullAwareNoExtra<T: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout D,
        strict: Bool,
        rejectingNull: Bool
    ) throws(CodingError.Decoding) -> T? {
        try decodeOptionalLenientNoExtra(
            type,
            name: name,
            from: &decoder,
            strict: strict,
            rejectingNull: rejectingNull
        )
    }

    @inlinable
    @inline(never)
    public static func decodeOptionalTriState<T: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout D,
        strict: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> T? {
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            if !extraFields.isEmpty {
                extraFields.removeValue(forKey: name.description)
            }
            return val
        case let .failure(err):
            try _handleOptionalFailure(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                extraFields: &extraFields
            )
            return nil
        }
    }

    @inlinable
    @inline(never)
    public static func decodeOptionalTriStateNoExtra<T: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout D,
        strict: Bool
    ) throws(CodingError.Decoding) -> T? {
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureNoExtra(name: name, error: err, strict: strict)
            return nil
        }
    }

    @inlinable
    @inline(__always)
    public static func decodeOptionalNonNullable<T: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout D,
        strict: Bool
    ) throws(CodingError.Decoding) -> T? {
        if try decoder.decodeNil() {
            if strict {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        return try decoder.decode(type)
    }

    @inline(never)
    @inlinable
    public static func decodeWireTypeTag<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) -> String? {
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(String.self)
        }) {
        case let .success(tag):
            return tag
        case .failure:
            _PetrelPureDecodeScope.markImpure()
            return nil
        }
    }

    @inline(never)
    @_optimize(size)
    public static func throwMissingRequiredField(
        _ key: StaticString,
        at path: CodingPath
    ) throws(CodingError.Decoding) -> Never {
        try _LexiconNewCodableHelpers.throwMissingRequiredField(key, at: path)
    }

    @inline(never)
    @_optimize(size)
    public static func throwMissingRequiredField(
        missingBit: Int,
        nulSeparatedNames: StaticString,
        at path: CodingPath
    ) throws(CodingError.Decoding) -> Never {
        try _LexiconNewCodableHelpers.throwMissingRequiredField(
            missingBit: missingBit,
            nulSeparatedNames: nulSeparatedNames,
            at: path
        )
    }

    @inline(never)
    @_optimize(size)
    public static func decodeRequiredData<D: CBORDecoderProtocol & ~Escapable>(
        name _: StaticString,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> Data {
        try decoder.decodeBytes(visitor: _RawDataVisitor())
    }

    @inline(never)
    @_optimize(size)
    public static func decodeOptionalData<D: CBORDecoderProtocol & ~Escapable>(
        name: StaticString,
        from decoder: inout D,
        strict: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> Data? {
        if try decoder.decodeNil() {
            if strict {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decodeBytes(visitor: _RawDataVisitor())
        }) {
        case let .success(raw):
            return raw
        case let .failure(err):
            try _handleOptionalFailure(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                extraFields: &extraFields
            )
            return nil
        }
    }

    @inline(never)
    @_optimize(size)
    public static func decodeOptionalDataNoExtra<D: CBORDecoderProtocol & ~Escapable>(
        name: StaticString,
        from decoder: inout D,
        strict: Bool
    ) throws(CodingError.Decoding) -> Data? {
        if try decoder.decodeNil() {
            if strict {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decodeBytes(visitor: _RawDataVisitor())
        }) {
        case let .success(raw):
            return raw
        case let .failure(err):
            try _handleOptionalFailureNoExtra(name: name, error: err, strict: strict)
            return nil
        }
    }

    @inline(never)
    @_optimize(size)
    public static func decodeWireTypeTagFast(
        from decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor
    ) throws(CodingError.Decoding) -> String? {
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(String.self)
        }) {
        case let .success(tag):
            return tag
        case .failure:
            _PetrelPureDecodeScope.markImpure()
            try decoder._skipUnknownValue(&cursor)
            return nil
        }
    }

    @inline(never)
    @_optimize(size)
    public static func decodeUnknownExtraFieldFast(
        from decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) {
        let pathComponents = decoder.codingPath.components
        guard case let .stringKey(key) = pathComponents.last else {
            throw CodingError.dataCorrupted(
                at: decoder.codingPath,
                debugDescription: "Unknown field value arrived without its key"
            )
        }
        if extraFields.index(forKey: key) == nil {
            extraFields[key] = try ATProtoData._decodeExtraFieldValue(
                from: &decoder,
                codingPathDepth: pathComponents.count
            )
        } else {
            _PetrelPureDecodeScope.markImpure()
            try decoder._skipUnknownValue(&cursor)
        }
    }

    @inline(never)
    @_optimize(size)
    @usableFromInline
    static func _handleOptionalFailureFast(
        name: StaticString,
        error: CodingError.Decoding,
        strict: Bool,
        decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) {
        if strict { throw error }
        _LexiconDecodeDiagnostics.optionalPropertyDegraded(name, error)
        if case let .success(raw) = decoder.tryDecode({ d throws(CodingError.Decoding) in
            try ATProtoData.decode(from: &d)
        }) {
            extraFields[name.description] = raw
        } else {
            try decoder._skipUnknownValue(&cursor)
        }
    }

    @inline(never)
    @_optimize(size)
    @usableFromInline
    static func _handleOptionalFailureNoExtraFast(
        name: StaticString,
        error: CodingError.Decoding,
        strict: Bool,
        decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor
    ) throws(CodingError.Decoding) {
        if strict { throw error }
        _LexiconDecodeDiagnostics.optionalPropertyDegraded(name, error)
        try decoder._skipUnknownValue(&cursor)
    }

    @inline(never)
    @_optimize(size)
    @usableFromInline
    static func _handleOptionalFailureOrNullFast(
        name: StaticString,
        error: CodingError.Decoding,
        strict: Bool,
        rejectingNull: Bool,
        decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return
        }
        try _handleOptionalFailureFast(
            name: name,
            error: error,
            strict: strict,
            decoder: &decoder,
            cursor: &cursor,
            extraFields: &extraFields
        )
    }

    @inline(never)
    @_optimize(size)
    @usableFromInline
    static func _handleOptionalFailureOrNullNoExtraFast(
        name: StaticString,
        error: CodingError.Decoding,
        strict: Bool,
        rejectingNull: Bool,
        decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor
    ) throws(CodingError.Decoding) {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return
        }
        try _handleOptionalFailureNoExtraFast(
            name: name,
            error: error,
            strict: strict,
            decoder: &decoder,
            cursor: &cursor
        )
    }

    @inlinable
    @inline(never)
    public static func decodeOptionalLenientFast<T: CBORDecodable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor,
        strict: Bool,
        rejectingNull: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> T? {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor,
                extraFields: &extraFields
            )
            return nil
        }
    }

    @inlinable
    @inline(never)
    public static func decodeOptionalLenientNoExtraFast<T: CBORDecodable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor,
        strict: Bool,
        rejectingNull: Bool
    ) throws(CodingError.Decoding) -> T? {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureNoExtraFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor
            )
            return nil
        }
    }

    @inlinable
    @inline(never)
    public static func decodeOptionalNullAwareFast<T: CBORDecodable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor,
        strict: Bool,
        rejectingNull: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> T? {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor,
                extraFields: &extraFields
            )
            return nil
        }
    }

    @inlinable
    @inline(never)
    public static func decodeOptionalNullAwareNoExtraFast<T: CBORDecodable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor,
        strict: Bool,
        rejectingNull: Bool
    ) throws(CodingError.Decoding) -> T? {
        if try decoder.decodeNil() {
            if strict, rejectingNull {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureNoExtraFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor
            )
            return nil
        }
    }

    @inlinable
    @inline(never)
    public static func decodeOptionalTriStateFast<T: CBORDecodable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor,
        strict: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> T? {
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor,
                extraFields: &extraFields
            )
            return nil
        }
    }

    @inlinable
    @inline(never)
    public static func decodeOptionalTriStateNoExtraFast<T: CBORDecodable>(
        _ type: T.Type,
        name: StaticString,
        from decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor,
        strict: Bool
    ) throws(CodingError.Decoding) -> T? {
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decode(type)
        }) {
        case let .success(val):
            return val
        case let .failure(err):
            try _handleOptionalFailureNoExtraFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor
            )
            return nil
        }
    }

    @inline(never)
    @_optimize(size)
    public static func decodeRequiredDataFast(
        name _: StaticString,
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> Data {
        try decoder.decodeBytes(visitor: _RawDataVisitor())
    }

    @inline(never)
    @_optimize(size)
    public static func decodeOptionalDataFast(
        name: StaticString,
        from decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor,
        strict: Bool,
        extraFields: inout [String: ATProtoData]
    ) throws(CodingError.Decoding) -> Data? {
        if try decoder.decodeNil() {
            if strict {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decodeBytes(visitor: _RawDataVisitor())
        }) {
        case let .success(raw):
            return raw
        case let .failure(err):
            try _handleOptionalFailureFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor,
                extraFields: &extraFields
            )
            return nil
        }
    }

    @inline(never)
    @_optimize(size)
    public static func decodeOptionalDataNoExtraFast(
        name: StaticString,
        from decoder: inout CBORParserDecoder,
        cursor: inout _CBORStructCursor,
        strict: Bool
    ) throws(CodingError.Decoding) -> Data? {
        if try decoder.decodeNil() {
            if strict {
                try _throwNonNullableNull(name: name, decoder: decoder)
            }
            return nil
        }
        switch decoder.tryDecode({ d throws(CodingError.Decoding) in
            try d.decodeBytes(visitor: _RawDataVisitor())
        }) {
        case let .success(raw):
            return raw
        case let .failure(err):
            try _handleOptionalFailureNoExtraFast(
                name: name,
                error: err,
                strict: strict,
                decoder: &decoder,
                cursor: &cursor
            )
            return nil
        }
    }

    @inlinable
    public static func encodeData(_ value: Data, to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeBytes(value.bytes)
    }
}
