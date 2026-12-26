import Foundation
import PetrelCore
import SIMDSerialization

extension ATProtocolUnknown: _PetrelFastJSONCodable {
    @_optimize(size)
    public static func _petrelFastDecodeJSON(from data: Data) throws -> Self? {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            return try PetrelJSON._fastDecodeHook(Self.self, from: data)
        }
        return nil
    }

    @_optimize(size)
    public func _petrelFastEncodeJSON() throws -> Data? {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            return try PetrelJSON._fastEncodeHook(self)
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
        if let lexType = T.self as? any(ATProtocolValue & _LexiconObjectCodable & _LexiconObjectNewCodable).Type {
            return try _openDecodeLexiconBox(lexType, from: &decoder)
        }
        return try _TypedRecordBox(decoder.decode(T.self))
    }

    private static func _openDecodeLexiconBox<
        T: ATProtocolValue & _LexiconObjectCodable & _LexiconObjectNewCodable,
        D: JSONDecoderProtocol & ~Escapable
    >(
        _: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox {
        try _LexiconTypedRecordBox(decoder.decode(T.self))
    }

    private static func _decodeWithBox<D: JSONDecoderProtocol & ~Escapable>(
        _ box: NewCodableEntryBox,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox {
        try _openDecodeBox(box.metatype, from: &decoder)
    }

    @usableFromInline
    enum _PeekedTypeTag {
        case core(ATProtocolUnknown.Registry.CoreTypeID)
        case other(String)
    }

    @usableFromInline
    struct _PeekedTypeTagVisitor: DecodingStringVisitor {
        @usableFromInline typealias DecodedValue = _PeekedTypeTag
        @usableFromInline let allowCoreFastPath: Bool

        @inlinable
        init(allowCoreFastPath: Bool) {
            self.allowCoreFastPath = allowCoreFastPath
        }

        @inlinable
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> _PeekedTypeTag {
            if allowCoreFastPath, let coreID = ATProtocolUnknown.Registry.matchCoreTypeID(buffer) {
                return .core(coreID)
            }
            return .other(String(copying: buffer))
        }

        @inlinable
        func visitString(_ string: String) throws(CodingError.Decoding) -> _PeekedTypeTag {
            if allowCoreFastPath, let coreID = ATProtocolUnknown.Registry.matchCoreTypeID(string) {
                return .core(coreID)
            }
            return .other(string)
        }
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
        peekedCoreID: ATProtocolUnknown.Registry.CoreTypeID?,
        peekedOtherType: String?,
        impureTypedCandidate: (typeValue: String?, coreID: ATProtocolUnknown.Registry.CoreTypeID?, box: _ATProtocolUnknownBox)?,
        attemptedNC: Bool
    ) -> ATProtocolUnknown {
        guard case let .object(dict) = rawData,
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
    static func _decodeFallbackObject<D: JSONDictionaryDecoder & ~Escapable>(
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

        // Decode unregistered/fallback objects via the uniform strict iterative `ATProtoData`
        // path so unknown `$type`s, impure records, and invalid typed candidates enforce
        // strict RFC 8259 trailing-comma rejection and O(1) stack / O(n) time bounds at
        // every nesting depth `0..64`. (Pure registered-`$type` records hydrate on the hot
        // typed `JSONDecodable` path in `_decodeEagerObject` and remain lenient on single
        // trailing commas, matching Foundation.)
        //
        // A record nested deeper than `ATProtoData.maxDecodingDepth` comes back as a
        // decoding-failure placeholder (lenient mode) so it cannot fail the enclosing response.
        let (rawData, degraded) = try decoder.withWrappingDecoder { d throws(CodingError.Decoding) in
            try ATProtoData._decodeSlotIteratively(from: &d)
        }
        if degraded {
            return ATProtocolUnknown(data: rawData)
        }
        return _hydrateFallbackObject(
            rawData: rawData,
            peekedCoreID: peekedCoreID,
            peekedOtherType: peekedOtherType,
            impureTypedCandidate: impureTypedCandidate,
            attemptedNC: attemptedNC
        )
    }

    /// Eagerly decodes a JSON object into `ATProtocolUnknown`.
    ///
    /// Trailing-comma policy:
    /// - Pure registered-`$type` records (e.g. `app.bsky.feed.post`, including records carrying
    ///   valid non-float `extraFields` strictly below `ATProtoData.maxDecodingDepth`) hydrate directly
    ///   in a single pass on the hot typed `JSONDecodable` path (`decodeCoreNewCodable` / overlay
    ///   `NewCodableEntryBox`). Their outer object remains **lenient** on a single trailing comma
    ///   (matching direct typed decode and Foundation), while each `extraFields` value is parsed
    ///   via strict RFC 8259 `ATProtoData._decodeExtraFieldValue`.
    /// - Unregistered `$type` objects, impure/fallback objects (records with floating-point
    ///   `extraFields`, duplicate unknown keys, deep `extraFields` reaching `maxDecodingDepth`,
    ///   lenient optional degradation, or legacy/extra-key blobs/links/bytes), and non-object
    ///   inputs route through `ATProtoData._decodeIteratively` and strictly reject trailing commas
    ///   at every nesting depth `0..64`.
    @inlinable
    static func _decodeEagerObject<D: JSONDictionaryDecoder & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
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

    @usableFromInline
    struct _RawJSONTypeTagPeek: JSONDecodable {
        @usableFromInline let typeID: String?

        @inlinable
        init(typeID: String?) {
            self.typeID = typeID
        }

        @inlinable
        static func decode<D: JSONDecoderProtocol & ~Escapable>(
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

    static func _decodeRawJSONToDataNC(
        _ bytes: [UInt8],
        strict: Bool
    ) throws -> ATProtoData {
        try PetrelJSON.decodeNewCodable(ATProtoData.self, from: bytes.span.bytes, strict: strict)
    }

    static func _peekRawJSONTypeIdentifierNC(_ bytes: [UInt8]) -> String? {
        (try? _petrelNewJSONDecoder().decode(_RawJSONTypeTagPeek.self, from: bytes.span.bytes))?.typeID
    }

    static func _openDecodeRawJSONNC<T: PetrelJSONDecodable, R>(
        _: T.Type,
        bytes: [UInt8],
        strict: Bool,
        as _: R.Type
    ) throws -> R {
        try PetrelJSON.decodeNewCodable(T.self, from: bytes.span.bytes, strict: strict) as! R
    }

    /// Shared `NewCodable` entry point for `ATProtocolUnknown`.
    ///
    /// - `.lazy` captures raw bytes via strict RFC 8259 `decodeRawJSONBytes()` (or decodes
    ///   strict `ATProtoData` under `decodeStrict`), rejecting trailing commas at all depths `0..64`.
    /// - `.eager` keeps registered-`$type` typed records without `extraFields` on the lenient
    ///   typed hot path (matching Foundation), while unregistered/fallback objects, arrays,
    ///   and scalars route through `ATProtoData` (strict RFC 8259 at all depths `0..64`).
    @inlinable
    @inline(__always)
    static func _decodeImpl<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        _PetrelPureDecodeScope.markImpure()
        if _PetrelUnknownModeScope.isLazy {
            if _PetrelNewCodableStrictScope.isStrict {
                return try ATProtocolUnknown(data: ATProtoData.decode(from: &decoder))
            }
            if _PetrelUnknownModeScope.isMaterializingGeneric {
                // Same slot builder the eager fallback uses: full AT data model checks, and an
                // over-deep value degrades to a placeholder as it does under Foundation.
                return try ATProtocolUnknown(data: ATProtoData._decodeSlotIteratively(from: &decoder).data)
            }
            return try ATProtocolUnknown(_storage: .rawJSON(decoder.decodeRawJSONBytes()))
        }
        var enteredObject = false
        let objectResult = decoder.tryDecode { d throws(CodingError.Decoding) in
            try d.decodeStruct { dictDecoder throws(CodingError.Decoding) in
                enteredObject = true
                return try ATProtocolUnknown._decodeEagerObject(from: &dictDecoder)
            }
        }
        switch objectResult {
        case let .success(value):
            return value
        case let .failure(error):
            if enteredObject {
                throw error
            }
            return try ATProtocolUnknown(data: ATProtoData._decodeSlotIteratively(from: &decoder).data)
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        try _decodeImpl(from: &decoder)
    }

    public static func decode(
        from decoder: inout JSONParserDecoder
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        try _decodeImpl(from: &decoder)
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
        case let .rawDAGCBOR(data):
            let rawData: ATProtoData
            do {
                rawData = try Self._decodeRawDAGCBORToData(data)
            } catch {
                throw CodingError.invalidEncodedValue(
                    valueDescription: String(describing: error),
                    at: encoder.codingPath,
                    debugDescription: String(describing: error)
                )
            }
            try rawData.encode(to: &encoder)
        }
    }
}

// MARK: - DAG-CBOR Support & Conformances (ATProtocolUnknown)

extension ATProtocolUnknown: _PetrelFastDAGCBORCodable {
    @_optimize(size)
    public static func _petrelFastDecodeDAGCBOR(from bytes: RawSpan) throws -> Self? {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            return try PetrelDAGCBOR._fastDecodeHook(Self.self, from: bytes)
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
extension ATProtocolUnknown: PetrelCBORCodable {
    @inline(never)
    @usableFromInline
    static func _decodeDAGCBORFallbackObject<D: CBORDictionaryDecoder & ~Escapable>(
        from decoder: inout D,
        peekedCoreID: ATProtocolUnknown.Registry.CoreTypeID?,
        peekedOtherType: String?,
        impureCandidateBox: _ATProtocolUnknownBox?,
        attemptedCoreCBOR: Bool
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        var impureTypedCandidate: (typeValue: String?, coreID: ATProtocolUnknown.Registry.CoreTypeID?, box: _ATProtocolUnknownBox)?
        if let impureCandidateBox {
            impureTypedCandidate = (peekedOtherType, peekedCoreID, impureCandidateBox)
        }
        let (rawData, degraded) = try decoder.withWrappingDecoder { d throws(CodingError.Decoding) in
            try ATProtoData._decodeCBORSlotIteratively(from: &d)
        }
        if degraded {
            return ATProtocolUnknown(data: rawData)
        }
        return _hydrateFallbackObject(
            rawData: rawData,
            peekedCoreID: peekedCoreID,
            peekedOtherType: peekedOtherType,
            impureTypedCandidate: impureTypedCandidate,
            attemptedNC: attemptedCoreCBOR
        )
    }

    @inlinable
    static func _decodeEagerDAGCBORObject<D: CBORDictionaryDecoder & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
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
                do {
                    return try decoder.withWrappingDecoder { inner throws(CodingError.Decoding) in
                        let decodedBox: _ATProtocolUnknownBox
                        do {
                            decodedBox = try _PetrelPureDecodeScope.$current.withValue(pureBox) { () throws(CodingError.Decoding) in
                                guard let value = try ATProtocolUnknown.Registry.decodeCoreDAGCBOR(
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
                } catch {
                    // A throwing speculative decode leaves the enclosing map at its original
                    // position so the fallback can capture all fields, including the type tag.
                    return try ATProtocolUnknown._decodeDAGCBORFallbackObject(
                        from: &decoder,
                        peekedCoreID: coreID,
                        peekedOtherType: nil,
                        impureCandidateBox: candidateBox,
                        attemptedCoreCBOR: !coreUnsupported
                    )
                }

            case let .other(typeValue):
                return try ATProtocolUnknown._decodeDAGCBORFallbackObject(
                    from: &decoder,
                    peekedCoreID: nil,
                    peekedOtherType: typeValue,
                    impureCandidateBox: nil,
                    attemptedCoreCBOR: false
                )

            case nil:
                return try ATProtocolUnknown._decodeDAGCBORFallbackObject(
                    from: &decoder,
                    peekedCoreID: nil,
                    peekedOtherType: nil,
                    impureCandidateBox: nil,
                    attemptedCoreCBOR: false
                )
            }
        }

        return try ATProtocolUnknown._decodeDAGCBORFallbackObject(
            from: &decoder,
            peekedCoreID: nil,
            peekedOtherType: nil,
            impureCandidateBox: nil,
            attemptedCoreCBOR: false
        )
    }

    @usableFromInline
    struct _RawCBORTypeTagPeek: CBORDecodable {
        @usableFromInline let typeID: String?

        @inlinable
        init(typeID: String?) {
            self.typeID = typeID
        }

        @inlinable
        static func decode<D: CBORDecoderProtocol & ~Escapable>(
            from decoder: inout D
        ) throws(CodingError.Decoding) -> Self {
            try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
                let found = try? structDecoder.peekField(key: "$type") { valueDecoder throws(CodingError.Decoding) in
                    try valueDecoder.decode(String.self)
                }
                return Self(typeID: found)
            }
        }
    }

    static func _peekRawDAGCBORTypeIdentifierNC(_ data: Data) -> String? {
        (try? NewCBORDecoder(options: .dagCBOR).decode(_RawCBORTypeTagPeek.self, fromData: data))?.typeID
    }

    static func _openDecodeRawDAGCBORNC<T: PetrelCBORDecodable, R>(
        _: T.Type,
        data: Data,
        strict: Bool,
        as _: R.Type
    ) throws -> R {
        try PetrelDAGCBOR.decodeNewCodable(T.self, from: data.bytes, strict: strict) as! R
    }

    static func _decodePrevalidatedRecordDAGCBORNC(
        from data: Data,
        stringifyUnsignedAboveIntMax: Bool
    ) throws -> ATProtocolUnknown {
        try _decodePrevalidatedRecordDAGCBORNC(from: data.bytes, stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax)
    }

    static func _decodePrevalidatedRecordDAGCBORNC(
        from bytes: RawSpan,
        stringifyUnsignedAboveIntMax: Bool
    ) throws -> ATProtocolUnknown {
        do {
            let rawData = try ATProtoData._decodePrevalidatedCBORRecord(
                bytes,
                stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax
            )
            return _hydrateFromData(rawData)
        } catch {
            throw PetrelDAGCBOR.bridgeDecodingError(error)
        }
    }

    /// Retains a snapshot of one canonical DAG-CBOR item for deferred decoding.
    @inlinable
    public static func decodeDAGCBORLazy<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        let alreadyCanonical = decoder.rawCBORBytesAreCanonicalDAGCBOR
        return try decoder.withRawCBORBytes { span throws(CodingError.Decoding) in
            if !alreadyCanonical {
                // The source decoder enforces its own limits. Only certify the wire profile here.
                var options = NewCBORDecoder.Options.dagCBOR
                options.maximumRecursionDepth = .max
                options.maximumNodeCount = .max
                options.maximumContainerElements = .max
                _ = try NewCBORDecoder.validateDAGCBOR(span.bytes, options: options)
            }
            let data = span.withUnsafeBufferPointer { Data($0) }
            return ATProtocolUnknown(_storage: .rawDAGCBOR(data))
        }
    }

    @inlinable
    @inline(__always)
    static func _decodeDAGCBORImpl<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        _PetrelPureDecodeScope.markImpure()
        if _PetrelUnknownModeScope.isLazy {
            if _PetrelNewCodableStrictScope.isStrict {
                return try ATProtocolUnknown(data: ATProtoData.decode(from: &decoder))
            }
            if _PetrelUnknownModeScope.isMaterializingGeneric {
                return try ATProtocolUnknown(data: ATProtoData._decodeCBORSlotIteratively(from: &decoder).data)
            }
            return try decodeDAGCBORLazy(from: &decoder)
        }
        var enteredObject = false
        let objectResult = decoder.tryDecode { d throws(CodingError.Decoding) in
            try d.decodeStruct { dictDecoder throws(CodingError.Decoding) in
                enteredObject = true
                return try ATProtocolUnknown._decodeEagerDAGCBORObject(from: &dictDecoder)
            }
        }
        switch objectResult {
        case let .success(value):
            return value
        case let .failure(error):
            if enteredObject {
                throw error
            }
            return try ATProtocolUnknown(data: ATProtoData._decodeCBORSlotIteratively(from: &decoder).data)
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        try _decodeDAGCBORImpl(from: &decoder)
    }

    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        try _decodeDAGCBORImpl(from: &decoder)
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        switch _storage {
        case let .typed(box):
            try box.encodeDAGCBOR(to: &encoder)
        case let .data(raw):
            try raw.encode(to: &encoder)
        case let .rawJSON(bytes):
            let rawData: ATProtoData
            do {
                rawData = try Self._decodeRawJSONToData(bytes)
            } catch {
                throw CodingError.invalidEncodedValue(
                    valueDescription: String(describing: error),
                    at: encoder.codingPath,
                    debugDescription: String(describing: error)
                )
            }
            try rawData.encode(to: &encoder)
        case let .rawDAGCBOR(data):
            try encoder.encodeRawCBOR(data.bytes)
        }
    }
}
