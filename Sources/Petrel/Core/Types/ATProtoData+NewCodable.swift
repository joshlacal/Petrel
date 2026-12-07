import Foundation
import NewCodable
import PetrelCore

extension ATProtoData: _PetrelFastJSONCodable {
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
extension ATProtoData: PetrelJSONCodable {
    /// Parses an arbitrary-precision JSON number directly from a UTF-8 `Span<UInt8>`,
    /// avoiding `String` heap allocation on the common signed 64-bit integer path.
    @usableFromInline
    internal static func _decodeNumberSpan(
        _ bytes: Span<UInt8>,
        at path: CodingPath
    ) throws(CodingError.Decoding) -> ATProtoData {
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
                                return .integer(Int(-Int64(acc)))
                            } else if acc == UInt64(Int64.max) &+ 1 {
                                return .integer(Int(Int64.min))
                            }
                        } else if acc <= UInt64(Int64.max) {
                            return .integer(Int(acc))
                        } else {
                            throw CodingError.dataCorrupted(
                                at: path,
                                debugDescription: "Unsigned integer \(acc) exceeds the signed 64-bit integer range"
                            )
                        }
                    }
                    let s = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
                    throw CodingError.dataCorrupted(
                        at: path,
                        debugDescription: "Integer \(s) exceeds the signed 64-bit integer range"
                    )
                }
            }
        }
        let s = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        return try _decodeNumberString(s, at: path)
    }

    @usableFromInline
    internal static func _decodeNumberString(
        _ s: String,
        at path: CodingPath
    ) throws(CodingError.Decoding) -> ATProtoData {
        var hasFractionOrExponent = false
        for byte in s.utf8 {
            if byte == 0x2E || byte == 0x65 || byte == 0x45 {
                hasFractionOrExponent = true
                break
            }
        }
        if !hasFractionOrExponent {
            if let intVal = Int(s) {
                return .integer(intVal)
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
                return .integer(exactInt)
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

    @usableFromInline
    internal struct _ATProtoDataVisitor: JSONDecodingVisitor {
        @usableFromInline typealias DecodedValue = ATProtoData

        @usableFromInline let depth: Int

        @usableFromInline
        init(depth: Int = 0) {
            self.depth = depth
        }

        @usableFromInline var prefersArbitraryPrecisionNumbers: Bool { true }

        @usableFromInline
        func visitNone() throws(CodingError.Decoding) -> ATProtoData { .null }

        @usableFromInline
        func visit(_ bool: Bool) throws(CodingError.Decoding) -> ATProtoData { .bool(bool) }

        @usableFromInline
        func visit(_ integer: Int) throws(CodingError.Decoding) -> ATProtoData { .integer(integer) }

        @usableFromInline
        func visit(_ integer: Int64) throws(CodingError.Decoding) -> ATProtoData { .integer(Int(integer)) }

        @usableFromInline
        func visit(_ integer: UInt64) throws(CodingError.Decoding) -> ATProtoData {
            if let exact = Int(exactly: integer) {
                return .integer(exact)
            }
            throw CodingError.dataCorrupted(
                debugDescription: "Unsigned integer \(integer) exceeds the signed 64-bit integer range"
            )
        }

        @usableFromInline
        func visit(_ double: Double) throws(CodingError.Decoding) -> ATProtoData {
            guard double.isFinite else {
                throw CodingError.dataCorrupted(debugDescription: "Non-finite JSON number")
            }
            if double == double.rounded(.towardZero) {
                if let exact = Int(exactly: double) {
                    return .integer(exact)
                }
                throw CodingError.dataCorrupted(debugDescription: "Integer exceeds the signed 64-bit integer range")
            }
            if _PetrelNewCodableStrictScope.isStrict {
                throw CodingError.dataCorrupted(
                    debugDescription: "Floating-point number is not allowed in strict AT Protocol decoding"
                )
            }
            return .float(double)
        }

        @usableFromInline
        func visitArbitraryPrecisionNumber(_ span: UTF8Span) throws(CodingError.Decoding) -> ATProtoData {
            try ATProtoData._decodeNumberSpan(span.span, at: CodingPath([]))
        }

        @usableFromInline
        func visitArbitraryPrecisionNumber(_ string: String) throws(CodingError.Decoding) -> ATProtoData {
            try ATProtoData._decodeNumberString(string, at: CodingPath([]))
        }

        @usableFromInline
        func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> ATProtoData {
            .string(String(copying: buffer))
        }

        @usableFromInline
        func visit(decoder: inout some JSONArrayDecoder & ~Escapable) throws(CodingError.Decoding) -> ATProtoData {
            guard depth < ATProtoData.maxDecodingDepth else {
                throw CodingError.dataCorrupted(
                    at: decoder.codingPath,
                    debugDescription: "ATProtoData nesting depth exceeded \(ATProtoData.maxDecodingDepth)"
                )
            }
            var array: [ATProtoData] = []
            if let hint = decoder.sizeHint {
                array.reserveCapacity(hint)
            }
            let childVisitor = _ATProtoDataVisitor(depth: depth + 1)
            try decoder.decodeEachElement { elemDecoder throws(CodingError.Decoding) in
                array.append(try elemDecoder.decodeAny(childVisitor))
            }
            return .array(array)
        }

        @usableFromInline
        func visit(decoder: inout some JSONDictionaryDecoder & ~Escapable) throws(CodingError.Decoding) -> ATProtoData {
            guard depth < ATProtoData.maxDecodingDepth else {
                throw CodingError.dataCorrupted(
                    at: decoder.codingPath,
                    debugDescription: "ATProtoData nesting depth exceeded \(ATProtoData.maxDecodingDepth)"
                )
            }
            var dict: [String: ATProtoData] = [:]
            if let hint = decoder.sizeHint {
                dict.reserveCapacity(hint)
            }
            let childVisitor = _ATProtoDataVisitor(depth: depth + 1)
            try decoder.decodeEachKeyAndValue { key, valueDecoder throws(CodingError.Decoding) in
                ATProtoData._insertFirstWins(try valueDecoder.decodeAny(childVisitor), forKey: key, into: &dict)
            }
            return try ATProtoData._finalizeDecodedObject(dict, from: decoder)
        }
    }

    /// Stores `value` under `key` unless the object already had that key.
    ///
    /// JSON objects with duplicate keys keep the FIRST occurrence on every decode path:
    /// NewCodable `peekField`, generated keyed decoders, and Foundation `JSONDecoder` all
    /// resolve duplicates first-wins, so the raw ``ATProtoData`` (and its `$type`) must too.
    /// The later value is still fully decoded (and therefore validated) before it is dropped.
    /// Costs one hash lookup on the common unique-key path.
    @inlinable
    @inline(__always)
    internal static func _insertFirstWins<V>(_ value: V, forKey key: String, into dict: inout [String: V]) {
        if let previous = dict.updateValue(value, forKey: key) {
            _restoreFirstValue(previous, forKey: key, into: &dict)
        }
    }

    @inline(never)
    @usableFromInline
    internal static func _restoreFirstValue<V>(_ previous: V, forKey key: String, into dict: inout [String: V]) {
        dict[key] = previous
    }

    /// Converts single-key `{"$link": ...}` and `{"$bytes": ...}` JSON objects to their
    /// semantic ATProto Data Model cases; all other maps remain `.object`.
    ///
    /// Lazily evaluates `decoder.codingPath` only on the cold error path so ordinary objects
    /// pay zero coding-path array allocations.
    @inlinable
    @inline(__always)
    internal static func _finalizeDecodedObject<D: JSONDictionaryDecoder & ~Escapable>(
        _ dict: [String: ATProtoData],
        from decoder: borrowing D
    ) throws(CodingError.Decoding) -> ATProtoData {
        if dict.count != 1 {
            return .object(dict)
        }
        return try _finalizeSingleKeyObject(dict, from: decoder)
    }

    @inline(never)
    @usableFromInline
    internal static func _finalizeSingleKeyObject<D: JSONDictionaryDecoder & ~Escapable>(
        _ dict: [String: ATProtoData],
        from decoder: borrowing D
    ) throws(CodingError.Decoding) -> ATProtoData {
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
        return .object(dict)
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtoData {
        _PetrelPureDecodeScope.markImpure()
        return try decoder.decodeAny(_ATProtoDataVisitor(depth: 0))
    }

    @inlinable
    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        switch self {
        case .null:
            try encoder.encodeNil()
        case let .bool(v):
            try encoder.encode(v)
        case let .integer(v):
            try encoder.encode(v)
        case let .float(v):
            try encoder.encode(v)
        case let .string(v):
            try encoder.encodeString(v)
        case let .bytes(v):
            try v.encode(to: &encoder)
        case let .link(v):
            try v.encode(to: &encoder)
        case let .array(arr):
            try encoder.encodeArray { a throws(CodingError.Encoding) in
                for item in arr {
                    try a.encode(item)
                }
            }
        case let .object(dict):
            try encoder.encodeDictionary { d throws(CodingError.Encoding) in
                for (k, v) in dict {
                    try d.encode(key: k, value: v)
                }
            }
        }
    }
}
