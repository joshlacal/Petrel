import Foundation
import PetrelCore
import SIMDSerialization

// MARK: - Generated Lexicon Object & Union Protocols

/// `NewCodable` counterpart of `_LexiconObjectCodable` adopted by generated Lexicon
/// object, record, input, and output structs so union enums and `ATProtocolValueContainer`
/// can decode and encode without re-scanning or duplicating `$type`.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol _LexiconObjectNewCodable: PetrelJSONCodable {
    static func _decodeNewCodable(
        from decoder: inout JSONParserDecoder,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self

    static func _decodeNewCodable<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self

    func _encodeNewCodable(
        to encoder: inout JSONDirectEncoder,
        withTypeTag typeTag: String?
    ) throws(CodingError.Encoding)
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
private struct _LexiconConcreteJSONDispatchAdapter<T: _LexiconObjectNewCodable>: JSONDecodable {
    let value: T

    @inline(__always)
    init(_ value: T) {
        self.value = value
    }

    @inline(__always)
    static func decode(
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> Self {
        try Self(T._decodeNewCodable(from: &decoder, hidingTypeTag: false))
    }

    @inline(never)
    @_optimize(size)
    static func decode<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> Self {
        let primitive = try decoder.decodeJSONPrimitive()
        let bytes: GrowableEncodingBytes
        do {
            bytes = try NewJSONEncoder(options: .init(withoutEscapingSlashes: true)).encode(primitive)
        } catch {
            throw CodingError.dataCorrupted(
                at: decoder.codingPath,
                debugDescription: "Failed to bridge JSONPrimitive to JSONParserDecoder: \(error)"
            )
        }
        return try _petrelNewJSONDecoder().decode(_LexiconConcreteJSONDispatchAdapter<T>.self, from: bytes.bytes)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
private struct _ConcreteJSONValueDispatchAdapter<U: JSONDecodable>: JSONDecodable {
    let value: U

    @inline(__always)
    init(_ value: U) {
        self.value = value
    }

    @inline(__always)
    static func decode(
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> Self {
        try Self(U.decode(from: &decoder))
    }

    @inline(never)
    @_optimize(size)
    static func decode<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> Self {
        let primitive = try decoder.decodeJSONPrimitive()
        let bytes: GrowableEncodingBytes
        do {
            bytes = try NewJSONEncoder(options: .init(withoutEscapingSlashes: true)).encode(primitive)
        } catch {
            throw CodingError.dataCorrupted(
                at: decoder.codingPath,
                debugDescription: "Failed to bridge JSONPrimitive to JSONParserDecoder: \(error)"
            )
        }
        return try _petrelNewJSONDecoder().decode(_ConcreteJSONValueDispatchAdapter<U>.self, from: bytes.bytes)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension _LexiconObjectNewCodable {
    /// Backwards-compatibility fallback for unregenerated overlay types that still implement
    /// only generic `_decodeNewCodable<D>(from:hidingTypeTag:)`. Regenerated concrete-only types
    /// override `_decodeNewCodable(from: inout JSONParserDecoder, hidingTypeTag:)` directly.
    @inline(never)
    @_optimize(size)
    static func _decodeNewCodable(
        from decoder: inout JSONParserDecoder,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self {
        try _decodeNewCodableFromGeneric(from: &decoder, hidingTypeTag: hidingTypeTag)
    }

    @inline(never)
    @_optimize(size)
    internal static func _decodeNewCodableFromGeneric<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self {
        try _decodeNewCodable(from: &decoder, hidingTypeTag: hidingTypeTag)
    }

    @inline(never)
    @_optimize(size)
    static func _decodeNewCodable<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self {
        if hidingTypeTag {
            return try decoder.decode(_LexiconUnionMemberAdapter<Self>.self).value
        }
        return try decoder.decode(_LexiconConcreteJSONDispatchAdapter<Self>.self).value
    }

    @inline(never)
    @_optimize(size)
    static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Self {
        try _decodeNewCodable(from: &decoder, hidingTypeTag: false)
    }

    @inlinable
    @inline(__always)
    static func decode(
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> Self {
        try _decodeNewCodable(from: &decoder, hidingTypeTag: false)
    }

    @inlinable
    func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try _encodeNewCodable(to: &encoder, withTypeTag: nil)
    }
}

/// Zero-overhead adapter routing generic `D: JSONDecoderProtocol` union-member decodes
/// through `JSONDecoderProtocol.decode(_:)` so `JSONParserDecoder` dispatches to the
/// concrete `_LexiconObjectNewCodable._decodeNewCodable(from: inout JSONParserDecoder, ...)`
/// entry point even across overlay module boundaries, while non-`JSONParserDecoder` inputs
/// (`JSONPrimitiveDecoder`) bridge through temporary UTF-8 bytes into `JSONParserDecoder`.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@usableFromInline
struct _LexiconUnionMemberAdapter<T: _LexiconObjectNewCodable>: JSONDecodable {
    @usableFromInline
    let value: T

    @inlinable
    @inline(__always)
    init(_ value: T) {
        self.value = value
    }

    @inlinable
    @inline(__always)
    static func decode(
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> Self {
        try Self(T._decodeNewCodable(from: &decoder, hidingTypeTag: true))
    }

    @usableFromInline
    @inline(never)
    @_optimize(size)
    static func decode<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> Self {
        let primitive = try decoder.decodeJSONPrimitive()
        let bytes: GrowableEncodingBytes
        do {
            bytes = try NewJSONEncoder(options: .init(withoutEscapingSlashes: true)).encode(primitive)
        } catch {
            throw CodingError.dataCorrupted(
                at: decoder.codingPath,
                debugDescription: "Failed to bridge JSONPrimitive union member to JSONParserDecoder: \(error)"
            )
        }
        return try _petrelNewJSONDecoder().decode(_LexiconUnionMemberAdapter<T>.self, from: bytes.bytes)
    }
}

/// Static overload-resolved union member helpers for `NewCodable`.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconUnionNewCoding {
    /// Generic `JSONDecoderProtocol` bridge for generated unions, enums, and subscription `Message`s
    /// that only emit a concrete `decode(from: inout JSONParserDecoder)`.
    @inline(never)
    @_optimize(size)
    public static func decodeFromGeneric<U: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: U.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> U {
        try decoder.decode(_ConcreteJSONValueDispatchAdapter<U>.self).value
    }

    @inlinable
    @inline(__always)
    public static func decodeMember<T: _LexiconObjectNewCodable>(
        _ type: T.Type,
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> T {
        try type._decodeNewCodable(from: &decoder, hidingTypeTag: true)
    }

    @inlinable
    @inline(__always)
    public static func decodeMember<T: _LexiconObjectNewCodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> T {
        try decoder.decode(_LexiconUnionMemberAdapter<T>.self).value
    }

    @inlinable
    public static func decodeMember<T: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> T {
        _PetrelPureDecodeScope.markImpure()
        return try decoder.decode(type)
    }

    @inlinable
    @inline(__always)
    public static func encodeMember<T: _LexiconObjectNewCodable>(
        _ value: T,
        typeTag: String,
        to encoder: inout JSONDirectEncoder
    ) throws(CodingError.Encoding) {
        try value._encodeNewCodable(to: &encoder, withTypeTag: typeTag)
    }

    @inlinable
    public static func encodeMember<T: JSONEncodable>(
        _ value: T,
        typeTag: String,
        to encoder: inout JSONDirectEncoder
    ) throws(CodingError.Encoding) {
        // Encode to an intermediate JSONPrimitive so we can ensure `$type` is written.
        // A union member that does not encode to a JSON object cannot carry its
        // discriminator, so it is an encoding error rather than an untagged member.
        let bytes = try NewJSONEncoder().encode(value)
        let primitive: JSONPrimitive
        do {
            primitive = try _petrelNewJSONDecoder().decode(JSONPrimitive.self, from: bytes.bytes)
        } catch {
            throw _memberEncodingError(
                typeTag: typeTag,
                reason: "its encoded JSON could not be re-read (\(error))",
                at: encoder.codingPath
            )
        }
        guard case var .dictionary(pairs) = primitive else {
            throw _memberEncodingError(
                typeTag: typeTag,
                reason: "it did not encode to a JSON object",
                at: encoder.codingPath
            )
        }
        pairs.removeAll { $0.key == "$type" }
        pairs.insert((key: "$type", value: .string(typeTag)), at: 0)
        try JSONPrimitive.dictionary(pairs).encode(to: &encoder)
    }

    @usableFromInline
    @inline(never)
    static func _memberEncodingError(
        typeTag: String,
        reason: String,
        at codingPath: CodingPath
    ) -> CodingError.Encoding {
        CodingError.invalidEncodedValue(
            valueDescription: "union member \(typeTag)",
            at: codingPath,
            debugDescription: "Cannot encode union member '\(typeTag)': \(reason)"
        )
    }
}

/// Helper for Lexicon `strict_decode` reference properties under `NewCodable`.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconStrictRefNewCoding {
    @inline(never)
    @_optimize(size)
    public static func decodeStrictReference<T: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D,
        allowedKeys: Set<String>,
        expectedTypeIdentifier: String
    ) throws(CodingError.Decoding) -> T {
        let primitive = try decoder.decodeJSONPrimitive()
        guard case let .dictionary(dict) = primitive else {
            throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "Strict reference must be a JSON object")
        }
        var unknownKeys: [String] = []
        for (k, _) in dict {
            if k != "$type", !allowedKeys.contains(k) {
                unknownKeys.append(k)
            }
        }
        guard unknownKeys.isEmpty else {
            throw CodingError.dataCorrupted(
                at: decoder.codingPath,
                debugDescription: "Strict reference contains unknown keys: \(unknownKeys.sorted())"
            )
        }
        // Duplicate `$type`: first occurrence wins (same as every other decode path).
        if let typeVal = dict.first(where: { $0.key == "$type" })?.value {
            guard case let .string(actualType) = typeVal else {
                throw CodingError.dataCorrupted(
                    at: decoder.codingPath,
                    debugDescription: "Strict reference $type must be a string"
                )
            }
            guard actualType == expectedTypeIdentifier else {
                throw CodingError.dataCorrupted(
                    at: decoder.codingPath,
                    debugDescription: "Strict reference discriminator mismatch"
                )
            }
        }
        let bytes: GrowableEncodingBytes
        do {
            bytes = try NewJSONEncoder(options: .init(withoutEscapingSlashes: true)).encode(primitive)
        } catch {
            throw CodingError.dataCorrupted(
                at: decoder.codingPath,
                debugDescription: "Failed to encode strict reference JSONPrimitive: \(error)"
            )
        }
        return try _petrelNewJSONDecoder().decode(type, from: bytes.bytes)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@usableFromInline
func _petrelLeafDecodeError(
    _ what: StaticString,
    _ error: any Error,
    at path: CodingPath
) -> CodingError.Decoding {
    CodingError.dataCorrupted(at: path, debugDescription: "Invalid \(what): \(error)")
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@usableFromInline
func _petrelLeafEncodeError(
    _ error: any Error,
    at path: CodingPath
) -> CodingError.Encoding {
    CodingError.invalidEncodedValue(valueDescription: String(describing: error), at: path)
}

// MARK: - Validated ATProto Leaf Types

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtocolURI: PetrelJSONCodable {
    @usableFromInline
    struct _NewCodableVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = ATProtocolURI

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> ATProtocolURI {
            switch ATProtocolURI.parseUTF8Bytes(
                buffer.span,
                grammar: .restrictedOrSpace,
                acceptingLegacySpaceForm: true
            ) {
            case let .success(parsed):
                return ATProtocolURI(
                    validated: String(copying: buffer),
                    slash1: parsed.slash1,
                    slash2: parsed.slash2,
                    didMethodEnd: parsed.didMethodEnd,
                    didSecondColon: parsed.didSecondColon,
                    flags: parsed.flags,
                    spaceStorage: parsed.spaceStorage
                )
            case let .failure(failure):
                throw CodingError.dataCorrupted(debugDescription: "Invalid AT-URI: \(failure.reason)")
            }
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> ATProtocolURI {
            do {
                return try ATProtocolURI(uriString: string, grammar: .restrictedOrSpace, acceptingLegacySpaceForm: true)
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid AT-URI: \(error)")
            }
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtocolURI {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(uriString())
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension SpaceRef: PetrelJSONCodable {
    @usableFromInline
    struct _NewCodableVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = SpaceRef

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> SpaceRef {
            do {
                return try SpaceRef(utf8Bytes: buffer.span)
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid SpaceRef: \(error)")
            }
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> SpaceRef {
            do {
                return try SpaceRef(uriString: string)
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid SpaceRef: \(error)")
            }
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> SpaceRef {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(uriString())
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension URI: PetrelJSONCodable {
    @usableFromInline
    struct _NewCodableVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = URI

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> URI {
            switch ATProtoSyntax.uriFailureBytes(buffer.span) {
            case .valid:
                return URI(unchecked: String(copying: buffer), hasValidSyntax: true)
            case let .invalid(reason):
                throw CodingError.dataCorrupted(debugDescription: "Invalid URI: \(reason)")
            case .needsScalarFallback:
                let s = String(copying: buffer)
                if let reason = ATProtoSyntax.uriFailureScalarFallback(s) {
                    throw CodingError.dataCorrupted(debugDescription: "Invalid URI \(syntaxExcerpt(s)): \(reason)")
                }
                return URI(unchecked: s, hasValidSyntax: true)
            }
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> URI {
            if let reason = ATProtoSyntax.uriFailure(string) {
                throw CodingError.dataCorrupted(debugDescription: "Invalid URI \(syntaxExcerpt(string)): \(reason)")
            }
            return URI(unchecked: string, hasValidSyntax: true)
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> URI {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        let checked: String
        do {
            checked = try checkedString()
        } catch {
            throw _petrelLeafEncodeError(error, at: encoder.codingPath)
        }
        try encoder.encodeString(checked)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension CIDString: PetrelJSONCodable {
    @usableFromInline
    struct _NewCodableVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = CIDString

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> CIDString {
            if let reason = ATProtoSyntax.cidFailureBytes(buffer.span) {
                throw CodingError.dataCorrupted(debugDescription: "Invalid CID: \(reason)")
            }
            return CIDString(validated: String(copying: buffer))
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> CIDString {
            if let reason = ATProtoSyntax.cidFailure(string) {
                throw CodingError.dataCorrupted(debugDescription: "Invalid CID \(syntaxExcerpt(string)): \(reason)")
            }
            return CIDString(validated: string)
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> CIDString {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(string)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtocolDate: PetrelJSONCodable {
    @usableFromInline
    struct _NewCodableVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = ATProtocolDate

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> ATProtocolDate {
            switch DatetimeSyntax.parseStrictBytes(buffer.span) {
            case let .success(parsed):
                switch parsed.kind {
                case .canonicalMillisZ:
                    return ATProtocolDate(_referenceInterval: parsed.referenceInterval, rawStorage: .canonicalMillisZ)
                case .canonicalSecondsZ:
                    return ATProtocolDate(_referenceInterval: parsed.referenceInterval, rawStorage: .canonicalSecondsZ)
                case .other:
                    return ATProtocolDate(_referenceInterval: parsed.referenceInterval, rawStorage: .verbatim(String(copying: buffer)))
                }
            case let .failure(failure):
                throw CodingError.dataCorrupted(debugDescription: "Invalid datetime: \(failure.reason)")
            }
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> ATProtocolDate {
            switch DatetimeSyntax.parseClassified(string) {
            case let .success(parsed):
                switch parsed.kind {
                case .canonicalMillisZ:
                    return ATProtocolDate(_referenceInterval: parsed.referenceInterval, rawStorage: .canonicalMillisZ)
                case .canonicalSecondsZ:
                    return ATProtocolDate(_referenceInterval: parsed.referenceInterval, rawStorage: .canonicalSecondsZ)
                case .other:
                    return ATProtocolDate(_referenceInterval: parsed.referenceInterval, rawStorage: .verbatim(string))
                }
            case let .failure(failure):
                throw CodingError.dataCorrupted(debugDescription: "Invalid datetime \(syntaxExcerpt(string)): \(failure.reason)")
            }
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtocolDate {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        let encoded = try _encodeATProtocolDate { span throws(CodingError.Encoding) in
            try encoder.encodeString(span)
        }
        if !encoded {
            throw _unrepresentableDateError(at: encoder.codingPath)
        }
    }

    /// Built only when encoding fails. `encoder.codingPath` assembles an array of path
    /// components, so the encoders read it here and not on the way into every date.
    @usableFromInline
    @inline(never)
    func _unrepresentableDateError(at codingPath: CodingPath) -> CodingError.Encoding {
        CodingError.invalidEncodedValue(
            valueDescription: "Date \(date.timeIntervalSince1970) is outside years 0000-9999 and has no atproto datetime form",
            at: codingPath
        )
    }

    /// Writes the wire spelling through `body` and returns `true`, or returns `false`
    /// without calling `body` when the date has no atproto datetime form.
    @usableFromInline
    func _encodeATProtocolDate(
        _ body: (UTF8Span) throws(CodingError.Encoding) -> Void
    ) throws(CodingError.Encoding) -> Bool {
        switch rawStorage {
        case let .verbatim(rawString):
            let span = rawString.utf8Span
            try body(span)
            return true
        case .canonicalMillisZ, .none:
            var storage: (UInt64, UInt64, UInt64) = (0, 0, 0)
            let count = withUnsafeMutableBytes(of: &storage) { rawBuf -> Int in
                DatetimeSyntax.writeCanonicalUTF8(
                    date,
                    includeMillis: true,
                    to: rawBuf.baseAddress!.assumingMemoryBound(to: UInt8.self)
                )
            }
            guard count == 24 else {
                return false
            }
            try withUnsafeBytes(of: &storage) { rawBuf throws(CodingError.Encoding) in
                let ptr = rawBuf.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let utf8 = UTF8Span(unchecked: Span<UInt8>(_unsafeStart: ptr, count: 24), isKnownASCII: true)
                try body(utf8)
            }
            return true
        case .canonicalSecondsZ:
            var storage: (UInt64, UInt64, UInt64) = (0, 0, 0)
            let count = withUnsafeMutableBytes(of: &storage) { rawBuf -> Int in
                DatetimeSyntax.writeCanonicalUTF8(
                    date,
                    includeMillis: false,
                    to: rawBuf.baseAddress!.assumingMemoryBound(to: UInt8.self)
                )
            }
            guard count == 20 else {
                return false
            }
            try withUnsafeBytes(of: &storage) { rawBuf throws(CodingError.Encoding) in
                let ptr = rawBuf.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let utf8 = UTF8Span(unchecked: Span<UInt8>(_unsafeStart: ptr, count: 20), isKnownASCII: true)
                try body(utf8)
            }
            return true
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension DID: PetrelJSONCodable {
    @usableFromInline
    struct _NewCodableVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = DID

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> DID {
            switch ATProtoSyntax.parseDIDOffsets(buffer.span) {
            case let .success(offsets):
                return DID(
                    validated: String(copying: buffer),
                    methodEnd: UInt16(offsets.methodEnd),
                    secondColon: Int16(offsets.secondColon)
                )
            case let .failure(failure):
                throw CodingError.dataCorrupted(debugDescription: "Invalid DID: \(failure.reason)")
            }
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> DID {
            do {
                return try DID(didString: string)
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid DID: \(error)")
            }
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> DID {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(didString())
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Handle: PetrelJSONCodable {
    @usableFromInline
    struct _NewCodableVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = Handle

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> Handle {
            let span = buffer.span
            switch ATProtoSyntax.validateHandleBytes(span) {
            case let .success(hasUpper):
                let wire = String(copying: buffer)
                if !hasUpper {
                    return Handle(validated: wire, hasUppercase: false)
                }
                return Handle(validatedLowercased: wire, utf8Bytes: span)
            case let .failure(failure):
                throw CodingError.dataCorrupted(debugDescription: "Invalid handle: \(failure.reason)")
            }
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> Handle {
            do {
                return try Handle(handleString: string)
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid handle: \(error)")
            }
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Handle {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(wireValue)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATIdentifier: PetrelJSONCodable {
    @usableFromInline
    struct _NewCodableVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = ATIdentifier

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> ATIdentifier {
            let bytes = buffer.span
            if bytes.count >= 4,
               bytes[0] == 0x64, bytes[1] == 0x69, bytes[2] == 0x64, bytes[3] == SyntaxByte.colon
            {
                switch ATProtoSyntax.parseDIDOffsets(bytes) {
                case let .success(offsets):
                    return .did(DID(
                        validated: String(copying: buffer),
                        methodEnd: UInt16(offsets.methodEnd),
                        secondColon: Int16(offsets.secondColon)
                    ))
                case let .failure(failure):
                    throw CodingError.dataCorrupted(debugDescription: "Invalid DID: \(failure.reason)")
                }
            } else {
                switch ATProtoSyntax.validateHandleBytes(bytes) {
                case let .success(hasUpper):
                    let wire = String(copying: buffer)
                    if !hasUpper {
                        return .handle(Handle(validated: wire, hasUppercase: false))
                    }
                    return .handle(Handle(validatedLowercased: wire, utf8Bytes: bytes))
                case let .failure(failure):
                    throw CodingError.dataCorrupted(debugDescription: "Invalid handle: \(failure.reason)")
                }
            }
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> ATIdentifier {
            do {
                return try ATIdentifier(string: string)
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid ATIdentifier: \(error)")
            }
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATIdentifier {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(wireValue)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension NSID: PetrelJSONCodable {
    @usableFromInline
    struct _NewCodableVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = NSID

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> NSID {
            let bytes = buffer.span
            switch ATProtoSyntax.validateNSIDBytes(bytes) {
            case let .success(lastDot):
                let auth = bytes.extracting(0 ..< lastDot).withUnsafeBufferPointer {
                    String(decoding: $0, as: UTF8.self)
                }
                let nm = bytes.extracting((lastDot + 1) ..< bytes.count).withUnsafeBufferPointer {
                    String(decoding: $0, as: UTF8.self)
                }
                return NSID(validated: String(copying: buffer), authority: auth, name: nm)
            case let .failure(failure):
                throw CodingError.dataCorrupted(debugDescription: "Invalid NSID: \(failure.reason)")
            }
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> NSID {
            do {
                return try NSID(nsidString: string)
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid NSID: \(error)")
            }
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> NSID {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(nsidString())
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension RecordKey: PetrelJSONCodable {
    @usableFromInline
    struct _NewCodableVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = RecordKey

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> RecordKey {
            if let reason = ATProtoSyntax.recordKeyFailureBytes(buffer.span) {
                throw CodingError.dataCorrupted(debugDescription: "Invalid RecordKey: \(reason)")
            }
            return RecordKey(validatedKey: String(copying: buffer))
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> RecordKey {
            if let reason = ATProtoSyntax.recordKeyFailure(string) {
                throw CodingError.dataCorrupted(debugDescription: "Invalid RecordKey \(syntaxExcerpt(string)): \(reason)")
            }
            return RecordKey(validatedKey: string)
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> RecordKey {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(value)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension TID: PetrelJSONCodable {
    @usableFromInline
    struct _NewCodableVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = TID

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> TID {
            switch ATProtoSyntax.tidValueBytes(buffer.span) {
            case let .success(val):
                return TID(validatedValue: val, originalString: String(copying: buffer))
            case let .failure(failure):
                throw CodingError.dataCorrupted(debugDescription: "Invalid TID: \(failure.reason)")
            }
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> TID {
            do {
                return try TID(tidString: string)
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid TID: \(error)")
            }
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> TID {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(description)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension LanguageCodeContainer: PetrelJSONCodable {
    @usableFromInline
    struct _NewCodableVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = LanguageCodeContainer

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> LanguageCodeContainer {
            guard LanguageTag.isWellFormedBytes(buffer.span) else {
                throw CodingError.dataCorrupted(debugDescription: "Not a well-formed BCP 47 language tag")
            }
            return LanguageCodeContainer(uncheckedWellFormed: String(copying: buffer))
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> LanguageCodeContainer {
            guard LanguageTag.isWellFormed(string) else {
                throw CodingError.dataCorrupted(debugDescription: "Not a well-formed BCP 47 language tag: \(syntaxExcerpt(string))")
            }
            return LanguageCodeContainer(uncheckedWellFormed: string)
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> LanguageCodeContainer {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        let checked: String
        do {
            checked = try checkedLanguageTag()
        } catch {
            throw _petrelLeafEncodeError(error, at: encoder.codingPath)
        }
        try encoder.encodeString(checked)
    }
}

// MARK: - Zero-Closure Preformatted Field Encoders for ATProto Leaf Types

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension JSONDirectEncoder.DictionaryEncoder {
    @inlinable
    @inline(__always)
    mutating func _encodePreformatted(_ prefix: StaticString, value: borrowing DID) throws(CodingError.Encoding) {
        try _encodePreformatted(prefix, value: value.didString())
    }

    @inlinable
    @inline(__always)
    mutating func _encodePreformatted(_ prefix: StaticString, value: borrowing Handle) throws(CodingError.Encoding) {
        try _encodePreformatted(prefix, value: value.wireValue)
    }

    @inlinable
    @inline(__always)
    mutating func _encodePreformatted(_ prefix: StaticString, value: borrowing ATProtocolURI) throws(CodingError.Encoding) {
        try _encodePreformatted(prefix, value: value.uriString())
    }

    @inlinable
    @inline(__always)
    mutating func _encodePreformatted(_ prefix: StaticString, value: borrowing CIDString) throws(CodingError.Encoding) {
        try _encodePreformatted(prefix, value: value.string)
    }

    @inlinable
    @inline(__always)
    mutating func _encodePreformatted(_ prefix: StaticString, value: borrowing NSID) throws(CodingError.Encoding) {
        try _encodePreformatted(prefix, value: value.nsidString())
    }

    @inlinable
    @inline(__always)
    mutating func _encodePreformatted(_ prefix: StaticString, value: borrowing RecordKey) throws(CodingError.Encoding) {
        try _encodePreformatted(prefix, value: value.value)
    }

    @inlinable
    @inline(__always)
    mutating func _encodePreformatted(_ prefix: StaticString, value: borrowing TID) throws(CodingError.Encoding) {
        try _encodePreformatted(prefix, value: value.description)
    }

    @inlinable
    @inline(__always)
    mutating func _encodePreformatted(_ prefix: StaticString, value: borrowing ATIdentifier) throws(CodingError.Encoding) {
        try _encodePreformatted(prefix, value: value.wireValue)
    }

    @inlinable
    @inline(__always)
    mutating func _encodePreformatted(_ prefix: StaticString, value: borrowing SpaceRef) throws(CodingError.Encoding) {
        try _encodePreformatted(prefix, value: value.uriString())
    }

    @inlinable
    @inline(__always)
    mutating func _encodePreformatted(_ prefix: StaticString, value: borrowing URI) throws(CodingError.Encoding) {
        let checked: String
        do {
            checked = try value.checkedString()
        } catch {
            try _encodePreformatted(prefix) { encoder throws(CodingError.Encoding) in
                throw _petrelLeafEncodeError(error, at: encoder.codingPath)
            }
            return
        }
        try _encodePreformatted(prefix, value: checked)
    }

    @inlinable
    @inline(__always)
    mutating func _encodePreformatted(_ prefix: StaticString, value: borrowing LanguageCodeContainer) throws(CodingError.Encoding) {
        let checked: String
        do {
            checked = try value.checkedLanguageTag()
        } catch {
            try _encodePreformatted(prefix) { encoder throws(CodingError.Encoding) in
                throw _petrelLeafEncodeError(error, at: encoder.codingPath)
            }
            return
        }
        try _encodePreformatted(prefix, value: checked)
    }
}

/// Claims the bit for a known JSON object field so duplicate keys resolve
/// first-occurrence-wins (matching iOS 18–25 Foundation `JSONDecoder`).
/// Returns `true` on the first occurrence and `false` on subsequent duplicates,
/// letting `decodeEachField` syntactically validate and skip the duplicate value.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@inlinable
@inline(__always)
func _petrelClaimFirstField(_ seen: inout UInt32, bit: UInt32) -> Bool {
    let mask: UInt32 = 1 &<< bit
    guard (seen & mask) == 0 else { return false }
    seen |= mask
    return true
}

// MARK: - Blob & Bytes

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Blob: PetrelJSONCodable {
    @usableFromInline
    enum _NewCodableFields: JSONOptimizedCodingField, _JSONRawKeyDecodingField {
        case dollarType
        case ref
        case mimeType
        case size
        case cid
        case unknown

        @_transparent
        @usableFromInline
        var staticString: StaticString {
            switch self {
            case .dollarType: "$type"
            case .ref: "ref"
            case .mimeType: "mimeType"
            case .size: "size"
            case .cid: "cid"
            // Invariant: `.unknown` comes only from decode-side key lookup; encoders never write it.
            case .unknown: fatalError()
            }
        }

        @usableFromInline
        static func _fieldRawBytes(_ _base: UnsafePointer<UInt8>, count _count: Int) throws(CodingError.Decoding) -> _NewCodableFields {
            #if _endian(little)
                switch _count {
                case 3:
                    switch _NewCodableMacroSupport.loadU24(_base) {
                    case 0x666572: return .ref
                    case 0x646963: return .cid
                    default: break
                    }
                case 4:
                    if _NewCodableMacroSupport.loadU32(_base) == 0x657A_6973 { return .size }
                case 5:
                    if _NewCodableMacroSupport.loadPacked5to7(_base, count: 5) == 0x6570_7974_7079_7424 { return .dollarType }
                case 8:
                    if _NewCodableMacroSupport.loadU64(_base) == 0x6570_7954_656D_696D { return .mimeType }
                default: break
                }
            #else
                switch _count {
                case 3:
                    if _NewCodableMacroSupport.rawBytesEqual(_base, "ref", count: 3) { return .ref }
                    if _NewCodableMacroSupport.rawBytesEqual(_base, "cid", count: 3) { return .cid }
                case 4:
                    if _NewCodableMacroSupport.rawBytesEqual(_base, "size", count: 4) { return .size }
                case 5:
                    if _NewCodableMacroSupport.rawBytesEqual(_base, "$type", count: 5) { return .dollarType }
                case 8:
                    if _NewCodableMacroSupport.rawBytesEqual(_base, "mimeType", count: 8) { return .mimeType }
                default: break
                }
            #endif
            return .unknown
        }
    }

    @inlinable
    @_optimize(size)
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Blob {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var hasType = false
            var typeValue: String?
            var refValue: ATProtoLink?
            var mimeTypeValue: String?
            var sizeValue: Int?
            var hasCid = false
            var cidValue: String?
            var fieldCount = 0
            var seen: UInt32 = 0
            var _field: _NewCodableFields = .unknown

            try structDecoder._decodeEachFieldCompact { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                fieldCount += 1
                switch _field {
                case .dollarType:
                    guard _petrelClaimFirstField(&seen, bit: 0) else { return }
                    hasType = true
                    typeValue = try valueDecoder.decode(String.self)
                case .ref:
                    guard _petrelClaimFirstField(&seen, bit: 1) else { return }
                    refValue = try valueDecoder.decode(ATProtoLink.self)
                case .mimeType:
                    guard _petrelClaimFirstField(&seen, bit: 2) else { return }
                    mimeTypeValue = try valueDecoder.decode(String.self)
                case .size:
                    guard _petrelClaimFirstField(&seen, bit: 3) else { return }
                    sizeValue = try valueDecoder.decode(Int.self)
                case .cid:
                    guard _petrelClaimFirstField(&seen, bit: 4) else { return }
                    hasCid = true
                    cidValue = try valueDecoder.decode(String?.self)
                case .unknown:
                    break
                }
            }

            return try _finalizeBlob(
                hasType: hasType,
                typeValue: typeValue,
                refValue: refValue,
                mimeTypeValue: mimeTypeValue,
                sizeValue: sizeValue,
                hasCid: hasCid,
                cidValue: cidValue,
                fieldCount: fieldCount,
                codingPath: { structDecoder.codingPath }
            )
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> Blob {
        try decoder._decodeStructFast { _d, _c throws(CodingError.Decoding) in
            var hasType = false
            var typeValue: String?
            var refValue: ATProtoLink?
            var mimeTypeValue: String?
            var sizeValue: Int?
            var hasCid = false
            var cidValue: String?
            var fieldCount = 0
            var seen: UInt32 = 0

            // Speculative modern-blob wire order: $type, ref, mimeType, size
            if try _d._trySpecField("\"$type\":", into: &typeValue, cursor: &_c) {
                hasType = true
                seen |= 1 << 0
                fieldCount &+= 1
                if _d._tryMatchSpecKey("\"ref\":", cursor: _c) {
                    refValue = try ATProtoLink.decode(from: &_d)
                    seen |= 1 << 1
                    fieldCount &+= 1
                    _c.hasMore = try _d._advanceObjectField(&_c)
                    if try _d._trySpecField("\"mimeType\":", into: &mimeTypeValue, cursor: &_c) {
                        seen |= 1 << 2
                        fieldCount &+= 1
                        if try _d._trySpecField("\"size\":", into: &sizeValue, cursor: &_c) {
                            seen |= 1 << 3
                            fieldCount &+= 1
                        }
                    }
                }
            }

            while _c.hasMore {
                fieldCount &+= 1
                switch try _d._readFieldKey(_NewCodableFields.self) {
                case .dollarType:
                    if _petrelClaimFirstField(&seen, bit: 0) {
                        hasType = true
                        try _d._decodeField(into: &typeValue)
                    } else {
                        try _d._skipUnknownValue(&_c)
                    }
                case .ref:
                    if _petrelClaimFirstField(&seen, bit: 1) {
                        refValue = try ATProtoLink.decode(from: &_d)
                    } else {
                        try _d._skipUnknownValue(&_c)
                    }
                case .mimeType:
                    if _petrelClaimFirstField(&seen, bit: 2) {
                        try _d._decodeField(into: &mimeTypeValue)
                    } else {
                        try _d._skipUnknownValue(&_c)
                    }
                case .size:
                    if _petrelClaimFirstField(&seen, bit: 3) {
                        try _d._decodeField(into: &sizeValue)
                    } else {
                        try _d._skipUnknownValue(&_c)
                    }
                case .cid:
                    if _petrelClaimFirstField(&seen, bit: 4) {
                        hasCid = true
                        try _d._decodeOptionalField(into: &cidValue)
                    } else {
                        try _d._skipUnknownValue(&_c)
                    }
                case .unknown:
                    try _d._skipUnknownValue(&_c)
                }
                _c.hasMore = try _d._advanceObjectField(&_c)
            }

            return try _finalizeBlob(
                hasType: hasType,
                typeValue: typeValue,
                refValue: refValue,
                mimeTypeValue: mimeTypeValue,
                sizeValue: sizeValue,
                hasCid: hasCid,
                cidValue: cidValue,
                fieldCount: fieldCount,
                codingPath: { _d.codingPath }
            )
        }
    }

    @usableFromInline
    @inline(__always)
    static func _finalizeBlob(
        hasType: Bool,
        typeValue: String?,
        refValue: ATProtoLink?,
        mimeTypeValue: String?,
        sizeValue: Int?,
        hasCid: Bool,
        cidValue: String?,
        fieldCount: Int,
        codingPath: () -> CodingPath
    ) throws(CodingError.Decoding) -> Blob {
        if _slowPath(hasCid && !hasType) {
            _PetrelPureDecodeScope.markImpure()
            guard let cid = cidValue else {
                throw CodingError.dataCorrupted(at: codingPath(), debugDescription: "Legacy blob missing 'cid'")
            }
            guard let mimeType = mimeTypeValue else {
                throw CodingError.dataCorrupted(at: codingPath(), debugDescription: "Legacy blob missing 'mimeType'")
            }
            return Blob(type: "blob", ref: nil, mimeType: mimeType, size: -1, cid: cid)
        }

        guard let type = typeValue else {
            throw CodingError.dataCorrupted(at: codingPath(), debugDescription: "Blob missing '$type'")
        }
        guard type == "blob" else {
            throw CodingError.dataCorrupted(at: codingPath(), debugDescription: "A blob must have $type \"blob\"")
        }
        guard let ref = refValue else {
            throw CodingError.dataCorrupted(at: codingPath(), debugDescription: "Blob missing 'ref'")
        }
        guard let mimeType = mimeTypeValue else {
            throw CodingError.dataCorrupted(at: codingPath(), debugDescription: "Blob missing 'mimeType'")
        }
        guard !mimeType.isEmpty else {
            throw CodingError.dataCorrupted(at: codingPath(), debugDescription: "A blob's mimeType must not be empty")
        }
        guard let size = sizeValue else {
            throw CodingError.dataCorrupted(at: codingPath(), debugDescription: "Blob missing 'size'")
        }
        guard size >= 0 else {
            throw CodingError.dataCorrupted(at: codingPath(), debugDescription: "A blob's size must not be negative")
        }
        if cidValue != nil || fieldCount != 4 {
            _PetrelPureDecodeScope.markImpure()
        }
        return Blob(type: type, ref: ref, mimeType: mimeType, size: size, cid: cidValue)
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        if isLegacy, let cid {
            try encoder.encodeDictionary { d throws(CodingError.Encoding) in
                d._reserveCompactCapacity(96)
                try d._encodePreformatted("\"cid\":", value: cid)
                try d._encodePreformatted(",\"mimeType\":", value: mimeType)
            }
            return
        }
        guard size >= 0 else {
            throw CodingError.invalidEncodedValue(
                valueDescription: "A blob's size must not be negative",
                at: encoder.codingPath
            )
        }
        try encoder.encodeDictionary { d throws(CodingError.Encoding) in
            d._reserveCompactCapacity(160)
            try d._encodePreformatted("\"$type\":", value: type)
            if let ref {
                try d._encodePreformatted(",\"ref\":", value: ref)
            }
            try d._encodePreformatted(",\"mimeType\":", value: mimeType)
            try d._encodePreformatted(",\"size\":", value: size)
            if let cid {
                try d._encodePreformatted(",\"cid\":", value: cid)
            }
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Bytes: PetrelJSONCodable {
    @usableFromInline
    enum _NewCodableFields: JSONOptimizedCodingField, _JSONRawKeyDecodingField {
        case dollarBytes
        case unknown

        @_transparent
        @usableFromInline
        var staticString: StaticString {
            switch self {
            case .dollarBytes: "$bytes"
            // Invariant: `.unknown` comes only from decode-side key lookup; encoders never write it.
            case .unknown: fatalError()
            }
        }

        @usableFromInline
        static func _fieldRawBytes(_ _base: UnsafePointer<UInt8>, count _count: Int) throws(CodingError.Decoding) -> _NewCodableFields {
            #if _endian(little)
                if _count == 6, _NewCodableMacroSupport.loadPacked5to7(_base, count: 6) == 0x7365_7479_7479_6224 {
                    return .dollarBytes
                }
            #else
                if _count == 6, _NewCodableMacroSupport.rawBytesEqual(_base, "$bytes", count: 6) {
                    return .dollarBytes
                }
            #endif
            return .unknown
        }
    }

    @usableFromInline
    struct _BytesVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = Data

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> Data {
            guard let decoded = Bytes.decodeRFC4648Base64(buffer.span) else {
                throw CodingError.dataCorrupted(debugDescription: "String is not RFC 4648 base64")
            }
            return decoded
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> Data {
            guard let decoded = Bytes.decodeRFC4648Base64(string) else {
                throw CodingError.dataCorrupted(debugDescription: "String is not RFC 4648 base64")
            }
            return decoded
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Bytes {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var decodedData: Data?
            var seenDollarBytes = false
            var fieldCount = 0
            var _field: _NewCodableFields = .unknown
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                fieldCount &+= 1
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                switch _field {
                case .dollarBytes:
                    guard !seenDollarBytes else { return }
                    seenDollarBytes = true
                    decodedData = try valueDecoder.decodeString(_BytesVisitor())
                case .unknown:
                    break
                }
            }
            guard let decodedData else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Bytes missing '$bytes'")
            }
            if fieldCount != 1 {
                _PetrelPureDecodeScope.markImpure()
            }
            return Bytes(data: decodedData)
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> Bytes {
        try decoder._decodeStructFast { _d, _c throws(CodingError.Decoding) in
            if _d._tryMatchSpecKey("\"$bytes\":", cursor: _c) {
                let decodedData = try _d.decodeString(_BytesVisitor())
                _c.hasMore = try _d._advanceObjectField(&_c)
                if _fastPath(!_c.hasMore) {
                    return Bytes(data: decodedData)
                }
                // Extra keys or duplicate `$bytes` after first `$bytes`: skip and mark impure.
                _PetrelPureDecodeScope.markImpure()
                while _c.hasMore {
                    _ = try _d._readFieldKey(_NewCodableFields.self)
                    try _d._skipUnknownValue(&_c)
                    _c.hasMore = try _d._advanceObjectField(&_c)
                }
                return Bytes(data: decodedData)
            }

            var decodedData: Data?
            var seenDollarBytes = false
            var fieldCount = 0
            while _c.hasMore {
                fieldCount &+= 1
                switch try _d._readFieldKey(_NewCodableFields.self) {
                case .dollarBytes:
                    if !seenDollarBytes {
                        seenDollarBytes = true
                        decodedData = try _d.decodeString(_BytesVisitor())
                    } else {
                        try _d._skipUnknownValue(&_c)
                    }
                case .unknown:
                    try _d._skipUnknownValue(&_c)
                }
                _c.hasMore = try _d._advanceObjectField(&_c)
            }
            guard let decodedData else {
                throw CodingError.dataCorrupted(at: _d.codingPath, debugDescription: "Bytes missing '$bytes'")
            }
            if fieldCount != 1 {
                _PetrelPureDecodeScope.markImpure()
            }
            return Bytes(data: decodedData)
        }
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        var base64String = data.base64EncodedString()
        while base64String.utf8.last == 0x3D {
            base64String.removeLast()
        }
        try encoder.encodeDictionary { d throws(CodingError.Encoding) in
            d._reserveCompactCapacity(base64String.utf8.count &+ 16)
            try d._encodePreformatted("\"$bytes\":", value: base64String)
        }
    }
}

// MARK: - ATProtoNullable

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtoNullable: PetrelJSONDecodable, JSONDecodable where Wrapped: JSONDecodable {
    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtoNullable<Wrapped> {
        if try decoder.decodeNil() {
            return .null
        }
        return try .value(decoder.decode(Wrapped.self))
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtoNullable: PetrelJSONEncodable, JSONEncodable where Wrapped: JSONEncodable {
    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        switch self {
        case .null:
            try encoder.encodeNil()
        case let .value(wrapped):
            try wrapped.encode(to: &encoder)
        }
    }
}

// MARK: - DIDDocument, Service, VerificationMethod

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Service: PetrelJSONCodable {
    @usableFromInline
    enum _NewCodableFields: JSONOptimizedCodingField {
        case id, type, serviceEndpoint, unknown

        @_transparent
        @usableFromInline
        var staticString: StaticString {
            switch self {
            case .id: "id"
            case .type: "type"
            case .serviceEndpoint: "serviceEndpoint"
            // Invariant: `.unknown` comes only from decode-side key lookup; encoders never write it.
            case .unknown: fatalError()
            }
        }

        @inlinable
        static func field(for key: UTF8Span) throws(CodingError.Decoding) -> _NewCodableFields {
            switch UTF8SpanComparator(key) {
            case "id": .id
            case "type": .type
            case "serviceEndpoint": .serviceEndpoint
            default: .unknown
            }
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Service {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var id: String?
            var type: String?
            var serviceEndpoint: String?
            var seen: UInt32 = 0
            var _field: _NewCodableFields = .unknown
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                switch _field {
                case .id:
                    guard _petrelClaimFirstField(&seen, bit: 0) else { return }
                    id = try valueDecoder.decode(String.self)
                case .type:
                    guard _petrelClaimFirstField(&seen, bit: 1) else { return }
                    type = try valueDecoder.decode(String.self)
                case .serviceEndpoint:
                    guard _petrelClaimFirstField(&seen, bit: 2) else { return }
                    serviceEndpoint = try valueDecoder.decode(String.self)
                case .unknown:
                    break
                }
            }
            guard let id else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Service missing 'id'")
            }
            guard let type else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Service missing 'type'")
            }
            guard let serviceEndpoint else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Service missing 'serviceEndpoint'")
            }
            return Service(id: id, type: type, serviceEndpoint: serviceEndpoint)
        }
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeDictionary { d throws(CodingError.Encoding) in
            d._reserveCompactCapacity(96)
            try d._encodePreformatted("\"id\":", value: id)
            try d._encodePreformatted(",\"type\":", value: type)
            try d._encodePreformatted(",\"serviceEndpoint\":", value: serviceEndpoint)
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension VerificationMethod: PetrelJSONCodable {
    @usableFromInline
    enum _NewCodableFields: JSONOptimizedCodingField {
        case id, type, controller, publicKeyMultibase, unknown

        @_transparent
        @usableFromInline
        var staticString: StaticString {
            switch self {
            case .id: "id"
            case .type: "type"
            case .controller: "controller"
            case .publicKeyMultibase: "publicKeyMultibase"
            // Invariant: `.unknown` comes only from decode-side key lookup; encoders never write it.
            case .unknown: fatalError()
            }
        }

        @inlinable
        static func field(for key: UTF8Span) throws(CodingError.Decoding) -> _NewCodableFields {
            switch UTF8SpanComparator(key) {
            case "id": .id
            case "type": .type
            case "controller": .controller
            case "publicKeyMultibase": .publicKeyMultibase
            default: .unknown
            }
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> VerificationMethod {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var id: String?
            var type: String?
            var controller: String?
            var publicKeyMultibase: String?
            var seen: UInt32 = 0
            var _field: _NewCodableFields = .unknown
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                switch _field {
                case .id:
                    guard _petrelClaimFirstField(&seen, bit: 0) else { return }
                    id = try valueDecoder.decode(String.self)
                case .type:
                    guard _petrelClaimFirstField(&seen, bit: 1) else { return }
                    type = try valueDecoder.decode(String.self)
                case .controller:
                    guard _petrelClaimFirstField(&seen, bit: 2) else { return }
                    controller = try valueDecoder.decode(String.self)
                case .publicKeyMultibase:
                    guard _petrelClaimFirstField(&seen, bit: 3) else { return }
                    publicKeyMultibase = try valueDecoder.decode(String?.self)
                case .unknown:
                    break
                }
            }
            guard let id else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "VerificationMethod missing 'id'")
            }
            guard let type else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "VerificationMethod missing 'type'")
            }
            guard let controller else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "VerificationMethod missing 'controller'")
            }
            return VerificationMethod(id: id, type: type, controller: controller, publicKeyMultibase: publicKeyMultibase ?? "")
        }
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeDictionary { d throws(CodingError.Encoding) in
            d._reserveCompactCapacity(160)
            try d._encodePreformatted("\"id\":", value: id)
            try d._encodePreformatted(",\"type\":", value: type)
            try d._encodePreformatted(",\"controller\":", value: controller)
            try d._encodePreformatted(",\"publicKeyMultibase\":", value: publicKeyMultibase)
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension DIDDocument: PetrelJSONCodable {
    private enum _NewCodableFields: UInt32, JSONOptimizedCodingField {
        case context = 0, id, alsoKnownAs, verificationMethod, service, unknown

        @_transparent
        var staticString: StaticString {
            switch self {
            case .context: "@context"
            case .id: "id"
            case .alsoKnownAs: "alsoKnownAs"
            case .verificationMethod: "verificationMethod"
            case .service: "service"
            // Invariant: `.unknown` comes only from decode-side key lookup; encoders never write it.
            case .unknown: fatalError()
            }
        }

        static func field(for key: UTF8Span) throws(CodingError.Decoding) -> _NewCodableFields {
            switch UTF8SpanComparator(key) {
            case "@context": .context
            case "id": .id
            case "alsoKnownAs": .alsoKnownAs
            case "verificationMethod": .verificationMethod
            case "service": .service
            default: .unknown
            }
        }
    }

    private enum _ServiceSlot: JSONDecodable {
        case readable(Service)
        case unreadable(id: String, type: String?)

        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> _ServiceSlot {
            if case let .success(service) = decoder.tryDecode({ d throws(CodingError.Decoding) in
                try d.decode(Service.self)
            }) {
                return .readable(service)
            }
            return try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
                var id: String?
                var type: String?
                var seen: UInt32 = 0
                var _field: Service._NewCodableFields = .unknown
                try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                    _field = try fieldDecoder.decode(Service._NewCodableFields.self)
                } andValue: { valueDecoder throws(CodingError.Decoding) in
                    switch _field {
                    case .id:
                        guard _petrelClaimFirstField(&seen, bit: 0) else { return }
                        id = try valueDecoder.decode(String.self)
                    case .type:
                        guard _petrelClaimFirstField(&seen, bit: 1) else { return }
                        if case let .success(t) = valueDecoder.tryDecode({ d throws(CodingError.Decoding) in
                            try d.decode(String.self)
                        }) {
                            type = t
                        }
                    case .serviceEndpoint, .unknown:
                        break
                    }
                }
                guard let id else {
                    throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Service slot missing 'id'")
                }
                return .unreadable(id: id, type: type)
            }
        }
    }

    private static func decodeTolerantArray<Element: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: Element.Type,
        from decoder: inout D
    ) -> [Element] {
        switch decoder.tryDecode({ d throws(CodingError.Decoding) -> [Element] in
            var result: [Element] = []
            try d.decodeArray { arrayDecoder throws(CodingError.Decoding) in
                try arrayDecoder.decodeEachElement { elemDecoder throws(CodingError.Decoding) in
                    if case let .success(elem) = elemDecoder.tryDecode({ inner throws(CodingError.Decoding) in
                        try inner.decode(type)
                    }) {
                        result.append(elem)
                    } else {
                        _ = try elemDecoder.decodeJSONPrimitive()
                    }
                }
            }
            return result
        }) {
        case let .success(arr):
            return arr
        case .failure:
            return []
        }
    }

    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> DIDDocument {
        _PetrelPureDecodeScope.markImpure()
        return try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var context: [String] = []
            var id: String?
            var alsoKnownAs: [String] = []
            var verificationMethod: [VerificationMethod] = []
            var serviceSlots: [_ServiceSlot] = []
            var seen: UInt32 = 0
            var _field: _NewCodableFields = .unknown

            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                guard _field != .unknown, _petrelClaimFirstField(&seen, bit: _field.rawValue) else {
                    return
                }
                switch _field {
                case .context:
                    if case let .success(single) = valueDecoder.tryDecode({ d throws(CodingError.Decoding) in
                        try d.decode(String.self)
                    }) {
                        context = [single]
                    } else {
                        context = Self.decodeTolerantArray(String.self, from: &valueDecoder)
                    }
                case .id:
                    id = try valueDecoder.decode(String.self)
                case .alsoKnownAs:
                    alsoKnownAs = Self.decodeTolerantArray(String.self, from: &valueDecoder)
                case .verificationMethod:
                    verificationMethod = Self.decodeTolerantArray(VerificationMethod.self, from: &valueDecoder)
                case .service:
                    serviceSlots = Self.decodeTolerantArray(_ServiceSlot.self, from: &valueDecoder)
                case .unknown:
                    break
                }
            }

            guard let id else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "DIDDocument missing 'id'")
            }

            var readable: [Service] = []
            var unreadable: [UnreadableService] = []
            for (position, slot) in serviceSlots.enumerated() {
                switch slot {
                case let .readable(svc):
                    readable.append(svc)
                case let .unreadable(slotId, slotType):
                    unreadable.append(UnreadableService(position: position, id: slotId, type: slotType))
                }
            }

            return DIDDocument(
                context: context,
                id: id,
                alsoKnownAs: alsoKnownAs,
                verificationMethod: verificationMethod,
                service: readable,
                unreadableServices: unreadable
            )
        }
    }

    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeDictionary { d throws(CodingError.Encoding) in
            try d.encode(field: _NewCodableFields.context, value: context)
            try d.encode(field: _NewCodableFields.id, value: id)
            try d.encode(field: _NewCodableFields.alsoKnownAs, value: alsoKnownAs)
            try d.encode(field: _NewCodableFields.verificationMethod, value: verificationMethod)
            try d.encode(field: _NewCodableFields.service, value: service)
        }
    }
}

// MARK: - JSONValue (ATProtoErrorResponse uses @PetrelWireCodable)

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension JSONValue: PetrelJSONCodable {
    private struct _Visitor: JSONDecodingVisitor {
        typealias DecodedValue = Any

        var prefersArbitraryPrecisionNumbers: Bool {
            false
        }

        func visitNone() throws(CodingError.Decoding) -> Any {
            NSNull()
        }

        func visit(_ bool: Bool) throws(CodingError.Decoding) -> Any {
            bool
        }

        func visit(_ int: Int) throws(CodingError.Decoding) -> Any {
            int
        }

        func visit(_ int: Int64) throws(CodingError.Decoding) -> Any {
            Int(int)
        }

        func visit(_ int: UInt64) throws(CodingError.Decoding) -> Any {
            Double(int)
        }

        func visit(_ double: Double) throws(CodingError.Decoding) -> Any {
            double
        }

        func visitArbitraryPrecisionNumber(_ span: UTF8Span) throws(CodingError.Decoding) -> Any {
            let bytes = span.span
            if !bytes.isEmpty {
                var isPlainInt = true
                var idx = 0
                let negative = bytes[0] == 0x2D
                if negative { idx = 1 }
                if idx < bytes.count {
                    var acc: UInt64 = 0
                    while idx < bytes.count {
                        let b = bytes[idx]
                        guard b >= 0x30 && b <= 0x39 else {
                            isPlainInt = false
                            break
                        }
                        let (mul, mOv) = acc.multipliedReportingOverflow(by: 10)
                        let (add, aOv) = mul.addingReportingOverflow(UInt64(b - 0x30))
                        if mOv || aOv {
                            isPlainInt = false
                            break
                        }
                        acc = add
                        idx += 1
                    }
                    if isPlainInt {
                        if negative {
                            if acc <= UInt64(Int64.max) { return Int(-Int64(acc)) }
                            if acc == UInt64(Int64.max) &+ 1 { return Int(Int64.min) }
                        } else if acc <= UInt64(Int64.max) {
                            return Int(acc)
                        }
                    }
                }
            }
            let s = String(copying: span)
            if let i = Int(s) { return i }
            if let d = Double(s) { return d }
            throw CodingError.dataCorrupted(debugDescription: "Invalid JSON number: \(s)")
        }

        func visitArbitraryPrecisionNumber(_ string: String) throws(CodingError.Decoding) -> Any {
            if let i = Int(string) { return i }
            if let d = Double(string) { return d }
            throw CodingError.dataCorrupted(debugDescription: "Invalid JSON number: \(string)")
        }

        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> Any {
            String(copying: buffer)
        }

        func visit(decoder: inout some JSONArrayDecoder & ~Escapable) throws(CodingError.Decoding) -> Any {
            var arr: [Any] = []
            try decoder.decodeEachElement { elem throws(CodingError.Decoding) in
                try arr.append(elem.decodeAny(_Visitor()))
            }
            return arr
        }

        func visit(decoder: inout some JSONDictionaryDecoder & ~Escapable) throws(CodingError.Decoding) -> Any {
            var dict: [String: Any] = [:]
            try decoder.decodeEachKeyAndValue { key, val throws(CodingError.Decoding) in
                try ATProtoData._insertFirstWins(val.decodeAny(_Visitor()), forKey: key, into: &dict)
            }
            return dict
        }
    }

    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> JSONValue {
        try JSONValue(decoder.decodeAny(_Visitor()))
    }

    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        switch value {
        case is NSNull:
            try encoder.encodeNil()
        case let bool as Bool:
            try encoder.encode(bool)
        case let int as Int:
            try encoder.encode(int)
        case let double as Double:
            try encoder.encode(double)
        case let string as String:
            try encoder.encodeString(string)
        case let array as [Any]:
            try encoder.encodeArray { arr throws(CodingError.Encoding) in
                for elem in array {
                    try arr.encode(JSONValue(elem))
                }
            }
        case let dict as [String: Any]:
            try encoder.encodeDictionary { d throws(CodingError.Encoding) in
                for (k, v) in dict {
                    try d.encode(key: k, value: JSONValue(v))
                }
            }
        default:
            throw CodingError.invalidEncodedValue(valueDescription: "Invalid JSON value", at: encoder.codingPath)
        }
    }
}

// MARK: - Auth & Session Models

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension TokenType: PetrelJSONCodable {
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> TokenType {
        let s = try decoder.decode(String.self)
        guard let v = TokenType(rawValue: s) else {
            throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "Invalid TokenType: \(s)")
        }
        return v
    }

    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(rawValue)
    }
}

// XRPCErrorBody, OAuthErrorResponse, and PARResponse synthesize their NewCodable
// conformances via `@PetrelWireCodable`.

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension TokenResponse: PetrelJSONDecodable {
    enum _Fields: UInt32, JSONOptimizedCodingField {
        case accessToken = 0
        case tokenType
        case expiresIn
        case refreshToken
        case scope
        case sub
        case dpopJkt
        case unknown

        @_transparent
        var staticString: StaticString {
            switch self {
            case .accessToken: "access_token"
            case .tokenType: "token_type"
            case .expiresIn: "expires_in"
            case .refreshToken: "refresh_token"
            case .scope: "scope"
            case .sub: "sub"
            case .dpopJkt: "dpop_jkt"
            // Invariant: `.unknown` comes only from decode-side key lookup; encoders never write it.
            case .unknown: fatalError()
            }
        }

        static func field(for key: UTF8Span) throws(CodingError.Decoding) -> _Fields {
            switch UTF8SpanComparator(key) {
            case "access_token": .accessToken
            case "token_type": .tokenType
            case "expires_in": .expiresIn
            case "refresh_token": .refreshToken
            case "scope": .scope
            case "sub": .sub
            case "dpop_jkt": .dpopJkt
            default: .unknown
            }
        }
    }

    static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> TokenResponse {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var accessTokenVal: String?
            var tokenTypeVal: String?
            var expiresInVal: Int?
            var refreshTokenVal: String?
            var scopeVal: String?
            var subVal: String?
            var dpopJktVal: String?
            var seen: UInt32 = 0
            var _field: _Fields = .unknown
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_Fields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                guard _field != .unknown, _petrelClaimFirstField(&seen, bit: _field.rawValue) else {
                    return
                }
                switch _field {
                case .accessToken:
                    accessTokenVal = try valueDecoder.decode(String.self)
                case .tokenType:
                    tokenTypeVal = try valueDecoder.decode(String.self)
                case .expiresIn:
                    expiresInVal = try valueDecoder.decode(Int?.self)
                case .refreshToken:
                    refreshTokenVal = try valueDecoder.decode(String?.self)
                case .scope:
                    scopeVal = try valueDecoder.decode(String.self)
                case .sub:
                    subVal = try valueDecoder.decode(String?.self)
                case .dpopJkt:
                    dpopJktVal = try valueDecoder.decode(String?.self)
                case .unknown:
                    break
                }
            }
            guard let accessTokenVal else {
                throw CodingError.keyNotFound("access_token", at: structDecoder.codingPath)
            }
            guard let tokenTypeVal else {
                throw CodingError.keyNotFound("token_type", at: structDecoder.codingPath)
            }
            guard let scopeVal else {
                throw CodingError.keyNotFound("scope", at: structDecoder.codingPath)
            }
            let result = TokenResponse(
                accessToken: accessTokenVal,
                tokenType: tokenTypeVal,
                expiresIn: expiresInVal,
                refreshToken: refreshTokenVal,
                scope: scopeVal,
                sub: subVal,
                dpopJkt: dpopJktVal
            )
            guard result.grantedScopes.contains("atproto") else {
                throw CodingError.dataCorrupted(
                    at: structDecoder.codingPath,
                    debugDescription: "OAuth token response scope must contain atproto"
                )
            }
            return result
        }
    }
}

// ProtectedResourceMetadata and AuthorizationServerMetadata synthesize their NewCodable
// conformances via `@PetrelWireCodable(keyStrategy: .snakeCase)`.

// MARK: - Generated Lexicon Object & Union CBOR Protocols

/// DAG-CBOR counterpart of `_LexiconObjectNewCodable` adopted by generated Lexicon
/// object, record, input, and output structs.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol _LexiconObjectCBORCodable: PetrelCBORCodable {
    static func _decodeDAGCBOR(
        from decoder: inout CBORParserDecoder,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self

    static func _decodeDAGCBOR<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self

    func _encodeDAGCBOR(
        to encoder: inout CBORDirectEncoder,
        withTypeTag typeTag: String?
    ) throws(CodingError.Encoding)
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@inline(never)
@_optimize(size)
private func _petrelBridgeCBORPrimitiveToConcrete<R: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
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
private struct _LexiconConcreteCBORDispatchAdapter<T: _LexiconObjectCBORCodable>: CBORDecodable {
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
private struct _ConcreteCBORValueDispatchAdapter<U: CBORDecodable>: CBORDecodable {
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
        return try decoder.decode(_LexiconConcreteCBORDispatchAdapter<Self>.self).value
    }

    @inline(never)
    @_optimize(size)
    static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Self {
        try _decodeDAGCBOR(from: &decoder, hidingTypeTag: false)
    }

    @inlinable
    @inline(__always)
    static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> Self {
        try _decodeDAGCBOR(from: &decoder, hidingTypeTag: false)
    }

    @inlinable
    func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try _encodeDAGCBOR(to: &encoder, withTypeTag: nil)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@usableFromInline
struct _LexiconUnionMemberCBORAdapter<T: _LexiconObjectCBORCodable>: CBORDecodable {
    @usableFromInline
    let value: T

    @inlinable
    @inline(__always)
    init(_ value: T) {
        self.value = value
    }

    @inlinable
    @inline(__always)
    static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> Self {
        try Self(T._decodeDAGCBOR(from: &decoder, hidingTypeTag: true))
    }

    @usableFromInline
    @inline(never)
    @_optimize(size)
    static func decode<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> Self {
        try _petrelBridgeCBORPrimitiveToConcrete(Self.self, from: &decoder)
    }
}

/// Static overload-resolved union member helpers for DAG-CBOR.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconUnionCBORCoding {
    /// Generic `CBORDecoderProtocol` bridge for generated unions, enums, and subscription `Message`s
    /// that only emit a concrete `decode(from: inout CBORParserDecoder)`.
    @inline(never)
    @_optimize(size)
    public static func decodeFromGeneric<U: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: U.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> U {
        try decoder.decode(_ConcreteCBORValueDispatchAdapter<U>.self).value
    }

    @inlinable
    @inline(__always)
    public static func decodeMember<T: _LexiconObjectCBORCodable>(
        _ type: T.Type,
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> T {
        try type._decodeDAGCBOR(from: &decoder, hidingTypeTag: true)
    }

    @inlinable
    @inline(__always)
    public static func decodeMember<T: _LexiconObjectCBORCodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> T {
        try decoder.decode(_LexiconUnionMemberCBORAdapter<T>.self).value
    }

    @inlinable
    public static func decodeMember<T: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> T {
        _PetrelPureDecodeScope.markImpure()
        return try decoder.decode(type)
    }

    @inlinable
    @inline(__always)
    public static func encodeMember<T: _LexiconObjectCBORCodable>(
        _ value: T,
        typeTag: String,
        to encoder: inout CBORDirectEncoder
    ) throws(CodingError.Encoding) {
        try value._encodeDAGCBOR(to: &encoder, withTypeTag: typeTag)
    }

    @inlinable
    public static func encodeMember<T: CBOREncodable>(
        _ value: T,
        typeTag: String,
        to encoder: inout CBORDirectEncoder
    ) throws(CodingError.Encoding) {
        let bytes = try NewCBOREncoder(options: .dagCBORRepositoryBlock).encode(value)
        let primitive: CBORPrimitive
        do {
            primitive = try NewCBORDecoder(options: .dagCBOR).decode(CBORPrimitive.self, from: bytes.bytes)
        } catch {
            throw _LexiconUnionNewCoding._memberEncodingError(
                typeTag: typeTag,
                reason: "its encoded CBOR could not be re-read (\(error))",
                at: encoder.codingPath
            )
        }
        guard case var .map(pairs) = primitive else {
            throw _LexiconUnionNewCoding._memberEncodingError(
                typeTag: typeTag,
                reason: "it did not encode to a CBOR map",
                at: encoder.codingPath
            )
        }
        pairs.removeAll {
            if case .textString("$type") = $0.key { return true }
            return false
        }
        pairs.append((key: .textString("$type"), value: .textString(typeTag)))
        pairs.sort { lhs, rhs in
            guard case let .textString(lk) = lhs.key, case let .textString(rk) = rhs.key else {
                return false
            }
            return DAGCBOR.canonicalKeyPrecedes(lk, rk)
        }
        try CBORPrimitive.map(pairs).encode(to: &encoder)
    }
}

/// Helper for Lexicon `strict_decode` reference properties under DAG-CBOR.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconStrictRefCBORCoding {
    @inline(never)
    @_optimize(size)
    public static func decodeStrictReference<T: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D,
        allowedKeys: Set<String>,
        expectedTypeIdentifier: String
    ) throws(CodingError.Decoding) -> T {
        let primitive = try decoder.decodeCBORPrimitive()
        guard case let .map(pairs) = primitive else {
            throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "Strict reference must be a CBOR map")
        }
        var unknownKeys: [String] = []
        var firstTypeValue: CBORPrimitive?
        for (k, v) in pairs {
            guard case let .textString(keyStr) = k else {
                throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "Strict reference map key must be a text string")
            }
            if keyStr == "$type" {
                if firstTypeValue == nil {
                    firstTypeValue = v
                }
            } else if !allowedKeys.contains(keyStr) {
                unknownKeys.append(keyStr)
            }
        }
        guard unknownKeys.isEmpty else {
            throw CodingError.dataCorrupted(
                at: decoder.codingPath,
                debugDescription: "Strict reference contains unknown keys: \(unknownKeys.sorted())"
            )
        }
        if let typeVal = firstTypeValue {
            guard case let .textString(actualType) = typeVal else {
                throw CodingError.dataCorrupted(
                    at: decoder.codingPath,
                    debugDescription: "Strict reference $type must be a string"
                )
            }
            guard actualType == expectedTypeIdentifier else {
                throw CodingError.dataCorrupted(
                    at: decoder.codingPath,
                    debugDescription: "Strict reference discriminator mismatch"
                )
            }
        }
        let bytes: GrowableEncodingBytes
        do {
            bytes = try NewCBOREncoder(options: .rfc8949).encode(primitive)
        } catch {
            throw CodingError.dataCorrupted(
                at: decoder.codingPath,
                debugDescription: "Failed to encode strict reference CBORPrimitive: \(error)"
            )
        }
        return try NewCBORDecoder(options: .rfc8949).decode(type, from: bytes.bytes)
    }
}

// MARK: - ATProto Leaf Type CBOR Conformances

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtocolURI: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtocolURI {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> ATProtocolURI {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(uriString())
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension SpaceRef: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> SpaceRef {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> SpaceRef {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(uriString())
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension URI: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> URI {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> URI {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        let checked: String
        do {
            checked = try checkedString()
        } catch {
            throw _petrelLeafEncodeError(error, at: encoder.codingPath)
        }
        try encoder.encodeString(checked)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension CIDString: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> CIDString {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> CIDString {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(string)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtocolDate: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtocolDate {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> ATProtocolDate {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        let encoded = try _encodeATProtocolDate { span throws(CodingError.Encoding) in
            try encoder.encodeString(span)
        }
        if !encoded {
            throw _unrepresentableDateError(at: encoder.codingPath)
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension DID: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> DID {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> DID {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(didString())
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Handle: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Handle {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> Handle {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(wireValue)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATIdentifier: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATIdentifier {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> ATIdentifier {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(wireValue)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension NSID: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> NSID {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> NSID {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(nsidString())
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension RecordKey: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> RecordKey {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> RecordKey {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(value)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension TID: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> TID {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> TID {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(description)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension LanguageCodeContainer: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> LanguageCodeContainer {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> LanguageCodeContainer {
        try decoder.decodeString(_NewCodableVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        let checked: String
        do {
            checked = try checkedLanguageTag()
        } catch {
            throw _petrelLeafEncodeError(error, at: encoder.codingPath)
        }
        try encoder.encodeString(checked)
    }
}

// MARK: - Blob, Bytes, ATProtoNullable CBOR Conformances

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Blob: PetrelCBORCodable {
    @inlinable
    @_optimize(size)
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Blob {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var hasType = false
            var typeValue: String?
            var refValue: ATProtoLink?
            var mimeTypeValue: String?
            var sizeValue: Int?
            var hasCid = false
            var cidValue: String?
            var fieldCount = 0
            var seen: UInt32 = 0
            var _field: _NewCodableFields = .unknown

            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                fieldCount += 1
                switch _field {
                case .dollarType:
                    guard _petrelClaimFirstField(&seen, bit: 0) else { return }
                    hasType = true
                    typeValue = try valueDecoder.decode(String.self)
                case .ref:
                    guard _petrelClaimFirstField(&seen, bit: 1) else { return }
                    refValue = try valueDecoder.decode(ATProtoLink.self)
                case .mimeType:
                    guard _petrelClaimFirstField(&seen, bit: 2) else { return }
                    mimeTypeValue = try valueDecoder.decode(String.self)
                case .size:
                    guard _petrelClaimFirstField(&seen, bit: 3) else { return }
                    sizeValue = try valueDecoder.decode(Int.self)
                case .cid:
                    guard _petrelClaimFirstField(&seen, bit: 4) else { return }
                    hasCid = true
                    cidValue = try valueDecoder.decode(String?.self)
                case .unknown:
                    break
                }
            }

            return try _finalizeBlob(
                hasType: hasType,
                typeValue: typeValue,
                refValue: refValue,
                mimeTypeValue: mimeTypeValue,
                sizeValue: sizeValue,
                hasCid: hasCid,
                cidValue: cidValue,
                fieldCount: fieldCount,
                codingPath: { structDecoder.codingPath }
            )
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> Blob {
        try decoder._decodeStructFast { _d, _c throws(CodingError.Decoding) in
            var hasType = false
            var typeValue: String?
            var refValue: ATProtoLink?
            var mimeTypeValue: String?
            var sizeValue: Int?
            var hasCid = false
            var cidValue: String?
            var fieldCount = 0
            var seen: UInt32 = 0

            // Speculative canonical DAG-CBOR modern-blob order: ref (3), size (4), $type (5), mimeType (8)
            if _d._tryMatchCanonicalCBORKey("ref", cursor: &_c) {
                refValue = try ATProtoLink.decode(from: &_d)
                seen |= 1 << 1
                fieldCount &+= 1
                _c.hasMore = try _d._advanceObjectField(&_c)
                if _d._tryMatchCanonicalCBORKey("size", cursor: &_c) {
                    sizeValue = try Int.decode(from: &_d)
                    seen |= 1 << 3
                    fieldCount &+= 1
                    _c.hasMore = try _d._advanceObjectField(&_c)
                    if _d._tryMatchCanonicalCBORKey("$type", cursor: &_c) {
                        typeValue = try String.decode(from: &_d)
                        hasType = true
                        seen |= 1 << 0
                        fieldCount &+= 1
                        _c.hasMore = try _d._advanceObjectField(&_c)
                        if _d._tryMatchCanonicalCBORKey("mimeType", cursor: &_c) {
                            mimeTypeValue = try String.decode(from: &_d)
                            seen |= 1 << 2
                            fieldCount &+= 1
                            _c.hasMore = try _d._advanceObjectField(&_c)
                        }
                    }
                }
            }

            while _c.hasMore {
                fieldCount &+= 1
                switch try _d._readFieldKey(_NewCodableFields.self, cursor: &_c) {
                case .dollarType:
                    if _petrelClaimFirstField(&seen, bit: 0) {
                        hasType = true
                        try _d._decodeField(into: &typeValue)
                    } else {
                        try _d._skipUnknownValue(&_c)
                    }
                case .ref:
                    if _petrelClaimFirstField(&seen, bit: 1) {
                        refValue = try ATProtoLink.decode(from: &_d)
                    } else {
                        try _d._skipUnknownValue(&_c)
                    }
                case .mimeType:
                    if _petrelClaimFirstField(&seen, bit: 2) {
                        try _d._decodeField(into: &mimeTypeValue)
                    } else {
                        try _d._skipUnknownValue(&_c)
                    }
                case .size:
                    if _petrelClaimFirstField(&seen, bit: 3) {
                        try _d._decodeField(into: &sizeValue)
                    } else {
                        try _d._skipUnknownValue(&_c)
                    }
                case .cid:
                    if _petrelClaimFirstField(&seen, bit: 4) {
                        hasCid = true
                        try _d._decodeOptionalField(into: &cidValue)
                    } else {
                        try _d._skipUnknownValue(&_c)
                    }
                case .unknown:
                    try _d._skipUnknownValue(&_c)
                }
                _c.hasMore = try _d._advanceObjectField(&_c)
            }

            return try _finalizeBlob(
                hasType: hasType,
                typeValue: typeValue,
                refValue: refValue,
                mimeTypeValue: mimeTypeValue,
                sizeValue: sizeValue,
                hasCid: hasCid,
                cidValue: cidValue,
                fieldCount: fieldCount,
                codingPath: { _d.codingPath }
            )
        }
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        if isLegacy, let cid {
            try encoder.encodeStructFields(count: 2) { d throws(CodingError.Encoding) in
                try d.encode(field: _NewCodableFields.cid, value: cid)
                try d.encode(field: _NewCodableFields.mimeType, value: mimeType)
            }
            return
        }
        guard size >= 0 else {
            throw CodingError.invalidEncodedValue(
                valueDescription: "A blob's size must not be negative",
                at: encoder.codingPath
            )
        }
        let fieldCount = 3 + (cid != nil ? 1 : 0) + (ref != nil ? 1 : 0)
        // Canonical DAG-CBOR key order: cid (3) < ref (3) < size (4) < $type (5) < mimeType (8)
        try encoder.encodeStructFields(count: fieldCount) { d throws(CodingError.Encoding) in
            if let cid {
                try d.encode(field: _NewCodableFields.cid, value: cid)
            }
            if let ref {
                try d.encode(field: _NewCodableFields.ref, value: ref)
            }
            try d.encode(field: _NewCodableFields.size, value: size)
            try d.encode(field: _NewCodableFields.dollarType, value: type)
            try d.encode(field: _NewCodableFields.mimeType, value: mimeType)
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Bytes: PetrelCBORCodable {
    @usableFromInline
    struct _CBORBytesVisitor: DecodingBytesVisitor {
        @usableFromInline typealias DecodedValue = Bytes

        @inlinable init() {}

        @inlinable
        func visitBytes(_ span: RawSpan) throws(CodingError.Decoding) -> Bytes {
            Bytes(data: span.withUnsafeBytes { Data($0) })
        }

        @inlinable
        func visitBytes(_ bytes: [UInt8]) throws(CodingError.Decoding) -> Bytes {
            Bytes(data: Data(bytes))
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Bytes {
        try decoder.decodeBytes(visitor: _CBORBytesVisitor())
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> Bytes {
        try decoder.decodeBytes(visitor: _CBORBytesVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeBytes(data.bytes)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtoNullable: PetrelCBORDecodable, CBORDecodable where Wrapped: CBORDecodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtoNullable<Wrapped> {
        if try decoder.decodeNil() {
            return .null
        }
        return try .value(decoder.decode(Wrapped.self))
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> ATProtoNullable<Wrapped> {
        if try decoder.decodeNil() {
            return .null
        }
        return try .value(decoder.decode(Wrapped.self))
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtoNullable: PetrelCBOREncodable, CBOREncodable where Wrapped: CBOREncodable {
    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        switch self {
        case .null:
            try encoder.encodeNil()
        case let .value(wrapped):
            try wrapped.encode(to: &encoder)
        }
    }
}

// MARK: - DIDDocument, Service, VerificationMethod, JSONValue, TokenType (CBOR)

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Service: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Service {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var id: String?
            var type: String?
            var serviceEndpoint: String?
            var seen: UInt32 = 0
            var _field: _NewCodableFields = .unknown
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                switch _field {
                case .id:
                    guard _petrelClaimFirstField(&seen, bit: 0) else { return }
                    id = try valueDecoder.decode(String.self)
                case .type:
                    guard _petrelClaimFirstField(&seen, bit: 1) else { return }
                    type = try valueDecoder.decode(String.self)
                case .serviceEndpoint:
                    guard _petrelClaimFirstField(&seen, bit: 2) else { return }
                    serviceEndpoint = try valueDecoder.decode(String.self)
                case .unknown:
                    break
                }
            }
            guard let id else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Service missing 'id'")
            }
            guard let type else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Service missing 'type'")
            }
            guard let serviceEndpoint else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Service missing 'serviceEndpoint'")
            }
            return Service(id: id, type: type, serviceEndpoint: serviceEndpoint)
        }
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try encoder._beginCanonicalMap(count: 3, estimatedCapacity: 96)
        encoder._appendPreformattedCBOR("\u{62}id")
        try encoder.encodeString(id)
        encoder._appendPreformattedCBOR("\u{64}type")
        try encoder.encodeString(type)
        encoder._appendPreformattedCBOR("\u{6f}serviceEndpoint")
        try encoder.encodeString(serviceEndpoint)
        encoder._endCanonicalMap()
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension VerificationMethod: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> VerificationMethod {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var id: String?
            var type: String?
            var controller: String?
            var publicKeyMultibase: String?
            var seen: UInt32 = 0
            var _field: _NewCodableFields = .unknown
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                switch _field {
                case .id:
                    guard _petrelClaimFirstField(&seen, bit: 0) else { return }
                    id = try valueDecoder.decode(String.self)
                case .type:
                    guard _petrelClaimFirstField(&seen, bit: 1) else { return }
                    type = try valueDecoder.decode(String.self)
                case .controller:
                    guard _petrelClaimFirstField(&seen, bit: 2) else { return }
                    controller = try valueDecoder.decode(String.self)
                case .publicKeyMultibase:
                    guard _petrelClaimFirstField(&seen, bit: 3) else { return }
                    publicKeyMultibase = try valueDecoder.decode(String?.self)
                case .unknown:
                    break
                }
            }
            guard let id else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "VerificationMethod missing 'id'")
            }
            guard let type else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "VerificationMethod missing 'type'")
            }
            guard let controller else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "VerificationMethod missing 'controller'")
            }
            return VerificationMethod(id: id, type: type, controller: controller, publicKeyMultibase: publicKeyMultibase ?? "")
        }
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try encoder._beginCanonicalMap(count: 4, estimatedCapacity: 160)
        encoder._appendPreformattedCBOR("\u{62}id")
        try encoder.encodeString(id)
        encoder._appendPreformattedCBOR("\u{64}type")
        try encoder.encodeString(type)
        encoder._appendPreformattedCBOR("\u{6a}controller")
        try encoder.encodeString(controller)
        encoder._appendPreformattedCBOR("\u{72}publicKeyMultibase")
        try encoder.encodeString(publicKeyMultibase)
        encoder._endCanonicalMap()
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension DIDDocument: PetrelCBORCodable {
    private enum _CBORServiceSlot: CBORDecodable {
        case readable(Service)
        case unreadable(id: String, type: String?)

        static func decode(
            from decoder: inout some CBORDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> _CBORServiceSlot {
            if case let .success(service) = decoder.tryDecode({ d throws(CodingError.Decoding) in
                try d.decode(Service.self)
            }) {
                return .readable(service)
            }
            return try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
                var id: String?
                var type: String?
                var seen: UInt32 = 0
                var _field: Service._NewCodableFields = .unknown
                try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                    _field = try fieldDecoder.decode(Service._NewCodableFields.self)
                } andValue: { valueDecoder throws(CodingError.Decoding) in
                    switch _field {
                    case .id:
                        guard _petrelClaimFirstField(&seen, bit: 0) else { return }
                        id = try valueDecoder.decode(String.self)
                    case .type:
                        guard _petrelClaimFirstField(&seen, bit: 1) else { return }
                        if case let .success(t) = valueDecoder.tryDecode({ d throws(CodingError.Decoding) in
                            try d.decode(String.self)
                        }) {
                            type = t
                        }
                    case .serviceEndpoint, .unknown:
                        break
                    }
                }
                guard let id else {
                    throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Service slot missing 'id'")
                }
                return .unreadable(id: id, type: type)
            }
        }
    }

    private static func decodeTolerantCBORArray<Element: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: Element.Type,
        from decoder: inout D
    ) -> [Element] {
        switch decoder.tryDecode({ d throws(CodingError.Decoding) -> [Element] in
            var result: [Element] = []
            try d.decodeArray { arrayDecoder throws(CodingError.Decoding) in
                try arrayDecoder.decodeEachElement { elemDecoder throws(CodingError.Decoding) in
                    if case let .success(elem) = elemDecoder.tryDecode({ inner throws(CodingError.Decoding) in
                        try inner.decode(type)
                    }) {
                        result.append(elem)
                    } else {
                        _ = try elemDecoder.decode(CBORPrimitive.self)
                    }
                }
            }
            return result
        }) {
        case let .success(arr):
            return arr
        case .failure:
            return []
        }
    }

    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> DIDDocument {
        _PetrelPureDecodeScope.markImpure()
        return try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var context: [String] = []
            var id: String?
            var alsoKnownAs: [String] = []
            var verificationMethod: [VerificationMethod] = []
            var serviceSlots: [_CBORServiceSlot] = []
            var seen: UInt32 = 0
            var _field: _NewCodableFields = .unknown

            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                guard _field != .unknown, _petrelClaimFirstField(&seen, bit: _field.rawValue) else {
                    return
                }
                switch _field {
                case .context:
                    if case let .success(single) = valueDecoder.tryDecode({ d throws(CodingError.Decoding) in
                        try d.decode(String.self)
                    }) {
                        context = [single]
                    } else {
                        context = Self.decodeTolerantCBORArray(String.self, from: &valueDecoder)
                    }
                case .id:
                    id = try valueDecoder.decode(String.self)
                case .alsoKnownAs:
                    alsoKnownAs = Self.decodeTolerantCBORArray(String.self, from: &valueDecoder)
                case .verificationMethod:
                    verificationMethod = Self.decodeTolerantCBORArray(VerificationMethod.self, from: &valueDecoder)
                case .service:
                    serviceSlots = Self.decodeTolerantCBORArray(_CBORServiceSlot.self, from: &valueDecoder)
                case .unknown:
                    break
                }
            }

            guard let id else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "DIDDocument missing 'id'")
            }

            var readable: [Service] = []
            var unreadable: [UnreadableService] = []
            for (position, slot) in serviceSlots.enumerated() {
                switch slot {
                case let .readable(svc):
                    readable.append(svc)
                case let .unreadable(slotId, slotType):
                    unreadable.append(UnreadableService(position: position, id: slotId, type: slotType))
                }
            }

            return DIDDocument(
                context: context,
                id: id,
                alsoKnownAs: alsoKnownAs,
                verificationMethod: verificationMethod,
                service: readable,
                unreadableServices: unreadable
            )
        }
    }

    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        // Match toCBORValue(): @context is required, even when empty.
        let count = 2 + (service.isEmpty ? 0 : 1) + (alsoKnownAs.isEmpty ? 0 : 1) + (verificationMethod.isEmpty ? 0 : 1)
        try encoder._beginCanonicalMap(count: count, estimatedCapacity: 256)
        encoder._appendPreformattedCBOR("\u{62}id")
        try encoder.encodeString(id)
        if !service.isEmpty {
            encoder._appendPreformattedCBOR("\u{67}service")
            try encoder.encode(service)
        }
        encoder._appendPreformattedCBOR("\u{68}@context")
        try encoder.encode(context)
        if !alsoKnownAs.isEmpty {
            encoder._appendPreformattedCBOR("\u{6b}alsoKnownAs")
            try encoder.encode(alsoKnownAs)
        }
        if !verificationMethod.isEmpty {
            encoder._appendPreformattedCBOR("\u{72}verificationMethod")
            try encoder.encode(verificationMethod)
        }
        encoder._endCanonicalMap()
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension JSONValue: PetrelCBORCodable {
    private struct _CBORVisitor: CBORDecodingVisitor {
        typealias DecodedValue = Any

        func visitNone() throws(CodingError.Decoding) -> Any {
            NSNull()
        }

        func visitUndefined() throws(CodingError.Decoding) -> Any {
            throw CodingError.dataCorrupted(debugDescription: "CBOR undefined is not allowed in DAG-CBOR JSONValue")
        }

        func visitSimple(_ value: UInt8) throws(CodingError.Decoding) -> Any {
            throw CodingError.dataCorrupted(debugDescription: "Unsupported CBOR simple value \(value)")
        }

        func visit(_ bool: Bool) throws(CodingError.Decoding) -> Any {
            bool
        }

        func visit(_ int: Int) throws(CodingError.Decoding) -> Any {
            int
        }

        func visit(_ int: Int64) throws(CodingError.Decoding) -> Any {
            Int(int)
        }

        func visit(_ int: UInt64) throws(CodingError.Decoding) -> Any {
            guard int <= UInt64(Int.max) else {
                throw CodingError.dataCorrupted(debugDescription: "CBOR unsigned integer \(int) exceeds Int.max")
            }
            return Int(int)
        }

        func visit(_ double: Double) throws(CodingError.Decoding) -> Any {
            double
        }

        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> Any {
            String(copying: buffer)
        }

        func visitBytes(_ span: RawSpan) throws(CodingError.Decoding) -> Any {
            span.withUnsafeBytes { Data($0) }
        }

        func visitBytes(_ bytes: [UInt8]) throws(CodingError.Decoding) -> Any {
            Data(bytes)
        }

        func visitTag(_ tag: UInt64, decoder: inout some CBORDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> Any {
            guard tag == 42 else {
                throw CodingError.dataCorrupted(debugDescription: "Unsupported CBOR tag \(tag)")
            }
            return try ATProtoLink.decodeTag42Payload(from: &decoder)
        }

        func visit(decoder: inout some CBORArrayDecoder & ~Escapable) throws(CodingError.Decoding) -> Any {
            var arr: [Any] = []
            try decoder.decodeEachElement { elem throws(CodingError.Decoding) in
                try arr.append(elem.decodeAny(_CBORVisitor()))
            }
            return arr
        }

        func visit(decoder: inout some CBORDictionaryDecoder & ~Escapable) throws(CodingError.Decoding) -> Any {
            var dict: [String: Any] = [:]
            try decoder.decodeEachKeyAndValue { key, val throws(CodingError.Decoding) in
                try ATProtoData._insertFirstWins(val.decodeAny(_CBORVisitor()), forKey: key, into: &dict)
            }
            return dict
        }
    }

    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> JSONValue {
        try JSONValue(decoder.decodeAny(_CBORVisitor()))
    }

    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        switch value {
        case is NSNull:
            try encoder.encodeNil()
        case let bool as Bool:
            try encoder.encode(bool)
        case let int as Int:
            try encoder.encode(int)
        case let string as String:
            try encoder.encodeString(string)
        case let data as Data:
            try encoder.encodeBytes(data.bytes)
        case let link as ATProtoLink:
            try link.encode(to: &encoder)
        case let array as [Any]:
            try encoder.encodeArray(elementCount: array.count) { arr throws(CodingError.Encoding) in
                for elem in array {
                    try arr.encode(JSONValue(elem))
                }
            }
        case let dict as [String: Any]:
            var pairs = Array(dict)
            pairs.sort { DAGCBOR.canonicalKeyPrecedes($0.key, $1.key) }
            try encoder.encodeDictionary(elementCount: pairs.count) { d throws(CodingError.Encoding) in
                for (k, v) in pairs {
                    try d.encode(key: k, value: JSONValue(v))
                }
            }
        default:
            throw CodingError.invalidEncodedValue(valueDescription: "Invalid CBOR value in JSONValue", at: encoder.codingPath)
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension TokenType: PetrelCBORCodable {
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> TokenType {
        let s = try decoder.decode(String.self)
        guard let v = TokenType(rawValue: s) else {
            throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "Invalid TokenType: \(s)")
        }
        return v
    }

    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(rawValue)
    }
}
