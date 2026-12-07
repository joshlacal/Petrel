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

    func _encodeNewCodable(
        to encoder: inout JSONDirectEncoder,
        withTypeTag typeTag: String?
    ) throws(CodingError.Encoding)
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension _LexiconObjectNewCodable {
    @inlinable
    static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Self {
        try _decodeNewCodable(from: &decoder, hidingTypeTag: false)
    }

    @inlinable
    func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try _encodeNewCodable(to: &encoder, withTypeTag: nil)
    }
}

/// Static overload-resolved union member helpers for `NewCodable`.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public enum _LexiconUnionNewCoding {
    @inlinable
    @inline(__always)
    public static func decodeMember<T: _LexiconObjectNewCodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> T {
        try type._decodeNewCodable(from: &decoder, hidingTypeTag: true)
    }

    @inlinable
    public static func decodeMember<T: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> T {
        _PetrelPureDecodeScope.markImpure()
        return try type.decode(from: &decoder)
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
        let bytes = try NewJSONEncoder().encode(value)
        do {
            let primitive = try NewJSONDecoder().decode(JSONPrimitive.self, from: bytes.bytes)
            if case var .dictionary(dict) = primitive {
                dict["$type"] = .string(typeTag)
                try JSONPrimitive.dictionary(dict).encode(to: &encoder)
                return
            }
        } catch {
            // Fall through to raw encoding if not an object.
        }
        try value.encode(to: &encoder)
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
        if let typeVal = dict["$type"] {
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
internal func _petrelLeafDecodeError(
    _ what: StaticString,
    _ error: any Error,
    at path: CodingPath
) -> CodingError.Decoding {
    CodingError.dataCorrupted(at: path, debugDescription: "Invalid \(what): \(error)")
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@usableFromInline
internal func _petrelLeafEncodeError(
    _ error: any Error,
    at path: CodingPath
) -> CodingError.Encoding {
    CodingError.invalidEncodedValue(valueDescription: String(describing: error), at: path)
}

// MARK: - Validated ATProto Leaf Types

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtocolURI: PetrelJSONCodable {
    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtocolURI {
        let s = try decoder.decode(String.self)
        do {
            return try ATProtocolURI(uriString: s, grammar: .restrictedOrSpace, acceptingLegacySpaceForm: true)
        } catch {
            throw _petrelLeafDecodeError("AT-URI", error, at: decoder.codingPath)
        }
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(uriString())
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension SpaceRef: PetrelJSONCodable {
    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> SpaceRef {
        let s = try decoder.decode(String.self)
        do {
            return try SpaceRef(uriString: s)
        } catch {
            throw _petrelLeafDecodeError("SpaceRef", error, at: decoder.codingPath)
        }
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(uriString())
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension URI: PetrelJSONCodable {
    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> URI {
        let s = try decoder.decode(String.self)
        do {
            return try URI(validating: s)
        } catch {
            throw _petrelLeafDecodeError("URI", error, at: decoder.codingPath)
        }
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
    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> CIDString {
        let s = try decoder.decode(String.self)
        do {
            return try CIDString(cidString: s)
        } catch {
            throw _petrelLeafDecodeError("CID", error, at: decoder.codingPath)
        }
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(string)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtocolDate: PetrelJSONCodable {
    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtocolDate {
        let s = try decoder.decode(String.self)
        do {
            return try ATProtocolDate(datetimeString: s)
        } catch {
            throw _petrelLeafDecodeError("datetime", error, at: decoder.codingPath)
        }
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
extension DID: PetrelJSONCodable {
    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> DID {
        let s = try decoder.decode(String.self)
        do {
            return try DID(didString: s)
        } catch {
            throw _petrelLeafDecodeError("DID", error, at: decoder.codingPath)
        }
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(didString())
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Handle: PetrelJSONCodable {
    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Handle {
        let s = try decoder.decode(String.self)
        do {
            return try Handle(handleString: s)
        } catch {
            throw _petrelLeafDecodeError("handle", error, at: decoder.codingPath)
        }
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(wireValue)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATIdentifier: PetrelJSONCodable {
    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATIdentifier {
        let s = try decoder.decode(String.self)
        do {
            return try ATIdentifier(string: s)
        } catch {
            throw _petrelLeafDecodeError("ATIdentifier", error, at: decoder.codingPath)
        }
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(wireValue)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension NSID: PetrelJSONCodable {
    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> NSID {
        let s = try decoder.decode(String.self)
        do {
            return try NSID(nsidString: s)
        } catch {
            throw _petrelLeafDecodeError("NSID", error, at: decoder.codingPath)
        }
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(nsidString())
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension RecordKey: PetrelJSONCodable {
    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> RecordKey {
        let s = try decoder.decode(String.self)
        do {
            return try RecordKey(keyString: s)
        } catch {
            throw _petrelLeafDecodeError("RecordKey", error, at: decoder.codingPath)
        }
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(value)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension TID: PetrelJSONCodable {
    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> TID {
        let s = try decoder.decode(String.self)
        do {
            return try TID(tidString: s)
        } catch {
            throw _petrelLeafDecodeError("TID", error, at: decoder.codingPath)
        }
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(originalString)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension LanguageCodeContainer: PetrelJSONCodable {
    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> LanguageCodeContainer {
        let s = try decoder.decode(String.self)
        do {
            return try LanguageCodeContainer(validating: s)
        } catch {
            throw _petrelLeafDecodeError("language tag", error, at: decoder.codingPath)
        }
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

// MARK: - Blob & Bytes

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Blob: PetrelJSONCodable {
    @usableFromInline
    internal enum _NewCodableFields: JSONOptimizedCodingField {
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
            var _field: _NewCodableFields?

            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                fieldCount += 1
                switch _field! {
                case .dollarType:
                    hasType = true
                    typeValue = try valueDecoder.decode(String.self)
                case .ref:
                    refValue = try valueDecoder.decode(ATProtoLink.self)
                case .mimeType:
                    mimeTypeValue = try valueDecoder.decode(String.self)
                case .size:
                    sizeValue = try valueDecoder.decode(Int.self)
                case .cid:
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
    internal enum _NewCodableFields: JSONOptimizedCodingField {
        case dollarBytes
        case unknown

        @_transparent
        @usableFromInline
        var staticString: StaticString {
            switch self {
            case .dollarBytes: "$bytes"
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

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> Bytes {
        _PetrelPureDecodeScope.markImpure()
        return try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var base64String: String?
            var _field: _NewCodableFields?
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                switch _field! {
                case .dollarBytes:
                    base64String = try valueDecoder.decode(String.self)
                case .unknown:
                    break
                }
            }
            guard let base64String else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Bytes missing '$bytes'")
            }
            guard let decoded = Bytes.decodeRFC4648Base64(base64String) else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "String is not RFC 4648 base64")
            }
            return Bytes(data: decoded)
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
    internal enum _NewCodableFields: JSONOptimizedCodingField {
        case id, type, serviceEndpoint, unknown

        @_transparent
        @usableFromInline
        var staticString: StaticString {
            switch self {
            case .id: "id"
            case .type: "type"
            case .serviceEndpoint: "serviceEndpoint"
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
            var _field: _NewCodableFields?
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                switch _field! {
                case .id: id = try valueDecoder.decode(String.self)
                case .type: type = try valueDecoder.decode(String.self)
                case .serviceEndpoint: serviceEndpoint = try valueDecoder.decode(String.self)
                case .unknown: break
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
    internal enum _NewCodableFields: JSONOptimizedCodingField {
        case id, type, controller, publicKeyMultibase, unknown

        @_transparent
        @usableFromInline
        var staticString: StaticString {
            switch self {
            case .id: "id"
            case .type: "type"
            case .controller: "controller"
            case .publicKeyMultibase: "publicKeyMultibase"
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
            var _field: _NewCodableFields?
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                switch _field! {
                case .id: id = try valueDecoder.decode(String.self)
                case .type: type = try valueDecoder.decode(String.self)
                case .controller: controller = try valueDecoder.decode(String.self)
                case .publicKeyMultibase: publicKeyMultibase = try valueDecoder.decode(String?.self)
                case .unknown: break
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
    private enum _NewCodableFields: JSONOptimizedCodingField {
        case context, id, alsoKnownAs, verificationMethod, service, unknown

        @_transparent
        var staticString: StaticString {
            switch self {
            case .context: "@context"
            case .id: "id"
            case .alsoKnownAs: "alsoKnownAs"
            case .verificationMethod: "verificationMethod"
            case .service: "service"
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
                var _field: Service._NewCodableFields?
                try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                    _field = try fieldDecoder.decode(Service._NewCodableFields.self)
                } andValue: { valueDecoder throws(CodingError.Decoding) in
                    switch _field! {
                    case .id:
                        id = try valueDecoder.decode(String.self)
                    case .type:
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
                        _ = try elemDecoder.decode(BlackHoleDecodable.self)
                    }
                }
            }
            return result
        }) {
        case let .success(arr):
            return arr
        case .failure:
            _ = try? decoder.decode(BlackHoleDecodable.self)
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
            var _field: _NewCodableFields?

            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                switch _field! {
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
    private enum _NewCodableFields: JSONOptimizedCodingField {
        case error, message, unknown

        @_transparent
        var staticString: StaticString {
            switch self {
            case .error: "error"
            case .message: "message"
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
            var _field: _NewCodableFields?
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                switch _field! {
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

        var prefersArbitraryPrecisionNumbers: Bool { false }
        func visitNone() throws(CodingError.Decoding) -> Any { NSNull() }
        func visit(_ bool: Bool) throws(CodingError.Decoding) -> Any { bool }
        func visit(_ int: Int) throws(CodingError.Decoding) -> Any { int }
        func visit(_ int: Int64) throws(CodingError.Decoding) -> Any { Int(int) }
        func visit(_ int: UInt64) throws(CodingError.Decoding) -> Any { Double(int) }
        func visit(_ double: Double) throws(CodingError.Decoding) -> Any { double }
        func visitArbitraryPrecisionNumber(_ span: UTF8Span) throws(CodingError.Decoding) -> Any {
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
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> Any { String(copying: buffer) }

        func visit(decoder: inout some JSONArrayDecoder & ~Escapable) throws(CodingError.Decoding) -> Any {
            var arr: [Any] = []
            try decoder.decodeEachElement { elem throws(CodingError.Decoding) in
                arr.append(try elem.decodeAny(_Visitor()))
            }
            return arr
        }

        func visit(decoder: inout some JSONDictionaryDecoder & ~Escapable) throws(CodingError.Decoding) -> Any {
            var dict: [String: Any] = [:]
            try decoder.decodeEachKeyAndValue { key, val throws(CodingError.Decoding) in
                dict[key] = try val.decodeAny(_Visitor())
            }
            return dict
        }
    }

    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> JSONValue {
        JSONValue(try decoder.decodeAny(_Visitor()))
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
