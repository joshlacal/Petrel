import Foundation
import SIMDSerialization
import PetrelCore

// MARK: - Supporting Types & Helpers for Attached Macros

/// Alias for ``LexiconRecordKeyType`` used in `@ATProtoRecord(..., key:)`.
public typealias LexiconRecordKeyKind = LexiconRecordKeyType

/// Internal Foundation bridges exported for macro expansions so consumer files that only
/// `import Petrel` (without `import Foundation`) compile cleanly.
@_documentation(visibility: internal)
public typealias _PetrelMacroData = Foundation.Data

@_documentation(visibility: internal)
public typealias _PetrelMacroURLQueryItem = Foundation.URLQueryItem

/// Key-mapping strategy for ``PetrelWireCodable(keyStrategy:decodableOnly:)``.
public enum PetrelWireKeyStrategy: Sendable, Equatable, Hashable {
    /// Use property names verbatim unless overridden by `@LexiconKey` or `CodingKeys`.
    case useDefaultKeys
    /// Convert camelCase property names to `snake_case` unless overridden by `@LexiconKey` or `CodingKeys`.
    case snakeCase
}

/// Static compile-time query-item encoding helper called by `@Parametrizable` expansions.
///
/// Any stored property whose type does not conform to ``QueryParameterConvertible`` (or
/// `RawRepresentable` with a `QueryParameterConvertible` raw value, or optional/array thereof)
/// produces a compile-time error instead of failing or dropping fields at runtime.
public enum _PetrelQueryItemEncoder {
    @inlinable
    public static func append<T: QueryParameterConvertible>(
        _ value: T,
        name: String,
        to items: inout [URLQueryItem]
    ) {
        if let item = value.asQueryItem(name: name) {
            items.append(item)
        }
    }

    @inlinable
    public static func append<T: QueryParameterConvertible>(
        _ value: T?,
        name: String,
        to items: inout [URLQueryItem]
    ) {
        if let value, let item = value.asQueryItem(name: name) {
            items.append(item)
        }
    }

    @inlinable
    public static func append<T: QueryParameterConvertible>(
        _ values: [T],
        name: String,
        to items: inout [URLQueryItem]
    ) {
        for value in values {
            if let item = value.asQueryItem(name: name) {
                items.append(item)
            }
        }
    }

    @inlinable
    public static func append<T: QueryParameterConvertible>(
        _ values: [T]?,
        name: String,
        to items: inout [URLQueryItem]
    ) {
        guard let values else { return }
        for value in values {
            if let item = value.asQueryItem(name: name) {
                items.append(item)
            }
        }
    }

    @_disfavoredOverload
    @inlinable
    public static func append<T: RawRepresentable>(
        _ value: T,
        name: String,
        to items: inout [URLQueryItem]
    ) where T.RawValue: QueryParameterConvertible {
        if let item = value.rawValue.asQueryItem(name: name) {
            items.append(item)
        }
    }

    @_disfavoredOverload
    @inlinable
    public static func append<T: RawRepresentable>(
        _ value: T?,
        name: String,
        to items: inout [URLQueryItem]
    ) where T.RawValue: QueryParameterConvertible {
        if let value, let item = value.rawValue.asQueryItem(name: name) {
            items.append(item)
        }
    }

    @_disfavoredOverload
    @inlinable
    public static func append<T: RawRepresentable>(
        _ values: [T],
        name: String,
        to items: inout [URLQueryItem]
    ) where T.RawValue: QueryParameterConvertible {
        for value in values {
            if let item = value.rawValue.asQueryItem(name: name) {
                items.append(item)
            }
        }
    }

    @_disfavoredOverload
    @inlinable
    public static func append<T: RawRepresentable>(
        _ values: [T]?,
        name: String,
        to items: inout [URLQueryItem]
    ) where T.RawValue: QueryParameterConvertible {
        guard let values else { return }
        for value in values {
            if let item = value.rawValue.asQueryItem(name: name) {
                items.append(item)
            }
        }
    }
}

/// Static overload-resolved value coding helpers used by `@PetrelWireCodable` under `NewCodable`.
///
/// Handles `URL`, `URL?`, `[URL]`, and `[URL]?` without retroactive conformances on `Foundation.URL`.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _PetrelWireValueCoding {
    @inlinable
    @inline(__always)
    public static func decode<T: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> T {
        try decoder.decode(type)
    }

    @inlinable
    public static func decode<D: JSONDecoderProtocol & ~Escapable>(
        _: URL.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> URL {
        let raw = try decoder.decode(String.self)
        guard let url = URL(string: raw) else {
            throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "Invalid URL: \(raw)")
        }
        return url
    }

    @inlinable
    public static func decode<D: JSONDecoderProtocol & ~Escapable>(
        _: URL?.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> URL? {
        guard let raw = try decoder.decode(String?.self) else { return nil }
        guard let url = URL(string: raw) else {
            throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "Invalid URL: \(raw)")
        }
        return url
    }

    @inlinable
    public static func decode<D: JSONDecoderProtocol & ~Escapable>(
        _: [URL].Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> [URL] {
        let rawList = try decoder.decode([String].self)
        var urls: [URL] = []
        urls.reserveCapacity(rawList.count)
        for item in rawList {
            guard let url = URL(string: item) else {
                throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "Invalid URL: \(item)")
            }
            urls.append(url)
        }
        return urls
    }

    @inlinable
    public static func decode<D: JSONDecoderProtocol & ~Escapable>(
        _: [URL]?.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> [URL]? {
        guard let rawList = try decoder.decode([String]?.self) else { return nil }
        var urls: [URL] = []
        urls.reserveCapacity(rawList.count)
        for item in rawList {
            guard let url = URL(string: item) else {
                throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "Invalid URL: \(item)")
            }
            urls.append(url)
        }
        return urls
    }

    @inlinable
    @inline(__always)
    public static func encodableValue<T: JSONEncodable>(_ value: T) -> T {
        value
    }

    @inlinable
    @inline(__always)
    public static func encodableValue(_ value: URL) -> String {
        value.absoluteString
    }

    @inlinable
    @inline(__always)
    public static func encodableValue(_ value: [URL]) -> [String] {
        value.map(\.absoluteString)
    }
}

// MARK: - Attached Macro Declarations

/// Synthesizes full AT Protocol Lexicon record conformances (`ATProtocolValue`, `ATProtocolCodable`,
/// Foundation `_LexiconObjectCodable`, OS 26+ `_LexiconObjectNewCodable`, `_PetrelFastJSONCodable`,
/// OS 26+ `_LexiconObjectCBORCodable`, `_PetrelFastDAGCBORCodable`, canonical DAG-CBOR `toCBORValue()`,
/// `extraFields`, memberwise `init`, `Equatable`, `Hashable`, and `Sendable`) with compile-time NSID validation.
@attached(
    member,
    names:
        named(typeIdentifier),
        named(recordKeyType),
        named(extraFields),
        named(init),
        named(encode),
        named(_encode),
        named(_NewCodableFields),
        named(_decodeNewCodable),
        named(_encodeNewCodable),
        named(_decodeDAGCBOR),
        named(_encodeDAGCBORWithExtraFields),
        named(_encodeDAGCBOR),
        named(hash),
        named(isEqual),
        named(==),
        named(toCBORValue),
        named(knownFieldKeys),
        named(hasValue),
        named(CodingKeys)
)
@attached(
    extension,
    conformances:
        ATProtocolValue,
        ATProtocolCodable,
        _LexiconObjectCodable,
        _LexiconObjectNewCodable,
        _PetrelFastJSONCodable,
        _LexiconObjectCBORCodable,
        _PetrelFastDAGCBORCodable,
        Equatable,
        Hashable,
        Sendable,
    names:
        named(_petrelFastDecodeJSON),
        named(_petrelFastEncodeJSON),
        named(_petrelFastDecodeDAGCBOR),
        named(_petrelFastEncodeDAGCBOR)
)
public macro ATProtoRecord(
    _ nsid: String,
    key: LexiconRecordKeyKind = .tid,
    preserveExtraFields: Bool = true
) = #externalMacro(module: "PetrelMacrosPlugin", type: "ATProtoRecordMacro")

/// Synthesizes full AT Protocol Lexicon object conformances (`ATProtocolValue`, `ATProtocolCodable`,
/// Foundation `_LexiconObjectCodable`, OS 26+ `_LexiconObjectNewCodable`, `_PetrelFastJSONCodable`,
/// OS 26+ `_LexiconObjectCBORCodable`, `_PetrelFastDAGCBORCodable`, canonical DAG-CBOR `toCBORValue()`,
/// `extraFields`, `$type` round-tripping, memberwise `init`, `Equatable`, `Hashable`, and `Sendable`).
@attached(
    member,
    names:
        named(typeIdentifier),
        named(extraFields),
        named(wireTypeTag),
        named(init),
        named(encode),
        named(_encode),
        named(_NewCodableFields),
        named(_decodeNewCodable),
        named(_encodeNewCodable),
        named(_decodeDAGCBOR),
        named(_encodeDAGCBORWithExtraFields),
        named(_encodeDAGCBOR),
        named(hash),
        named(isEqual),
        named(==),
        named(toCBORValue),
        named(knownFieldKeys),
        named(hasValue),
        named(CodingKeys)
)
@attached(
    extension,
    conformances:
        ATProtocolValue,
        ATProtocolCodable,
        _LexiconObjectCodable,
        _LexiconObjectNewCodable,
        _PetrelFastJSONCodable,
        _LexiconObjectCBORCodable,
        _PetrelFastDAGCBORCodable,
        Equatable,
        Hashable,
        Sendable,
    names:
        named(_petrelFastDecodeJSON),
        named(_petrelFastEncodeJSON),
        named(_petrelFastDecodeDAGCBOR),
        named(_petrelFastEncodeDAGCBOR)
)
public macro ATProtoObject(
    typeIdentifier: String? = nil,
    preserveExtraFields: Bool = true
) = #externalMacro(module: "PetrelMacrosPlugin", type: "ATProtoObjectMacro")

/// Overrides the JSON/DAG-CBOR wire key name of a stored property in `@ATProtoRecord`,
/// `@ATProtoObject`, or `@PetrelWireCodable`.
@attached(peer)
public macro LexiconKey(_ name: String) = #externalMacro(module: "PetrelMacrosPlugin", type: "LexiconKeyMacro")

/// Stores a `var` property indirectly via ``IndirectBox`` to break value-type recursion cycles
/// in `@ATProtoRecord` and `@ATProtoObject` structs.
@attached(accessor)
@attached(peer, names: prefixed(_))
public macro Indirect() = #externalMacro(module: "PetrelMacrosPlugin", type: "IndirectMacro")

/// Synthesizes AT Protocol Lexicon `$type`-discriminated union decoding, encoding (Foundation +
/// OS 26+ `PetrelJSONCodable` + `_PetrelFastJSONCodable` + `PetrelCBORCodable` + `_PetrelFastDAGCBORCodable`),
/// canonical DAG-CBOR `toCBORValue()`, `.unexpected(ATProtocolUnknown)` handling (for open unions),
/// optional payload accessor properties, `ATProtocolValue`, `ATProtocolCodable`, `Equatable`, `Hashable`,
/// and `Sendable`.
@attached(member, names: arbitrary)
@attached(
    extension,
    conformances:
        ATProtocolValue,
        ATProtocolCodable,
        PetrelJSONCodable,
        _PetrelFastJSONCodable,
        PetrelCBORCodable,
        _PetrelFastDAGCBORCodable,
        Equatable,
        Hashable,
        Sendable,
    names:
        named(_petrelFastDecodeJSON),
        named(_petrelFastEncodeJSON),
        named(_petrelFastDecodeDAGCBOR),
        named(_petrelFastEncodeDAGCBOR)
)
public macro ATProtoUnion(closed: Bool = false) = #externalMacro(module: "PetrelMacrosPlugin", type: "ATProtoUnionMacro")

/// Annotates an enum case inside `@ATProtoUnion` with its AT Protocol `$type` discriminator string.
@attached(peer)
public macro UnionCase(_ typeIdentifier: String) = #externalMacro(module: "PetrelMacrosPlugin", type: "UnionCaseMacro")

/// Synthesizes zero-`Mirror` static `asQueryItems() -> [URLQueryItem]` (and `queryParameterNames`
/// when `@QueryName` is present) using compile-time ``QueryParameterConvertible`` constraints.
@attached(member, names: named(asQueryItems), named(queryParameterNames))
@attached(extension, conformances: Parametrizable, Sendable)
public macro Parametrizable() = #externalMacro(module: "PetrelMacrosPlugin", type: "ParametrizableMacro")

/// Overrides the URL query wire parameter name for a stored property in a `@Parametrizable` struct.
@attached(peer)
public macro QueryName(_ wireName: String) = #externalMacro(module: "PetrelMacrosPlugin", type: "QueryNameMacro")

/// Synthesizes the availability-gated `_PetrelFastJSONCodable` (or `_PetrelFastJSONDecodable` when
/// `decodableOnly: true`) static dispatch bridge into `PetrelJSON.decodeNewCodable` / `encodeNewCodable`.
@attached(
    extension,
    conformances: _PetrelFastJSONCodable, _PetrelFastJSONDecodable,
    names: named(_petrelFastDecodeJSON), named(_petrelFastEncodeJSON)
)
public macro PetrelFastJSON(
    decodableOnly: Bool = false
) = #externalMacro(module: "PetrelMacrosPlugin", type: "PetrelFastJSONMacro")

/// Synthesizes length-switched OS 26+ `PetrelJSONCodable` (or `PetrelJSONDecodable` when
/// `decodableOnly: true`) and `_PetrelFastJSONCodable` / `_PetrelFastJSONDecodable` conformances
/// with first-key-wins duplicate-key parity and built-in `URL` / `[URL]` wire coding.
@attached(
    member,
    names:
        named(CodingKeys),
        named(_NewCodableFields),
        named(decode),
        named(encode)
)
@attached(
    extension,
    conformances:
        PetrelJSONCodable,
        PetrelJSONDecodable,
        _PetrelFastJSONCodable,
        _PetrelFastJSONDecodable,
    names:
        named(_petrelFastDecodeJSON),
        named(_petrelFastEncodeJSON)
)
public macro PetrelWireCodable(
    keyStrategy: PetrelWireKeyStrategy = .useDefaultKeys,
    decodableOnly: Bool = false
) = #externalMacro(module: "PetrelMacrosPlugin", type: "PetrelWireCodableMacro")
