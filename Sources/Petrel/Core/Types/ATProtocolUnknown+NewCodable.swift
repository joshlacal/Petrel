import Foundation
import NewCodable
import PetrelCore

extension ATProtocolUnknown: _PetrelFastJSONCodable {
    @inlinable
    public static func _petrelFastDecodeJSON(from data: Data) throws -> Self? {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            return try PetrelJSON.decodeNewCodable(Self.self, from: data)
        }
        return nil
    }

    @inlinable
    public func _petrelFastEncodeJSON() throws -> Data? {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            return try PetrelJSON.encodeNewCodable(self)
        }
        return nil
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtocolUnknown: PetrelJSONCodable {
    @usableFromInline
    final class NewCodableEntryBox: Sendable {
        @usableFromInline
        let metatype: any (ATProtocolValue & PetrelJSONDecodable).Type

        @usableFromInline
        init<T: ATProtocolValue & PetrelJSONDecodable>(_ type: T.Type) {
            metatype = type
        }
    }

    static func _makeNewCodableEntryBox<T: ATProtocolValue & PetrelJSONDecodable>(
        _ type: T.Type
    ) -> NewCodableEntryBox {
        NewCodableEntryBox(type)
    }

    private static func _openDecodeBox<T: ATProtocolValue & PetrelJSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox {
        if let lexType = T.self as? any (ATProtocolValue & _LexiconObjectCodable & _LexiconObjectNewCodable).Type {
            return try _openDecodeLexiconBox(lexType, from: &decoder)
        }
        return _TypedRecordBox(try decoder.decode(T.self))
    }

    private static func _openDecodeLexiconBox<
        T: ATProtocolValue & _LexiconObjectCodable & _LexiconObjectNewCodable,
        D: JSONDecoderProtocol & ~Escapable
    >(
        _: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox {
        _LexiconTypedRecordBox(try decoder.decode(T.self))
    }

    private static func _decodeWithBox<D: JSONDecoderProtocol & ~Escapable>(
        _ box: NewCodableEntryBox,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox {
        try _openDecodeBox(box.metatype, from: &decoder)
    }

    @usableFromInline
    internal enum _PeekedTypeTag {
        case core(ATProtocolUnknown.Registry.CoreTypeID)
        case other(String)
    }

    @usableFromInline
    internal struct _PeekedTypeTagVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = _PeekedTypeTag
        @usableFromInline let allowCoreFastPath: Bool

        @inlinable
        init(allowCoreFastPath: Bool) {
            self.allowCoreFastPath = allowCoreFastPath
        }

        @inlinable
        internal func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> _PeekedTypeTag {
            if allowCoreFastPath, let coreID = ATProtocolUnknown.Registry.matchCoreTypeID(buffer) {
                return .core(coreID)
            }
            return .other(String(copying: buffer))
        }

        @inlinable
        internal func visitString(_ string: String) throws(CodingError.Decoding) -> _PeekedTypeTag {
            if allowCoreFastPath, let coreID = ATProtocolUnknown.Registry.matchCoreTypeID(string) {
                return .core(coreID)
            }
            return .other(string)
        }
    }

    @inline(never)
    @usableFromInline
    internal static func _decodeLazyObject<D: JSONDictionaryDecoder & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        var dict: [String: ATProtoData] = [:]
        if let hint = decoder.sizeHint {
            dict.reserveCapacity(hint)
        }
        let childVisitor = ATProtoData._ATProtoDataVisitor(depth: 1)
        try decoder.decodeEachKeyAndValue { key, valueDecoder throws(CodingError.Decoding) in
            ATProtoData._insertFirstWins(try valueDecoder.decodeAny(childVisitor), forKey: key, into: &dict)
        }
        return ATProtocolUnknown(data: try ATProtoData._finalizeDecodedObject(dict, from: decoder))
    }

    @inline(never)
    private static func _tryDecodeOverlayCandidate<D: JSONDictionaryDecoder & ~Escapable>(
        from decoder: inout D,
        typeValue: String
    ) throws(CodingError.Decoding) -> (
        pureResult: ATProtocolUnknown?,
        impureBox: _ATProtocolUnknownBox?,
        attemptedNC: Bool
    ) {
        guard let resolved = ATProtocolUnknown.registry.resolve(for: typeValue) else {
            return (nil, nil, false)
        }
        let canUseNewCodable: Bool
        switch resolved {
        case .core:
            canUseNewCodable = true
        case let .override(entry):
            canUseNewCodable = entry.newCodableBox is NewCodableEntryBox
        }
        guard canUseNewCodable else {
            return (nil, nil, false)
        }

        let pureBox = _PetrelPureBoxTLS.borrowReset()
        var candidateBox: _ATProtocolUnknownBox?
        var coreUnsupported = false
        let fastResult: Result<ATProtocolUnknown, CodingError.Decoding> =
            try decoder.withWrappingDecoder { d throws(CodingError.Decoding) in
                d.tryDecode { inner throws(CodingError.Decoding) in
                    let decodedBox: _ATProtocolUnknownBox
                    do {
                        decodedBox = try _PetrelPureDecodeScope.$current.withValue(pureBox) { () throws(CodingError.Decoding) in
                            switch resolved {
                            case let .core(coreType, _, _):
                                guard let value = try ATProtocolUnknown.Registry.decodeCoreNewCodable(
                                    coreType,
                                    from: &inner
                                ) else {
                                    coreUnsupported = true
                                    throw CodingError.dataCorrupted(debugDescription: "__petrel_nc_unsupported")
                                }
                                return value
                            case let .override(entry):
                                let box = entry.newCodableBox as! NewCodableEntryBox
                                return try ATProtocolUnknown._decodeWithBox(box, from: &inner)
                            }
                        }
                    } catch let decodeErr as CodingError.Decoding {
                        throw decodeErr
                    } catch {
                        throw CodingError.dataCorrupted(at: inner.codingPath, debugDescription: String(describing: error))
                    }

                    if resolved.isPureEligibleCoreType, pureBox.isPure {
                        return ATProtocolUnknown(_storage: .typed(decodedBox))
                    }
                    candidateBox = decodedBox
                    throw CodingError.dataCorrupted(debugDescription: "__petrel_impure_rewind")
                }
            }
        if case let .success(pureResult) = fastResult {
            return (pureResult, nil, !coreUnsupported)
        }
        return (nil, candidateBox, !coreUnsupported)
    }

    @inline(never)
    private static func _hydrateFallbackObject(
        rawData: ATProtoData,
        dict: [String: ATProtoData],
        peekedCoreID: ATProtocolUnknown.Registry.CoreTypeID?,
        peekedOtherType: String?,
        impureTypedCandidate: (typeValue: String?, coreID: ATProtocolUnknown.Registry.CoreTypeID?, box: _ATProtocolUnknownBox)?,
        attemptedNC: Bool
    ) -> ATProtocolUnknown {
        guard case .object = rawData,
              case let .string(typeValue)? = dict["$type"]
        else {
            return ATProtocolUnknown(data: rawData)
        }

        if let candidate = impureTypedCandidate {
            let matchesPeeked: Bool
            if let expectedType = candidate.typeValue {
                matchesPeeked = expectedType == typeValue
            } else if let expectedCoreID = candidate.coreID {
                matchesPeeked = ATProtocolUnknown.Registry.matchCoreTypeID(typeValue) == expectedCoreID
            } else {
                matchesPeeked = false
            }
            if matchesPeeked {
                if let cborVal = try? candidate.box.toCBORValue(),
                   ATProtoData.isSpecTolerantMatch(typed: ATProtoData.fromCBORValue(cborVal), raw: rawData)
                {
                    return ATProtocolUnknown(_storage: .typed(candidate.box))
                }
                return ATProtocolUnknown(data: rawData)
            }
        }

        guard let resolved = ATProtocolUnknown.registry.resolve(for: typeValue) else {
            return ATProtocolUnknown(data: rawData)
        }
        if attemptedNC {
            if let peekedOtherType, peekedOtherType == typeValue {
                return ATProtocolUnknown(data: rawData)
            }
            if let peekedCoreID, ATProtocolUnknown.Registry.matchCoreTypeID(typeValue) == peekedCoreID {
                return ATProtocolUnknown(data: rawData)
            }
        }

        let memDecoder = ATProtoDataDecoder(
            value: rawData,
            userInfo: _PetrelNewCodableStrictScope.isStrict
                ? [.atprotoStrictDecoding: true]
                : [:]
        )
        guard let box = resolved.typedBox(from: memDecoder),
              let cborVal = try? box.toCBORValue(),
              ATProtoData.isSpecTolerantMatch(typed: ATProtoData.fromCBORValue(cborVal), raw: rawData)
        else {
            return ATProtocolUnknown(data: rawData)
        }
        return ATProtocolUnknown(_storage: .typed(box))
    }

    @inline(never)
    @usableFromInline
    internal static func _decodeFallbackObject<D: JSONDictionaryDecoder & ~Escapable>(
        from decoder: inout D,
        peekedCoreID: ATProtocolUnknown.Registry.CoreTypeID?,
        peekedOtherType: String?,
        impureCandidateBox: _ATProtocolUnknownBox?,
        attemptedCoreNC: Bool
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        var impureTypedCandidate: (typeValue: String?, coreID: ATProtocolUnknown.Registry.CoreTypeID?, box: _ATProtocolUnknownBox)?
        if let impureCandidateBox {
            impureTypedCandidate = (peekedOtherType, peekedCoreID, impureCandidateBox)
        }
        var attemptedNC = attemptedCoreNC

        // Handle non-core or overridden `$type` via NewCodable overlay entry when available.
        if let typeValue = peekedOtherType, impureCandidateBox == nil {
            let attempt = try _tryDecodeOverlayCandidate(from: &decoder, typeValue: typeValue)
            if attempt.attemptedNC {
                attemptedNC = true
            }
            if let pureResult = attempt.pureResult {
                return pureResult
            }
            if let candidateBox = attempt.impureBox {
                impureTypedCandidate = (typeValue, nil, candidateBox)
            }
        }

        // Decode pure ATProtoData in a single pass.
        var dict: [String: ATProtoData] = [:]
        if let hint = decoder.sizeHint {
            dict.reserveCapacity(hint)
        }
        let childVisitor = ATProtoData._ATProtoDataVisitor(depth: 1)
        try decoder.decodeEachKeyAndValue { key, valueDecoder throws(CodingError.Decoding) in
            ATProtoData._insertFirstWins(try valueDecoder.decodeAny(childVisitor), forKey: key, into: &dict)
        }

        let rawData = try ATProtoData._finalizeDecodedObject(dict, from: decoder)
        return _hydrateFallbackObject(
            rawData: rawData,
            dict: dict,
            peekedCoreID: peekedCoreID,
            peekedOtherType: peekedOtherType,
            impureTypedCandidate: impureTypedCandidate,
            attemptedNC: attemptedNC
        )
    }

    @usableFromInline
    internal struct _UnknownVisitor: JSONDecodingVisitor {
        @usableFromInline typealias DecodedValue = ATProtocolUnknown

        @inlinable
        init() {}

        @inlinable var prefersArbitraryPrecisionNumbers: Bool { true }

        @inlinable
        func visitNone() throws(CodingError.Decoding) -> ATProtocolUnknown {
            ATProtocolUnknown(data: .null)
        }

        @inlinable
        func visit(_ bool: Bool) throws(CodingError.Decoding) -> ATProtocolUnknown {
            ATProtocolUnknown(data: .bool(bool))
        }

        @inlinable
        func visit(_ integer: Int) throws(CodingError.Decoding) -> ATProtocolUnknown {
            ATProtocolUnknown(data: .integer(integer))
        }

        @inlinable
        func visit(_ integer: Int64) throws(CodingError.Decoding) -> ATProtocolUnknown {
            ATProtocolUnknown(data: .integer(Int(integer)))
        }

        @inlinable
        func visit(_ integer: UInt64) throws(CodingError.Decoding) -> ATProtocolUnknown {
            if let exact = Int(exactly: integer) {
                return ATProtocolUnknown(data: .integer(exact))
            }
            throw CodingError.dataCorrupted(
                debugDescription: "Unsigned integer \(integer) exceeds the signed 64-bit integer range"
            )
        }

        @inlinable
        func visit(_ double: Double) throws(CodingError.Decoding) -> ATProtocolUnknown {
            guard double.isFinite else {
                throw CodingError.dataCorrupted(debugDescription: "Non-finite JSON number")
            }
            if double == double.rounded(.towardZero) {
                if let exact = Int(exactly: double) {
                    return ATProtocolUnknown(data: .integer(exact))
                }
                throw CodingError.dataCorrupted(debugDescription: "Integer exceeds the signed 64-bit integer range")
            }
            if _PetrelNewCodableStrictScope.isStrict {
                throw CodingError.dataCorrupted(
                    debugDescription: "Floating-point number is not allowed in strict AT Protocol decoding"
                )
            }
            return ATProtocolUnknown(data: .float(double))
        }

        @inlinable
        func visitArbitraryPrecisionNumber(_ span: UTF8Span) throws(CodingError.Decoding) -> ATProtocolUnknown {
            ATProtocolUnknown(data: try ATProtoData._decodeNumberSpan(span.span, at: CodingPath([])))
        }

        @inlinable
        func visitArbitraryPrecisionNumber(_ string: String) throws(CodingError.Decoding) -> ATProtocolUnknown {
            ATProtocolUnknown(data: try ATProtoData._decodeNumberString(string, at: CodingPath([])))
        }

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> ATProtocolUnknown {
            ATProtocolUnknown(data: .string(String(copying: buffer)))
        }

        @inlinable
        func visit(decoder: inout some JSONArrayDecoder & ~Escapable) throws(CodingError.Decoding) -> ATProtocolUnknown {
            var array: [ATProtoData] = []
            if let hint = decoder.sizeHint {
                array.reserveCapacity(hint)
            }
            let childVisitor = ATProtoData._ATProtoDataVisitor(depth: 1)
            try decoder.decodeEachElement { elemDecoder throws(CodingError.Decoding) in
                array.append(try elemDecoder.decodeAny(childVisitor))
            }
            return ATProtocolUnknown(data: .array(array))
        }

        @inlinable
        func visit(decoder: inout some JSONDictionaryDecoder & ~Escapable) throws(CodingError.Decoding) -> ATProtocolUnknown {
            // Lazy mode: skip `$type` peek & registry lookup completely.
            if _PetrelUnknownModeScope.isLazy {
                return try ATProtocolUnknown._decodeLazyObject(from: &decoder)
            }

            // Eager mode: peek `$type` via zero-alloc `UTF8Span` visitor when not nested inside
            // an outer speculative decode (guarantees O(depth) on deeply nested open unions).
            if _PetrelPureDecodeScope.current == nil {
                let allowCore = !ATProtocolUnknown.registry.hasCoreOverrideFast
                let peekedTag = try? decoder.peekField(key: "$type") { d throws(CodingError.Decoding) in
                    try d.decodeString(_PeekedTypeTagVisitor(allowCoreFastPath: allowCore))
                }
                switch peekedTag {
                case let .core(coreID):
                    let pureBox = _PetrelPureBoxTLS.borrowReset()
                    var candidateBox: _ATProtocolUnknownBox?
                    var coreUnsupported = false
                    let isPureEligible = ATProtocolUnknown.Registry.isPureEligibleCoreType(coreID)
                    let fastResult: Result<ATProtocolUnknown, CodingError.Decoding> =
                        try decoder.withWrappingDecoder { d throws(CodingError.Decoding) in
                            d.tryDecode { inner throws(CodingError.Decoding) in
                                let decodedBox: _ATProtocolUnknownBox
                                do {
                                    decodedBox = try _PetrelPureDecodeScope.$current.withValue(pureBox) { () throws(CodingError.Decoding) in
                                        guard let value = try ATProtocolUnknown.Registry.decodeCoreNewCodable(
                                            coreID,
                                            from: &inner
                                        ) else {
                                            coreUnsupported = true
                                            throw CodingError.dataCorrupted(debugDescription: "__petrel_nc_unsupported")
                                        }
                                        return value
                                    }
                                } catch let decodeErr as CodingError.Decoding {
                                    throw decodeErr
                                } catch {
                                    throw CodingError.dataCorrupted(at: inner.codingPath, debugDescription: String(describing: error))
                                }

                                if isPureEligible, pureBox.isPure {
                                    return ATProtocolUnknown(_storage: .typed(decodedBox))
                                }
                                candidateBox = decodedBox
                                throw CodingError.dataCorrupted(debugDescription: "__petrel_impure_rewind")
                            }
                        }
                    if case let .success(pureResult) = fastResult {
                        return pureResult
                    }
                    return try ATProtocolUnknown._decodeFallbackObject(
                        from: &decoder,
                        peekedCoreID: coreID,
                        peekedOtherType: nil,
                        impureCandidateBox: candidateBox,
                        attemptedCoreNC: !coreUnsupported
                    )

                case let .other(typeValue):
                    return try ATProtocolUnknown._decodeFallbackObject(
                        from: &decoder,
                        peekedCoreID: nil,
                        peekedOtherType: typeValue,
                        impureCandidateBox: nil,
                        attemptedCoreNC: false
                    )

                case nil:
                    return try ATProtocolUnknown._decodeFallbackObject(
                        from: &decoder,
                        peekedCoreID: nil,
                        peekedOtherType: nil,
                        impureCandidateBox: nil,
                        attemptedCoreNC: false
                    )
                }
            }

            return try ATProtocolUnknown._decodeFallbackObject(
                from: &decoder,
                peekedCoreID: nil,
                peekedOtherType: nil,
                impureCandidateBox: nil,
                attemptedCoreNC: false
            )
        }
    }

    @usableFromInline
    internal struct _RawJSONTypeTagPeek: JSONDecodable {
        @usableFromInline let typeID: String?

        @inlinable
        internal init(typeID: String?) {
            self.typeID = typeID
        }

        @inlinable
        internal static func decode<D: JSONDecoderProtocol & ~Escapable>(
            from decoder: inout D
        ) throws(CodingError.Decoding) -> Self {
            try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
                // Duplicate `$type` keys: the FIRST occurrence wins, matching the eager
                // `peekField` path, `ATProtoData` object decoding, and Foundation's JSONDecoder.
                var found: String?
                var sawType = false
                var isType = false
                try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in
                    isType = !sawType && fieldDecoder.matches("$type")
                } andValue: { valueDecoder throws(CodingError.Decoding) in
                    if isType {
                        sawType = true
                        switch valueDecoder.tryDecode({ d throws(CodingError.Decoding) in
                            try d.decode(String.self)
                        }) {
                        case let .success(tag):
                            found = tag
                        case .failure:
                            found = nil
                        }
                    }
                }
                return Self(typeID: found)
            }
        }
    }

    internal static func _decodeRawJSONToDataNC(
        _ bytes: [UInt8],
        strict: Bool
    ) throws -> ATProtoData {
        try PetrelJSON.decodeNewCodable(ATProtoData.self, from: bytes.span.bytes, strict: strict)
    }

    internal static func _peekRawJSONTypeIdentifierNC(_ bytes: [UInt8]) -> String? {
        (try? NewJSONDecoder().decode(_RawJSONTypeTagPeek.self, from: bytes.span.bytes))?.typeID
    }

    internal static func _openDecodeRawJSONNC<T: PetrelJSONDecodable, R>(
        _: T.Type,
        bytes: [UInt8],
        strict: Bool,
        as _: R.Type
    ) throws -> R {
        try PetrelJSON.decodeNewCodable(T.self, from: bytes.span.bytes, strict: strict) as! R
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        _PetrelPureDecodeScope.markImpure()
        if _PetrelUnknownModeScope.isLazy, !_PetrelNewCodableStrictScope.isStrict {
            return ATProtocolUnknown(_storage: .rawJSON(try decoder.decodeRawJSONBytes()))
        }
        return try decoder.decodeAny(_UnknownVisitor())
    }

    public static func decode(
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        _PetrelPureDecodeScope.markImpure()
        if _PetrelUnknownModeScope.isLazy, !_PetrelNewCodableStrictScope.isStrict {
            return ATProtocolUnknown(_storage: .rawJSON(try decoder.decodeRawJSONBytes()))
        }
        return try decoder.decodeAny(_UnknownVisitor())
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        switch _storage {
        case let .typed(box):
            try box.encodeNewCodable(to: &encoder)
        case let .data(raw):
            try raw.encode(to: &encoder)
        case let .rawJSON(bytes):
            // Lazy captures come from `decodeRawJSONBytes()`, which validated the bytes as one
            // complete JSON value; they are re-emitted verbatim (not canonicalized).
            try encoder.encodeUncheckedRawJSON(bytes.span)
        }
    }
}
