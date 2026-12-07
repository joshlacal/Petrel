import Foundation
import NewCodable
import PetrelCore

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtocolValueContainer: PetrelJSONCodable {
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

    private static func _openDecode<T: ATProtocolValue & PetrelJSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> any ATProtocolValue {
        try T.decode(from: &decoder)
    }

    private static func _decodeWithBox<D: JSONDecoderProtocol & ~Escapable>(
        _ box: NewCodableEntryBox,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> any ATProtocolValue {
        try _openDecode(box.metatype, from: &decoder)
    }

    /// Parses an arbitrary-precision JSON number directly from a UTF-8 `Span<UInt8>`,
    /// avoiding any `String` heap allocation on the common signed 64-bit integer path.
    private static func _decodeNumberSpan(
        _ bytes: Span<UInt8>,
        at path: CodingPath
    ) throws(CodingError.Decoding) -> ATProtocolValueContainer {
        guard !bytes.isEmpty else {
            throw CodingError.dataCorrupted(at: path, debugDescription: "Empty JSON number")
        }
        var hasFractionOrExponent = false
        for i in bytes.indices {
            let b = bytes[i]
            if b == 0x2E || b == 0x65 || b == 0x45 { // '.', 'e', 'E'
                hasFractionOrExponent = true
                break
            }
        }
        if !hasFractionOrExponent {
            var idx = 0
            let isNegative = bytes[0] == 0x2D // '-'
            if isNegative {
                idx = 1
            }
            if idx < bytes.count {
                var acc: UInt64 = 0
                var overflow = false
                var allDigits = true
                while idx < bytes.count {
                    let b = bytes[idx]
                    guard b >= 0x30 && b <= 0x39 else {
                        allDigits = false
                        break
                    }
                    let (mul, mOv) = acc.multipliedReportingOverflow(by: 10)
                    let (add, aOv) = mul.addingReportingOverflow(UInt64(b - 0x30))
                    if mOv || aOv {
                        overflow = true
                        break
                    }
                    acc = add
                    idx += 1
                }
                if allDigits {
                    if !overflow {
                        if isNegative {
                            if acc <= UInt64(Int64.max) {
                                return .number(Int(-Int64(acc)))
                            } else if acc == UInt64(Int64.max) &+ 1 {
                                return .number(Int(Int64.min))
                            }
                        } else if acc <= UInt64(Int64.max) {
                            return .number(Int(acc))
                        } else {
                            throw CodingError.dataCorrupted(
                                at: path,
                                debugDescription: "Unsigned integer \(acc) exceeds the signed 64-bit integer range"
                            )
                        }
                    }
                    let s = bytes.withUnsafeBufferPointer { buf in
                        String(decoding: buf, as: UTF8.self)
                    }
                    throw CodingError.dataCorrupted(
                        at: path,
                        debugDescription: "Integer \(s) exceeds the signed 64-bit integer range"
                    )
                }
            }
        }
        let s = bytes.withUnsafeBufferPointer { buf in
            String(decoding: buf, as: UTF8.self)
        }
        return try _decodeNumberString(s, at: path)
    }

    private static func _decodeNumberString(
        _ s: String,
        at path: CodingPath
    ) throws(CodingError.Decoding) -> ATProtocolValueContainer {
        // Fast path: plain integer without fractional part or exponent.
        var hasFractionOrExponent = false
        for byte in s.utf8 {
            if byte == 0x2E || byte == 0x65 || byte == 0x45 { // '.', 'e', 'E'
                hasFractionOrExponent = true
                break
            }
        }
        if !hasFractionOrExponent {
            if let intVal = Int(s) {
                return .number(intVal)
            }
            if let uintVal = UInt64(s) {
                throw CodingError.dataCorrupted(
                    at: path,
                    debugDescription: "Unsigned integer \(uintVal) exceeds the signed 64-bit integer range"
                )
            }
            throw CodingError.dataCorrupted(
                at: path,
                debugDescription: "Integer \(s) exceeds the signed 64-bit integer range"
            )
        }

        guard let doubleVal = Double(s), doubleVal.isFinite else {
            throw CodingError.dataCorrupted(at: path, debugDescription: "Non-finite JSON number: \(s)")
        }
        if doubleVal == doubleVal.rounded(.towardZero) {
            if let exactInt = Int(exactly: doubleVal) {
                return .number(exactInt)
            }
            throw CodingError.dataCorrupted(
                at: path,
                debugDescription: "Integer \(s) exceeds the signed 64-bit integer range"
            )
        }
        if _PetrelNewCodableStrictScope.isStrict {
            throw CodingError.dataCorrupted(
                at: path,
                debugDescription: "Floating-point number \(s) is not allowed in strict AT Protocol decoding"
            )
        }
        return .float(doubleVal)
    }

    private struct _NewCodableVisitor: JSONDecodingVisitor {
        typealias DecodedValue = ATProtocolValueContainer

        let allowTypedFirst: Bool

        var prefersArbitraryPrecisionNumbers: Bool { true }

        func visitNone() throws(CodingError.Decoding) -> ATProtocolValueContainer {
            .null
        }

        func visit(_ bool: Bool) throws(CodingError.Decoding) -> ATProtocolValueContainer {
            .bool(bool)
        }

        func visit(_ integer: Int) throws(CodingError.Decoding) -> ATProtocolValueContainer {
            .number(integer)
        }

        func visit(_ integer: Int64) throws(CodingError.Decoding) -> ATProtocolValueContainer {
            .number(Int(integer))
        }

        func visit(_ integer: UInt64) throws(CodingError.Decoding) -> ATProtocolValueContainer {
            if let exact = Int(exactly: integer) {
                return .number(exact)
            }
            throw CodingError.dataCorrupted(
                debugDescription: "Unsigned integer \(integer) exceeds the signed 64-bit integer range"
            )
        }

        func visit(_ double: Double) throws(CodingError.Decoding) -> ATProtocolValueContainer {
            guard double.isFinite else {
                throw CodingError.dataCorrupted(debugDescription: "Non-finite JSON number")
            }
            if double == double.rounded(.towardZero) {
                if let exact = Int(exactly: double) {
                    return .number(exact)
                }
                throw CodingError.dataCorrupted(debugDescription: "Integer exceeds the signed 64-bit integer range")
            }
            if _PetrelNewCodableStrictScope.isStrict {
                throw CodingError.dataCorrupted(debugDescription: "Floating-point number is not allowed in strict AT Protocol decoding")
            }
            return .float(double)
        }

        func visitArbitraryPrecisionNumber(_ span: UTF8Span) throws(CodingError.Decoding) -> ATProtocolValueContainer {
            try ATProtocolValueContainer._decodeNumberSpan(span.span, at: CodingPath([]))
        }

        func visitArbitraryPrecisionNumber(_ string: String) throws(CodingError.Decoding) -> ATProtocolValueContainer {
            try ATProtocolValueContainer._decodeNumberString(string, at: CodingPath([]))
        }

        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> ATProtocolValueContainer {
            .string(String(copying: buffer))
        }

        func visit(decoder: inout some JSONArrayDecoder & ~Escapable) throws(CodingError.Decoding) -> ATProtocolValueContainer {
            var array: [ATProtocolValueContainer] = []
            if let hint = decoder.sizeHint {
                array.reserveCapacity(hint)
            }
            let childVisitor = _NewCodableVisitor(allowTypedFirst: allowTypedFirst)
            try decoder.decodeEachElement { elemDecoder throws(CodingError.Decoding) in
                array.append(try elemDecoder.decodeAny(childVisitor))
            }
            return .array(array)
        }

        func visit(decoder: inout some JSONDictionaryDecoder & ~Escapable) throws(CodingError.Decoding) -> ATProtocolValueContainer {
            // Fast path: peek `$type` without allocating an intermediate dictionary.
            var peekedType: String?
            if allowTypedFirst {
                peekedType = try? decoder.peekField(key: "$type") { d throws(CodingError.Decoding) in
                    try d.decode(String.self)
                }
            }

            var impureTypedCandidate: (typeValue: String, value: ATProtocolValueContainer)?
            var attemptedNewCodableForPeekedType = false

            if let typeValue = peekedType,
               let resolved = ATProtocolValueContainer.decoderFactory.resolve(for: typeValue)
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
                    var candidateValue: any ATProtocolValue?
                    var coreUnsupported = false
                    let fastResult: Result<ATProtocolValueContainer, CodingError.Decoding> =
                        try decoder.withWrappingDecoder { d throws(CodingError.Decoding) in
                            d.tryDecode { inner throws(CodingError.Decoding) in
                                let decoded: any ATProtocolValue
                                do {
                                    decoded = try _PetrelPureDecodeScope.$current.withValue(pureBox) { () throws(CodingError.Decoding) in
                                        switch resolved {
                                        case let .core(coreType, _, _):
                                            guard let value = try ATProtocolValueContainer.TypeDecoderFactory.decodeCoreNewCodable(
                                                coreType,
                                                from: &inner
                                            ) else {
                                                coreUnsupported = true
                                                throw CodingError.dataCorrupted(debugDescription: "__petrel_nc_unsupported")
                                            }
                                            return value
                                        case let .override(entry):
                                            let box = entry.newCodableBox as! NewCodableEntryBox
                                            return try ATProtocolValueContainer._decodeWithBox(box, from: &inner)
                                        }
                                    }
                                } catch let decodeErr as CodingError.Decoding {
                                    throw decodeErr
                                } catch {
                                    throw CodingError.dataCorrupted(at: inner.codingPath, debugDescription: String(describing: error))
                                }
                                if resolved.isPureEligibleCoreType, pureBox.isPure {
                                    return .knownType(decoded)
                                }
                                // Impure or overlay type: keep decoded value, then throw sentinel
                                // so `tryDecode` rewinds the cursor to decode `rawObject` for
                                // `isSpecTolerantMatch` verification.
                                candidateValue = decoded
                                throw CodingError.dataCorrupted(debugDescription: "__petrel_impure_rewind")
                            }
                        }
                    if !coreUnsupported {
                        attemptedNewCodableForPeekedType = true
                    }
                    if case let .success(pureResult) = fastResult {
                        return pureResult
                    }
                    if let candidateValue {
                        impureTypedCandidate = (typeValue, .knownType(candidateValue))
                    }
                }
            }

            // Decode raw dictionary (single pass).
            var dict: [String: ATProtocolValueContainer] = [:]
            if let hint = decoder.sizeHint {
                dict.reserveCapacity(hint)
            }
            let childVisitor = _NewCodableVisitor(allowTypedFirst: allowTypedFirst && impureTypedCandidate == nil)
            try decoder.decodeEachKeyAndValue { key, valueDecoder throws(CodingError.Decoding) in
                dict[key] = try valueDecoder.decodeAny(childVisitor)
            }

            // Special single-key IPLD objects: {"$link": "..."} and {"$bytes": "..."}.
            if dict.count == 1 {
                if let linkVal = dict["$link"] {
                    guard case let .string(cidString) = linkVal else {
                        throw CodingError.dataCorrupted(
                            at: decoder.codingPath,
                            debugDescription: "Invalid $link value; expected string"
                        )
                    }
                    do {
                        return .link(try ATProtoLink(cidString: cidString))
                    } catch {
                        throw CodingError.dataCorrupted(
                            at: decoder.codingPath,
                            debugDescription: "Invalid $link CID: \(error)"
                        )
                    }
                }
                if let bytesVal = dict["$bytes"] {
                    guard case let .string(base64String) = bytesVal else {
                        throw CodingError.dataCorrupted(
                            at: decoder.codingPath,
                            debugDescription: "Invalid $bytes value; expected base64 string"
                        )
                    }
                    guard let data = Bytes.decodeRFC4648Base64(base64String) else {
                        throw CodingError.dataCorrupted(
                            at: decoder.codingPath,
                            debugDescription: "String is not RFC 4648 base64"
                        )
                    }
                    return .bytes(Bytes(data: data))
                }
            }

            let rawObject = ATProtocolValueContainer.object(dict)
            guard case let .string(typeValue)? = dict["$type"] else {
                return rawObject
            }

            let rawFallback = ATProtocolValueContainer.unknownType(typeValue, rawObject)

            if let candidate = impureTypedCandidate, candidate.typeValue == typeValue {
                return ATProtocolValueContainer.isSpecTolerantMatch(typed: candidate.value, raw: rawObject)
                    ? candidate.value
                    : rawFallback
            }

            guard let resolved = ATProtocolValueContainer.decoderFactory.resolve(for: typeValue) else {
                return rawFallback
            }

            // If a typed NewCodable decode was attempted and failed above (when allowTypedFirst
            // was true), do not retry; otherwise (nested inside another impure record or
            // closure-registered custom decoder), run the entry via `ATProtocolValueContainerDecoder`.
            if attemptedNewCodableForPeekedType, allowTypedFirst, peekedType == typeValue {
                return rawFallback
            }

            let containerDecoder = ATProtocolValueContainerDecoder(
                value: rawObject,
                userInfo: _PetrelNewCodableStrictScope.isStrict
                    ? [.atprotoStrictDecoding: true]
                    : [:]
            )
            guard let typedValue = resolved.knownTypeValue(from: containerDecoder) else {
                return rawFallback
            }
            return ATProtocolValueContainer.isSpecTolerantMatch(typed: typedValue, raw: rawObject)
                ? typedValue
                : rawFallback
        }
    }

    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtocolValueContainer {
        _PetrelPureDecodeScope.markImpure()
        return try decoder.decodeAny(_NewCodableVisitor(allowTypedFirst: true))
    }

    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        switch self {
        case let .string(stringValue):
            try encoder.encodeString(stringValue)
        case let .number(intValue):
            try encoder.encode(intValue)
        case let .bigNumber(bigNumberString):
            try encoder.encodeString(bigNumberString)
        case let .float(floatValue):
            try encoder.encode(floatValue)
        case let .bool(boolValue):
            try encoder.encode(boolValue)
        case .null:
            try encoder.encodeNil()
        case let .link(linkValue):
            try linkValue.encode(to: &encoder)
        case let .bytes(bytesValue):
            try bytesValue.encode(to: &encoder)
        case let .array(arrayValue):
            try encoder.encodeArray { arr throws(CodingError.Encoding) in
                for value in arrayValue {
                    try arr.encode(value)
                }
            }
        case let .object(objectValue):
            try encoder.encodeDictionary { d throws(CodingError.Encoding) in
                for (key, value) in objectValue {
                    try d.encode(key: key, value: value)
                }
            }
        case let .knownType(customValue):
            let typeIdentifier = type(of: customValue).typeIdentifier
            if let lexiconObj = customValue as? any _LexiconObjectNewCodable {
                try lexiconObj._encodeNewCodable(
                    to: &encoder,
                    withTypeTag: typeIdentifier.isEmpty ? nil : typeIdentifier
                )
            } else if let ncValue = customValue as? any PetrelJSONEncodable {
                if typeIdentifier.isEmpty {
                    try ncValue.encode(to: &encoder)
                } else {
                    try _LexiconUnionNewCoding.encodeMember(ncValue, typeTag: typeIdentifier, to: &encoder)
                }
            } else {
                // Fallback for third-party `ATProtocolValue` conformers not yet adopting `NewCodable`.
                if typeIdentifier.isEmpty {
                    try encoder.encode(customValue)
                } else {
                    let data: Data
                    do {
                        data = try JSONEncoder().encode(customValue)
                    } catch {
                        throw CodingError.invalidEncodedValue(
                            valueDescription: String(describing: error),
                            at: encoder.codingPath
                        )
                    }
                    let prim: JSONPrimitive
                    do {
                        prim = try NewJSONDecoder().decode(JSONPrimitive.self, fromData: data)
                    } catch {
                        throw CodingError.invalidEncodedValue(
                            valueDescription: String(describing: error),
                            at: encoder.codingPath
                        )
                    }
                    if case var .dictionary(pairs) = prim {
                        pairs.removeAll { $0.key == "$type" }
                        pairs.insert((key: "$type", value: .string(typeIdentifier)), at: 0)
                        try JSONPrimitive.dictionary(pairs).encode(to: &encoder)
                        return
                    }
                    try prim.encode(to: &encoder)
                }
            }
        case let .unknownType(_, unknownValue):
            try unknownValue.encode(to: &encoder)
        case let .decodeError(errorMessage):
            throw CodingError.invalidEncodedValue(
                valueDescription: "Cannot encode a decoding error: \(errorMessage)",
                at: encoder.codingPath
            )
        }
    }
}
