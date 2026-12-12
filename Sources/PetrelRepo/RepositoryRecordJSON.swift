import Foundation
import Petrel
import PetrelCore

/// Why a JSON document is not a valid AT Protocol data-model value.
public enum RepositoryRecordJSONError: Error, Sendable, Equatable {
    /// The text is not well-formed JSON (RFC 8259), or has trailing content.
    case malformedJSON
    /// An object repeats a key.
    case duplicateKey(String)
    /// A number has a fractional part or is outside the 64-bit integer range.
    /// The data model has no floating-point type.
    case nonIntegerNumber
    /// A `$link` object is not exactly `{"$link": "<cid>"}` with a valid CID.
    case invalidLink
    /// A `$bytes` object is not exactly `{"$bytes": "<base64>"}`.
    case invalidBytes
    /// A `$type: "blob"` object lacks `ref`, `mimeType` or `size`, one of
    /// them has the wrong type, `size` is not positive, or it has extra fields.
    case invalidBlob
    /// A record's top level is not an object with a non-empty string `$type`.
    case invalidRecord
    /// The document nests more deeply than the limit.
    case nestingTooDeep
}

public extension PublicRecordValue {
    /// Parses the JSON representation of a data-model value.
    ///
    /// Applies the data model's JSON conventions: `{"$link": cid}` becomes a
    /// link, `{"$bytes": base64}` becomes bytes, a number must be an integer
    /// (`123.0` is accepted as 123; `123.456` is not), and a blob object must
    /// have a link `ref`, a string `mimeType` and an integer `size`.
    ///
    /// The parser is strict JSON: no duplicate keys, no trailing content, no
    /// lone surrogates.
    ///
    /// - Parameters:
    ///   - json: UTF-8 JSON text.
    ///   - maximumDepth: Deepest allowed nesting of arrays and objects.
    /// - Throws: ``RepositoryRecordJSONError``.
    init(json: Data, maximumDepth: Int = 64) throws {
        self = try json.bytes.withUnsafeBytes { rawBuf in
            let span = Span<UInt8>(_unsafeElements: rawBuf.bindMemory(to: UInt8.self))
            var parser = DataModelJSONParser(maximumDepth: maximumDepth)
            return try parser.parseDocument(span)
        }
    }

    /// The JSON representation of this value, with object keys sorted.
    func jsonData() -> Data {
        var output = [UInt8]()
        output.reserveCapacity(256)
        DataModelJSONWriter.write(self, to: &output)
        return Data(output)
    }

    /// Encodes this value as canonical DAG-CBOR (DRISL).
    ///
    /// The encoder is strict, as the specification asks of writers: integers
    /// must be within ±(2^53 − 1) and links must be blessed CIDs.
    ///
    /// - Throws: ``PublicRepositoryDomainError``.
    func dagCBOR(maximumDepth: Int = 64) throws -> Data {
        try PublicRepositoryRecordCodec.encodeValue(self, maximumDepth: maximumDepth)
    }

    /// Strictly decodes a DAG-CBOR map into a data-model value.
    ///
    /// Rejects everything DAG-CBOR forbids: floats, indefinite lengths,
    /// non-minimal integers and lengths, map keys that are unsorted,
    /// duplicated or not strings, tags other than 42, a tag 42 that is not a
    /// CID, and trailing bytes.
    ///
    /// - Parameters:
    ///   - dagCBOR: The encoded map.
    ///   - policy: What to tolerate in integers and links.
    ///   - maximumDepth: Deepest allowed nesting.
    /// - Throws: ``RepositoryMSTValidationError/invalidRecordBlock`` or
    ///   ``RepositoryMSTValidationError/unsupportedRecordLink``.
    init(
        dagCBOR: Data,
        policy: RepositoryReadPolicy = .dataModel,
        maximumDepth: Int = 64
    ) throws {
        self = try RepositoryRecordBlockValidator.decodePublicRecordObject(
            dagCBOR, maximumDepth: maximumDepth, policy: policy
        )
    }

    /// Converts a pure ``ATProtoData`` data-model value (rejecting lenient-only floats).
    internal init(dataModel data: ATProtoData) throws {
        switch data {
        case .null: self = .null
        case let .bool(value): self = .bool(value)
        case let .integer(value): self = .integer(value)
        case let .string(value): self = .string(value)
        case let .bytes(value): self = .bytes(value.data)
        case let .link(value): self = .link(value.cid)
        case let .array(values):
            self = .array(try values.map { try PublicRecordValue(dataModel: $0) })
        case let .object(fields):
            self = .object(try fields.mapValues { try PublicRecordValue(dataModel: $0) })
        case .float:
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
    }
}

public extension PublicRecord {
    /// Parses a record from its JSON representation.
    ///
    /// The top level must be an object whose `$type` is a non-empty string.
    ///
    /// - Throws: ``RepositoryRecordJSONError``.
    init(json: Data, maximumDepth: Int = 64) throws {
        guard case let .object(fields) = try PublicRecordValue(json: json, maximumDepth: maximumDepth),
              case let .string(type)? = fields["$type"], !type.isEmpty else {
            throw RepositoryRecordJSONError.invalidRecord
        }
        self.init(fields)
    }

    /// The record's `$type`, if it has one.
    var type: String? {
        if case let .string(type)? = fields["$type"] { return type }
        return nil
    }

    /// The JSON representation of this record, with object keys sorted.
    func jsonData() -> Data {
        PublicRecordValue.object(fields).jsonData()
    }
}

// MARK: - Parser

/// A strict RFC 8259 parser operating directly over `Span<UInt8>` that produces
/// data-model values directly, so no intermediate number type can blur the line
/// between `1`, `1.0` and `true`.
private struct DataModelJSONParser: ~Copyable, ~Sendable {
    let maximumDepth: Int
    var offset = 0

    init(maximumDepth: Int) {
        self.maximumDepth = maximumDepth
    }

    mutating func parseDocument(_ bytes: Span<UInt8>) throws -> PublicRecordValue {
        skipWhitespace(bytes)
        let value = try parseValue(bytes, depth: 0)
        skipWhitespace(bytes)
        guard offset == bytes.count else { throw RepositoryRecordJSONError.malformedJSON }
        return value
    }

    @inline(__always)
    private mutating func skipWhitespace(_ bytes: Span<UInt8>) {
        let count = bytes.count
        while offset < count {
            let b = bytes[offset]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                offset &+= 1
            } else {
                return
            }
        }
    }

    private mutating func parseValue(_ bytes: Span<UInt8>, depth: Int) throws -> PublicRecordValue {
        guard offset < bytes.count else { throw RepositoryRecordJSONError.malformedJSON }
        switch bytes[offset] {
        case 0x7B: // '{'
            return try parseObject(bytes, depth: depth)
        case 0x5B: // '['
            return try parseArray(bytes, depth: depth)
        case 0x22: // '"'
            return .string(try parseString(bytes))
        case 0x74: // 't'
            guard bytes.count - offset >= 4,
                  bytes[offset &+ 1] == 0x72,
                  bytes[offset &+ 2] == 0x75,
                  bytes[offset &+ 3] == 0x65 else {
                throw RepositoryRecordJSONError.malformedJSON
            }
            offset &+= 4
            return .bool(true)
        case 0x66: // 'f'
            guard bytes.count - offset >= 5,
                  bytes[offset &+ 1] == 0x61,
                  bytes[offset &+ 2] == 0x6C,
                  bytes[offset &+ 3] == 0x73,
                  bytes[offset &+ 4] == 0x65 else {
                throw RepositoryRecordJSONError.malformedJSON
            }
            offset &+= 5
            return .bool(false)
        case 0x6E: // 'n'
            guard bytes.count - offset >= 4,
                  bytes[offset &+ 1] == 0x75,
                  bytes[offset &+ 2] == 0x6C,
                  bytes[offset &+ 3] == 0x6C else {
                throw RepositoryRecordJSONError.malformedJSON
            }
            offset &+= 4
            return .null
        default:
            return .integer(try parseNumber(bytes))
        }
    }

    private mutating func parseArray(_ bytes: Span<UInt8>, depth: Int) throws -> PublicRecordValue {
        guard depth < maximumDepth else { throw RepositoryRecordJSONError.nestingTooDeep }
        offset &+= 1
        var values: [PublicRecordValue] = []
        skipWhitespace(bytes)
        if offset < bytes.count, bytes[offset] == 0x5D { // ']'
            offset &+= 1
            return .array(values)
        }
        while true {
            skipWhitespace(bytes)
            values.append(try parseValue(bytes, depth: depth + 1))
            skipWhitespace(bytes)
            guard offset < bytes.count else { throw RepositoryRecordJSONError.malformedJSON }
            let sep = bytes[offset]
            if sep == 0x2C { // ','
                offset &+= 1
            } else if sep == 0x5D { // ']'
                offset &+= 1
                return .array(values)
            } else {
                throw RepositoryRecordJSONError.malformedJSON
            }
        }
    }

    private mutating func parseObject(_ bytes: Span<UInt8>, depth: Int) throws -> PublicRecordValue {
        guard depth < maximumDepth else { throw RepositoryRecordJSONError.nestingTooDeep }
        offset &+= 1
        skipWhitespace(bytes)
        if offset < bytes.count, bytes[offset] == 0x7D { // '}'
            offset &+= 1
            return .object([:])
        }

        // Fast zero-allocation path for single-key `{"$link":"..."}` and `{"$bytes":"..."}`.
        let count = bytes.count
        if offset < count, bytes[offset] == 0x22 {
            let saved = offset
            let remaining = count - offset
            if remaining >= 7,
               bytes[offset &+ 1] == 0x24, // '$'
               bytes[offset &+ 2] == 0x6C, // 'l'
               bytes[offset &+ 3] == 0x69, // 'i'
               bytes[offset &+ 4] == 0x6E, // 'n'
               bytes[offset &+ 5] == 0x6B, // 'k'
               bytes[offset &+ 6] == 0x22 // '"'
            {
                offset &+= 7
                skipWhitespace(bytes)
                if offset < count, bytes[offset] == 0x3A {
                    offset &+= 1
                    skipWhitespace(bytes)
                    if let spanRange = scanUnescapedASCIIString(bytes) {
                        skipWhitespace(bytes)
                        if offset < count, bytes[offset] == 0x7D {
                            offset &+= 1
                            guard let cid = try? CID.parse(utf8: bytes.extracting(spanRange)) else {
                                throw RepositoryRecordJSONError.invalidLink
                            }
                            return .link(cid)
                        }
                    }
                }
                offset = saved
            } else if remaining >= 8,
                      bytes[offset &+ 1] == 0x24, // '$'
                      bytes[offset &+ 2] == 0x62, // 'b'
                      bytes[offset &+ 3] == 0x79, // 'y'
                      bytes[offset &+ 4] == 0x74, // 't'
                      bytes[offset &+ 5] == 0x65, // 'e'
                      bytes[offset &+ 6] == 0x73, // 's'
                      bytes[offset &+ 7] == 0x22 // '"'
            {
                offset &+= 8
                skipWhitespace(bytes)
                if offset < count, bytes[offset] == 0x3A {
                    offset &+= 1
                    skipWhitespace(bytes)
                    if let spanRange = scanUnescapedASCIIString(bytes) {
                        skipWhitespace(bytes)
                        if offset < count, bytes[offset] == 0x7D {
                            offset &+= 1
                            guard let decoded = Self.decodeBase64Span(bytes.extracting(spanRange)) else {
                                throw RepositoryRecordJSONError.invalidBytes
                            }
                            return .bytes(decoded)
                        }
                    }
                }
                offset = saved
            }
        }

        var fields: [String: PublicRecordValue] = [:]
        fields.reserveCapacity(4)
        while true {
            skipWhitespace(bytes)
            guard offset < count, bytes[offset] == 0x22 else {
                throw RepositoryRecordJSONError.malformedJSON
            }
            let key = try parseString(bytes)
            skipWhitespace(bytes)
            guard offset < count, bytes[offset] == 0x3A else {
                throw RepositoryRecordJSONError.malformedJSON
            }
            offset &+= 1
            skipWhitespace(bytes)
            let value = try parseValue(bytes, depth: depth + 1)
            guard fields.updateValue(value, forKey: key) == nil else {
                throw RepositoryRecordJSONError.duplicateKey(key)
            }
            skipWhitespace(bytes)
            guard offset < count else { throw RepositoryRecordJSONError.malformedJSON }
            let sep = bytes[offset]
            if sep == 0x2C { // ','
                offset &+= 1
            } else if sep == 0x7D { // '}'
                offset &+= 1
                return try Self.interpret(fields)
            } else {
                throw RepositoryRecordJSONError.malformedJSON
            }
        }
    }

    /// Scans a quoted unescaped printable-ASCII string without allocating. Returns `nil`
    /// (without asserting an error, so the caller can rewind) if not a plain ASCII string.
    @inline(__always)
    private mutating func scanUnescapedASCIIString(_ bytes: Span<UInt8>) -> Range<Int>? {
        let count = bytes.count
        guard offset < count, bytes[offset] == 0x22 else { return nil }
        let start = offset &+ 1
        var i = start
        while i < count {
            let b = bytes[i]
            if b == 0x22 {
                offset = i &+ 1
                return start ..< i
            }
            if b < 0x20 || b == 0x5C || b >= 0x80 {
                return nil
            }
            i &+= 1
        }
        return nil
    }

    /// Applies the data model's reserved-key conventions to a JSON object.
    private static func interpret(
        _ fields: [String: PublicRecordValue]
    ) throws -> PublicRecordValue {
        if let link = fields["$link"] {
            guard fields.count == 1, case let .string(text) = link,
                  let cid = try? CID.parse(text) else {
                throw RepositoryRecordJSONError.invalidLink
            }
            return .link(cid)
        }
        if let encoded = fields["$bytes"] {
            guard fields.count == 1, case let .string(text) = encoded,
                  let data = decodeBase64(text) else {
                throw RepositoryRecordJSONError.invalidBytes
            }
            return .bytes(data)
        }
        if let type = fields["$type"] {
            // `$type` is always a non-empty string wherever it appears.
            guard case let .string(name) = type, !name.isEmpty else {
                throw RepositoryRecordJSONError.invalidRecord
            }
            if name == "blob" {
                // The draft requires a positive `size` and rejects additional fields.
                guard fields.count == 4,
                      case .link? = fields["ref"],
                      case .string? = fields["mimeType"],
                      case let .integer(size)? = fields["size"], size > 0 else {
                    throw RepositoryRecordJSONError.invalidBlob
                }
            }
        }
        return .object(fields)
    }

    /// RFC 4648 §4 base64; padding is optional, as the data model allows.
    private static func decodeBase64(_ text: String) -> Data? {
        if let decoded = text.utf8.withContiguousStorageIfAvailable({ decodeBase64Span($0.span) }) {
            return decoded
        }
        var owned = text
        return owned.withUTF8 { decodeBase64Span($0.span) }
    }

    @inline(__always)
    private static func base64Sextet(_ b: UInt8) -> UInt8 {
        if (b &- 0x41) < 26 { return b &- 0x41 }
        if (b &- 0x61) < 26 { return b &- 0x61 &+ 26 }
        if (b &- 0x30) < 10 { return b &- 0x30 &+ 52 }
        if b == 0x2B { return 62 }
        if b == 0x2F { return 63 }
        return 0xFF
    }

    private static func decodeBase64Span(_ span: Span<UInt8>) -> Data? {
        var payloadCount = span.count
        while payloadCount > 0 && span[payloadCount &- 1] == 0x3D { // '='
            payloadCount &-= 1
        }
        let remainder = payloadCount & 3
        guard remainder != 1 else { return nil }
        if payloadCount == 0 { return Data() }

        let outCount = (payloadCount * 3) / 4
        var output = Data(count: outCount)
        let ok = output.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let dst = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return outCount == 0
            }
            var inIdx = 0
            var outIdx = 0
            let fullEnd = payloadCount - remainder
            while inIdx < fullEnd {
                let s0 = base64Sextet(span[inIdx])
                let s1 = base64Sextet(span[inIdx &+ 1])
                let s2 = base64Sextet(span[inIdx &+ 2])
                let s3 = base64Sextet(span[inIdx &+ 3])
                if (s0 | s1 | s2 | s3) & 0xC0 != 0 { return false }
                dst[outIdx] = (s0 << 2) | (s1 >> 4)
                dst[outIdx &+ 1] = (s1 << 4) | (s2 >> 2)
                dst[outIdx &+ 2] = (s2 << 6) | s3
                inIdx &+= 4
                outIdx &+= 3
            }
            if remainder == 2 {
                let s0 = base64Sextet(span[inIdx])
                let s1 = base64Sextet(span[inIdx &+ 1])
                if (s0 | s1) & 0xC0 != 0 { return false }
                dst[outIdx] = (s0 << 2) | (s1 >> 4)
            } else if remainder == 3 {
                let s0 = base64Sextet(span[inIdx])
                let s1 = base64Sextet(span[inIdx &+ 1])
                let s2 = base64Sextet(span[inIdx &+ 2])
                if (s0 | s1 | s2) & 0xC0 != 0 { return false }
                dst[outIdx] = (s0 << 2) | (s1 >> 4)
                dst[outIdx &+ 1] = (s1 << 4) | (s2 >> 2)
            }
            return true
        }
        return ok ? output : nil
    }

    private mutating func parseNumber(_ bytes: Span<UInt8>) throws -> Int {
        let count = bytes.count
        let isNegative = offset < count && bytes[offset] == 0x2D // '-'
        if isNegative { offset &+= 1 }
        let integerStart = offset
        var acc: UInt64 = 0
        var overflowed = false
        while offset < count {
            let d = bytes[offset] &- 0x30
            if d >= 10 { break }
            let (mul, o1) = acc.multipliedReportingOverflow(by: 10)
            let (sum, o2) = mul.addingReportingOverflow(UInt64(d))
            acc = sum
            if o1 || o2 { overflowed = true }
            offset &+= 1
        }
        let integerEnd = offset
        let integerDigits = integerEnd - integerStart
        guard integerDigits > 0,
              integerDigits == 1 || bytes[integerStart] != 0x30 else {
            throw RepositoryRecordJSONError.malformedJSON
        }

        // Fast path: plain integer (no '.' and no 'e'/'E').
        if offset >= count || (bytes[offset] != 0x2E && bytes[offset] != 0x65 && bytes[offset] != 0x45) {
            guard !overflowed else { throw RepositoryRecordJSONError.nonIntegerNumber }
            if isNegative {
                let minMag = UInt64(Int.max) &+ 1
                guard acc <= minMag else { throw RepositoryRecordJSONError.nonIntegerNumber }
                return acc == minMag ? Int.min : -Int(acc)
            } else {
                guard acc <= UInt64(Int.max) else { throw RepositoryRecordJSONError.nonIntegerNumber }
                return Int(acc)
            }
        }

        var fraction = offset ..< offset
        if offset < count, bytes[offset] == 0x2E { // '.'
            offset &+= 1
            let fractionStart = offset
            while offset < count, (bytes[offset] &- 0x30) < 10 { offset &+= 1 }
            guard offset > fractionStart else { throw RepositoryRecordJSONError.malformedJSON }
            fraction = fractionStart ..< offset
        }
        var exponent: (isNegative: Bool, digits: Range<Int>)?
        if offset < count, bytes[offset] == 0x65 || bytes[offset] == 0x45 { // 'e' / 'E'
            offset &+= 1
            var exponentIsNegative = false
            if offset < count, bytes[offset] == 0x2B || bytes[offset] == 0x2D {
                exponentIsNegative = bytes[offset] == 0x2D
                offset &+= 1
            }
            let exponentStart = offset
            while offset < count, (bytes[offset] &- 0x30) < 10 { offset &+= 1 }
            guard offset > exponentStart else { throw RepositoryRecordJSONError.malformedJSON }
            exponent = (exponentIsNegative, exponentStart ..< offset)
        }
        var digits: [UInt8] = []
        digits.reserveCapacity(integerDigits + fraction.count)
        for i in integerStart ..< integerEnd { digits.append(bytes[i]) }
        for i in fraction { digits.append(bytes[i]) }
        let expData: (isNegative: Bool, digits: [UInt8])? = exponent.map { exp in
            var arr: [UInt8] = []
            arr.reserveCapacity(exp.digits.count)
            for i in exp.digits { arr.append(bytes[i]) }
            return (isNegative: exp.isNegative, digits: arr)
        }
        return try Self.exactInteger(
            isNegative: isNegative,
            digits: digits,
            fractionDigits: fraction.count,
            exponent: expData
        )
    }

    /// The integer `±digits × 10^(exponent − fractionDigits)`, or
    /// `nonIntegerNumber` if that value is not a whole number in `Int`'s range.
    private static func exactInteger(
        isNegative: Bool,
        digits: [UInt8],
        fractionDigits: Int,
        exponent: (isNegative: Bool, digits: [UInt8])?
    ) throws -> Int {
        var significand = digits.drop { $0 == 0x30 }
        if significand.isEmpty { return 0 }
        var scale = -fractionDigits
        while significand.last == 0x30 {
            significand.removeLast()
            scale += 1
        }
        if let exponent {
            let magnitude = exponent.digits.drop { $0 == 0x30 }
            guard magnitude.count <= 9 else { throw RepositoryRecordJSONError.nonIntegerNumber }
            let value = Int(String(decoding: magnitude, as: UTF8.self)) ?? 0
            scale += exponent.isNegative ? -value : value
        }
        guard scale >= 0, significand.count + scale <= 19 else {
            throw RepositoryRecordJSONError.nonIntegerNumber
        }
        let text = (isNegative ? "-" : "")
            + String(decoding: significand, as: UTF8.self)
            + String(repeating: "0", count: scale)
        guard let value = Int(text) else { throw RepositoryRecordJSONError.nonIntegerNumber }
        return value
    }

    private mutating func parseString(_ bytes: Span<UInt8>) throws -> String {
        offset &+= 1 // skip opening '"'
        let start = offset
        let count = bytes.count

        // Fast single-pass scan over unescaped UTF-8 strings (99%+ of JSON keys & values).
        let unescapedEnd: Int? = try bytes.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else {
                throw RepositoryRecordJSONError.malformedJSON
            }
            var i = start
            while true {
                // SIMD16 fast-skip for plain printable ASCII (no '"', '\\', ctrl < 0x20, or >= 0x80).
                let c20 = SIMD16<UInt8>(repeating: 0x20)
                let cQuote = SIMD16<UInt8>(repeating: 0x22)
                let cSlash = SIMD16<UInt8>(repeating: 0x5C)
                let c80 = SIMD16<UInt8>(repeating: 0x80)
                while i &+ 16 <= count {
                    let v = base.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
                    let special = (v .< c20) .| (v .== cQuote) .| (v .== cSlash) .| (v .>= c80)
                    let m = unsafeBitCast(special, to: SIMD2<UInt64>.self)
                    if (m[0] | m[1]) == 0 {
                        i &+= 16
                        continue
                    }
                    break
                }
                guard i < count else { throw RepositoryRecordJSONError.malformedJSON }
                let b0 = bytes[i]
                if b0 == 0x22 { // '"'
                    return i
                } else if b0 == 0x5C { // '\\'
                    offset = i
                    return nil
                } else if b0 < 0x20 {
                    throw RepositoryRecordJSONError.malformedJSON
                } else if b0 < 0x80 {
                    i &+= 1
                } else {
                    i = try Self.advanceValidatedUTF8Scalar(bytes, from: i, end: count)
                }
            }
        }

        if let end = unescapedEnd {
            offset = end &+ 1
            if end == start { return "" }
            return bytes.extracting(start ..< end).withUnsafeBytes {
                String(decoding: $0, as: UTF8.self)
            }
        }

        // Slow path: string contains at least one escape sequence (`offset` points at first '\\').
        return try parseEscapedString(bytes, contentStart: start, firstEscape: offset)
    }

    @inline(__always)
    private static func advanceValidatedUTF8Scalar(_ bytes: Span<UInt8>, from i: Int, end: Int) throws -> Int {
        let b0 = bytes[i]
        if b0 >= 0xC2 && b0 <= 0xDF {
            guard i + 1 < end, (bytes[i + 1] & 0xC0) == 0x80 else {
                throw RepositoryRecordJSONError.malformedJSON
            }
            return i &+ 2
        } else if b0 >= 0xE0 && b0 <= 0xEF {
            guard i + 2 < end else { throw RepositoryRecordJSONError.malformedJSON }
            let b1 = bytes[i + 1]
            let b2 = bytes[i + 2]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else {
                throw RepositoryRecordJSONError.malformedJSON
            }
            if b0 == 0xE0 && b1 < 0xA0 { throw RepositoryRecordJSONError.malformedJSON }
            if b0 == 0xED && b1 >= 0xA0 { throw RepositoryRecordJSONError.malformedJSON }
            return i &+ 3
        } else if b0 >= 0xF0 && b0 <= 0xF4 {
            guard i + 3 < end else { throw RepositoryRecordJSONError.malformedJSON }
            let b1 = bytes[i + 1]
            let b2 = bytes[i + 2]
            let b3 = bytes[i + 3]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else {
                throw RepositoryRecordJSONError.malformedJSON
            }
            if b0 == 0xF0 && b1 < 0x90 { throw RepositoryRecordJSONError.malformedJSON }
            if b0 == 0xF4 && b1 >= 0x90 { throw RepositoryRecordJSONError.malformedJSON }
            return i &+ 4
        } else {
            throw RepositoryRecordJSONError.malformedJSON
        }
    }

    private mutating func parseEscapedString(
        _ bytes: Span<UInt8>,
        contentStart: Int,
        firstEscape: Int
    ) throws -> String {
        let count = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity((firstEscape - contentStart) + 32)
        if firstEscape > contentStart {
            bytes.extracting(contentStart ..< firstEscape).withUnsafeBytes { raw in
                out.append(contentsOf: raw)
            }
        }
        offset = firstEscape
        while true {
            guard offset < count else { throw RepositoryRecordJSONError.malformedJSON }
            let b0 = bytes[offset]
            if b0 == 0x22 { // '"'
                offset &+= 1
                return String(decoding: out, as: UTF8.self)
            } else if b0 == 0x5C { // '\\'
                offset &+= 1
                guard offset < count else { throw RepositoryRecordJSONError.malformedJSON }
                let esc = bytes[offset]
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
                    var code = try parseHex4(bytes)
                    if code >= 0xD800 && code <= 0xDBFF {
                        guard count - offset >= 2,
                              bytes[offset] == 0x5C,
                              bytes[offset &+ 1] == 0x75 else {
                            throw RepositoryRecordJSONError.malformedJSON
                        }
                        offset &+= 2
                        let low = try parseHex4(bytes)
                        guard low >= 0xDC00 && low <= 0xDFFF else {
                            throw RepositoryRecordJSONError.malformedJSON
                        }
                        code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                    } else if code >= 0xDC00 && code <= 0xDFFF {
                        throw RepositoryRecordJSONError.malformedJSON
                    }
                    // Encode Unicode scalar directly to UTF-8 bytes.
                    if code < 0x80 {
                        out.append(UInt8(code))
                    } else if code < 0x800 {
                        out.append(UInt8(0xC0 | (code >> 6)))
                        out.append(UInt8(0x80 | (code & 0x3F)))
                    } else if code < 0x10000 {
                        out.append(UInt8(0xE0 | (code >> 12)))
                        out.append(UInt8(0x80 | ((code >> 6) & 0x3F)))
                        out.append(UInt8(0x80 | (code & 0x3F)))
                    } else {
                        out.append(UInt8(0xF0 | (code >> 18)))
                        out.append(UInt8(0x80 | ((code >> 12) & 0x3F)))
                        out.append(UInt8(0x80 | ((code >> 6) & 0x3F)))
                        out.append(UInt8(0x80 | (code & 0x3F)))
                    }
                default:
                    throw RepositoryRecordJSONError.malformedJSON
                }
            } else if b0 < 0x20 {
                throw RepositoryRecordJSONError.malformedJSON
            } else if b0 < 0x80 {
                let runStart = offset
                offset &+= 1
                while offset < count {
                    let b = bytes[offset]
                    if b < 0x20 || b == 0x22 || b == 0x5C || b >= 0x80 { break }
                    offset &+= 1
                }
                bytes.extracting(runStart ..< offset).withUnsafeBytes { raw in
                    out.append(contentsOf: raw)
                }
            } else {
                let next = try Self.advanceValidatedUTF8Scalar(bytes, from: offset, end: count)
                bytes.extracting(offset ..< next).withUnsafeBytes { raw in
                    out.append(contentsOf: raw)
                }
                offset = next
            }
        }
    }

    @inline(__always)
    private mutating func parseHex4(_ bytes: Span<UInt8>) throws -> UInt32 {
        guard bytes.count - offset >= 4 else { throw RepositoryRecordJSONError.malformedJSON }
        var value: UInt32 = 0
        for i in 0 ..< 4 {
            let byte = bytes[offset &+ i]
            let digit: UInt32
            if (byte &- 0x30) < 10 {
                digit = UInt32(byte &- 0x30)
            } else if (byte &- 0x41) < 6 {
                digit = UInt32(byte &- 0x41 &+ 10)
            } else if (byte &- 0x61) < 6 {
                digit = UInt32(byte &- 0x61 &+ 10)
            } else {
                throw RepositoryRecordJSONError.malformedJSON
            }
            value = (value << 4) | digit
        }
        offset &+= 4
        return value
    }
}

// MARK: - Writer

private enum DataModelJSONWriter {
    private static let hexLower: StaticString = "0123456789abcdef"
    private static let base64Alphabet: StaticString = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

    static func write(_ value: PublicRecordValue, to output: inout [UInt8]) {
        switch value {
        case .null:
            output.append(contentsOf: [0x6E, 0x75, 0x6C, 0x6C])
        case let .bool(flag):
            if flag {
                output.append(contentsOf: [0x74, 0x72, 0x75, 0x65])
            } else {
                output.append(contentsOf: [0x66, 0x61, 0x6C, 0x73, 0x65])
            }
        case let .integer(number):
            writeSignedInt(Int64(number), to: &output)
        case let .string(text):
            writeString(text, to: &output)
        case let .bytes(data):
            output.append(contentsOf: [0x7B, 0x22, 0x24, 0x62, 0x79, 0x74, 0x65, 0x73, 0x22, 0x3A, 0x22])
            writeUnpaddedBase64(data, to: &output)
            output.append(contentsOf: [0x22, 0x7D])
        case let .link(cid):
            output.append(contentsOf: [0x7B, 0x22, 0x24, 0x6C, 0x69, 0x6E, 0x6B, 0x22, 0x3A, 0x22])
            cid.appendUTF8String(to: &output)
            output.append(contentsOf: [0x22, 0x7D])
        case let .array(values):
            output.append(0x5B) // '['
            for index in 0 ..< values.count {
                if index > 0 { output.append(0x2C) }
                write(values[index], to: &output)
            }
            output.append(0x5D) // ']'
        case let .object(fields):
            output.append(0x7B) // '{'
            let count = fields.count
            if count == 1, let first = fields.first {
                writeString(first.key, to: &output)
                output.append(0x3A)
                write(first.value, to: &output)
            } else if count > 1 {
                var pairs = Array(fields)
                pairs.sort { $0.key < $1.key }
                for index in 0 ..< count {
                    if index > 0 { output.append(0x2C) }
                    writeString(pairs[index].key, to: &output)
                    output.append(0x3A)
                    write(pairs[index].value, to: &output)
                }
            }
            output.append(0x7D) // '}'
        }
    }

    @inline(__always)
    private static func writeSignedInt(_ value: Int64, to output: inout [UInt8]) {
        var mag: UInt64
        if value < 0 {
            output.append(0x2D)
            mag = UInt64(bitPattern: 0 &- value)
        } else {
            mag = UInt64(bitPattern: value)
        }
        if mag < 10 {
            output.append(UInt8(truncatingIfNeeded: mag) &+ 0x30)
            return
        }
        var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                     UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var n = 0
        withUnsafeMutableBytes(of: &digits) { raw in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            while mag > 0 {
                ptr[n] = UInt8(truncatingIfNeeded: mag % 10) &+ 0x30
                mag /= 10
                n &+= 1
            }
            while n > 0 {
                n &-= 1
                output.append(ptr[n])
            }
        }
    }

    private static func writeString(_ text: borrowing String, to output: inout [UInt8]) {
        output.append(0x22)
        if text.utf8.withContiguousStorageIfAvailable({ buf -> Bool in
            writeEscapedUTF8(buf, to: &output)
            return true
        }) == nil {
            var owned = copy text
            owned.withUTF8 { writeEscapedUTF8($0, to: &output) }
        }
        output.append(0x22)
    }

    private static func writeEscapedUTF8(_ buf: UnsafeBufferPointer<UInt8>, to output: inout [UInt8]) {
        let count = buf.count
        guard count > 0, let base = buf.baseAddress else { return }
        let hex = hexLower.utf8Start
        var chunkStart = 0
        var i = 0
        while i < count {
            let b = base[i]
            if b >= 0x20 && b != 0x22 && b != 0x5C {
                i &+= 1
                continue
            }
            if i > chunkStart {
                output.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: chunkStart), count: i - chunkStart))
            }
            switch b {
            case 0x22: output.append(contentsOf: [0x5C, 0x22])
            case 0x5C: output.append(contentsOf: [0x5C, 0x5C])
            case 0x0A: output.append(contentsOf: [0x5C, 0x6E])
            case 0x0D: output.append(contentsOf: [0x5C, 0x72])
            case 0x09: output.append(contentsOf: [0x5C, 0x74])
            default:
                output.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hex[Int(b >> 4)], hex[Int(b & 0x0F)]])
            }
            i &+= 1
            chunkStart = i
        }
        if count > chunkStart {
            output.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: chunkStart), count: count - chunkStart))
        }
    }

    private static func writeUnpaddedBase64(_ data: borrowing Data, to output: inout [UInt8]) {
        let n = data.count
        guard n > 0 else { return }
        let table = base64Alphabet.utf8Start
        let outLen = (n * 4 + 2) / 3
        let oldCount = output.count
        output.append(contentsOf: repeatElement(0, count: outLen))
        output.withUnsafeMutableBufferPointer { dstBuf in
            let dst = dstBuf.baseAddress!.advanced(by: oldCount)
            data.withUnsafeBytes { raw in
                let src = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                var i = 0
                var o = 0
                let fullEnd = n - (n % 3)
                while i < fullEnd {
                    let v = (UInt32(src[i]) << 16) | (UInt32(src[i &+ 1]) << 8) | UInt32(src[i &+ 2])
                    dst[o] = table[Int((v >> 18) & 0x3F)]
                    dst[o &+ 1] = table[Int((v >> 12) & 0x3F)]
                    dst[o &+ 2] = table[Int((v >> 6) & 0x3F)]
                    dst[o &+ 3] = table[Int(v & 0x3F)]
                    i &+= 3
                    o &+= 4
                }
                let rem = n - fullEnd
                if rem == 1 {
                    let b0 = UInt32(src[i])
                    dst[o] = table[Int(b0 >> 2)]
                    dst[o &+ 1] = table[Int((b0 & 0x03) << 4)]
                } else if rem == 2 {
                    let v = (UInt32(src[i]) << 8) | UInt32(src[i &+ 1])
                    dst[o] = table[Int((v >> 10) & 0x3F)]
                    dst[o &+ 1] = table[Int((v >> 4) & 0x3F)]
                    dst[o &+ 2] = table[Int((v & 0x0F) << 2)]
                }
            }
        }
    }
}
