import CPetrelBLAKE3
import Foundation
@testable import PetrelCrypto
import Testing
#if canImport(CryptoKit)
    import CryptoKit
#else
    import Crypto
#endif

/// `SpaceSetHash` (single-chunk SIMD4 BLAKE3 XOF fast path, multi-chunk C
/// fallback) vs a straight-line oracle built on the vendored reference
/// `CPetrelBLAKE3` hasher and CryptoKit SHA-256.
///
/// Oracle: delta(path, cid) = BLAKE3-XOF(path ‖ "/" ‖ cid, 2048 bytes) read as
/// 1,024 little-endian `UInt16` lanes; the set state is the lane-wise sum mod
/// 2^16; the digest is SHA-256 over the 2,048 little-endian state bytes.
@Suite("SpaceSetHash SIMD vs CPetrelBLAKE3 oracle")
struct SpaceSetHashOracleTests {
    struct Oracle {
        var lanes = [UInt16](repeating: 0, count: 1024)

        static func delta(_ input: [UInt8]) -> [UInt16] {
            var hasher = petrel_blake3_hasher()
            petrel_blake3_hasher_init(&hasher)
            input.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    petrel_blake3_hasher_update(&hasher, base, buf.count)
                }
            }
            var out = [UInt8](repeating: 0, count: 2048)
            out.withUnsafeMutableBufferPointer { buf in
                petrel_blake3_hasher_finalize(&hasher, buf.baseAddress, 2048)
            }
            return (0 ..< 1024).map { UInt16(out[2 * $0]) | (UInt16(out[2 * $0 + 1]) << 8) }
        }

        mutating func apply(path: String, cid: String, subtracting: Bool) {
            let d = Self.delta(Array(path.utf8) + [0x2F] + Array(cid.utf8))
            for i in 0 ..< 1024 {
                lanes[i] = subtracting ? lanes[i] &- d[i] : lanes[i] &+ d[i]
            }
        }

        var digest: Data {
            var bytes = [UInt8]()
            bytes.reserveCapacity(2048)
            for lane in lanes {
                bytes.append(UInt8(truncatingIfNeeded: lane))
                bytes.append(UInt8(truncatingIfNeeded: lane >> 8))
            }
            return Data(SHA256.hash(data: bytes))
        }
    }

    /// Splits a total `path ‖ "/" ‖ cid` length into a path and cid of ASCII
    /// characters (the separator accounts for one byte).
    static func pair(total: Int, pathShare: Int, _ rng: inout SplitMix64) -> (String, String) {
        precondition(total >= 1, "test helper: the separator alone is one byte")
        let payload = total - 1
        let pathLength = min(payload, pathShare)
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789/._-~:".utf8)
        func make(_ n: Int) -> String {
            String(decoding: (0 ..< n).map { _ in alphabet[Int(rng.next() % UInt64(alphabet.count))] }, as: UTF8.self)
        }
        return (make(pathLength), make(payload - pathLength))
    }

    /// `path + 1 + cid` lengths straddling the 64-byte BLAKE3 block and the
    /// 1,024-byte chunk (the SIMD fast path's upper bound).
    static let totals = [1, 2, 63, 64, 65, 1023, 1024, 1025, 2048]

    @Test("single add matches the oracle at block/chunk boundaries for every split")
    func boundaryTotals() {
        var rng = SplitMix64(seed: 0x5E74A54)
        for total in Self.totals {
            let payload = total - 1
            for share in Set([0, 1, payload / 2, max(0, payload - 1), payload]) {
                let (path, cid) = Self.pair(total: total, pathShare: share, &rng)
                #expect(path.utf8.count + 1 + cid.utf8.count == total)
                var hash = SpaceSetHash()
                hash.add(path: path, cid: cid)
                var oracle = Oracle()
                oracle.apply(path: path, cid: cid, subtracting: false)
                #expect(hash.digest == oracle.digest, "total \(total) path \(path.utf8.count)")
            }
        }
    }

    @Test("seeded random sets: adds, removes and order independence match the oracle")
    func seededRandomSets() {
        var rng = SplitMix64(seed: 0xB1A4E3)
        for round in 0 ..< 24 {
            var hash = SpaceSetHash()
            var oracle = Oracle()
            var members: [(String, String)] = []
            for _ in 0 ..< 12 {
                let total = 1 + Int(rng.next() % 2200)
                let share = Int(rng.next() % UInt64(total))
                let (path, cid) = Self.pair(total: total, pathShare: share, &rng)
                members.append((path, cid))
                hash.add(path: path, cid: cid)
                oracle.apply(path: path, cid: cid, subtracting: false)
            }
            #expect(hash.digest == oracle.digest, "round \(round) after adds")

            // Remove half (in a different order) and compare again.
            for (path, cid) in members.shuffled(using: &rng).prefix(6) {
                hash.remove(path: path, cid: cid)
                oracle.apply(path: path, cid: cid, subtracting: true)
            }
            #expect(hash.digest == oracle.digest, "round \(round) after removes")
        }
    }

    @Test("add then remove returns to the empty-set digest; insertion order is irrelevant")
    func inverseAndCommutative() {
        var rng = SplitMix64(seed: 0xC0DE)
        let empty = SpaceSetHash().digest
        #expect(empty == Oracle().digest)
        let items = Self.totals.map { Self.pair(total: $0, pathShare: $0 / 3, &rng) }
        var forward = SpaceSetHash()
        var backward = SpaceSetHash()
        for (p, c) in items {
            forward.add(path: p, cid: c)
        }
        for (p, c) in items.reversed() {
            backward.add(path: p, cid: c)
        }
        #expect(forward.digest == backward.digest)
        for (p, c) in items {
            forward.remove(path: p, cid: c)
        }
        #expect(forward.digest == empty)
    }

    @Test("non-ASCII paths hash by their UTF-8 bytes")
    func unicodePaths() {
        let path = "app.bsky.feed.post/caf\u{E9}-\u{1F426}"
        let cid = "bafyreidh754j3y7isnikzv2itrkywmhrfqcx646hl6w5r62wqecioychoi"
        var hash = SpaceSetHash()
        hash.add(path: path, cid: cid)
        var oracle = Oracle()
        oracle.apply(path: path, cid: cid, subtracting: false)
        #expect(hash.digest == oracle.digest)
    }
}

/// Deterministic SplitMix64 PRNG (seeded, reproducible).
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
