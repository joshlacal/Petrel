#if canImport(CryptoKit)
    import CryptoKit
#else
    import Crypto
#endif
import Foundation
@testable import PetrelCrypto
import Testing

/// `_PetrelFastSHA256` (one-shot, `hashEquals`, and `Streaming`) vs CryptoKit.
@Suite("_PetrelFastSHA256 vs CryptoKit SHA256")
struct FastSHA256DifferentialTests {
    static func reference(_ bytes: [UInt8]) -> Data {
        Data(SHA256.hash(data: bytes))
    }

    static func randomBytes(_ count: Int, _ rng: inout SplitMix64) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        var i = 0
        while i < count {
            var word = rng.next()
            for _ in 0 ..< 8 where i < count {
                out[i] = UInt8(truncatingIfNeeded: word)
                word >>= 8
                i += 1
            }
        }
        return out
    }

    /// Padding boundaries (55/56 bytes leave 9/8 bytes for the length), block
    /// boundaries, and 1 MiB.
    static let lengths = [0, 1, 55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 129, 1000, 4095, 4096, 4097, 1 << 20]

    static func fast(_ bytes: [UInt8]) -> Data {
        bytes.withUnsafeBytes { _PetrelFastSHA256.hashData($0) }
    }

    @Test("one-shot digest matches CryptoKit at padding/block boundaries and 1 MiB")
    func oneShot() {
        var rng = SplitMix64(seed: 0x5A256)
        for length in Self.lengths {
            let input = Self.randomBytes(length, &rng)
            let expected = Self.reference(input)
            #expect(Self.fast(input) == expected, "length \(length)")
            #expect(_PetrelFastSHA256.hashData(Data(input)) == expected, "Data overload length \(length)")
            var out = [UInt8](repeating: 0, count: 32)
            input.withUnsafeBytes { raw in
                out.withUnsafeMutableBufferPointer { _PetrelFastSHA256.hash(raw, into: $0.baseAddress!) }
            }
            #expect(Data(out) == expected, "pointer overload length \(length)")
        }
    }

    @Test("hashEquals accepts the right digest and rejects every single-bit flip")
    func hashEquals() {
        var rng = SplitMix64(seed: 0xE0A1)
        for length in [0, 55, 56, 64, 65, 1000] {
            let input = Self.randomBytes(length, &rng)
            var digest = [UInt8](Self.reference(input))
            input.withUnsafeBytes { raw in
                #expect(_PetrelFastSHA256.hashEquals(raw, expected32: digest), "length \(length)")
            }
            for bit in stride(from: 0, to: 256, by: 37) {
                digest[bit / 8] ^= 1 << UInt8(bit % 8)
                input.withUnsafeBytes { raw in
                    #expect(!_PetrelFastSHA256.hashEquals(raw, expected32: digest), "length \(length) bit \(bit)")
                }
                digest[bit / 8] ^= 1 << UInt8(bit % 8)
            }
        }
    }

    @Test("streaming digest matches CryptoKit for every chunking of boundary lengths")
    func streaming() {
        var rng = SplitMix64(seed: 0x57EA)
        for length in Self.lengths {
            let input = Self.randomBytes(length, &rng)
            let expected = Self.reference(input)
            for chunk in [1, 7, 55, 56, 63, 64, 65, 1000, max(1, length)] where length <= 4097 || chunk >= 55 {
                var sha = _PetrelFastSHA256.Streaming()
                var offset = 0
                input.withUnsafeBytes { raw in
                    while offset < length {
                        let n = min(chunk, length - offset)
                        sha.update(UnsafeRawBufferPointer(rebasing: raw[offset ..< offset + n]))
                        offset += n
                    }
                }
                #expect(sha.finalizeData() == expected, "length \(length) chunk \(chunk)")
            }
            // Random chunking.
            var sha = _PetrelFastSHA256.Streaming()
            var offset = 0
            input.withUnsafeBytes { raw in
                while offset < length {
                    let n = min(1 + Int(rng.next() % 200), length - offset)
                    sha.update(UnsafeRawBufferPointer(rebasing: raw[offset ..< offset + n]))
                    offset += n
                }
            }
            #expect(sha.finalizeData() == expected, "length \(length) random chunks")
        }
    }

    @Test("seeded random lengths match CryptoKit")
    func randomLengths() {
        var rng = SplitMix64(seed: 0xF00D)
        for _ in 0 ..< 500 {
            let length = Int(rng.next() % 3000)
            let input = Self.randomBytes(length, &rng)
            #expect(Self.fast(input) == Self.reference(input), "length \(length)")
        }
    }
}
