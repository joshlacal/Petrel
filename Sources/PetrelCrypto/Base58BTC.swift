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

    /// Encodes bytes as base58btc (no multibase prefix). Each leading zero
    /// byte becomes one leading `1`.
    public static func encode(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        let count = data.count
        let maxDigits = count * 138 / 100 + 1
        let alpha = alphabetStatic.utf8Start
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: maxDigits) { digits in
            var digitLength = 0
            var leadingZeros = 0
            var countingLeadingZeros = true
            data.withUnsafeBytes { rawBuf in
                guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0 ..< count {
                    let byte = ptr[i]
                    if countingLeadingZeros {
                        if byte == 0 {
                            leadingZeros += 1
                            continue
                        }
                        countingLeadingZeros = false
                    }
                    var carry = Int(byte)
                    for index in 0 ..< digitLength {
                        carry += Int(digits[index]) << 8
                        digits[index] = UInt8(carry % 58)
                        carry /= 58
                    }
                    while carry > 0 {
                        digits[digitLength] = UInt8(carry % 58)
                        digitLength += 1
                        carry /= 58
                    }
                }
            }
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

    /// Decodes base58btc (no multibase prefix). Each leading `1` becomes one
    /// leading zero byte.
    ///
    /// - Throws: ``PetrelCryptoError/invalidIdentifier(_:)`` for an empty
    ///   string, more than 256 characters, or a character outside the
    ///   alphabet.
    public static func decode(_ value: String) throws -> Data {
        let utf8Count = value.utf8.count
        guard utf8Count > 0, utf8Count <= 256 else {
            throw PetrelCryptoError.invalidIdentifier("base58btc value")
        }
        let maxOut = utf8Count * 733 / 1_000 + 1
        return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: maxOut) { output in
            var outputLength = 0
            var leadingZeros = 0
            var countingLeadingOnes = true
            for byte in value.utf8 {
                let digit = Int(lookupTable[Int(byte)])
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
                for index in 0 ..< outputLength {
                    carry += Int(output[index]) * 58
                    output[index] = UInt8(carry & 0xff)
                    carry >>= 8
                }
                while carry > 0 {
                    output[outputLength] = UInt8(carry & 0xff)
                    outputLength += 1
                    carry >>= 8
                }
            }
            let totalLen = leadingZeros + outputLength
            var result = Data(count: totalLen)
            result.withUnsafeMutableBytes { rawBuf in
                guard let dst = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                // Data(count:) zero-initializes leadingZeros; copy reversed output tail.
                for i in 0 ..< outputLength {
                    dst[leadingZeros + i] = output[outputLength - 1 - i]
                }
            }
            return result
        }
    }
}
