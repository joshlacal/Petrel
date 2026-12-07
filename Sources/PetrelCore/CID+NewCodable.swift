import Foundation
import NewCodable

// MARK: - ATProtoLink

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtoLink: PetrelJSONCodable {
    @usableFromInline
    internal enum _NewCodableFields: JSONOptimizedCodingField {
        case dollarLink
        case unknown

        @_transparent
        @usableFromInline
        var staticString: StaticString {
            switch self {
            case .dollarLink: "$link"
            case .unknown: fatalError()
            }
        }

        @inlinable
        static func field(for key: UTF8Span) throws(CodingError.Decoding) -> _NewCodableFields {
            switch UTF8SpanComparator(key) {
            case "$link": .dollarLink
            default: .unknown
            }
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtoLink {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var cidString: String?
            var fieldCount = 0
            var _field: _NewCodableFields?
            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                fieldCount += 1
                switch _field! {
                case .dollarLink:
                    cidString = try valueDecoder.decode(String.self)
                case .unknown:
                    break
                }
            }
            guard let cidString else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "ATProtoLink: missing required field '$link'")
            }
            do {
                let link = try ATProtoLink(cidString: cidString)
                if fieldCount != 1 {
                    _PetrelPureDecodeScope.markImpure()
                }
                return link
            } catch {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "Invalid ATProtoLink CID: \(error)")
            }
        }
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        do {
            try Self.validate(cid)
        } catch {
            throw CodingError.invalidEncodedValue(valueDescription: String(describing: error), at: encoder.codingPath)
        }
        try encoder.encodeDictionary { d throws(CodingError.Encoding) in
            try d.encode(field: _NewCodableFields.dollarLink, value: cid.string)
        }
    }
}

// MARK: - CID

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension CID: PetrelJSONCodable {
    @usableFromInline
    internal struct _CIDVisitor: JSONDecodingVisitor {
        @usableFromInline typealias DecodedValue = CID

        @inlinable init() {}

        @inlinable
        var prefersArbitraryPrecisionNumbers: Bool { false }

        @inlinable
        func visit(_ bool: Bool) throws(CodingError.Decoding) -> CID {
            throw CodingError.dataCorrupted(debugDescription: "Expected CID string or $link object, got Bool")
        }

        @inlinable
        func visitNone() throws(CodingError.Decoding) -> CID {
            throw CodingError.dataCorrupted(debugDescription: "Expected CID string or $link object, got null")
        }

        @inlinable
        func visitArbitraryPrecisionNumber(_ span: UTF8Span) throws(CodingError.Decoding) -> CID {
            throw CodingError.dataCorrupted(debugDescription: "Expected CID string or $link object, got number")
        }

        @inlinable
        func visitArbitraryPrecisionNumber(_ string: String) throws(CodingError.Decoding) -> CID {
            throw CodingError.dataCorrupted(debugDescription: "Expected CID string or $link object, got number")
        }

        @inlinable
        func visit(decoder: inout some JSONArrayDecoder & ~Escapable) throws(CodingError.Decoding) -> CID {
            throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "Expected CID string or $link object, got array")
        }

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> CID {
            let s = String(copying: buffer)
            do {
                return try CID.parse(s)
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid CID string: \(error)")
            }
        }

        @inlinable
        func visit(decoder: inout some JSONDictionaryDecoder & ~Escapable) throws(CodingError.Decoding) -> CID {
            var cidString: String?
            var _field: ATProtoLink._NewCodableFields?
            try decoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(ATProtoLink._NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                switch _field! {
                case .dollarLink:
                    cidString = try valueDecoder.decode(String.self)
                case .unknown:
                    break
                }
            }
            guard let cidString else {
                throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "CID object missing '$link'")
            }
            do {
                return try CID.parse(cidString)
            } catch {
                throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "Invalid CID: \(error)")
            }
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> CID {
        try decoder.decodeAny(_CIDVisitor())
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeString(string)
    }
}
