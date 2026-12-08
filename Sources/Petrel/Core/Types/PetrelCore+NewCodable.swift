import Foundation
import NewCodable
import PetrelCore

// MARK: - Generated Lexicon Object & Union Protocols

/// `NewCodable` counterpart of `_LexiconObjectCodable` adopted by generated Lexicon
/// object, record, input, and output structs so union enums and `ATProtocolValueContainer`
/// can decode and encode without re-scanning or duplicating `$type`.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol _LexiconObjectNewCodable: PetrelJSONCodable {
    static func _decodeNewCodable<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self

    static func _decodeNewCodable(
        from decoder: inout JSONParserDecoder,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self

    func _encodeNewCodable(
        to encoder: inout JSONDirectEncoder,
        withTypeTag typeTag: String?
    ) throws(CodingError.Encoding)
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension _LexiconObjectNewCodable {
    @inlinable
    @inline(__always)
    static func _decodeNewCodable(
        from decoder: inout JSONParserDecoder,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self {
        try _decodeNewCodableFromGeneric(from: &decoder, hidingTypeTag: hidingTypeTag)
    }

    @inlinable
    @inline(__always)
    internal static func _decodeNewCodableFromGeneric<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        hidingTypeTag: Bool
    ) throws(CodingError.Decoding) -> Self {
        try _decodeNewCodable(from: &decoder, hidingTypeTag: hidingTypeTag)
    }

    @inlinable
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
/// entry point even across overlay module boundaries.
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

    @inlinable
    @inline(__always)
    static func decode<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> Self {
        try Self(T._decodeNewCodable(from: &decoder, hidingTypeTag: true))
    }
}

/// Static overload-resolved union member helpers for `NewCodable`.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconUnionNewCoding {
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
            primitive = try NewJSONDecoder().decode(JSONPrimitive.self, from: bytes.bytes)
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
    @inlinable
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
        var primDecoder = JSONPrimitiveDecoder(value: primitive)
        return try type.decode(from: &primDecoder)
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
                    return ATProtocolDate(date: parsed.date, rawStorage: .canonicalMillisZ)
                case .canonicalSecondsZ:
                    return ATProtocolDate(date: parsed.date, rawStorage: .canonicalSecondsZ)
                case .other:
                    return ATProtocolDate(date: parsed.date, rawStorage: .verbatim(String(copying: buffer)))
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
                    return ATProtocolDate(date: parsed.date, rawStorage: .canonicalMillisZ)
                case .canonicalSecondsZ:
                    return ATProtocolDate(date: parsed.date, rawStorage: .canonicalSecondsZ)
                case .other:
                    return ATProtocolDate(date: parsed.date, rawStorage: .verbatim(string))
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
        switch rawStorage {
        case let .verbatim(rawString):
            try encoder.encodeString(rawString)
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
                throw CodingError.invalidEncodedValue(
                    valueDescription: "Date \(date.timeIntervalSince1970) is outside years 0000-9999 and has no atproto datetime form",
                    at: encoder.codingPath
                )
            }
            try withUnsafeBytes(of: &storage) { rawBuf throws(CodingError.Encoding) in
                let ptr = rawBuf.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let utf8 = UTF8Span(unchecked: Span<UInt8>(_unsafeStart: ptr, count: 24), isKnownASCII: true)
                try encoder.encodeString(utf8)
            }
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
                throw CodingError.invalidEncodedValue(
                    valueDescription: "Date \(date.timeIntervalSince1970) is outside years 0000-9999 and has no atproto datetime form",
                    at: encoder.codingPath
                )
            }
            try withUnsafeBytes(of: &storage) { rawBuf throws(CodingError.Encoding) in
                let ptr = rawBuf.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let utf8 = UTF8Span(unchecked: Span<UInt8>(_unsafeStart: ptr, count: 20), isKnownASCII: true)
                try encoder.encodeString(utf8)
            }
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
    enum _NewCodableFields: JSONOptimizedCodingField {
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

        @inlinable
        static func field(for key: UTF8Span) throws(CodingError.Decoding) -> _NewCodableFields {
            switch UTF8SpanComparator(key) {
            case "$type": .dollarType
            case "ref": .ref
            case "mimeType": .mimeType
            case "size": .size
            case "cid": .cid
            default: .unknown
            }
        }
    }

    @inlinable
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

            if hasCid, !hasType {
                _PetrelPureDecodeScope.markImpure()
                guard let cid = cidValue else {
                    throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Legacy blob missing 'cid'")
                }
                guard let mimeType = mimeTypeValue else {
                    throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Legacy blob missing 'mimeType'")
                }
                return Blob(type: "blob", ref: nil, mimeType: mimeType, size: -1, cid: cid)
            }

            guard let type = typeValue else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Blob missing '$type'")
            }
            guard type == "blob" else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "A blob must have $type \"blob\"")
            }
            guard let ref = refValue else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Blob missing 'ref'")
            }
            guard let mimeType = mimeTypeValue else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Blob missing 'mimeType'")
            }
            guard !mimeType.isEmpty else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "A blob's mimeType must not be empty")
            }
            guard let size = sizeValue else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Blob missing 'size'")
            }
            guard size >= 0 else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "A blob's size must not be negative")
            }
            if cidValue != nil || fieldCount != 4 {
                _PetrelPureDecodeScope.markImpure()
            }
            return Blob(type: type, ref: ref, mimeType: mimeType, size: size, cid: cidValue)
        }
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        if isLegacy, let cid {
            try encoder.encodeDictionary { d throws(CodingError.Encoding) in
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
        try encoder.encodeDictionary { d throws(CodingError.Encoding) in
            try d.encode(field: _NewCodableFields.dollarType, value: type)
            if let ref {
                try d.encode(field: _NewCodableFields.ref, value: ref)
            }
            try d.encode(field: _NewCodableFields.mimeType, value: mimeType)
            try d.encode(field: _NewCodableFields.size, value: size)
            if let cid {
                try d.encode(field: _NewCodableFields.cid, value: cid)
            }
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Bytes: PetrelJSONCodable {
    @usableFromInline
    enum _NewCodableFields: JSONOptimizedCodingField {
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

        @inlinable
        static func field(for key: UTF8Span) throws(CodingError.Decoding) -> _NewCodableFields {
            switch UTF8SpanComparator(key) {
            case "$bytes": .dollarBytes
            default: .unknown
            }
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
        _PetrelPureDecodeScope.markImpure()
        return try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var decodedData: Data?
            var seenDollarBytes = false
            var _field: _NewCodableFields = .unknown
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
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
            try d.encode(field: _NewCodableFields.dollarBytes, value: base64String)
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
            try d.encode(field: _NewCodableFields.id, value: id)
            try d.encode(field: _NewCodableFields.type, value: type)
            try d.encode(field: _NewCodableFields.serviceEndpoint, value: serviceEndpoint)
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
            try d.encode(field: _NewCodableFields.id, value: id)
            try d.encode(field: _NewCodableFields.type, value: type)
            try d.encode(field: _NewCodableFields.controller, value: controller)
            try d.encode(field: _NewCodableFields.publicKeyMultibase, value: publicKeyMultibase)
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

// MARK: - ATProtoErrorResponse & JSONValue

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtoErrorResponse: PetrelJSONCodable {
    private enum _NewCodableFields: UInt32, JSONOptimizedCodingField {
        case error = 0, message, unknown

        @_transparent
        var staticString: StaticString {
            switch self {
            case .error: "error"
            case .message: "message"
            // Invariant: `.unknown` comes only from decode-side key lookup; encoders never write it.
            case .unknown: fatalError()
            }
        }

        static func field(for key: UTF8Span) throws(CodingError.Decoding) -> _NewCodableFields {
            switch UTF8SpanComparator(key) {
            case "error": .error
            case "message": .message
            default: .unknown
            }
        }
    }

    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtoErrorResponse {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var error: String?
            var message: String?
            var seen: UInt32 = 0
            var _field: _NewCodableFields = .unknown
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                guard _field != .unknown, _petrelClaimFirstField(&seen, bit: _field.rawValue) else {
                    return
                }
                switch _field {
                case .error: error = try valueDecoder.decode(String.self)
                case .message: message = try valueDecoder.decode(String?.self)
                case .unknown: break
                }
            }
            guard let error else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "ATProtoErrorResponse missing 'error'")
            }
            return ATProtoErrorResponse(error: error, message: message)
        }
    }

    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeDictionary { d throws(CodingError.Encoding) in
            try d.encode(field: _NewCodableFields.error, value: error)
            if let message {
                try d.encode(field: _NewCodableFields.message, value: message)
            }
        }
    }
}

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

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension XRPCErrorBody: PetrelJSONDecodable {
    enum _Fields: UInt32, JSONOptimizedCodingField {
        case error = 0
        case message
        case unknown

        @_transparent
        var staticString: StaticString {
            switch self {
            case .error: "error"
            case .message: "message"
            // Invariant: `.unknown` comes only from decode-side key lookup; encoders never write it.
            case .unknown: fatalError()
            }
        }

        static func field(for key: UTF8Span) throws(CodingError.Decoding) -> _Fields {
            switch UTF8SpanComparator(key) {
            case "error": .error
            case "message": .message
            default: .unknown
            }
        }
    }

    static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> XRPCErrorBody {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var errorVal: String?
            var messageVal: String?
            var seen: UInt32 = 0
            var _field: _Fields = .unknown
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_Fields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                guard _field != .unknown, _petrelClaimFirstField(&seen, bit: _field.rawValue) else {
                    return
                }
                switch _field {
                case .error:
                    errorVal = try valueDecoder.decode(String.self)
                case .message:
                    messageVal = try valueDecoder.decode(String?.self)
                case .unknown:
                    break
                }
            }
            guard let errorVal else {
                throw CodingError.keyNotFound("error", at: structDecoder.codingPath)
            }
            return XRPCErrorBody(error: errorVal, message: messageVal)
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension OAuthErrorResponse: PetrelJSONDecodable {
    enum _Fields: UInt32, JSONOptimizedCodingField {
        case error = 0
        case errorDescription
        case unknown

        @_transparent
        var staticString: StaticString {
            switch self {
            case .error: "error"
            case .errorDescription: "error_description"
            // Invariant: `.unknown` comes only from decode-side key lookup; encoders never write it.
            case .unknown: fatalError()
            }
        }

        static func field(for key: UTF8Span) throws(CodingError.Decoding) -> _Fields {
            switch UTF8SpanComparator(key) {
            case "error": .error
            case "error_description": .errorDescription
            default: .unknown
            }
        }
    }

    static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> OAuthErrorResponse {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var errorVal: String?
            var descVal: String?
            var seen: UInt32 = 0
            var _field: _Fields = .unknown
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_Fields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                guard _field != .unknown, _petrelClaimFirstField(&seen, bit: _field.rawValue) else {
                    return
                }
                switch _field {
                case .error:
                    errorVal = try valueDecoder.decode(String.self)
                case .errorDescription:
                    descVal = try valueDecoder.decode(String?.self)
                case .unknown:
                    break
                }
            }
            guard let errorVal else {
                throw CodingError.keyNotFound("error", at: structDecoder.codingPath)
            }
            return OAuthErrorResponse(error: errorVal, errorDescription: descVal)
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension PARResponse: PetrelJSONDecodable {
    enum _Fields: UInt32, JSONOptimizedCodingField {
        case requestURI = 0
        case expiresIn
        case unknown

        @_transparent
        var staticString: StaticString {
            switch self {
            case .requestURI: "request_uri"
            case .expiresIn: "expires_in"
            // Invariant: `.unknown` comes only from decode-side key lookup; encoders never write it.
            case .unknown: fatalError()
            }
        }

        static func field(for key: UTF8Span) throws(CodingError.Decoding) -> _Fields {
            switch UTF8SpanComparator(key) {
            case "request_uri": .requestURI
            case "expires_in": .expiresIn
            default: .unknown
            }
        }
    }

    static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> PARResponse {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var requestURIVal: String?
            var expiresInVal: Int?
            var seen: UInt32 = 0
            var _field: _Fields = .unknown
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_Fields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                guard _field != .unknown, _petrelClaimFirstField(&seen, bit: _field.rawValue) else {
                    return
                }
                switch _field {
                case .requestURI:
                    requestURIVal = try valueDecoder.decode(String.self)
                case .expiresIn:
                    expiresInVal = try valueDecoder.decode(Int?.self)
                case .unknown:
                    break
                }
            }
            guard let requestURIVal else {
                throw CodingError.keyNotFound("request_uri", at: structDecoder.codingPath)
            }
            return PARResponse(requestURI: requestURIVal, expiresIn: expiresInVal)
        }
    }
}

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

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ProtectedResourceMetadata: PetrelJSONCodable {
    enum _Fields: UInt32, JSONOptimizedCodingField {
        case resource = 0
        case authorizationServers
        case scopesSupported
        case bearerMethodsSupported
        case resourceDocumentation
        case unknown

        @_transparent
        var staticString: StaticString {
            switch self {
            case .resource: "resource"
            case .authorizationServers: "authorization_servers"
            case .scopesSupported: "scopes_supported"
            case .bearerMethodsSupported: "bearer_methods_supported"
            case .resourceDocumentation: "resource_documentation"
            // Invariant: `.unknown` comes only from decode-side key lookup; encoders never write it.
            case .unknown: fatalError()
            }
        }

        static func field(for key: UTF8Span) throws(CodingError.Decoding) -> _Fields {
            switch UTF8SpanComparator(key) {
            case "resource": .resource
            case "authorization_servers": .authorizationServers
            case "scopes_supported": .scopesSupported
            case "bearer_methods_supported": .bearerMethodsSupported
            case "resource_documentation": .resourceDocumentation
            default: .unknown
            }
        }
    }

    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ProtectedResourceMetadata {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var resourceVal: URL?
            var authorizationServersVal: [URL]?
            var scopesSupportedVal: [String]?
            var bearerMethodsSupportedVal: [String]?
            var resourceDocumentationVal: URL?
            var seen: UInt32 = 0
            var _field: _Fields = .unknown
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_Fields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                guard _field != .unknown, _petrelClaimFirstField(&seen, bit: _field.rawValue) else {
                    return
                }
                switch _field {
                case .resource:
                    let raw = try valueDecoder.decode(String.self)
                    guard let url = URL(string: raw) else {
                        throw CodingError.dataCorrupted(at: valueDecoder.codingPath, debugDescription: "Invalid URL: \(raw)")
                    }
                    resourceVal = url
                case .authorizationServers:
                    let rawList = try valueDecoder.decode([String].self)
                    var urls: [URL] = []
                    urls.reserveCapacity(rawList.count)
                    for item in rawList {
                        guard let url = URL(string: item) else {
                            throw CodingError.dataCorrupted(at: valueDecoder.codingPath, debugDescription: "Invalid URL: \(item)")
                        }
                        urls.append(url)
                    }
                    authorizationServersVal = urls
                case .scopesSupported:
                    scopesSupportedVal = try valueDecoder.decode([String]?.self)
                case .bearerMethodsSupported:
                    bearerMethodsSupportedVal = try valueDecoder.decode([String]?.self)
                case .resourceDocumentation:
                    if let raw = try valueDecoder.decode(String?.self) {
                        guard let url = URL(string: raw) else {
                            throw CodingError.dataCorrupted(at: valueDecoder.codingPath, debugDescription: "Invalid URL: \(raw)")
                        }
                        resourceDocumentationVal = url
                    }
                case .unknown:
                    break
                }
            }
            guard let resourceVal else {
                throw CodingError.keyNotFound("resource", at: structDecoder.codingPath)
            }
            guard let authorizationServersVal else {
                throw CodingError.keyNotFound("authorization_servers", at: structDecoder.codingPath)
            }
            return ProtectedResourceMetadata(
                resource: resourceVal,
                authorizationServers: authorizationServersVal,
                scopesSupported: scopesSupportedVal,
                bearerMethodsSupported: bearerMethodsSupportedVal,
                resourceDocumentation: resourceDocumentationVal
            )
        }
    }

    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeDictionary { d throws(CodingError.Encoding) in
            try d.encode(field: _Fields.resource, value: resource.absoluteString)
            try d.encode(field: _Fields.authorizationServers, value: authorizationServers.map(\.absoluteString))
            if let scopesSupported {
                try d.encode(field: _Fields.scopesSupported, value: scopesSupported)
            }
            if let bearerMethodsSupported {
                try d.encode(field: _Fields.bearerMethodsSupported, value: bearerMethodsSupported)
            }
            if let resourceDocumentation {
                try d.encode(field: _Fields.resourceDocumentation, value: resourceDocumentation.absoluteString)
            }
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension AuthorizationServerMetadata: PetrelJSONCodable {
    enum _Fields: UInt32, JSONOptimizedCodingField {
        case issuer = 0
        case scopesSupported
        case subjectTypesSupported
        case responseTypesSupported
        case responseModesSupported
        case grantTypesSupported
        case codeChallengeMethodsSupported
        case uiLocalesSupported
        case displayValuesSupported
        case authorizationResponseIssParameterSupported
        case requestObjectSigningAlgValuesSupported
        case requestObjectEncryptionAlgValuesSupported
        case requestObjectEncryptionEncValuesSupported
        case requestParameterSupported
        case requestUriParameterSupported
        case requireRequestUriRegistration
        case jwksUri
        case authorizationEndpoint
        case tokenEndpoint
        case tokenEndpointAuthMethodsSupported
        case tokenEndpointAuthSigningAlgValuesSupported
        case revocationEndpoint
        case introspectionEndpoint
        case pushedAuthorizationRequestEndpoint
        case requirePushedAuthorizationRequests
        case dpopSigningAlgValuesSupported
        case clientIdMetadataDocumentSupported
        case protectedResources
        case unknown

        @_transparent
        var staticString: StaticString {
            switch self {
            case .issuer: "issuer"
            case .scopesSupported: "scopes_supported"
            case .subjectTypesSupported: "subject_types_supported"
            case .responseTypesSupported: "response_types_supported"
            case .responseModesSupported: "response_modes_supported"
            case .grantTypesSupported: "grant_types_supported"
            case .codeChallengeMethodsSupported: "code_challenge_methods_supported"
            case .uiLocalesSupported: "ui_locales_supported"
            case .displayValuesSupported: "display_values_supported"
            case .authorizationResponseIssParameterSupported: "authorization_response_iss_parameter_supported"
            case .requestObjectSigningAlgValuesSupported: "request_object_signing_alg_values_supported"
            case .requestObjectEncryptionAlgValuesSupported: "request_object_encryption_alg_values_supported"
            case .requestObjectEncryptionEncValuesSupported: "request_object_encryption_enc_values_supported"
            case .requestParameterSupported: "request_parameter_supported"
            case .requestUriParameterSupported: "request_uri_parameter_supported"
            case .requireRequestUriRegistration: "require_request_uri_registration"
            case .jwksUri: "jwks_uri"
            case .authorizationEndpoint: "authorization_endpoint"
            case .tokenEndpoint: "token_endpoint"
            case .tokenEndpointAuthMethodsSupported: "token_endpoint_auth_methods_supported"
            case .tokenEndpointAuthSigningAlgValuesSupported: "token_endpoint_auth_signing_alg_values_supported"
            case .revocationEndpoint: "revocation_endpoint"
            case .introspectionEndpoint: "introspection_endpoint"
            case .pushedAuthorizationRequestEndpoint: "pushed_authorization_request_endpoint"
            case .requirePushedAuthorizationRequests: "require_pushed_authorization_requests"
            case .dpopSigningAlgValuesSupported: "dpop_signing_alg_values_supported"
            case .clientIdMetadataDocumentSupported: "client_id_metadata_document_supported"
            case .protectedResources: "protected_resources"
            // Invariant: `.unknown` comes only from decode-side key lookup; encoders never write it.
            case .unknown: fatalError()
            }
        }

        static func field(for key: UTF8Span) throws(CodingError.Decoding) -> _Fields {
            switch UTF8SpanComparator(key) {
            case "issuer": .issuer
            case "scopes_supported": .scopesSupported
            case "subject_types_supported": .subjectTypesSupported
            case "response_types_supported": .responseTypesSupported
            case "response_modes_supported": .responseModesSupported
            case "grant_types_supported": .grantTypesSupported
            case "code_challenge_methods_supported": .codeChallengeMethodsSupported
            case "ui_locales_supported": .uiLocalesSupported
            case "display_values_supported": .displayValuesSupported
            case "authorization_response_iss_parameter_supported": .authorizationResponseIssParameterSupported
            case "request_object_signing_alg_values_supported": .requestObjectSigningAlgValuesSupported
            case "request_object_encryption_alg_values_supported": .requestObjectEncryptionAlgValuesSupported
            case "request_object_encryption_enc_values_supported": .requestObjectEncryptionEncValuesSupported
            case "request_parameter_supported": .requestParameterSupported
            case "request_uri_parameter_supported": .requestUriParameterSupported
            case "require_request_uri_registration": .requireRequestUriRegistration
            case "jwks_uri": .jwksUri
            case "authorization_endpoint": .authorizationEndpoint
            case "token_endpoint": .tokenEndpoint
            case "token_endpoint_auth_methods_supported": .tokenEndpointAuthMethodsSupported
            case "token_endpoint_auth_signing_alg_values_supported": .tokenEndpointAuthSigningAlgValuesSupported
            case "revocation_endpoint": .revocationEndpoint
            case "introspection_endpoint": .introspectionEndpoint
            case "pushed_authorization_request_endpoint": .pushedAuthorizationRequestEndpoint
            case "require_pushed_authorization_requests": .requirePushedAuthorizationRequests
            case "dpop_signing_alg_values_supported": .dpopSigningAlgValuesSupported
            case "client_id_metadata_document_supported": .clientIdMetadataDocumentSupported
            case "protected_resources": .protectedResources
            default: .unknown
            }
        }
    }

    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> AuthorizationServerMetadata {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var issuerVal: String?
            var scopesSupportedVal: [String]?
            var subjectTypesSupportedVal: [String]?
            var responseTypesSupportedVal: [String]?
            var responseModesSupportedVal: [String]?
            var grantTypesSupportedVal: [String]?
            var codeChallengeMethodsSupportedVal: [String]?
            var uiLocalesSupportedVal: [String]?
            var displayValuesSupportedVal: [String]?
            var authorizationResponseIssParameterSupportedVal: Bool?
            var requestObjectSigningAlgValuesSupportedVal: [String]?
            var requestObjectEncryptionAlgValuesSupportedVal: [String]?
            var requestObjectEncryptionEncValuesSupportedVal: [String]?
            var requestParameterSupportedVal: Bool?
            var requestUriParameterSupportedVal: Bool?
            var requireRequestUriRegistrationVal: Bool?
            var jwksUriVal: String?
            var authorizationEndpointVal: String?
            var tokenEndpointVal: String?
            var tokenEndpointAuthMethodsSupportedVal: [String]?
            var tokenEndpointAuthSigningAlgValuesSupportedVal: [String]?
            var revocationEndpointVal: String?
            var introspectionEndpointVal: String?
            var pushedAuthorizationRequestEndpointVal: String?
            var requirePushedAuthorizationRequestsVal: Bool?
            var dpopSigningAlgValuesSupportedVal: [String]?
            var clientIdMetadataDocumentSupportedVal: Bool?
            var protectedResourcesVal: [String]?
            var seen: UInt32 = 0
            var _field: _Fields = .unknown
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_Fields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                guard _field != .unknown, _petrelClaimFirstField(&seen, bit: _field.rawValue) else {
                    return
                }
                switch _field {
                case .issuer: issuerVal = try valueDecoder.decode(String.self)
                case .scopesSupported: scopesSupportedVal = try valueDecoder.decode([String]?.self)
                case .subjectTypesSupported: subjectTypesSupportedVal = try valueDecoder.decode([String]?.self)
                case .responseTypesSupported: responseTypesSupportedVal = try valueDecoder.decode([String]?.self)
                case .responseModesSupported: responseModesSupportedVal = try valueDecoder.decode([String]?.self)
                case .grantTypesSupported: grantTypesSupportedVal = try valueDecoder.decode([String]?.self)
                case .codeChallengeMethodsSupported: codeChallengeMethodsSupportedVal = try valueDecoder.decode([String]?.self)
                case .uiLocalesSupported: uiLocalesSupportedVal = try valueDecoder.decode([String]?.self)
                case .displayValuesSupported: displayValuesSupportedVal = try valueDecoder.decode([String]?.self)
                case .authorizationResponseIssParameterSupported: authorizationResponseIssParameterSupportedVal = try valueDecoder.decode(Bool?.self)
                case .requestObjectSigningAlgValuesSupported: requestObjectSigningAlgValuesSupportedVal = try valueDecoder.decode([String]?.self)
                case .requestObjectEncryptionAlgValuesSupported: requestObjectEncryptionAlgValuesSupportedVal = try valueDecoder.decode([String]?.self)
                case .requestObjectEncryptionEncValuesSupported: requestObjectEncryptionEncValuesSupportedVal = try valueDecoder.decode([String]?.self)
                case .requestParameterSupported: requestParameterSupportedVal = try valueDecoder.decode(Bool?.self)
                case .requestUriParameterSupported: requestUriParameterSupportedVal = try valueDecoder.decode(Bool?.self)
                case .requireRequestUriRegistration: requireRequestUriRegistrationVal = try valueDecoder.decode(Bool?.self)
                case .jwksUri: jwksUriVal = try valueDecoder.decode(String?.self)
                case .authorizationEndpoint: authorizationEndpointVal = try valueDecoder.decode(String.self)
                case .tokenEndpoint: tokenEndpointVal = try valueDecoder.decode(String.self)
                case .tokenEndpointAuthMethodsSupported: tokenEndpointAuthMethodsSupportedVal = try valueDecoder.decode([String]?.self)
                case .tokenEndpointAuthSigningAlgValuesSupported: tokenEndpointAuthSigningAlgValuesSupportedVal = try valueDecoder.decode([String]?.self)
                case .revocationEndpoint: revocationEndpointVal = try valueDecoder.decode(String?.self)
                case .introspectionEndpoint: introspectionEndpointVal = try valueDecoder.decode(String?.self)
                case .pushedAuthorizationRequestEndpoint: pushedAuthorizationRequestEndpointVal = try valueDecoder.decode(String.self)
                case .requirePushedAuthorizationRequests: requirePushedAuthorizationRequestsVal = try valueDecoder.decode(Bool?.self)
                case .dpopSigningAlgValuesSupported: dpopSigningAlgValuesSupportedVal = try valueDecoder.decode([String]?.self)
                case .clientIdMetadataDocumentSupported: clientIdMetadataDocumentSupportedVal = try valueDecoder.decode(Bool?.self)
                case .protectedResources: protectedResourcesVal = try valueDecoder.decode([String]?.self)
                case .unknown: break
                }
            }
            guard let issuerVal else { throw CodingError.keyNotFound("issuer", at: structDecoder.codingPath) }
            guard let authorizationEndpointVal else { throw CodingError.keyNotFound("authorization_endpoint", at: structDecoder.codingPath) }
            guard let tokenEndpointVal else { throw CodingError.keyNotFound("token_endpoint", at: structDecoder.codingPath) }
            guard let pushedAuthorizationRequestEndpointVal else { throw CodingError.keyNotFound("pushed_authorization_request_endpoint", at: structDecoder.codingPath) }
            return AuthorizationServerMetadata(
                issuer: issuerVal,
                scopesSupported: scopesSupportedVal,
                subjectTypesSupported: subjectTypesSupportedVal,
                responseTypesSupported: responseTypesSupportedVal,
                responseModesSupported: responseModesSupportedVal,
                grantTypesSupported: grantTypesSupportedVal,
                codeChallengeMethodsSupported: codeChallengeMethodsSupportedVal,
                uiLocalesSupported: uiLocalesSupportedVal,
                displayValuesSupported: displayValuesSupportedVal,
                authorizationResponseIssParameterSupported: authorizationResponseIssParameterSupportedVal,
                requestObjectSigningAlgValuesSupported: requestObjectSigningAlgValuesSupportedVal,
                requestObjectEncryptionAlgValuesSupported: requestObjectEncryptionAlgValuesSupportedVal,
                requestObjectEncryptionEncValuesSupported: requestObjectEncryptionEncValuesSupportedVal,
                requestParameterSupported: requestParameterSupportedVal,
                requestUriParameterSupported: requestUriParameterSupportedVal,
                requireRequestUriRegistration: requireRequestUriRegistrationVal,
                jwksUri: jwksUriVal,
                authorizationEndpoint: authorizationEndpointVal,
                tokenEndpoint: tokenEndpointVal,
                tokenEndpointAuthMethodsSupported: tokenEndpointAuthMethodsSupportedVal,
                tokenEndpointAuthSigningAlgValuesSupported: tokenEndpointAuthSigningAlgValuesSupportedVal,
                revocationEndpoint: revocationEndpointVal,
                introspectionEndpoint: introspectionEndpointVal,
                pushedAuthorizationRequestEndpoint: pushedAuthorizationRequestEndpointVal,
                requirePushedAuthorizationRequests: requirePushedAuthorizationRequestsVal,
                dpopSigningAlgValuesSupported: dpopSigningAlgValuesSupportedVal,
                clientIdMetadataDocumentSupported: clientIdMetadataDocumentSupportedVal,
                protectedResources: protectedResourcesVal
            )
        }
    }

    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeDictionary { d throws(CodingError.Encoding) in
            try d.encode(field: _Fields.issuer, value: issuer)
            if let scopesSupported { try d.encode(field: _Fields.scopesSupported, value: scopesSupported) }
            if let subjectTypesSupported { try d.encode(field: _Fields.subjectTypesSupported, value: subjectTypesSupported) }
            if let responseTypesSupported { try d.encode(field: _Fields.responseTypesSupported, value: responseTypesSupported) }
            if let responseModesSupported { try d.encode(field: _Fields.responseModesSupported, value: responseModesSupported) }
            if let grantTypesSupported { try d.encode(field: _Fields.grantTypesSupported, value: grantTypesSupported) }
            if let codeChallengeMethodsSupported { try d.encode(field: _Fields.codeChallengeMethodsSupported, value: codeChallengeMethodsSupported) }
            if let uiLocalesSupported { try d.encode(field: _Fields.uiLocalesSupported, value: uiLocalesSupported) }
            if let displayValuesSupported { try d.encode(field: _Fields.displayValuesSupported, value: displayValuesSupported) }
            if let authorizationResponseIssParameterSupported { try d.encode(field: _Fields.authorizationResponseIssParameterSupported, value: authorizationResponseIssParameterSupported) }
            if let requestObjectSigningAlgValuesSupported { try d.encode(field: _Fields.requestObjectSigningAlgValuesSupported, value: requestObjectSigningAlgValuesSupported) }
            if let requestObjectEncryptionAlgValuesSupported { try d.encode(field: _Fields.requestObjectEncryptionAlgValuesSupported, value: requestObjectEncryptionAlgValuesSupported) }
            if let requestObjectEncryptionEncValuesSupported { try d.encode(field: _Fields.requestObjectEncryptionEncValuesSupported, value: requestObjectEncryptionEncValuesSupported) }
            if let requestParameterSupported { try d.encode(field: _Fields.requestParameterSupported, value: requestParameterSupported) }
            if let requestUriParameterSupported { try d.encode(field: _Fields.requestUriParameterSupported, value: requestUriParameterSupported) }
            if let requireRequestUriRegistration { try d.encode(field: _Fields.requireRequestUriRegistration, value: requireRequestUriRegistration) }
            if let jwksUri { try d.encode(field: _Fields.jwksUri, value: jwksUri) }
            try d.encode(field: _Fields.authorizationEndpoint, value: authorizationEndpoint)
            try d.encode(field: _Fields.tokenEndpoint, value: tokenEndpoint)
            if let tokenEndpointAuthMethodsSupported { try d.encode(field: _Fields.tokenEndpointAuthMethodsSupported, value: tokenEndpointAuthMethodsSupported) }
            if let tokenEndpointAuthSigningAlgValuesSupported { try d.encode(field: _Fields.tokenEndpointAuthSigningAlgValuesSupported, value: tokenEndpointAuthSigningAlgValuesSupported) }
            if let revocationEndpoint { try d.encode(field: _Fields.revocationEndpoint, value: revocationEndpoint) }
            if let introspectionEndpoint { try d.encode(field: _Fields.introspectionEndpoint, value: introspectionEndpoint) }
            try d.encode(field: _Fields.pushedAuthorizationRequestEndpoint, value: pushedAuthorizationRequestEndpoint)
            if let requirePushedAuthorizationRequests { try d.encode(field: _Fields.requirePushedAuthorizationRequests, value: requirePushedAuthorizationRequests) }
            if let dpopSigningAlgValuesSupported { try d.encode(field: _Fields.dpopSigningAlgValuesSupported, value: dpopSigningAlgValuesSupported) }
            if let clientIdMetadataDocumentSupported { try d.encode(field: _Fields.clientIdMetadataDocumentSupported, value: clientIdMetadataDocumentSupported) }
            if let protectedResources { try d.encode(field: _Fields.protectedResources, value: protectedResources) }
        }
    }
}
