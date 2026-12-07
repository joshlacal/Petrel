import Foundation
import NewCodable
import PetrelCore

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtocolUnknown: PetrelJSONCodable {
    final class NewCodableEntryBox: Sendable {
        let metatype: any (ATProtocolValue & PetrelJSONDecodable).Type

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
        _TypedRecordBox(try T.decode(from: &decoder))
    }

    private static func _decodeWithBox<D: JSONDecoderProtocol & ~Escapable>(
        _ box: NewCodableEntryBox,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox {
        try _openDecodeBox(box.metatype, from: &decoder)
    }

    private struct _UnknownVisitor: JSONDecodingVisitor {
        typealias DecodedValue = ATProtocolUnknown

        var prefersArbitraryPrecisionNumbers: Bool { true }

        func visitNone() throws(CodingError.Decoding) -> ATProtocolUnknown {
            ATProtocolUnknown(data: .null)
        }

        func visit(_ bool: Bool) throws(CodingError.Decoding) -> ATProtocolUnknown {
            ATProtocolUnknown(data: .bool(bool))
        }

        func visit(_ integer: Int) throws(CodingError.Decoding) -> ATProtocolUnknown {
            ATProtocolUnknown(data: .integer(integer))
        }

        func visit(_ integer: Int64) throws(CodingError.Decoding) -> ATProtocolUnknown {
            ATProtocolUnknown(data: .integer(Int(integer)))
        }

        func visit(_ integer: UInt64) throws(CodingError.Decoding) -> ATProtocolUnknown {
            if let exact = Int(exactly: integer) {
                return ATProtocolUnknown(data: .integer(exact))
            }
            throw CodingError.dataCorrupted(
                debugDescription: "Unsigned integer \(integer) exceeds the signed 64-bit integer range"
            )
        }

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

        func visitArbitraryPrecisionNumber(_ span: UTF8Span) throws(CodingError.Decoding) -> ATProtocolUnknown {
            ATProtocolUnknown(data: try ATProtoData._decodeNumberSpan(span.span, at: CodingPath([])))
        }

        func visitArbitraryPrecisionNumber(_ string: String) throws(CodingError.Decoding) -> ATProtocolUnknown {
            ATProtocolUnknown(data: try ATProtoData._decodeNumberString(string, at: CodingPath([])))
        }

        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> ATProtocolUnknown {
            ATProtocolUnknown(data: .string(String(copying: buffer)))
        }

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

        func visit(decoder: inout some JSONDictionaryDecoder & ~Escapable) throws(CodingError.Decoding) -> ATProtocolUnknown {
            // Lazy mode: skip `$type` peek & registry lookup completely; decode pure ATProtoData once.
            if _PetrelUnknownModeScope.mode == .lazy {
                var dict: [String: ATProtoData] = [:]
                if let hint = decoder.sizeHint {
                    dict.reserveCapacity(hint)
                }
                let childVisitor = ATProtoData._ATProtoDataVisitor(depth: 1)
                try decoder.decodeEachKeyAndValue { key, valueDecoder throws(CodingError.Decoding) in
                    dict[key] = try valueDecoder.decodeAny(childVisitor)
                }
                return ATProtocolUnknown(data: try ATProtoData._finalizeDecodedObject(dict, at: decoder.codingPath))
            }

            // Eager mode: peek `$type` without allocating an intermediate dictionary
            // (skipped when already nested inside an outer speculative decode to guarantee O(depth)).
            let peekedType: String?
            if _PetrelPureDecodeScope.current == nil {
                peekedType = try? decoder.peekField(key: "$type") { d throws(CodingError.Decoding) in
                    try d.decode(String.self)
                }
            } else {
                peekedType = nil
            }

            var impureTypedCandidate: (typeValue: String, box: _ATProtocolUnknownBox)?
            var attemptedNewCodableForPeekedType = false

            if let typeValue = peekedType,
               let resolved = ATProtocolUnknown.registry.resolve(for: typeValue)
            {
                let canUseNewCodable: Bool
                switch resolved {
                case .core:
                    canUseNewCodable = true
                case let .override(entry):
                    canUseNewCodable = entry.newCodableBox is NewCodableEntryBox
                }

                if canUseNewCodable {
                    let pureBox = _PetrelPureDecodeScope.Box()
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
                                // Impure core record or overlay type: keep decoded box and rewind
                                // to decode pure ATProtoData for lossless fidelity verification.
                                candidateBox = decodedBox
                                throw CodingError.dataCorrupted(debugDescription: "__petrel_impure_rewind")
                            }
                        }
                    if !coreUnsupported {
                        attemptedNewCodableForPeekedType = true
                    }
                    if case let .success(pureResult) = fastResult {
                        return pureResult
                    }
                    if let candidateBox {
                        impureTypedCandidate = (typeValue, candidateBox)
                    }
                }
            }

            // Decode pure ATProtoData in a single pass.
            var dict: [String: ATProtoData] = [:]
            if let hint = decoder.sizeHint {
                dict.reserveCapacity(hint)
            }
            let childVisitor = ATProtoData._ATProtoDataVisitor(depth: 1)
            try decoder.decodeEachKeyAndValue { key, valueDecoder throws(CodingError.Decoding) in
                dict[key] = try valueDecoder.decodeAny(childVisitor)
            }

            let rawData = try ATProtoData._finalizeDecodedObject(dict, at: decoder.codingPath)
            guard case .object = rawData,
                  case let .string(typeValue)? = dict["$type"]
            else {
                return ATProtocolUnknown(data: rawData)
            }

            if let candidate = impureTypedCandidate, candidate.typeValue == typeValue {
                if let cborVal = try? candidate.box.toCBORValue(),
                   ATProtoData.isSpecTolerantMatch(typed: ATProtoData.fromCBORValue(cborVal), raw: rawData)
                {
                    return ATProtocolUnknown(_storage: .typed(candidate.box))
                }
                return ATProtocolUnknown(data: rawData)
            }

            guard let resolved = ATProtocolUnknown.registry.resolve(for: typeValue) else {
                return ATProtocolUnknown(data: rawData)
            }
            if attemptedNewCodableForPeekedType, peekedType == typeValue {
                return ATProtocolUnknown(data: rawData)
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
    }

    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtocolUnknown {
        _PetrelPureDecodeScope.markImpure()
        return try decoder.decodeAny(_UnknownVisitor())
    }

    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        switch _storage {
        case let .typed(box):
            try box.encodeNewCodable(to: &encoder)
        case let .data(raw):
            try raw.encode(to: &encoder)
        }
    }
}
