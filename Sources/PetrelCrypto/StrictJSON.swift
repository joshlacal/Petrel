import Foundation

/// Duplicate-member-free JSON validation shared by cryptographic verifiers.
/// It validates complete UTF-8 JSON before Codable would otherwise accept
/// duplicate keys with last-value-wins semantics.
public enum StrictJSON {
    public static func validate(_ bytes: RawSpan) throws {
        try bytes.withUnsafeBytes { raw in
            var parser = Parser(topLevelIntegerMembers: [])
            try parser.parseDocument(Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self)))
        }
    }

    public static func validate(_ data: borrowing Data) throws {
        try validate(data.bytes)
    }

    /// Validates complete duplicate-free JSON while additionally requiring
    /// the named members of the root object to use JSON integer tokens.
    public static func validateTopLevelIntegerMembers(
        _ members: Set<String>,
        in bytes: RawSpan
    ) throws {
        try bytes.withUnsafeBytes { raw in
            var parser = Parser(topLevelIntegerMembers: members)
            try parser.parseDocument(Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self)))
        }
    }

    /// Validates complete duplicate-free JSON while additionally requiring
    /// the named members of the root object to use JSON integer tokens.
    public static func validateTopLevelIntegerMembers(
        _ members: Set<String>,
        in data: borrowing Data
    ) throws {
        try validateTopLevelIntegerMembers(members, in: data.bytes)
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        try validate(data.bytes)
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch let error as PetrelCryptoError {
            throw error
        } catch {
            throw PetrelCryptoError.malformed("invalid JSON")
        }
    }

    private struct Parser: ~Copyable, ~Sendable {
        static let maximumNestingDepth = 64

        let topLevelIntegerMembers: Set<String>
        var index = 0

        @inline(__always)
        private func peek(_ bytes: Span<UInt8>) -> UInt8? {
            index < bytes.count ? bytes[index] : nil
        }

        mutating func parseDocument(_ bytes: Span<UInt8>) throws {
            skipWhitespace(bytes)
            try parseValue(bytes, isTopLevel: true)
            skipWhitespace(bytes)
            guard index == bytes.count else { throw PetrelCryptoError.malformed("invalid JSON") }
        }

        mutating func parseValue(
            _ bytes: Span<UInt8>,
            isTopLevel: Bool = false,
            requiresIntegerToken: Bool = false,
            nestingDepth: Int = 0
        ) throws {
            skipWhitespace(bytes)
            guard let byte = peek(bytes) else { throw PetrelCryptoError.malformed("invalid JSON") }
            if requiresIntegerToken,
               byte != 0x2D,
               !(0x30 ... 0x39).contains(byte)
            {
                throw PetrelCryptoError.malformed("JSON member must be an integer")
            }
            switch byte {
            case 0x7B:
                guard !requiresIntegerToken else {
                    throw PetrelCryptoError.malformed("JSON member must be an integer")
                }
                let nestedDepth = try nextNestingDepth(after: nestingDepth)
                try parseObject(
                    bytes,
                    isTopLevel: isTopLevel,
                    nestingDepth: nestedDepth
                )
            case 0x5B:
                guard !requiresIntegerToken else {
                    throw PetrelCryptoError.malformed("JSON member must be an integer")
                }
                let nestedDepth = try nextNestingDepth(after: nestingDepth)
                try parseArray(bytes, nestingDepth: nestedDepth)
            case 0x22:
                try skipString(bytes)
            case 0x74:
                try consumeLiteral(bytes, 0x74, 0x72, 0x75, 0x65) // true
            case 0x66:
                try consumeLiteral(bytes, 0x66, 0x61, 0x6C, 0x73, 0x65) // false
            case 0x6E:
                try consumeLiteral(bytes, 0x6E, 0x75, 0x6C, 0x6C) // null
            case 0x2D, 0x30 ... 0x39:
                try parseNumber(bytes, requiresIntegerToken: requiresIntegerToken)
            default:
                throw PetrelCryptoError.malformed("invalid JSON")
            }
            if requiresIntegerToken,
               !(byte == 0x2D || (0x30 ... 0x39).contains(byte))
            {
                throw PetrelCryptoError.malformed("JSON member must be an integer")
            }
        }

        mutating func parseObject(
            _ bytes: Span<UInt8>,
            isTopLevel: Bool,
            nestingDepth: Int
        ) throws {
            try consume(bytes, 0x7B)
            skipWhitespace(bytes)
            if consumeIf(bytes, 0x7D) { return }
            var keys = Set<String>()
            while true {
                skipWhitespace(bytes)
                let key = try parseString(bytes)
                guard keys.insert(key).inserted else { throw PetrelCryptoError.malformed("duplicate JSON member") }
                skipWhitespace(bytes)
                try consume(bytes, 0x3A)
                try parseValue(
                    bytes,
                    requiresIntegerToken: isTopLevel
                        && topLevelIntegerMembers.contains(key),
                    nestingDepth: nestingDepth
                )
                skipWhitespace(bytes)
                if consumeIf(bytes, 0x7D) { return }
                try consume(bytes, 0x2C)
            }
        }

        mutating func parseArray(_ bytes: Span<UInt8>, nestingDepth: Int) throws {
            try consume(bytes, 0x5B)
            skipWhitespace(bytes)
            if consumeIf(bytes, 0x5D) { return }
            while true {
                try parseValue(bytes, nestingDepth: nestingDepth)
                skipWhitespace(bytes)
                if consumeIf(bytes, 0x5D) { return }
                try consume(bytes, 0x2C)
            }
        }

        func nextNestingDepth(after currentDepth: Int) throws -> Int {
            guard currentDepth < Self.maximumNestingDepth else {
                throw PetrelCryptoError.malformed("JSON exceeds maximum nesting depth")
            }
            return currentDepth + 1
        }

        /// Zero-allocation string validator for JSON string values (keys still decode to String for duplicate checks).
        mutating func skipString(_ bytes: Span<UInt8>) throws {
            try consume(bytes, 0x22)
            var chunkStart = index
            var sawNonASCII = false
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x22 {
                    if sawNonASCII {
                        try validateUTF8Chunk(bytes, start: chunkStart, to: index)
                    }
                    index += 1
                    return
                }
                if byte == 0x5C {
                    if sawNonASCII {
                        try validateUTF8Chunk(bytes, start: chunkStart, to: index)
                        sawNonASCII = false
                    }
                    index += 1
                    guard let escape = peek(bytes) else { throw PetrelCryptoError.malformed("invalid JSON string") }
                    index += 1
                    switch escape {
                    case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                        break
                    case 0x75:
                        try validateUnicodeEscape(bytes)
                    default:
                        throw PetrelCryptoError.malformed("invalid JSON string")
                    }
                    chunkStart = index
                } else {
                    guard byte >= 0x20 else { throw PetrelCryptoError.malformed("invalid JSON string") }
                    if byte >= 0x80 { sawNonASCII = true }
                    index += 1
                }
            }
            throw PetrelCryptoError.malformed("invalid JSON string")
        }

        mutating func parseString(_ bytes: Span<UInt8>) throws -> String {
            try consume(bytes, 0x22)
            var result = ""
            var chunkStart = index
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x22 {
                    try appendUTF8Chunk(bytes, start: chunkStart, to: index, into: &result)
                    index += 1
                    return result
                }
                if byte == 0x5C {
                    try appendUTF8Chunk(bytes, start: chunkStart, to: index, into: &result)
                    index += 1
                    guard let escape = peek(bytes) else { throw PetrelCryptoError.malformed("invalid JSON string") }
                    index += 1
                    switch escape {
                    case 0x22: result.append("\"")
                    case 0x5C: result.append("\\")
                    case 0x2F: result.append("/")
                    case 0x62: result.append("\u{08}")
                    case 0x66: result.append("\u{0C}")
                    case 0x6E: result.append("\n")
                    case 0x72: result.append("\r")
                    case 0x74: result.append("\t")
                    case 0x75: try appendUnicodeEscape(bytes, into: &result)
                    default: throw PetrelCryptoError.malformed("invalid JSON string")
                    }
                    chunkStart = index
                } else {
                    guard byte >= 0x20 else { throw PetrelCryptoError.malformed("invalid JSON string") }
                    index += 1
                }
            }
            throw PetrelCryptoError.malformed("invalid JSON string")
        }

        mutating func validateUnicodeEscape(_ bytes: Span<UInt8>) throws {
            let first = try parseHex16(bytes)
            if (0xD800 ... 0xDBFF).contains(first) {
                guard consumeIf(bytes, 0x5C), consumeIf(bytes, 0x75) else {
                    throw PetrelCryptoError.malformed("invalid JSON surrogate")
                }
                let second = try parseHex16(bytes)
                guard (0xDC00 ... 0xDFFF).contains(second) else {
                    throw PetrelCryptoError.malformed("invalid JSON surrogate")
                }
                let scalar = 0x10000 + ((UInt32(first) - 0xD800) << 10) + (UInt32(second) - 0xDC00)
                guard UnicodeScalar(scalar) != nil else {
                    throw PetrelCryptoError.malformed("invalid JSON scalar")
                }
            } else {
                guard !(0xDC00 ... 0xDFFF).contains(first), UnicodeScalar(UInt32(first)) != nil else {
                    throw PetrelCryptoError.malformed("invalid JSON surrogate")
                }
            }
        }

        mutating func appendUnicodeEscape(_ bytes: Span<UInt8>, into output: inout String) throws {
            let first = try parseHex16(bytes)
            if (0xD800 ... 0xDBFF).contains(first) {
                guard consumeIf(bytes, 0x5C), consumeIf(bytes, 0x75) else { throw PetrelCryptoError.malformed("invalid JSON surrogate") }
                let second = try parseHex16(bytes)
                guard (0xDC00 ... 0xDFFF).contains(second) else { throw PetrelCryptoError.malformed("invalid JSON surrogate") }
                let scalar = 0x10000 + ((UInt32(first) - 0xD800) << 10) + (UInt32(second) - 0xDC00)
                guard let value = UnicodeScalar(scalar) else { throw PetrelCryptoError.malformed("invalid JSON scalar") }
                output.unicodeScalars.append(value)
            } else {
                guard !(0xDC00 ... 0xDFFF).contains(first), let value = UnicodeScalar(UInt32(first)) else {
                    throw PetrelCryptoError.malformed("invalid JSON surrogate")
                }
                output.unicodeScalars.append(value)
            }
        }

        mutating func parseHex16(_ bytes: Span<UInt8>) throws -> UInt16 {
            guard index + 4 <= bytes.count else { throw PetrelCryptoError.malformed("invalid JSON escape") }
            var result: UInt16 = 0
            for _ in 0 ..< 4 {
                let byte = bytes[index]
                let nibble: UInt16
                switch byte {
                case 0x30 ... 0x39: nibble = UInt16(byte &- 0x30)
                case 0x41 ... 0x46: nibble = UInt16(byte &- 0x41 &+ 10)
                case 0x61 ... 0x66: nibble = UInt16(byte &- 0x61 &+ 10)
                default: throw PetrelCryptoError.malformed("invalid JSON escape")
                }
                result = (result << 4) | nibble
                index += 1
            }
            return result
        }

        mutating func parseNumber(_ bytes: Span<UInt8>, requiresIntegerToken: Bool) throws {
            _ = consumeIf(bytes, 0x2D)
            guard let first = peek(bytes) else { throw PetrelCryptoError.malformed("invalid JSON number") }
            if first == 0x30 {
                index += 1
            } else if (0x31 ... 0x39).contains(first) {
                index += 1
                while let digit = peek(bytes), (0x30 ... 0x39).contains(digit) { index += 1 }
            } else {
                throw PetrelCryptoError.malformed("invalid JSON number")
            }
            let hasFraction = consumeIf(bytes, 0x2E)
            if hasFraction {
                guard let digit = peek(bytes), (0x30 ... 0x39).contains(digit) else {
                    throw PetrelCryptoError.malformed("invalid JSON number")
                }
                while let digit = peek(bytes), (0x30 ... 0x39).contains(digit) { index += 1 }
            }
            var hasExponent = false
            if let exponent = peek(bytes), exponent == 0x45 || exponent == 0x65 {
                hasExponent = true
                index += 1
                _ = consumeIf(bytes, 0x2B) || consumeIf(bytes, 0x2D)
                guard let digit = peek(bytes), (0x30 ... 0x39).contains(digit) else {
                    throw PetrelCryptoError.malformed("invalid JSON number")
                }
                while let digit = peek(bytes), (0x30 ... 0x39).contains(digit) { index += 1 }
            }
            guard !requiresIntegerToken || (!hasFraction && !hasExponent) else {
                throw PetrelCryptoError.malformed("JSON member must be an integer")
            }
        }

        mutating func consumeLiteral(_ bytes: Span<UInt8>, _ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) throws {
            guard index + 4 <= bytes.count,
                  bytes[index] == b0,
                  bytes[index &+ 1] == b1,
                  bytes[index &+ 2] == b2,
                  bytes[index &+ 3] == b3
            else {
                throw PetrelCryptoError.malformed("invalid JSON")
            }
            index += 4
        }

        mutating func consumeLiteral(_ bytes: Span<UInt8>, _ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8, _ b4: UInt8) throws {
            guard index + 5 <= bytes.count,
                  bytes[index] == b0,
                  bytes[index &+ 1] == b1,
                  bytes[index &+ 2] == b2,
                  bytes[index &+ 3] == b3,
                  bytes[index &+ 4] == b4
            else {
                throw PetrelCryptoError.malformed("invalid JSON")
            }
            index += 5
        }

        mutating func skipWhitespace(_ bytes: Span<UInt8>) {
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                    index += 1
                } else {
                    break
                }
            }
        }

        mutating func consume(_ bytes: Span<UInt8>, _ expected: UInt8) throws {
            guard consumeIf(bytes, expected) else { throw PetrelCryptoError.malformed("invalid JSON") }
        }

        mutating func consumeIf(_ bytes: Span<UInt8>, _ expected: UInt8) -> Bool {
            guard index < bytes.count, bytes[index] == expected else { return false }
            index += 1
            return true
        }

        func validateUTF8Chunk(_ bytes: Span<UInt8>, start: Int, to end: Int) throws {
            guard start <= end else { throw PetrelCryptoError.malformed("invalid JSON UTF-8") }
            var i = start
            while i < end {
                let b0 = bytes[i]
                if b0 < 0x80 {
                    i += 1
                } else if b0 >= 0xC2 && b0 <= 0xDF {
                    guard i + 1 < end, (bytes[i + 1] & 0xC0) == 0x80 else {
                        throw PetrelCryptoError.malformed("invalid JSON UTF-8")
                    }
                    i += 2
                } else if b0 >= 0xE0 && b0 <= 0xEF {
                    guard i + 2 < end else { throw PetrelCryptoError.malformed("invalid JSON UTF-8") }
                    let b1 = bytes[i + 1]
                    let b2 = bytes[i + 2]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else {
                        throw PetrelCryptoError.malformed("invalid JSON UTF-8")
                    }
                    if b0 == 0xE0 && b1 < 0xA0 { throw PetrelCryptoError.malformed("invalid JSON UTF-8") }
                    if b0 == 0xED && b1 >= 0xA0 { throw PetrelCryptoError.malformed("invalid JSON UTF-8") }
                    i += 3
                } else if b0 >= 0xF0 && b0 <= 0xF4 {
                    guard i + 3 < end else { throw PetrelCryptoError.malformed("invalid JSON UTF-8") }
                    let b1 = bytes[i + 1]
                    let b2 = bytes[i + 2]
                    let b3 = bytes[i + 3]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else {
                        throw PetrelCryptoError.malformed("invalid JSON UTF-8")
                    }
                    if b0 == 0xF0 && b1 < 0x90 { throw PetrelCryptoError.malformed("invalid JSON UTF-8") }
                    if b0 == 0xF4 && b1 >= 0x90 { throw PetrelCryptoError.malformed("invalid JSON UTF-8") }
                    i += 4
                } else {
                    throw PetrelCryptoError.malformed("invalid JSON UTF-8")
                }
            }
        }

        func appendUTF8Chunk(_ bytes: Span<UInt8>, start: Int, to end: Int, into output: inout String) throws {
            guard start <= end else {
                throw PetrelCryptoError.malformed("invalid JSON UTF-8")
            }
            if start == end { return }
            let slice = bytes.extracting(start ..< end)
            let chunk = slice.withUnsafeBytes { raw -> String? in
                String(bytes: raw, encoding: .utf8)
            }
            guard let chunk else {
                throw PetrelCryptoError.malformed("invalid JSON UTF-8")
            }
            output.append(chunk)
        }
    }
}
