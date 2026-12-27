import Foundation
import SIMDSerialization
import PetrelCore

extension ATProtoData: _PetrelFastJSONCodable {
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
extension ATProtoData: PetrelJSONCodable {
    /// Parses an arbitrary-precision JSON number directly from a UTF-8 `Span<UInt8>`,
    /// avoiding `String` heap allocation on the common signed 64-bit integer path and
    /// resolving fractional/exponent literals with exact decimal arithmetic so integers
    /// above `2^53` (e.g. `9007199254740993.0`, `Int64.max.0`, `Int64.min.0`) are never
    /// rounded through IEEE-754 `Double`.
    ///
    /// Note on backend parity: Foundation's `JSONDecoder` coerces precision-losing
    /// sub-ULP floats (`1.00000000000000001` → `1`, `9007199254740992.5` → `9007199254740992`,
    /// `1e-9999` → `0`) to `Int` even under strict decoding, whereas exact decimal
    /// decomposition here classifies them as fractional (`.float` lenient, rejected in
    /// `ATProtoDecoding.decodeStrict`). Similarly, typed `Int` fields on `NewJSONDecoder`
    /// reject float-syntax literals with magnitude `>= 2^53` (e.g. `9007199254740993.0`,
    /// `9007199254740992.5`) rather than risking lossy `Double` conversion.
    @usableFromInline
    static func _decodeNumberSpan(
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
                    let (add, aOv) = mul.addingReportingOverflow(UInt64(b &- 0x30))
                    if mOv || aOv {
                        overflow = true
                        break
                    }
                    acc = add
                    idx &+= 1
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
        return try _decodeDecimalNumberSpan(bytes, at: path)
    }

    @inline(never)
    private static func _decodeDecimalNumberSpan(
        _ bytes: Span<UInt8>,
        at path: CodingPath
    ) throws(CodingError.Decoding) -> ATProtoData {
        let count = bytes.count
        guard count > 0 else {
            throw CodingError.dataCorrupted(at: path, debugDescription: "Empty JSON number")
        }
        var idx = 0
        let isNegative = bytes[0] == 0x2D // '-'
        if isNegative {
            idx = 1
        }
        guard idx < count else {
            throw CodingError.dataCorrupted(at: path, debugDescription: "Invalid JSON number")
        }

        // Exact decimal decomposition: value = (-1)^isNegative * acc * 10^scale,
        // where `acc` holds all significant digits between the first and last non-zero
        // digit (so `acc` is not divisible by 10), and `scale = exp + trailingZeros - totalFracDigits`.
        var acc: UInt64 = 0
        var sigOverflow = false
        var hasNonZero = false
        var trailingZeros: Int64 = 0
        var totalFracDigits: Int64 = 0

        @inline(__always)
        func feedDigit(_ d: UInt8) {
            if !hasNonZero {
                if d != 0 {
                    hasNonZero = true
                    acc = UInt64(d)
                }
            } else if d == 0 {
                trailingZeros &+= 1
            } else {
                if !sigOverflow {
                    var z = trailingZeros
                    while z > 0 {
                        let (m, ov) = acc.multipliedReportingOverflow(by: 10)
                        if ov {
                            sigOverflow = true
                            break
                        }
                        acc = m
                        z -= 1
                    }
                    if !sigOverflow {
                        let (m, mOv) = acc.multipliedReportingOverflow(by: 10)
                        let (a, aOv) = m.addingReportingOverflow(UInt64(d))
                        if mOv || aOv {
                            sigOverflow = true
                        } else {
                            acc = a
                        }
                    }
                }
                trailingZeros = 0
            }
        }

        let intStart = idx
        while idx < count {
            let b = bytes[idx]
            if b >= 0x30 && b <= 0x39 {
                feedDigit(b &- 0x30)
                idx &+= 1
            } else {
                break
            }
        }
        guard idx > intStart else {
            let s = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
            throw CodingError.dataCorrupted(at: path, debugDescription: "Invalid JSON number: \(s)")
        }

        if idx < count, bytes[idx] == 0x2E { // '.'
            idx &+= 1
            let fracStart = idx
            while idx < count {
                let b = bytes[idx]
                if b >= 0x30 && b <= 0x39 {
                    feedDigit(b &- 0x30)
                    totalFracDigits &+= 1
                    idx &+= 1
                } else {
                    break
                }
            }
            guard idx > fracStart else {
                let s = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
                throw CodingError.dataCorrupted(at: path, debugDescription: "Invalid JSON number: \(s)")
            }
        }

        var exp: Int64 = 0
        if idx < count, bytes[idx] == 0x65 || bytes[idx] == 0x45 { // 'e' / 'E'
            idx &+= 1
            var expNeg = false
            if idx < count, bytes[idx] == 0x2B || bytes[idx] == 0x2D {
                expNeg = bytes[idx] == 0x2D
                idx &+= 1
            }
            let expStart = idx
            var expMag: Int64 = 0
            let expCap: Int64 = 1_000_000_000
            while idx < count {
                let b = bytes[idx]
                if b >= 0x30 && b <= 0x39 {
                    if expMag < expCap {
                        expMag = expMag &* 10 &+ Int64(b &- 0x30)
                        if expMag > expCap {
                            expMag = expCap
                        }
                    }
                    idx &+= 1
                } else {
                    break
                }
            }
            guard idx > expStart else {
                let s = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
                throw CodingError.dataCorrupted(at: path, debugDescription: "Invalid JSON number: \(s)")
            }
            exp = expNeg ? -expMag : expMag
        }

        guard idx == count else {
            let s = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
            throw CodingError.dataCorrupted(at: path, debugDescription: "Invalid JSON number: \(s)")
        }

        // Exact zero (e.g. 0.0, -0.0, 0e100, -0.000e-9999).
        if !hasNonZero {
            return .integer(0)
        }

        let scale = exp + trailingZeros - totalFracDigits

        if scale < 0 {
            // Non-zero digit to the right of the decimal point: strictly fractional.
            let s = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
            if _PetrelNewCodableStrictScope.isStrict {
                throw CodingError.dataCorrupted(
                    at: path,
                    debugDescription: "Floating-point number \(s) is not allowed in strict AT Protocol decoding"
                )
            }
            guard let doubleVal = Double(s), doubleVal.isFinite else {
                throw CodingError.dataCorrupted(at: path, debugDescription: "Non-finite JSON number: \(s)")
            }
            return .float(doubleVal)
        }

        // Exact mathematical integer.
        if !sigOverflow, scale <= 19 {
            var val = acc
            var overflow = false
            var remaining = scale
            while remaining > 0 {
                let (m, ov) = val.multipliedReportingOverflow(by: 10)
                if ov {
                    overflow = true
                    break
                }
                val = m
                remaining -= 1
            }
            if !overflow {
                if isNegative {
                    if val <= UInt64(Int64.max) {
                        return .integer(Int(-Int64(val)))
                    } else if val == UInt64(Int64.max) &+ 1 {
                        return .integer(Int(Int64.min))
                    }
                } else if val <= UInt64(Int64.max) {
                    return .integer(Int(val))
                } else {
                    throw CodingError.dataCorrupted(
                        at: path,
                        debugDescription: "Unsigned integer \(val) exceeds the signed 64-bit integer range"
                    )
                }
            }
        }

        let s = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        throw CodingError.dataCorrupted(
            at: path,
            debugDescription: "Integer \(s) exceeds the signed 64-bit integer range"
        )
    }

    @usableFromInline
    static func _decodeNumberString(
        _ s: String,
        at path: CodingPath
    ) throws(CodingError.Decoding) -> ATProtoData {
        var copy = s
        return try copy.withUTF8 { buf throws(CodingError.Decoding) in
            try _decodeNumberSpan(buf.span, at: path)
        }
    }

    private struct _IterativeDecodeFailure: Error {
        let debugDescription: String
        let relativePath: [CodingPath.Component]
        var nestingDepthExceeded = false
    }

    /// Mutable container frame stored in-place inside `stack: [_IterativeFrame]`.
    ///
    /// Mutating `stack[topIdx].array` and `&stack[topIdx].dict` in place via `Array`'s
    /// `_modify` accessor (instead of popping an enum binding `case .array(var elements):`
    /// while the enum local remains live) preserves unique CoW refcount = 1 in BOTH
    /// Debug (`-Onone`) and Release (`-O`), guaranteeing strictly amortized O(1) appends
    /// and inserts (O(n) total) with zero per-container heap-box allocations.
    private struct _IterativeFrame {
        var isObject: Bool
        var remaining: Int = 0
        var array: [ATProtoData]
        var dict: [String: ATProtoData]
        var pendingKey: String?

        @inline(__always)
        static func makeArray() -> _IterativeFrame {
            _IterativeFrame(isObject: false, array: [], dict: [:], pendingKey: nil)
        }

        @inline(__always)
        static func makeObject(pendingKey: String) -> _IterativeFrame {
            _IterativeFrame(isObject: true, array: [], dict: [:], pendingKey: pendingKey)
        }

        @inline(__always)
        static func makeCBORArray(remaining: Int) -> _IterativeFrame {
            _IterativeFrame(isObject: false, remaining: remaining, array: [], dict: [:], pendingKey: nil)
        }

        @inline(__always)
        static func makeCBORMap(remaining: Int) -> _IterativeFrame {
            _IterativeFrame(isObject: true, remaining: remaining, array: [], dict: [:], pendingKey: nil)
        }
    }

    /// Uniform iterative entry point for NewCodable `ATProtoData` decoding at every depth `0..64`.
    ///
    /// Routes all depths through `decoder.withRawJSONBytes` (strict RFC 8259: no trailing commas)
    /// and the explicit heap-stack parser `_parseRawJSONIteratively`, delivering:
    /// - one uniform strict trailing-comma policy across depths `0..64` for `ATProtoData`,
    ///   typed Lexicon `extraFields`, and unregistered/fallback `ATProtocolUnknown` (no
    ///   depth-dependent split; registered-`$type` typed records without `extraFields` stay
    ///   lenient on the typed hot path, matching Foundation);
    /// - O(1) call stack independent of nesting depth (safe on 512 KiB secondary threads in Debug & Release);
    /// - O(n) linear scaling on arbitrarily wide arrays and objects in both Debug and Release.
    /// Decodes an undeclared extra-field value inside a generated/macro object or record.
    ///
    /// Runs iteratively (O(1) stack, strict RFC 8259 on the extra-field value) without
    /// unconditionally marking ``_PetrelPureDecodeScope`` impure, so records carrying valid
    /// extra fields stay on the single-pass typed hot path instead of rewinding and re-parsing
    /// the entire record through `ATProtoData` + DAG-CBOR round-trip verification.
    ///
    /// Marks `_PetrelPureDecodeScope` impure ONLY when:
    /// - A floating-point value (`.float`) appears anywhere in the extra-field subtree (which
    ///   DAG-CBOR rejects and `ATProtocolUnknown` must demote to `.data`), or
    /// - Combined container nesting depth (`extraDepth + max(1, codingPathDepth)`) reaches
    ///   ``maxDecodingDepth`` (`64`), so the fallback path enforces the exact whole-record
    ///   64-level nesting limit across both root and nested sub-object `extraFields`.
    @inline(never)
    public static func _decodeExtraFieldValue<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        codingPathDepth: Int? = nil
    ) throws(CodingError.Decoding) -> ATProtoData {
        let inPureScope = _PetrelPureDecodeScope.current != nil
        let initialDepth = inPureScope ? 1 : 0
        var sawFloat = false
        var maxObservedDepth = initialDepth
        let result: Result<ATProtoData, _IterativeDecodeFailure> = try decoder.withRawJSONBytes { span throws(CodingError.Decoding) in
            ATProtoData._parseRawJSONIteratively(
                span,
                initialDepth: initialDepth,
                sawFloat: &sawFloat,
                maxObservedDepth: &maxObservedDepth
            )
        }
        switch result {
        case let .success(value):
            if inPureScope {
                if _slowPath(sawFloat) {
                    _PetrelPureDecodeScope.markImpure()
                } else {
                    let extraDepth = maxObservedDepth &- initialDepth
                    let pathDepth = max(1, codingPathDepth ?? decoder.codingPath.components.count)
                    if _slowPath(extraDepth &+ pathDepth >= ATProtoData.maxDecodingDepth) {
                        _PetrelPureDecodeScope.markImpure()
                    }
                }
            }
            return value
        case let .failure(failure):
            try ATProtoData._throwIterativeFailure(failure, parentPath: decoder.codingPath)
        }
    }

    @inline(never)
    @usableFromInline
    static func _decodeIteratively<D: JSONDecoderProtocol & ~Escapable>(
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

    /// `_decodeIteratively` for an unknown-record slot (``ATProtocolUnknown``).
    ///
    /// A value nested deeper than ``maxDecodingDepth`` does not fail the enclosing response:
    /// lenient decoding returns an ``ATProtocolDecodingFailure`` placeholder instead
    /// (`degraded == true`). `withRawJSONBytes` has already validated and consumed the value by
    /// the time the depth check runs, so the decoder is left exactly where a success leaves it.
    /// Strict decoding throws as before.
    @inline(never)
    @usableFromInline
    static func _decodeSlotIteratively<D: JSONDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> (data: ATProtoData, degraded: Bool) {
        var degraded = false
        let result: Result<ATProtoData, _IterativeDecodeFailure> = try decoder.withRawJSONBytes { span throws(CodingError.Decoding) in
            let parsed = ATProtoData._parseRawJSONIteratively(span, initialDepth: 0)
            guard case let .failure(failure) = parsed,
                  failure.nestingDepthExceeded,
                  !_PetrelNewCodableStrictScope.isStrict
            else {
                return parsed
            }
            degraded = true
            let originalType = (try? _petrelNewJSONDecoder().decode(
                ATProtocolUnknown._RawJSONTypeTagPeek.self,
                from: span.bytes
            ))?.typeID
            return .success(ATProtocolDecodingFailure._nestingDepthPlaceholder(originalTypeIdentifier: originalType))
        }
        switch result {
        case let .success(value):
            return (value, degraded)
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
            if frame.isObject {
                if let pendingKey = frame.pendingKey {
                    components.append(.stringKey(pendingKey))
                }
            } else {
                components.append(.index(frame.array.count))
            }
        }
        if let trailing {
            components.append(trailing)
        }
        return components
    }

    @inline(__always)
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

    @inline(__always)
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
                return try .success(.link(ATProtoLink(cidString: cidString)))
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

    /// Parses one complete RFC 8259 JSON value from `span` into `ATProtoData` using an
    /// explicit heap stack (O(1) call stack independent of nesting depth, O(n) total time).
    @inline(never)
    private static func _parseRawJSONIteratively(
        _ span: Span<UInt8>,
        initialDepth: Int
    ) -> Result<ATProtoData, _IterativeDecodeFailure> {
        var sawFloat = false
        var maxObservedDepth = initialDepth
        return _parseRawJSONIteratively(
            span,
            initialDepth: initialDepth,
            sawFloat: &sawFloat,
            maxObservedDepth: &maxObservedDepth
        )
    }

    @inline(never)
    private static func _parseRawJSONIteratively(
        _ span: Span<UInt8>,
        initialDepth: Int,
        sawFloat: inout Bool,
        maxObservedDepth: inout Int
    ) -> Result<ATProtoData, _IterativeDecodeFailure> {
        var localSawFloat = false
        var localMaxDepth = initialDepth
        let parsed: Result<ATProtoData, _IterativeDecodeFailure> = span.withUnsafeBufferPointer { buf in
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

            func failDepthExceeded() -> Result<ATProtoData, _IterativeDecodeFailure> {
                .failure(_IterativeDecodeFailure(
                    debugDescription: "ATProtoData nesting depth exceeded \(ATProtoData.maxDecodingDepth)",
                    relativePath: _relativeCodingPath(for: stack),
                    nestingDepthExceeded: true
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
                        return failDepthExceeded()
                    }
                    let enteredArrDepth = initialDepth &+ stack.count &+ 1
                    if enteredArrDepth > localMaxDepth {
                        localMaxDepth = enteredArrDepth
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
                        stack.append(.makeArray())
                        continue parseValue
                    }

                case 0x7B: // '{'
                    guard initialDepth &+ stack.count < ATProtoData.maxDecodingDepth else {
                        return failDepthExceeded()
                    }
                    let enteredObjDepth = initialDepth &+ stack.count &+ 1
                    if enteredObjDepth > localMaxDepth {
                        localMaxDepth = enteredObjDepth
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
                        stack.append(.makeObject(pendingKey: key))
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
                    let isNegative = buf[offset] == 0x2D
                    if isNegative {
                        offset &+= 1
                        guard offset < count else {
                            return fail("Invalid JSON number")
                        }
                    }
                    var acc: UInt64 = 0
                    var intOverflow = false
                    let firstDigit = buf[offset]
                    if firstDigit == 0x30 {
                        offset &+= 1
                        if offset < count, buf[offset] >= 0x30, buf[offset] <= 0x39 {
                            return fail("Leading zeros are not allowed in JSON numbers")
                        }
                    } else if firstDigit >= 0x31, firstDigit <= 0x39 {
                        acc = UInt64(firstDigit &- 0x30)
                        offset &+= 1
                        while offset < count {
                            let d = buf[offset]
                            guard d >= 0x30 && d <= 0x39 else { break }
                            if !intOverflow {
                                let (mul, mOv) = acc.multipliedReportingOverflow(by: 10)
                                let (add, aOv) = mul.addingReportingOverflow(UInt64(d &- 0x30))
                                if mOv || aOv {
                                    intOverflow = true
                                } else {
                                    acc = add
                                }
                            }
                            offset &+= 1
                        }
                    } else {
                        return fail("Invalid JSON number")
                    }
                    var hasFractionOrExponent = false
                    if offset < count, buf[offset] == 0x2E { // '.'
                        hasFractionOrExponent = true
                        offset &+= 1
                        guard offset < count, buf[offset] >= 0x30, buf[offset] <= 0x39 else {
                            return fail("Expected digit after decimal point in JSON number")
                        }
                        while offset < count, buf[offset] >= 0x30, buf[offset] <= 0x39 {
                            offset &+= 1
                        }
                    }
                    if offset < count, buf[offset] == 0x65 || buf[offset] == 0x45 { // 'e'/'E'
                        hasFractionOrExponent = true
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
                    if !hasFractionOrExponent, !intOverflow {
                        if isNegative {
                            if acc <= UInt64(Int64.max) {
                                value = .integer(Int(-Int64(acc)))
                            } else if acc == UInt64(Int64.max) &+ 1 {
                                value = .integer(Int(Int64.min))
                            } else {
                                let s = span.extracting(numStart ..< offset).withUnsafeBufferPointer {
                                    String(decoding: $0, as: UTF8.self)
                                }
                                return fail("Integer \(s) exceeds the signed 64-bit integer range")
                            }
                        } else if acc <= UInt64(Int64.max) {
                            value = .integer(Int(acc))
                        } else {
                            return fail("Unsigned integer \(acc) exceeds the signed 64-bit integer range")
                        }
                    } else {
                        do throws(CodingError.Decoding) {
                            value = try ATProtoData._decodeDecimalNumberSpan(
                                span.extracting(numStart ..< offset),
                                at: CodingPath([])
                            )
                            if case .float = value {
                                localSawFloat = true
                            }
                        } catch {
                            return fail(error.userDebugDescription ?? "Invalid JSON number")
                        }
                    }

                default:
                    return fail("Unexpected character in JSON value")
                }

                // Deliver completed `value` up the explicit heap stack.
                // Mutate `stack[topIdx]` in place so `array` and `dict` stay uniquely referenced
                // (refcount == 1) in both Debug (-Onone) and Release (-O), giving O(n) total time.
                while !stack.isEmpty {
                    let topIdx = stack.count &- 1
                    if !stack[topIdx].isObject {
                        stack[topIdx].array.append(value)
                        skipWhitespace()
                        guard offset < count else {
                            return fail("Unexpected end of JSON array")
                        }
                        let sep = buf[offset]
                        if sep == 0x2C { // ','
                            offset &+= 1
                            continue parseValue
                        } else if sep == 0x5D { // ']'
                            offset &+= 1
                            let finished = stack.removeLast()
                            value = .array(finished.array)
                        } else {
                            return fail("Expected ',' or ']' in JSON array")
                        }
                    } else {
                        let key = stack[topIdx].pendingKey ?? ""
                        stack[topIdx].pendingKey = nil
                        ATProtoData._insertFirstWins(value, forKey: key, into: &stack[topIdx].dict)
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
                            stack[topIdx].pendingKey = nextKey
                            continue parseValue
                        } else if sep == 0x7D { // '}'
                            offset &+= 1
                            // Pop BEFORE finalizing `$link`/`$bytes` so any validation error reports
                            // the enclosing object's codingPath rather than a child key.
                            let finished = stack.removeLast()
                            if finished.dict.count == 1 {
                                switch _finalizeSingleKeyResult(finished.dict) {
                                case let .success(finalized):
                                    value = finalized
                                case let .failure(err):
                                    return fail(err.message)
                                }
                            } else {
                                value = .object(finished.dict)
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
        sawFloat = localSawFloat
        maxObservedDepth = localMaxDepth
        return parsed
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
    static func _insertFirstWins<V>(_ value: V, forKey key: String, into dict: inout [String: V]) {
        if let previous = dict.updateValue(value, forKey: key) {
            _restoreFirstValue(previous, forKey: key, into: &dict)
        }
    }

    @inline(never)
    @usableFromInline
    static func _restoreFirstValue<V>(_ previous: V, forKey key: String, into dict: inout [String: V]) {
        dict[key] = previous
    }

    @inlinable
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtoData {
        _PetrelPureDecodeScope.markImpure()
        return try ATProtoData._decodeIteratively(from: &decoder, initialDepth: 0)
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

// MARK: - DAG-CBOR Support & Conformances (ATProtoData)

extension ATProtoData: _PetrelFastDAGCBORCodable {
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
extension ATProtoData: PetrelCBORCodable {
    /// Parses one complete validated CBOR item from `raw` iteratively (`O(1)` call stack)
    /// into `ATProtoData`, preserving 1-key `$link`/`$bytes` map coercion and
    /// `maxDecodingDepth` checks.
    private static func _parseRawCBORIteratively(
        _ raw: Span<UInt8>,
        initialDepth: Int,
        stringifyUnsignedAboveIntMax: Bool,
        maxObservedDepth: inout Int
    ) -> Result<ATProtoData, _IterativeDecodeFailure> {
        let count = raw.count
        var offset = 0
        var stack: [_IterativeFrame] = []
        var localMaxDepth = initialDepth

        @inline(__always)
        func fail(
            _ message: String,
            trailing: CodingPath.Component? = nil,
            nestingDepthExceeded: Bool = false
        ) -> Result<ATProtoData, _IterativeDecodeFailure> {
            maxObservedDepth = localMaxDepth
            return .failure(_IterativeDecodeFailure(
                debugDescription: message,
                relativePath: ATProtoData._relativeCodingPath(for: stack, trailing: trailing),
                nestingDepthExceeded: nestingDepthExceeded
            ))
        }

        @inline(__always)
        func readArg() -> UInt64? {
            guard offset < count else { return nil }
            let info = raw[offset] & 0x1F
            offset &+= 1
            switch info {
            case 0 ..< 24:
                return UInt64(info)
            case 24:
                guard offset < count else { return nil }
                let v = UInt64(raw[offset])
                offset &+= 1
                return v
            case 25:
                guard count &- offset >= 2 else { return nil }
                let v = (UInt64(raw[offset]) << 8) | UInt64(raw[offset &+ 1])
                offset &+= 2
                return v
            case 26:
                guard count &- offset >= 4 else { return nil }
                let v = (UInt64(raw[offset]) << 24)
                    | (UInt64(raw[offset &+ 1]) << 16)
                    | (UInt64(raw[offset &+ 2]) << 8)
                    | UInt64(raw[offset &+ 3])
                offset &+= 4
                return v
            case 27:
                guard count &- offset >= 8 else { return nil }
                var v: UInt64 = 0
                for i in 0 ..< 8 {
                    v = (v << 8) | UInt64(raw[offset &+ i])
                }
                offset &+= 8
                return v
            default:
                return nil
            }
        }

        @inline(__always)
        func readTextString() -> String? {
            guard offset < count, (raw[offset] >> 5) == 3, let lenArg = readArg(),
                  lenArg <= UInt64(Int.max)
            else { return nil }
            let len = Int(lenArg)
            guard count &- offset >= len else { return nil }
            let start = offset
            offset &+= len
            return raw.withUnsafeBufferPointer { buf in
                let sub = UnsafeBufferPointer(start: buf.baseAddress!.advanced(by: start), count: len)
                return String(decoding: sub, as: UTF8.self)
            }
        }

        var rootResult: ATProtoData?

        valueLoop: while true {
            if let top = stack.last, top.isObject, top.pendingKey == nil {
                guard let key = readTextString() else {
                    return fail("CBOR map key must be a text string")
                }
                stack[stack.count &- 1].pendingKey = key
            }

            guard offset < count else {
                return fail("Unexpected end of CBOR input")
            }

            let major = raw[offset] >> 5
            var finishedValue: ATProtoData?

            switch major {
            case 0:
                guard let uint = readArg() else {
                    return fail("Invalid CBOR unsigned integer")
                }
                if uint <= UInt64(Int.max) {
                    finishedValue = .integer(Int(uint))
                } else if stringifyUnsignedAboveIntMax {
                    finishedValue = .string(String(uint))
                } else {
                    return fail("Unsigned integer \(uint) exceeds the signed 64-bit integer range")
                }

            case 1:
                guard let arg = readArg() else {
                    return fail("Invalid CBOR negative integer")
                }
                guard arg <= UInt64(Int64.max) else {
                    return fail("CBOR negative integer argument exceeds the Int64 decoding boundary")
                }
                finishedValue = .integer(Int(-Int64(arg) - 1))

            case 2:
                guard let lenArg = readArg(), lenArg <= UInt64(Int.max) else {
                    return fail("Invalid CBOR byte string length")
                }
                let len = Int(lenArg)
                guard count &- offset >= len else {
                    return fail("CBOR byte string exceeds remaining input")
                }
                let start = offset
                offset &+= len
                let data = raw.withUnsafeBufferPointer { buf in
                    Data(bytes: buf.baseAddress!.advanced(by: start), count: len)
                }
                finishedValue = .bytes(Bytes(data: data))

            case 3:
                guard let s = readTextString() else {
                    return fail("Invalid CBOR text string")
                }
                finishedValue = .string(s)

            case 4:
                guard let countArg = readArg(), countArg <= UInt64(Int.max) else {
                    return fail("Invalid CBOR array count")
                }
                let elemCount = Int(countArg)
                let nextDepth = initialDepth &+ stack.count &+ 1
                if nextDepth > localMaxDepth { localMaxDepth = nextDepth }
                if nextDepth > ATProtoData.maxDecodingDepth {
                    return fail(
                        "CBOR nesting depth exceeded \(ATProtoData.maxDecodingDepth)",
                        nestingDepthExceeded: true
                    )
                }
                if elemCount == 0 {
                    finishedValue = .array([])
                } else {
                    var frame = _IterativeFrame.makeCBORArray(remaining: elemCount)
                    frame.array.reserveCapacity(min(elemCount, 4096))
                    stack.append(frame)
                    continue valueLoop
                }

            case 5:
                guard let countArg = readArg(), countArg <= UInt64(Int.max) else {
                    return fail("Invalid CBOR map count")
                }
                let pairCount = Int(countArg)
                let nextDepth = initialDepth &+ stack.count &+ 1
                if nextDepth > localMaxDepth { localMaxDepth = nextDepth }
                if nextDepth > ATProtoData.maxDecodingDepth {
                    return fail(
                        "CBOR nesting depth exceeded \(ATProtoData.maxDecodingDepth)",
                        nestingDepthExceeded: true
                    )
                }
                if pairCount == 0 {
                    finishedValue = .object([:])
                } else {
                    var frame = _IterativeFrame.makeCBORMap(remaining: pairCount)
                    frame.dict.reserveCapacity(min(pairCount, 4096))
                    stack.append(frame)
                    continue valueLoop
                }

            case 6:
                guard let tag = readArg() else {
                    return fail("Invalid CBOR tag")
                }
                guard tag == 42 else {
                    return fail("Unsupported CBOR tag: \(tag)")
                }
                guard offset < count, (raw[offset] >> 5) == 2,
                      let lenArg = readArg(), lenArg <= UInt64(Int.max)
                else {
                    return fail("Tag 42 payload must be bytes starting with 0x00")
                }
                let len = Int(lenArg)
                guard count &- offset >= len, len > 1, raw[offset] == 0x00 else {
                    return fail("Tag 42 payload must be bytes starting with 0x00")
                }
                let start = offset
                offset &+= len
                do {
                    let cid: CID = try raw.withUnsafeBufferPointer { buf in
                        let ptr = buf.baseAddress!.advanced(by: start &+ 1)
                        let span = RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: ptr, count: len &- 1))
                        return try CID(bytes: span)
                    }
                    try ATProtoLink.validate(cid)
                    finishedValue = .link(ATProtoLink(cid: cid))
                } catch {
                    return fail("Invalid CID in Tag 42: \(error)")
                }

            case 7:
                let info = raw[offset] & 0x1F
                offset &+= 1
                switch info {
                case 20: finishedValue = .bool(false)
                case 21: finishedValue = .bool(true)
                case 22: finishedValue = .null
                default: return fail("Floating-point or unsupported simple CBOR value is not allowed in DAG-CBOR")
                }

            default:
                return fail("Unsupported CBOR major type \(major)")
            }

            while let current = finishedValue {
                guard !stack.isEmpty else {
                    rootResult = current
                    break valueLoop
                }
                let topIdx = stack.count &- 1
                if stack[topIdx].isObject {
                    let key = stack[topIdx].pendingKey ?? ""
                    stack[topIdx].pendingKey = nil
                    ATProtoData._insertFirstWins(current, forKey: key, into: &stack[topIdx].dict)
                } else {
                    stack[topIdx].array.append(current)
                }
                stack[topIdx].remaining &-= 1
                if stack[topIdx].remaining > 0 {
                    finishedValue = nil
                    break
                }
                let closed = stack.removeLast()
                if closed.isObject {
                    if closed.dict.count == 1 {
                        if let linkVal = closed.dict["$link"] {
                            guard case let .string(cidString) = linkVal,
                                  let cid = try? CID.parse(cidString)
                            else {
                                return fail("Invalid $link value; expected valid CID string")
                            }
                            finishedValue = .link(ATProtoLink(cid: cid))
                            continue
                        }
                        if let bytesVal = closed.dict["$bytes"] {
                            guard case let .string(base64String) = bytesVal,
                                  let data = Bytes.decodeRFC4648Base64(base64String)
                            else {
                                return fail("Invalid base64 in exact $bytes object")
                            }
                            finishedValue = .bytes(Bytes(data: data))
                            continue
                        }
                    }
                    finishedValue = .object(closed.dict)
                } else {
                    finishedValue = .array(closed.array)
                }
            }
        }

        maxObservedDepth = localMaxDepth
        guard let rootResult else {
            return fail("Empty CBOR value")
        }
        guard offset == count else {
            return fail("Unexpected trailing bytes in CBOR value")
        }
        return .success(rootResult)
    }

    @inline(never)
    @usableFromInline
    static func _decodeCBORIteratively<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        initialDepth: Int,
        stringifyUnsignedAboveIntMax: Bool = false
    ) throws(CodingError.Decoding) -> ATProtoData {
        var maxObserved = initialDepth
        let result: Result<ATProtoData, _IterativeDecodeFailure> = try decoder.withRawCBORBytes { span throws(CodingError.Decoding) in
            ATProtoData._parseRawCBORIteratively(
                span,
                initialDepth: initialDepth,
                stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax,
                maxObservedDepth: &maxObserved
            )
        }
        switch result {
        case let .success(value):
            return value
        case let .failure(failure):
            try ATProtoData._throwIterativeFailure(failure, parentPath: decoder.codingPath)
        }
    }

    @inline(never)
    @usableFromInline
    static func _decodeCBORSlotIteratively<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        stringifyUnsignedAboveIntMax: Bool = false
    ) throws(CodingError.Decoding) -> (data: ATProtoData, degraded: Bool) {
        let parsed = try decoder.withRawCBORBytes { span throws(CodingError.Decoding) in
            Self._parsePrevalidatedCBORSlot(span, stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax)
        }
        switch parsed {
        case let .success(slot):
            return slot
        case let .failure(failure):
            try Self._throwIterativeFailure(failure, parentPath: decoder.codingPath)
        }
    }

    /// The caller has validated the complete record against its CAR preflight limits.
    static func _decodePrevalidatedCBORRecord(
        _ data: Data,
        stringifyUnsignedAboveIntMax: Bool
    ) throws(CodingError.Decoding) -> ATProtoData {
        try _decodePrevalidatedCBORRecord(data.bytes, stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax)
    }

    /// Borrowed-bytes form of ``_decodePrevalidatedCBORRecord(_:stringifyUnsignedAboveIntMax:)``.
    static func _decodePrevalidatedCBORRecord(
        _ bytes: RawSpan,
        stringifyUnsignedAboveIntMax: Bool
    ) throws(CodingError.Decoding) -> ATProtoData {
        let parsed = Self._parsePrevalidatedCBORSlot(
            Span<UInt8>(_bytes: bytes),
            stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax
        )
        switch parsed {
        case let .success(slot):
            return slot.data
        case let .failure(failure):
            try Self._throwIterativeFailure(failure, parentPath: CodingPath([]))
        }
    }

    private static func _parsePrevalidatedCBORSlot(
        _ span: Span<UInt8>,
        stringifyUnsignedAboveIntMax: Bool
    ) -> Result<(data: ATProtoData, degraded: Bool), _IterativeDecodeFailure> {
        var maxObserved = 0
        let parsed = Self._parseRawCBORIteratively(
            span,
            initialDepth: 0,
            stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax,
            maxObservedDepth: &maxObserved
        )
        switch parsed {
        case let .success(value):
            return .success((value, false))
        case let .failure(failure):
            guard failure.nestingDepthExceeded, !_PetrelNewCodableStrictScope.isStrict else {
                return .failure(failure)
            }
            let originalType = try? NewCBORDecoder(options: .dagCBOR).withDecoder(from: span.bytes) { d throws(CodingError.Decoding) -> String? in
                try d.decodeStruct { s throws(CodingError.Decoding) in
                    try s.peekField(key: "$type") { val throws(CodingError.Decoding) in
                        try val.decode(String.self)
                    }
                }
            }
            let placeholder = ATProtocolDecodingFailure._nestingDepthPlaceholder(originalTypeIdentifier: originalType)
            return .success((placeholder, true))
        }
    }

    @inline(never)
    public static func _decodeExtraFieldValue<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D,
        codingPathDepth: Int? = nil
    ) throws(CodingError.Decoding) -> ATProtoData {
        let inPureScope = _PetrelPureDecodeScope.current != nil
        let initialDepth = inPureScope ? 1 : 0
        var maxObservedDepth = initialDepth
        let result: Result<ATProtoData, _IterativeDecodeFailure> = try decoder.withRawCBORBytes { span throws(CodingError.Decoding) in
            ATProtoData._parseRawCBORIteratively(
                span,
                initialDepth: initialDepth,
                stringifyUnsignedAboveIntMax: false,
                maxObservedDepth: &maxObservedDepth
            )
        }
        switch result {
        case let .success(value):
            if inPureScope {
                let extraDepth = maxObservedDepth &- initialDepth
                let pathDepth = max(1, codingPathDepth ?? decoder.codingPath.components.count)
                if _slowPath(extraDepth &+ pathDepth >= ATProtoData.maxDecodingDepth) {
                    _PetrelPureDecodeScope.markImpure()
                }
            }
            return value
        case let .failure(failure):
            try ATProtoData._throwIterativeFailure(failure, parentPath: decoder.codingPath)
        }
    }

    @inlinable
    public static func decode(
        from decoder: inout some CBORDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> ATProtoData {
        _PetrelPureDecodeScope.markImpure()
        return try ATProtoData._decodeCBORIteratively(from: &decoder, initialDepth: 0)
    }

    @inlinable
    public static func decode(
        from decoder: inout CBORParserDecoder
    ) throws(CodingError.Decoding) -> ATProtoData {
        _PetrelPureDecodeScope.markImpure()
        return try ATProtoData._decodeCBORIteratively(from: &decoder, initialDepth: 0)
    }

    @inlinable
    public func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        switch self {
        case .null:
            try encoder.encodeNil()
        case let .bool(v):
            try encoder.encode(v)
        case let .integer(v):
            try encoder.encode(v)
        case .float:
            throw CodingError.invalidEncodedValue(
                valueDescription: "Float",
                at: encoder.codingPath,
                debugDescription: "Floating-point values are not allowed in DAG-CBOR"
            )
        case let .string(v):
            try encoder.encodeString(v)
        case let .bytes(v):
            try v.encode(to: &encoder)
        case let .link(v):
            try v.encode(to: &encoder)
        case let .array(arr):
            try encoder.encodeArray(elementCount: arr.count) { a throws(CodingError.Encoding) in
                for item in arr {
                    try a.encode(item)
                }
            }
        case let .object(dict):
            var pairs = Array(dict)
            pairs.sort { DAGCBOR.canonicalKeyPrecedes($0.key, $1.key) }
            try encoder.encodeDictionary(elementCount: pairs.count) { d throws(CodingError.Encoding) in
                for (k, v) in pairs {
                    try d.encode(key: k, value: v)
                }
            }
        }
    }
}
