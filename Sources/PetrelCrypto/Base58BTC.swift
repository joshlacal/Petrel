import Foundation

/// Base58 with the Bitcoin alphabet, the `z` multibase used by multikeys
/// and `did:key`.
public enum Base58BTC {
    private static let alphabetStatic: StaticString = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
    private static let lookupTable: [Int8] = {
        var table = [Int8](repeating: -1, count: 256)
        let ptr = alphabetStatic.utf8Start
        for i in 0 ..< 58 {
            table[Int(ptr[i])] = Int8(i)
        }
        return table
    }()

    /// Encodes raw bytes as base58btc (no multibase prefix). Each leading zero
    /// byte becomes one leading `1`.
    public static func encode(_ bytes: RawSpan) -> String {
        bytes.withUnsafeBytes { raw in
            encode(Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self)))
        }
    }

    /// Encodes a byte span as base58btc (no multibase prefix). Each leading zero
    /// byte becomes one leading `1`.
    public static func encode(_ bytes: Span<UInt8>) -> String {
        let count = bytes.count
        guard count > 0 else { return "" }
        let maxDigits = count * 138 / 100 + 1
        let alpha = alphabetStatic.utf8Start
        return withTemporaryAllocation(of: UInt8.self, capacity: maxDigits) { (digits: inout OutputSpan<UInt8>) in
            var leadingZeros = 0
            var countingLeadingZeros = true
            for i in 0 ..< count {
                let byte = bytes[i]
                if countingLeadingZeros {
                    if byte == 0 {
                        leadingZeros += 1
                        continue
                    }
                    countingLeadingZeros = false
                }
                var carry = Int(byte)
                let currentLen = digits.count
                for index in 0 ..< currentLen {
                    carry += Int(digits[index]) << 8
                    digits[index] = UInt8(carry % 58)
                    carry /= 58
                }
                while carry > 0 {
                    digits.append(UInt8(carry % 58))
                    carry /= 58
                }
            }
            let digitLength = digits.count
            let outLen = leadingZeros + digitLength
            return String(unsafeUninitializedCapacity: outLen) { out in
                for i in 0 ..< leadingZeros {
                    out[i] = alpha[0]
                }
                for i in 0 ..< digitLength {
                    out[leadingZeros + i] = alpha[Int(digits[digitLength - 1 - i])]
                }
                return outLen
            }
        }
    }

    /// Encodes bytes as base58btc (no multibase prefix). Each leading zero
    /// byte becomes one leading `1`.
    public static func encode(_ data: borrowing Data) -> String {
        encode(data.bytes)
    }

    /// Decodes base58btc UTF-8 bytes (no multibase prefix). Each leading `1` becomes one
    /// leading zero byte.
    public static func decode(_ utf8: Span<UInt8>) throws -> Data {
        let utf8Count = utf8.count
        guard utf8Count > 0, utf8Count <= 256 else {
            throw PetrelCryptoError.invalidIdentifier("base58btc value")
        }
        let maxOut = utf8Count * 733 / 1_000 + 1
        return try withTemporaryAllocation(of: UInt8.self, capacity: maxOut) { (output: inout OutputSpan<UInt8>) in
            var leadingZeros = 0
            var countingLeadingOnes = true
            try lookupTable.withUnsafeBufferPointer { tbl in
                for i in 0 ..< utf8Count {
                    let digit = Int(tbl[Int(utf8[i])])
                    guard digit >= 0 else {
                        throw PetrelCryptoError.invalidIdentifier("base58btc value")
                    }
                    if countingLeadingOnes {
                        if digit == 0 {
                            leadingZeros += 1
                            continue
                        }
                        countingLeadingOnes = false
                    }
                    var carry = digit
                    let currentLen = output.count
                    for index in 0 ..< currentLen {
                        carry += Int(output[index]) * 58
                        output[index] = UInt8(carry & 0xFF)
                        carry >>= 8
                    }
                    while carry > 0 {
                        output.append(UInt8(carry & 0xFF))
                        carry >>= 8
                    }
                }
            }
            let outputLength = output.count
            let totalLen = leadingZeros + outputLength
            var result = Data(count: totalLen)
            result.withUnsafeMutableBytes { rawBuf in
                var dst = MutableSpan<UInt8>(_unsafeElements: rawBuf.bindMemory(to: UInt8.self))
                // Data(count:) zero-initializes leadingZeros; copy reversed output tail.
                for i in 0 ..< outputLength {
                    dst[leadingZeros + i] = output[outputLength - 1 - i]
                }
            }
            return result
        }
    }

    /// Decodes base58btc (no multibase prefix). Each leading `1` becomes one
    /// leading zero byte.
    ///
    /// - Throws: ``PetrelCryptoError/invalidIdentifier(_:)`` for an empty
    ///   string, more than 256 characters, or a character outside the
    ///   alphabet.
    public static func decode(_ value: borrowing String) throws -> Data {
        if let decoded = try value.utf8.withContiguousStorageIfAvailable({ try decode($0.span) }) {
            return decoded
        }
        let contiguous = Array(value.utf8)
        return try contiguous.withUnsafeBufferPointer { try decode($0.span) }
    }
}
