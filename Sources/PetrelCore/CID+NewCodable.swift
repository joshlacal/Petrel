import Foundation
import SIMDSerialization

// MARK: - ATProtoLink

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtoLink: PetrelJSONCodable {
    @usableFromInline
    enum _NewCodableFields: JSONOptimizedCodingField, _JSONRawKeyDecodingField {
        case dollarLink
        case unknown

        @_transparent
        @usableFromInline
        var staticString: StaticString {
            switch self {
            case .dollarLink: "$link"
            // Invariant: `.unknown` comes only from decode-side key lookup; encoders never write it.
            case .unknown: fatalError()
            }
        }

        @usableFromInline
        static func _fieldRawBytes(_ _base: UnsafePointer<UInt8>, count _count: Int) throws(CodingError.Decoding) -> _NewCodableFields {
            #if _endian(little)
            if _count == 5, _NewCodableMacroSupport.loadPacked5to7(_base, count: 5) == 0x6B6E_696C_6E69_6C24 {
                return .dollarLink
            }
            #else
            if _count == 5, _NewCodableMacroSupport.rawBytesEqual(_base, "$link", count: 5) {
                return .dollarLink
            }
            #endif
            return .unknown
        }
    }

    @usableFromInline
    struct _LinkStringVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = CID

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> CID {
            do {
                let cid = try CID.parse(utf8: buffer.span)
                try ATProtoLink.validate(cid)
                return cid
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid ATProtoLink CID: \(error)")
            }
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> CID {
            do {
                let cid = try CID.parse(string)
                try ATProtoLink.validate(cid)
                return cid
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid ATProtoLink CID: \(error)")
            }
        }
    }

    @inlinable
    @_optimize(size)
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtoLink {
        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
            var parsedCID: CID?
            var seenDollarLink = false
            var fieldCount = 0
            var _field: _NewCodableFields = .unknown
            try structDecoder._decodeEachFieldCompact { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(_NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                fieldCount += 1
                switch _field {
                case .dollarLink:
                    guard !seenDollarLink else { return }
                    seenDollarLink = true
                    parsedCID = try valueDecoder.decodeString(_LinkStringVisitor())
                case .unknown:
                    break
                }
            }
            guard let parsedCID else {
                throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "ATProtoLink: missing required field '$link'")
            }
            if fieldCount != 1 {
                _PetrelPureDecodeScope.markImpure()
            }
            return ATProtoLink(cid: parsedCID)
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> ATProtoLink {
        try decoder._decodeStructFast { _d, _c throws(CodingError.Decoding) in
            var parsedCID: CID?
            var seenDollarLink = false
            var fieldCount = 0
            if _d._tryMatchSpecKey("\"$link\":", cursor: _c) {
                seenDollarLink = true
                fieldCount = 1
                parsedCID = try _d.decodeString(_LinkStringVisitor())
                _c.hasMore = try _d._advanceObjectField(&_c)
                if _fastPath(!_c.hasMore), let cid = parsedCID {
                    return ATProtoLink(cid: cid)
                }
            }
            while _c.hasMore {
                fieldCount &+= 1
                switch try _d._readFieldKey(_NewCodableFields.self) {
                case .dollarLink:
                    if seenDollarLink {
                        try _d._skipUnknownValue(&_c)
                    } else {
                        seenDollarLink = true
                        parsedCID = try _d.decodeString(_LinkStringVisitor())
                    }
                case .unknown:
                    try _d._skipUnknownValue(&_c)
                }
                _c.hasMore = try _d._advanceObjectField(&_c)
            }
            guard let parsedCID else {
                throw CodingError.dataCorrupted(at: _d.codingPath, debugDescription: "ATProtoLink: missing required field '$link'")
            }
            if fieldCount != 1 {
                _PetrelPureDecodeScope.markImpure()
            }
            return ATProtoLink(cid: parsedCID)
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
            d._reserveCompactCapacity(76)
            try d._encodePreformatted("\"$link\":", value: cid)
        }
    }
}

// MARK: - CID

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension CID: PetrelJSONCodable {
    @usableFromInline
    struct _CIDStringVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = CID

        @inlinable init() {}

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> CID {
            do {
                return try CID.parse(utf8: buffer.span)
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid CID: \(error)")
            }
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> CID {
            do {
                return try CID.parse(string)
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid CID: \(error)")
            }
        }
    }

    @usableFromInline
    struct _CIDVisitor: JSONDecodingVisitor {
        @usableFromInline typealias DecodedValue = CID

        @inlinable init() {}

        @inlinable
        var prefersArbitraryPrecisionNumbers: Bool {
            false
        }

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
            do {
                return try CID.parse(utf8: buffer.span)
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid CID string: \(error)")
            }
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> CID {
            do {
                return try CID.parse(string)
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid CID string: \(error)")
            }
        }

        @inlinable
        func visit(decoder: inout some JSONDictionaryDecoder & ~Escapable) throws(CodingError.Decoding) -> CID {
            var parsedCID: CID?
            var seenDollarLink = false
            var _field: ATProtoLink._NewCodableFields = .unknown
            try decoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                _field = try fieldDecoder.decode(ATProtoLink._NewCodableFields.self)
            } andValue: { valueDecoder throws(CodingError.Decoding) in
                switch _field {
                case .dollarLink:
                    guard !seenDollarLink else { return }
                    seenDollarLink = true
                    parsedCID = try valueDecoder.decodeString(_CIDStringVisitor())
                case .unknown:
                    break
                }
            }
            guard let parsedCID else {
                throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "CID object missing '$link'")
            }
            return parsedCID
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
        if multihash.digest.count <= 64 {
            var buf = InlineArray<112, UInt8>(repeating: 0)
            let written = writeUTF8Base32(into: &buf)
            try buf.span.extracting(0 ..< written).withUnsafeBufferPointer { raw throws(CodingError.Encoding) in
                let utf8 = UTF8Span(unchecked: Span<UInt8>(_unsafeStart: raw.baseAddress!, count: written), isKnownASCII: true)
                try encoder.encodeString(utf8)
            }
            return
        }
        try encoder.encodeString(string)
    }
}
