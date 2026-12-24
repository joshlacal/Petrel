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

// MARK: - DAG-CBOR Conformances (ATProtoLink & CID)

extension ATProtoLink: _PetrelFastDAGCBORCodable {
    @_optimize(size)
    public static func _petrelFastDecodeDAGCBOR(from bytes: RawSpan) throws -> ATProtoLink? {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            return try PetrelDAGCBOR._fastDecodeHook(ATProtoLink.self, from: bytes)
        }
        return nil
    }

    @_optimize(size)
    public func _petrelFastEncodeDAGCBOR() throws -> Data? {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            return try PetrelDAGCBOR._fastEncodeHook(self)
        }
        return nil
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtoLink: PetrelCBORCodable {
    @usableFromInline
    struct _Tag42BytesVisitor: DecodingBytesVisitor {
        @usableFromInline typealias DecodedValue = ATProtoLink

        @inlinable init() {}

        @inlinable
        func visitBytes(_ bytes: RawSpan) throws(CodingError.Decoding) -> ATProtoLink {
            guard bytes.byteCount > 1 else {
                throw CodingError.dataCorrupted(debugDescription: "Tag 42 payload must start with 0x00 and have length > 1")
            }
            return try bytes.withUnsafeBytes { rawBuf throws(CodingError.Decoding) in
                guard rawBuf[0] == 0x00 else {
                    throw CodingError.dataCorrupted(debugDescription: "Tag 42 payload must start with 0x00")
                }
                let slice = UnsafeRawBufferPointer(rebasing: rawBuf.dropFirst())
                let cidSpan = RawSpan(_unsafeBytes: slice)
                do {
                    let parsed = try CID(bytes: cidSpan)
                    try ATProtoLink.validate(parsed)
                    return ATProtoLink(cid: parsed)
                } catch {
                    throw CodingError.dataCorrupted(debugDescription: "Invalid ATProtoLink CID: \(error)")
                }
            }
        }

        @inlinable
        func visitBytes(_ bytes: [UInt8]) throws(CodingError.Decoding) -> ATProtoLink {
            try visitBytes(bytes.span.bytes)
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> ATProtoLink {
        let cid: CID = try decoder.decodeTaggedBytes(expectedTag: 42, prefixByte: 0x00) { rawBytes throws(CodingError.Decoding) in
            do {
                let parsed = try CID(bytes: rawBytes)
                try ATProtoLink.validate(parsed)
                return parsed
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid ATProtoLink CID: \(error)")
            }
        }
        return ATProtoLink(cid: cid)
    }

    @inlinable
    public static func decode<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> ATProtoLink {
        try decoder.decodeTag { tag, inner throws(CodingError.Decoding) in
            guard tag == 42 else {
                throw CodingError.dataCorrupted(at: inner.codingPath, debugDescription: "Invalid CID encoding: expected tag 42, got \(tag)")
            }
            return try decodeTag42Payload(from: &inner)
        }
    }

    @inlinable
    package static func decodeTag42Payload<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> ATProtoLink {
        try decoder.decodeBytes(visitor: _Tag42BytesVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        do {
            try Self.validate(cid)
        } catch let error as DAGCBORError {
            throw CodingError.invalidEncodedValue(
                valueDescription: "ATProtoLink",
                at: encoder.codingPath,
                debugDescription: "Invalid ATProtoLink CID: \(error)"
            )
        } catch {
            throw CodingError.invalidEncodedValue(
                valueDescription: "ATProtoLink",
                at: encoder.codingPath,
                debugDescription: "Invalid ATProtoLink CID: \(error)"
            )
        }

        if cid.multihash.digest.count == 32 {
            var buf = InlineArray<36, UInt8>(repeating: 0)
            buf[0] = 0x01
            buf[1] = cid.codec.rawValue
            buf[2] = cid.multihash.algorithm
            buf[3] = cid.multihash.length
            cid.multihash.digest.withUnsafeBytes { rawBuf in
                if let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    for i in 0 ..< 32 {
                        buf[4 &+ i] = ptr[i]
                    }
                }
            }
            try encoder.encodeTaggedBytes(tag: 42, prefixByte: 0x00, buf.span.bytes)
            return
        }

        let cidBytes = cid.bytes
        try encoder.encodeTaggedBytes(tag: 42, prefixByte: 0x00, cidBytes.bytes)
    }
}

extension CID: _PetrelFastDAGCBORCodable {
    @_optimize(size)
    public static func _petrelFastDecodeDAGCBOR(from bytes: RawSpan) throws -> CID? {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            return try PetrelDAGCBOR._fastDecodeHook(CID.self, from: bytes)
        }
        return nil
    }

    @_optimize(size)
    public func _petrelFastEncodeDAGCBOR() throws -> Data? {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            return try PetrelDAGCBOR._fastEncodeHook(self)
        }
        return nil
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension CID: PetrelCBORCodable {
    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> CID {
        try decoder.decodeString(_CIDStringVisitor())
    }

    @inlinable
    public static func decode<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> CID {
        try decoder.decodeString(_CIDStringVisitor())
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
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
