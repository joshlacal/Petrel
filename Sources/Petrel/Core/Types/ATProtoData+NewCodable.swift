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
                try ATProtoData._throwDepthExceeded(at: decoder.codingPath)
            }
            var array: [ATProtoData] = []
            if let hint = decoder.sizeHint {
                array.reserveCapacity(hint)
            }
            let nextDepth = depth + 1
            if nextDepth >= ATProtoData._iterativeSwitchDepth {
                try decoder.decodeEachElement { elemDecoder throws(CodingError.Decoding) in
                    array.append(try ATProtoData._decodeIteratively(from: &elemDecoder, initialDepth: nextDepth))
                }
            } else {
                let childVisitor = _ATProtoDataVisitor(depth: nextDepth)
                try decoder.decodeEachElement { elemDecoder throws(CodingError.Decoding) in
                    array.append(try elemDecoder.decodeAny(childVisitor))
                }
            }
            return .array(array)
        }

        @usableFromInline
        func visit(decoder: inout some JSONDictionaryDecoder & ~Escapable) throws(CodingError.Decoding) -> ATProtoData {
            guard depth < ATProtoData.maxDecodingDepth else {
                try ATProtoData._throwDepthExceeded(at: decoder.codingPath)
            }
            var dict: [String: ATProtoData] = [:]
            if let hint = decoder.sizeHint {
                dict.reserveCapacity(hint)
            }
            let nextDepth = depth + 1
            if nextDepth >= ATProtoData._iterativeSwitchDepth {
                try decoder.decodeEachKeyAndValue { key, valueDecoder throws(CodingError.Decoding) in
                    ATProtoData._insertFirstWins(
                        try ATProtoData._decodeIteratively(from: &valueDecoder, initialDepth: nextDepth),
                        forKey: key,
                        into: &dict
                    )
                }
            } else {
                let childVisitor = _ATProtoDataVisitor(depth: nextDepth)
                try decoder.decodeEachKeyAndValue { key, valueDecoder throws(CodingError.Decoding) in
                    ATProtoData._insertFirstWins(try valueDecoder.decodeAny(childVisitor), forKey: key, into: &dict)
                }
            }
            return try ATProtoData._finalizeDecodedObject(dict, from: decoder)
        }
    }

    /// Nesting depth at which NewCodable `ATProtoData` switches from recursive
    /// `decodeAny` visitation to an explicit heap-stack iterative parser over
    /// `withRawJSONBytes`.
    ///
    /// Shallow payloads (`depth < 4`, covering virtually all real-world records
    /// and `extraFields`) stay single-pass on `JSONParserDecoder` with zero extra
    /// scanning and unchanged trailing-comma semantics. Deeper subtrees switch
    /// once to O(1) call stack so `maxDecodingDepth` (64) fits easily inside a
    /// 512 KiB secondary-thread stack in both Debug and Release builds.
    @usableFromInline
    internal static let _iterativeSwitchDepth = 4

    @inline(never)
    @usableFromInline
    internal static func _throwDepthExceeded(
        at path: CodingPath
    ) throws(CodingError.Decoding) -> Never {
        throw CodingError.dataCorrupted(
            at: path,
            debugDescription: "ATProtoData nesting depth exceeded \(ATProtoData.maxDecodingDepth)"
        )
    }

    private struct _IterativeDecodeFailure: Error {
        let debugDescription: String
        let relativePath: [CodingPath.Component]
    }

    private enum _IterativeFrame {
        case array([ATProtoData])
        case object(dict: [String: ATProtoData], pendingKey: String)
    }

    @inline(never)
    @usableFromInline
    internal static func _decodeIteratively<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        initialDepth: Int
    ) throws(CodingError.Decoding) -> ATProtoData {
        let result: Result<ATProtoData, _IterativeDecodeFailure> = try decoder.withRawJSONBytes { span throws(CodingError.Decoding) in
            ATProtoData._parseRawJSONIteratively(span, initialDepth: initialDepth)
        }
        switch result {
        case let .success(value):
            return value
        case let .failure(failure):
            try ATProtoData._throwIterativeFailure(failure, parentPath: decoder.codingPath)
        }
    }

    @inline(never)
    private static func _throwIterativeFailure(
        _ failure: _IterativeDecodeFailure,
        parentPath: CodingPath
    ) throws(CodingError.Decoding) -> Never {
        var components = parentPath.components
        components.append(contentsOf: failure.relativePath)
        throw CodingError.dataCorrupted(
            at: CodingPath(components),
            debugDescription: failure.debugDescription
        )
    }

    @inline(never)
    private static func _relativeCodingPath(
        for stack: [_IterativeFrame],
        trailing: CodingPath.Component? = nil
    ) -> [CodingPath.Component] {
        var components: [CodingPath.Component] = []
        components.reserveCapacity(stack.count + (trailing == nil ? 0 : 1))
        for frame in stack {
            switch frame {
            case let .array(elements):
                components.append(.index(elements.count))
            case let .object(_, pendingKey):
                components.append(.stringKey(pendingKey))
            }
        }
        if let trailing {
            components.append(trailing)
        }
        return components
    }

    @inline(never)
    private static func _parseHexDigit(_ byte: UInt8) -> UInt16? {
        switch byte {
        case 0x30 ... 0x39: return UInt16(byte &- 0x30)
        case 0x41 ... 0x46: return UInt16(byte &- 0x41 &+ 10)
        case 0x61 ... 0x66: return UInt16(byte &- 0x61 &+ 10)
        default: return nil
        }
    }

    @inline(never)
    private static func _parseFourHexDigits(
        _ buf: UnsafeBufferPointer<UInt8>,
        offset: inout Int
    ) -> UInt16? {
        guard offset &+ 4 <= buf.count else { return nil }
        guard let d0 = _parseHexDigit(buf[offset]),
              let d1 = _parseHexDigit(buf[offset &+ 1]),
              let d2 = _parseHexDigit(buf[offset &+ 2]),
              let d3 = _parseHexDigit(buf[offset &+ 3])
        else { return nil }
        offset &+= 4
        return (d0 << 12) | (d1 << 8) | (d2 << 4) | d3
    }

    private struct _IterativeErrorMessage: Error {
        let message: String
    }

    @inline(never)
    private static func _parseEscapedJSONString(
        _ buf: UnsafeBufferPointer<UInt8>,
        contentStart: Int,
        offset: inout Int
    ) -> Result<String, _IterativeErrorMessage> {
        let count = buf.count
        var out: [UInt8] = []
        let prefixLen = offset &- contentStart
        out.reserveCapacity(prefixLen &+ 16)
        if prefixLen > 0 {
            out.append(contentsOf: buf[contentStart ..< offset])
        }

        while offset < count {
            let b = buf[offset]
            if b == 0x22 { // '"'
                offset &+= 1
                do {
                    let utf8 = try UTF8Span(validating: out.span)
                    return .success(String(copying: utf8))
                } catch {
                    return .failure(_IterativeErrorMessage(message: "Invalid UTF-8 in JSON string"))
                }
            }
            if b < 0x20 {
                return .failure(_IterativeErrorMessage(message: "Unescaped control character in JSON string"))
            }
            if b != 0x5C { // '\'
                out.append(b)
                offset &+= 1
                continue
            }
            offset &+= 1
            guard offset < count else {
                return .failure(_IterativeErrorMessage(message: "Unterminated escape sequence in JSON string"))
            }
            let esc = buf[offset]
            offset &+= 1
            switch esc {
            case 0x22: out.append(0x22) // \"
            case 0x5C: out.append(0x5C) // \\
            case 0x2F: out.append(0x2F) // \/
            case 0x62: out.append(0x08) // \b
            case 0x66: out.append(0x0C) // \f
            case 0x6E: out.append(0x0A) // \n
            case 0x72: out.append(0x0D) // \r
            case 0x74: out.append(0x09) // \t
            case 0x75: // \uXXXX
                guard let unit = _parseFourHexDigits(buf, offset: &offset) else {
                    return .failure(_IterativeErrorMessage(message: "Invalid \\uXXXX escape sequence in JSON string"))
                }
                if (0xD800 ... 0xDBFF).contains(unit) {
                    guard offset &+ 2 <= count,
                          buf[offset] == 0x5C,
                          buf[offset &+ 1] == 0x75
                    else {
                        return .failure(_IterativeErrorMessage(message: "Unpaired high UTF-16 surrogate in JSON string"))
                    }
                    offset &+= 2
                    guard let low = _parseFourHexDigits(buf, offset: &offset),
                          (0xDC00 ... 0xDFFF).contains(low)
                    else {
                        return .failure(_IterativeErrorMessage(message: "Invalid low UTF-16 surrogate in JSON string"))
                    }
                    let codePoint = 0x10000 &+ ((UInt32(unit) &- 0xD800) << 10) &+ (UInt32(low) &- 0xDC00)
                    guard let scalar = UnicodeScalar(codePoint) else {
                        return .failure(_IterativeErrorMessage(message: "Invalid Unicode scalar in JSON string"))
                    }
                    UTF8.encode(scalar) { out.append($0) }
                } else if (0xDC00 ... 0xDFFF).contains(unit) {
                    return .failure(_IterativeErrorMessage(message: "Unpaired low UTF-16 surrogate in JSON string"))
                } else {
                    guard let scalar = UnicodeScalar(unit) else {
                        return .failure(_IterativeErrorMessage(message: "Invalid Unicode scalar in JSON string"))
                    }
                    UTF8.encode(scalar) { out.append($0) }
                }
            default:
                return .failure(_IterativeErrorMessage(message: "Invalid escape character in JSON string"))
            }
        }
        return .failure(_IterativeErrorMessage(message: "Unterminated JSON string"))
    }

    @inline(never)
    private static func _parseJSONString(
        _ buf: UnsafeBufferPointer<UInt8>,
        span: Span<UInt8>,
        offset: inout Int
    ) -> Result<String, _IterativeErrorMessage> {
        let count = buf.count
        guard offset < count, buf[offset] == 0x22 else {
            return .failure(_IterativeErrorMessage(message: "Expected '\"' at start of JSON string"))
        }
        offset &+= 1
        let start = offset
        var allASCII = true
        while offset < count {
            let b = buf[offset]
            if b == 0x22 { // '"'
                let end = offset
                offset &+= 1
                if allASCII {
                    let sub = span.extracting(start ..< end)
                    return .success(String(copying: UTF8Span(unchecked: sub, isKnownASCII: true)))
                }
                do {
                    let utf8 = try UTF8Span(validating: span.extracting(start ..< end))
                    return .success(String(copying: utf8))
                } catch {
                    return .failure(_IterativeErrorMessage(message: "Invalid UTF-8 in JSON string"))
                }
            }
            if b == 0x5C { // '\'
                return _parseEscapedJSONString(buf, contentStart: start, offset: &offset)
            }
            if b < 0x20 {
                return .failure(_IterativeErrorMessage(message: "Unescaped control character in JSON string"))
            }
            if b >= 0x80 {
                allASCII = false
            }
            offset &+= 1
        }
        return .failure(_IterativeErrorMessage(message: "Unterminated JSON string"))
    }

    @inline(never)
    private static func _finalizeSingleKeyResult(
        _ dict: [String: ATProtoData]
    ) -> Result<ATProtoData, _IterativeErrorMessage> {
        if let linkVal = dict["$link"] {
            guard case let .string(cidString) = linkVal else {
                return .failure(_IterativeErrorMessage(message: "Invalid $link value; expected string"))
            }
            do {
                return .success(.link(try ATProtoLink(cidString: cidString)))
            } catch {
                return .failure(_IterativeErrorMessage(message: "Invalid $link CID: \(error)"))
            }
        }
        if let bytesVal = dict["$bytes"] {
            guard case let .string(base64String) = bytesVal else {
                return .failure(_IterativeErrorMessage(message: "Invalid $bytes value; expected base64 string"))
            }
            guard let data = Bytes.decodeRFC4648Base64(base64String) else {
                return .failure(_IterativeErrorMessage(message: "String is not RFC 4648 base64"))
            }
            return .success(.bytes(Bytes(data: data)))
        }
        return .success(.object(dict))
    }

    /// Parses one complete JSON value from `span` into `ATProtoData` using an
    /// explicit heap stack (O(1) call stack independent of nesting depth).
    @inline(never)
    private static func _parseRawJSONIteratively(
        _ span: Span<UInt8>,
        initialDepth: Int
    ) -> Result<ATProtoData, _IterativeDecodeFailure> {
        span.withUnsafeBufferPointer { buf in
            let count = buf.count
            var offset = 0
            var stack: [_IterativeFrame] = []

            @inline(__always)
            func skipWhitespace() {
                while offset < count {
                    let b = buf[offset]
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                        offset &+= 1
                    } else {
                        break
                    }
                }
            }

            func fail(_ message: String, trailing: CodingPath.Component? = nil) -> Result<ATProtoData, _IterativeDecodeFailure> {
                .failure(_IterativeDecodeFailure(
                    debugDescription: message,
                    relativePath: _relativeCodingPath(for: stack, trailing: trailing)
                ))
            }

            parseValue: while true {
                skipWhitespace()
                guard offset < count else {
                    return fail("Unexpected end of JSON input")
                }

                let byte = buf[offset]
                var value: ATProtoData

                switch byte {
                case 0x5B: // '['
                    guard initialDepth &+ stack.count < ATProtoData.maxDecodingDepth else {
                        return fail("ATProtoData nesting depth exceeded \(ATProtoData.maxDecodingDepth)")
                    }
                    offset &+= 1
                    skipWhitespace()
                    guard offset < count else {
                        return fail("Unexpected end of JSON array")
                    }
                    if buf[offset] == 0x5D { // ']'
                        offset &+= 1
                        value = .array([])
                    } else {
                        stack.append(.array([]))
                        continue parseValue
                    }

                case 0x7B: // '{'
                    guard initialDepth &+ stack.count < ATProtoData.maxDecodingDepth else {
                        return fail("ATProtoData nesting depth exceeded \(ATProtoData.maxDecodingDepth)")
                    }
                    offset &+= 1
                    skipWhitespace()
                    guard offset < count else {
                        return fail("Unexpected end of JSON object")
                    }
                    if buf[offset] == 0x7D { // '}'
                        offset &+= 1
                        value = .object([:])
                    } else {
                        let key: String
                        switch _parseJSONString(buf, span: span, offset: &offset) {
                        case let .success(parsedKey):
                            key = parsedKey
                        case let .failure(err):
                            return fail(err.message)
                        }
                        skipWhitespace()
                        guard offset < count, buf[offset] == 0x3A else { // ':'
                            return fail("Expected ':' after object key", trailing: .stringKey(key))
                        }
                        offset &+= 1
                        stack.append(.object(dict: [:], pendingKey: key))
                        continue parseValue
                    }

                case 0x22: // '"'
                    switch _parseJSONString(buf, span: span, offset: &offset) {
                    case let .success(str):
                        value = .string(str)
                    case let .failure(err):
                        return fail(err.message)
                    }

                case 0x74: // 't' -> true
                    guard offset &+ 4 <= count,
                          buf[offset &+ 1] == 0x72,
                          buf[offset &+ 2] == 0x75,
                          buf[offset &+ 3] == 0x65
                    else {
                        return fail("Invalid JSON boolean literal")
                    }
                    offset &+= 4
                    value = .bool(true)

                case 0x66: // 'f' -> false
                    guard offset &+ 5 <= count,
                          buf[offset &+ 1] == 0x61,
                          buf[offset &+ 2] == 0x6C,
                          buf[offset &+ 3] == 0x73,
                          buf[offset &+ 4] == 0x65
                    else {
                        return fail("Invalid JSON boolean literal")
                    }
                    offset &+= 5
                    value = .bool(false)

                case 0x6E: // 'n' -> null
                    guard offset &+ 4 <= count,
                          buf[offset &+ 1] == 0x75,
                          buf[offset &+ 2] == 0x6C,
                          buf[offset &+ 3] == 0x6C
                    else {
                        return fail("Invalid JSON null literal")
                    }
                    offset &+= 4
                    value = .null

                case 0x2D, 0x30 ... 0x39: // '-', '0'...'9'
                    let numStart = offset
                    if buf[offset] == 0x2D {
                        offset &+= 1
                        guard offset < count else {
                            return fail("Invalid JSON number")
                        }
                    }
                    if buf[offset] == 0x30 {
                        offset &+= 1
                        if offset < count, buf[offset] >= 0x30, buf[offset] <= 0x39 {
                            return fail("Leading zeros are not allowed in JSON numbers")
                        }
                    } else if buf[offset] >= 0x31, buf[offset] <= 0x39 {
                        offset &+= 1
                        while offset < count, buf[offset] >= 0x30, buf[offset] <= 0x39 {
                            offset &+= 1
                        }
                    } else {
                        return fail("Invalid JSON number")
                    }
                    if offset < count, buf[offset] == 0x2E { // '.'
                        offset &+= 1
                        guard offset < count, buf[offset] >= 0x30, buf[offset] <= 0x39 else {
                            return fail("Expected digit after decimal point in JSON number")
                        }
                        while offset < count, buf[offset] >= 0x30, buf[offset] <= 0x39 {
                            offset &+= 1
                        }
                    }
                    if offset < count, buf[offset] == 0x65 || buf[offset] == 0x45 { // 'e'/'E'
                        offset &+= 1
                        if offset < count, buf[offset] == 0x2B || buf[offset] == 0x2D {
                            offset &+= 1
                        }
                        guard offset < count, buf[offset] >= 0x30, buf[offset] <= 0x39 else {
                            return fail("Expected digit in JSON number exponent")
                        }
                        while offset < count, buf[offset] >= 0x30, buf[offset] <= 0x39 {
                            offset &+= 1
                        }
                    }
                    do throws(CodingError.Decoding) {
                        value = try ATProtoData._decodeNumberSpan(
                            span.extracting(numStart ..< offset),
                            at: CodingPath([])
                        )
                    } catch {
                        return fail(error.userDebugDescription ?? "Invalid JSON number")
                    }

                default:
                    return fail("Unexpected character in JSON value")
                }

                // Deliver completed `value` up the explicit heap stack.
                while !stack.isEmpty {
                    // Pop first so `elements` / `dict` keeps unique CoW ownership while mutating.
                    let top = stack.removeLast()
                    switch top {
                    case .array(var elements):
                        elements.append(value)
                        skipWhitespace()
                        guard offset < count else {
                            return fail("Unexpected end of JSON array")
                        }
                        let sep = buf[offset]
                        if sep == 0x2C { // ','
                            offset &+= 1
                            stack.append(.array(elements))
                            continue parseValue
                        } else if sep == 0x5D { // ']'
                            offset &+= 1
                            value = .array(elements)
                        } else {
                            return fail("Expected ',' or ']' in JSON array")
                        }

                    case .object(var dict, let pendingKey):
                        ATProtoData._insertFirstWins(value, forKey: pendingKey, into: &dict)
                        skipWhitespace()
                        guard offset < count else {
                            return fail("Unexpected end of JSON object")
                        }
                        let sep = buf[offset]
                        if sep == 0x2C { // ','
                            offset &+= 1
                            skipWhitespace()
                            let nextKey: String
                            switch _parseJSONString(buf, span: span, offset: &offset) {
                            case let .success(parsedKey):
                                nextKey = parsedKey
                            case let .failure(err):
                                return fail(err.message)
                            }
                            skipWhitespace()
                            guard offset < count, buf[offset] == 0x3A else { // ':'
                                return fail("Expected ':' after object key", trailing: .stringKey(nextKey))
                            }
                            offset &+= 1
                            stack.append(.object(dict: dict, pendingKey: nextKey))
                            continue parseValue
                        } else if sep == 0x7D { // '}'
                            offset &+= 1
                            if dict.count == 1 {
                                switch _finalizeSingleKeyResult(dict) {
                                case let .success(finalized):
                                    value = finalized
                                case let .failure(err):
                                    return fail(err.message)
                                }
                            } else {
                                value = .object(dict)
                            }
                        } else {
                            return fail("Expected ',' or '}' in JSON object")
                        }
                    }
                }

                skipWhitespace()
                guard offset == count else {
                    return fail("Unexpected trailing characters in JSON value")
                }
                return .success(value)
            }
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
        switch _finalizeSingleKeyResult(dict) {
        case let .success(value):
            return value
        case let .failure(err):
            throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: err.message)
        }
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
