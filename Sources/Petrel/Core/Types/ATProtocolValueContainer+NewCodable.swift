import Foundation
import NewCodable
import PetrelCore

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension ATProtocolValueContainer: PetrelJSONCodable {
    final class NewCodableEntryBox: Sendable {
        let decodeParser: @Sendable (inout JSONParserDecoder) throws(CodingError.Decoding) -> any ATProtocolValue
        let decodePrimitive: @Sendable (inout JSONPrimitiveDecoder) throws(CodingError.Decoding) -> any ATProtocolValue

        init<T: ATProtocolValue & JSONDecodable>(_ type: T.Type) {
            decodeParser = { decoder throws(CodingError.Decoding) in
                try T.decode(from: &decoder)
            }
            decodePrimitive = { decoder throws(CodingError.Decoding) in
                try T.decode(from: &decoder)
            }
        }
    }

    static func _makeNewCodableEntryBox<T: ATProtocolValue & PetrelJSONDecodable>(
        _ type: T.Type
    ) -> NewCodableEntryBox {
        NewCodableEntryBox(type)
    }

    private static func _decodeWithBox<D: JSONDecoderProtocol & ~Escapable>(
        _ box: NewCodableEntryBox,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> any ATProtocolValue {
        if D.self == JSONParserDecoder.self {
            return try withUnsafeMutablePointer(to: &decoder) { ptr throws(CodingError.Decoding) in
                let raw = UnsafeMutableRawPointer(ptr)
                let parserPtr = raw.assumingMemoryBound(to: JSONParserDecoder.self)
                return try box.decodeParser(&parserPtr.pointee)
            }
        }
        if D.self == JSONPrimitiveDecoder.self {
            return try withUnsafeMutablePointer(to: &decoder) { ptr throws(CodingError.Decoding) in
                let raw = UnsafeMutableRawPointer(ptr)
                let primPtr = raw.assumingMemoryBound(to: JSONPrimitiveDecoder.self)
                return try box.decodePrimitive(&primPtr.pointee)
            }
        }
        let prim = try decoder.decodeJSONPrimitive()
        var primDecoder = JSONPrimitiveDecoder(value: prim)
        return try box.decodePrimitive(&primDecoder)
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
            try ATProtocolValueContainer._decodeNumberString(String(copying: span), at: CodingPath())
        }

        func visitArbitraryPrecisionNumber(_ string: String) throws(CodingError.Decoding) -> ATProtocolValueContainer {
            try ATProtocolValueContainer._decodeNumberString(string, at: CodingPath())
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

            if let typeValue = peekedType,
               let entry = ATProtocolValueContainer.decoderFactory.entry(for: typeValue),
               let box = entry.newCodableBox as? NewCodableEntryBox
            {
                let pureBox = _PetrelPureDecodeScope.Box()
                var candidateValue: (any ATProtocolValue)?
                let fastResult: Result<ATProtocolValueContainer, CodingError.Decoding> =
                    try decoder.withWrappingDecoder { d throws(CodingError.Decoding) in
                        d.tryDecode { inner throws(CodingError.Decoding) in
                            let decoded = try _PetrelPureDecodeScope.$current.withValue(pureBox) { () throws(CodingError.Decoding) in
                                try ATProtocolValueContainer._decodeWithBox(box, from: &inner)
                            }
                            if entry.isPureEligibleCoreType, pureBox.isPure {
                                return .knownType(decoded)
                            }
                            // Impure or overlay type: keep decoded value, then throw sentinel
                            // so `tryDecode` rewinds the cursor to decode `rawObject` for
                            // `isSpecTolerantMatch` verification.
                            candidateValue = decoded
                            throw CodingError.dataCorrupted(debugDescription: "__petrel_impure_rewind")
                        }
                    }
                if case let .success(pureResult) = fastResult {
                    return pureResult
                }
                if let candidateValue {
                    impureTypedCandidate = (typeValue, .knownType(candidateValue))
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

            guard let entry = ATProtocolValueContainer.decoderFactory.entry(for: typeValue) else {
                return rawFallback
            }

            // If a typed NewCodable box was present and failed above (when allowTypedFirst was true),
            // do not retry; otherwise (nested inside another impure record or closure-registered
            // custom decoder), run the entry via `ATProtocolValueContainerDecoder`.
            if entry.newCodableBox != nil, allowTypedFirst, peekedType == typeValue {
                return rawFallback
            }

            let containerDecoder = ATProtocolValueContainerDecoder(
                value: rawObject,
                userInfo: _PetrelNewCodableStrictScope.isStrict
                    ? [.atprotoStrictDecoding: true]
                    : [:]
            )
            guard let typedValue = entry.knownTypeValue(from: containerDecoder) else {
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
                    do {
                        let prim = try NewJSONDecoder().decode(JSONPrimitive.self, fromData: data)
                        if case var .dictionary(dict) = prim {
                            dict["$type"] = .string(typeIdentifier)
                            try JSONPrimitive.dictionary(dict).encode(to: &encoder)
                            return
                        }
                        try prim.encode(to: &encoder)
                    } catch let encError as CodingError.Encoding {
                        throw encError
                    } catch {
                        throw CodingError.invalidEncodedValue(
                            valueDescription: String(describing: error),
                            at: encoder.codingPath
                        )
                    }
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
