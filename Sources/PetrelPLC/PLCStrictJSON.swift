import Foundation

/// Structural JSON validation applied before `JSONSerialization`: rejects
/// duplicate object keys, trailing data and hostile nesting depth.
enum StrictJSON {
    static func validate(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            let span = Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self))
            var parser = Parser()
            try parser.parseValue(in: span)
            parser.skipWhitespace(in: span)
            guard parser.index == span.count else {
                throw PetrelPLCError.malformed("PLC JSON has trailing data")
            }
        }
    }

    private struct Parser: ~Copyable, ~Sendable {
        static let maximumNestingDepth = 64

        var index = 0

        mutating func parseValue(in bytes: Span<UInt8>, nestingDepth: Int = 0) throws {
            skipWhitespace(in: bytes)
            guard index < bytes.count else { throw malformed() }
            switch bytes[index] {
            case UInt8(ascii: "{"):
                let nestedDepth = try nextNestingDepth(after: nestingDepth)
                try parseObject(in: bytes, nestingDepth: nestedDepth)
            case UInt8(ascii: "["):
                let nestedDepth = try nextNestingDepth(after: nestingDepth)
                try parseArray(in: bytes, nestingDepth: nestedDepth)
            case UInt8(ascii: "\""):
                try skipString(in: bytes)
            case UInt8(ascii: "t"):
                try consume("true", in: bytes)
            case UInt8(ascii: "f"):
                try consume("false", in: bytes)
            case UInt8(ascii: "n"):
                try consume("null", in: bytes)
            case UInt8(ascii: "-"), UInt8(ascii: "0") ... UInt8(ascii: "9"):
                try parseNumber(in: bytes)
            default:
                throw malformed()
            }
        }

        mutating func parseObject(in bytes: Span<UInt8>, nestingDepth: Int) throws {
            index += 1
            skipWhitespace(in: bytes)
            if consumeIf(UInt8(ascii: "}"), in: bytes) { return }
            var keys = Set<String>()
            while true {
                skipWhitespace(in: bytes)
                let key = try parseKeyString(in: bytes)
                guard keys.insert(key).inserted else {
                    throw PetrelPLCError.malformed("PLC JSON contains a duplicate map key")
                }
                skipWhitespace(in: bytes)
                guard consumeIf(UInt8(ascii: ":"), in: bytes) else { throw malformed() }
                try parseValue(in: bytes, nestingDepth: nestingDepth)
                skipWhitespace(in: bytes)
                if consumeIf(UInt8(ascii: "}"), in: bytes) { return }
                guard consumeIf(UInt8(ascii: ","), in: bytes) else { throw malformed() }
            }
        }

        mutating func parseArray(in bytes: Span<UInt8>, nestingDepth: Int) throws {
            index += 1
            skipWhitespace(in: bytes)
            if consumeIf(UInt8(ascii: "]"), in: bytes) { return }
            while true {
                try parseValue(in: bytes, nestingDepth: nestingDepth)
                skipWhitespace(in: bytes)
                if consumeIf(UInt8(ascii: "]"), in: bytes) { return }
                guard consumeIf(UInt8(ascii: ","), in: bytes) else { throw malformed() }
            }
        }

        func nextNestingDepth(after currentDepth: Int) throws -> Int {
            guard currentDepth < Self.maximumNestingDepth else {
                throw PetrelPLCError.malformed("PLC JSON exceeds maximum nesting depth")
            }
            return currentDepth + 1
        }

        /// Validates a JSON string value in place without allocating a `String` for unescaped text.
        mutating func skipString(in bytes: Span<UInt8>) throws {
            guard consumeIf(UInt8(ascii: "\""), in: bytes) else { throw malformed() }
            let start = index
            var escaped = false
            var sawEscape = false
            while index < bytes.count {
                let byte = bytes[index]
                if byte == UInt8(ascii: "\""), !escaped {
                    let range = start ..< index
                    index += 1
                    guard Self.isValidUTF8(bytes, range) else { throw malformed() }
                    guard sawEscape else { return }
                    let raw = bytes.extracting(range).withUnsafeBufferPointer {
                        String(decoding: $0, as: UTF8.self)
                    }
                    guard let quoted = "\"\(raw)\"".data(using: .utf8),
                          (try JSONSerialization.jsonObject(
                              with: quoted,
                              options: [.fragmentsAllowed]
                          ) as? String) != nil
                    else {
                        throw malformed()
                    }
                    return
                }
                if byte < 0x20 { throw malformed() }
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                    sawEscape = true
                }
                index += 1
            }
            throw malformed()
        }

        mutating func parseKeyString(in bytes: Span<UInt8>) throws -> String {
            guard consumeIf(UInt8(ascii: "\""), in: bytes) else { throw malformed() }
            let start = index
            var escaped = false
            var sawEscape = false
            while index < bytes.count {
                let byte = bytes[index]
                if byte == UInt8(ascii: "\""), !escaped {
                    let range = start ..< index
                    index += 1
                    guard Self.isValidUTF8(bytes, range) else { throw malformed() }
                    let raw = bytes.extracting(range).withUnsafeBufferPointer {
                        String(decoding: $0, as: UTF8.self)
                    }
                    // Without an escape the string denotes itself; only
                    // escaped strings need the JSON decoder.
                    guard sawEscape else { return raw }
                    guard let quoted = "\"\(raw)\"".data(using: .utf8),
                          let decoded = try JSONSerialization.jsonObject(
                              with: quoted,
                              options: [.fragmentsAllowed]
                          ) as? String else {
                        throw malformed()
                    }
                    return decoded
                }
                if byte < 0x20 { throw malformed() }
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                    sawEscape = true
                }
                index += 1
            }
            throw malformed()
        }

        mutating func parseNumber(in bytes: Span<UInt8>) throws {
            let start = index
            while index < bytes.count {
                let b = bytes[index]
                if (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                    || b == UInt8(ascii: "-") || b == UInt8(ascii: "+")
                    || b == UInt8(ascii: ".") || b == UInt8(ascii: "e") || b == UInt8(ascii: "E")
                {
                    index += 1
                } else {
                    break
                }
            }
            guard index > start else { throw malformed() }
        }

        @inline(__always)
        mutating func consume(_ literal: StaticString, in bytes: Span<UInt8>) throws {
            let len = literal.utf8CodeUnitCount
            guard len <= bytes.count - index else { throw malformed() }
            let ptr = literal.utf8Start
            for i in 0 ..< len where bytes[index + i] != ptr[i] {
                throw malformed()
            }
            index += len
        }

        @inline(__always)
        mutating func skipWhitespace(in bytes: Span<UInt8>) {
            while index < bytes.count {
                switch bytes[index] {
                case 0x20, 0x09, 0x0A, 0x0D:
                    index += 1
                default:
                    return
                }
            }
        }

        @inline(__always)
        mutating func consumeIf(_ byte: UInt8, in bytes: Span<UInt8>) -> Bool {
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        private static func isValidUTF8(_ bytes: Span<UInt8>, _ range: Range<Int>) -> Bool {
            var i = range.lowerBound
            let end = range.upperBound
            while i < end {
                let b0 = bytes[i]
                if b0 < 0x80 {
                    i += 1
                    continue
                }
                if b0 >= 0xC2 && b0 <= 0xDF {
                    guard i + 1 < end, (bytes[i + 1] & 0xC0) == 0x80 else { return false }
                    i += 2
                } else if b0 >= 0xE0 && b0 <= 0xEF {
                    guard i + 2 < end else { return false }
                    let b1 = bytes[i + 1]
                    let b2 = bytes[i + 2]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return false }
                    if b0 == 0xE0 && b1 < 0xA0 { return false }
                    if b0 == 0xED && b1 >= 0xA0 { return false }
                    i += 3
                } else if b0 >= 0xF0 && b0 <= 0xF4 {
                    guard i + 3 < end else { return false }
                    let b1 = bytes[i + 1]
                    let b2 = bytes[i + 2]
                    let b3 = bytes[i + 3]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
                    if b0 == 0xF0 && b1 < 0x90 { return false }
                    if b0 == 0xF4 && b1 >= 0x90 { return false }
                    i += 4
                } else {
                    return false
                }
            }
            return true
        }

        private func malformed() -> PetrelPLCError {
            .malformed("PLC JSON is malformed")
        }
    }
}
