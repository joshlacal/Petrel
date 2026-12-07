import CPetrelBLAKE3
import Foundation

/// Spaces LtHash: 1,024 little-endian 16-bit lanes, added modulo 2^16.
public struct SpaceSetHash: Sendable {
    #if _endian(little)
    /// Stores the 1,024 16-bit lanes in 4-way XOF-transposed order (`8` groups × `16` words,
    /// where `lanes[group * 16 + word]` holds `[lo0, hi0, lo1, hi1, lo2, hi2, lo3, hi3]` across
    /// the 4 consecutive XOF blocks `4*group ..< 4*group+4`). Because lane-wise addition/subtraction
    /// mod `2^16` is independent per lane, `add`/`remove` never transpose at all; only `digest`
    /// un-transposes once into linear little-endian order before SHA-256.
    private var lanes = [SIMD8<UInt16>](repeating: .zero, count: 128)
    #else
    private var lanes = [UInt16](repeating: 0, count: 1024)
    #endif

    public init() {}

    public mutating func add(path: borrowing String, cid: borrowing String) {
        #if _endian(little)
        if path.utf8.count &+ 1 &+ cid.utf8.count <= 1024 {
            applySingleChunkSIMD(path: path, cid: cid, subtracting: false)
            return
        }
        #endif
        applyMultiChunkFallback(path: path, cid: cid, subtracting: false)
    }

    public mutating func remove(path: borrowing String, cid: borrowing String) {
        #if _endian(little)
        if path.utf8.count &+ 1 &+ cid.utf8.count <= 1024 {
            applySingleChunkSIMD(path: path, cid: cid, subtracting: true)
            return
        }
        #endif
        applyMultiChunkFallback(path: path, cid: cid, subtracting: true)
    }

    // MARK: - Single-Chunk 4-Way SIMD4<UInt32> BLAKE3 XOF Fast Path (Little-Endian)

    #if _endian(little)

    private static let iv0: UInt32 = 0x6A09_E667
    private static let iv1: UInt32 = 0xBB67_AE85
    private static let iv2: UInt32 = 0x3C6E_F372
    private static let iv3: UInt32 = 0xA54F_F53A
    private static let iv4: UInt32 = 0x510E_527F
    private static let iv5: UInt32 = 0x9B05_688C
    private static let iv6: UInt32 = 0x1F83_D9AB
    private static let iv7: UInt32 = 0x5BE0_CD19

    private static let flagChunkStart: UInt32 = 1 << 0
    private static let flagChunkEnd: UInt32 = 1 << 1
    private static let flagRoot: UInt32 = 1 << 3

    @inline(__always)
    private static func rotr32(_ w: UInt32, _ c: UInt32) -> UInt32 {
        (w &>> c) | (w &<< (32 &- c))
    }

    @inline(__always)
    private static func gScalar(
        _ a: inout UInt32,
        _ b: inout UInt32,
        _ c: inout UInt32,
        _ d: inout UInt32,
        _ x: UInt32,
        _ y: UInt32
    ) {
        a = a &+ b &+ x
        d = rotr32(d ^ a, 16)
        c = c &+ d
        b = rotr32(b ^ c, 12)
        a = a &+ b &+ y
        d = rotr32(d ^ a, 8)
        c = c &+ d
        b = rotr32(b ^ c, 7)
    }

    @inline(__always)
    private static func roundScalar(
        _ s0: inout UInt32, _ s1: inout UInt32, _ s2: inout UInt32, _ s3: inout UInt32,
        _ s4: inout UInt32, _ s5: inout UInt32, _ s6: inout UInt32, _ s7: inout UInt32,
        _ s8: inout UInt32, _ s9: inout UInt32, _ s10: inout UInt32, _ s11: inout UInt32,
        _ s12: inout UInt32, _ s13: inout UInt32, _ s14: inout UInt32, _ s15: inout UInt32,
        _ m0: UInt32, _ m1: UInt32, _ m2: UInt32, _ m3: UInt32,
        _ m4: UInt32, _ m5: UInt32, _ m6: UInt32, _ m7: UInt32,
        _ m8: UInt32, _ m9: UInt32, _ m10: UInt32, _ m11: UInt32,
        _ m12: UInt32, _ m13: UInt32, _ m14: UInt32, _ m15: UInt32
    ) {
        gScalar(&s0, &s4, &s8, &s12, m0, m1)
        gScalar(&s1, &s5, &s9, &s13, m2, m3)
        gScalar(&s2, &s6, &s10, &s14, m4, m5)
        gScalar(&s3, &s7, &s11, &s15, m6, m7)

        gScalar(&s0, &s5, &s10, &s15, m8, m9)
        gScalar(&s1, &s6, &s11, &s12, m10, m11)
        gScalar(&s2, &s7, &s8, &s13, m12, m13)
        gScalar(&s3, &s4, &s9, &s14, m14, m15)
    }

    /// Outlined single-block compression so `feedBytes` stays tiny and L1 i-cache resident.
    @inline(never)
    private static func compressInPlace(
        cv: inout (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32),
        block: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64),
        flags: UInt32
    ) {
        let m = loadBlockWords(from: block)
        var s0 = cv.0, s1 = cv.1, s2 = cv.2, s3 = cv.3
        var s4 = cv.4, s5 = cv.5, s6 = cv.6, s7 = cv.7
        var s8 = iv0, s9 = iv1, s10 = iv2, s11 = iv3
        var s12: UInt32 = 0, s13: UInt32 = 0, s14: UInt32 = 64, s15 = flags

        roundScalar(&s0, &s1, &s2, &s3, &s4, &s5, &s6, &s7, &s8, &s9, &s10, &s11, &s12, &s13, &s14, &s15,
                    m.0, m.1, m.2, m.3, m.4, m.5, m.6, m.7, m.8, m.9, m.10, m.11, m.12, m.13, m.14, m.15)
        roundScalar(&s0, &s1, &s2, &s3, &s4, &s5, &s6, &s7, &s8, &s9, &s10, &s11, &s12, &s13, &s14, &s15,
                    m.2, m.6, m.3, m.10, m.7, m.0, m.4, m.13, m.1, m.11, m.12, m.5, m.9, m.14, m.15, m.8)
        roundScalar(&s0, &s1, &s2, &s3, &s4, &s5, &s6, &s7, &s8, &s9, &s10, &s11, &s12, &s13, &s14, &s15,
                    m.3, m.4, m.10, m.12, m.13, m.2, m.7, m.14, m.6, m.5, m.9, m.0, m.11, m.15, m.8, m.1)
        roundScalar(&s0, &s1, &s2, &s3, &s4, &s5, &s6, &s7, &s8, &s9, &s10, &s11, &s12, &s13, &s14, &s15,
                    m.10, m.7, m.12, m.9, m.14, m.3, m.13, m.15, m.4, m.0, m.11, m.2, m.5, m.8, m.1, m.6)
        roundScalar(&s0, &s1, &s2, &s3, &s4, &s5, &s6, &s7, &s8, &s9, &s10, &s11, &s12, &s13, &s14, &s15,
                    m.12, m.13, m.9, m.11, m.15, m.10, m.14, m.8, m.7, m.2, m.5, m.3, m.0, m.1, m.6, m.4)
        roundScalar(&s0, &s1, &s2, &s3, &s4, &s5, &s6, &s7, &s8, &s9, &s10, &s11, &s12, &s13, &s14, &s15,
                    m.9, m.14, m.11, m.5, m.8, m.12, m.15, m.1, m.13, m.3, m.0, m.10, m.2, m.6, m.4, m.7)
        roundScalar(&s0, &s1, &s2, &s3, &s4, &s5, &s6, &s7, &s8, &s9, &s10, &s11, &s12, &s13, &s14, &s15,
                    m.11, m.15, m.5, m.0, m.1, m.9, m.8, m.6, m.14, m.10, m.2, m.12, m.3, m.4, m.7, m.13)

        cv.0 = s0 ^ s8
        cv.1 = s1 ^ s9
        cv.2 = s2 ^ s10
        cv.3 = s3 ^ s11
        cv.4 = s4 ^ s12
        cv.5 = s5 ^ s13
        cv.6 = s6 ^ s14
        cv.7 = s7 ^ s15
    }

    @inline(__always)
    private static func gSIMD4(
        _ a: inout SIMD4<UInt32>,
        _ b: inout SIMD4<UInt32>,
        _ c: inout SIMD4<UInt32>,
        _ d: inout SIMD4<UInt32>,
        _ x: SIMD4<UInt32>,
        _ y: SIMD4<UInt32>
    ) {
        a &+= b &+ x
        let da1 = d ^ a
        d = (da1 &>> 16) | (da1 &<< 16)
        c &+= d
        let bc1 = b ^ c
        b = (bc1 &>> 12) | (bc1 &<< 20)
        a &+= b &+ y
        let da2 = d ^ a
        d = (da2 &>> 8) | (da2 &<< 24)
        c &+= d
        let bc2 = b ^ c
        b = (bc2 &>> 7) | (bc2 &<< 25)
    }

    @inline(__always)
    private static func roundSIMD4(
        _ v0: inout SIMD4<UInt32>, _ v1: inout SIMD4<UInt32>, _ v2: inout SIMD4<UInt32>, _ v3: inout SIMD4<UInt32>,
        _ v4: inout SIMD4<UInt32>, _ v5: inout SIMD4<UInt32>, _ v6: inout SIMD4<UInt32>, _ v7: inout SIMD4<UInt32>,
        _ v8: inout SIMD4<UInt32>, _ v9: inout SIMD4<UInt32>, _ v10: inout SIMD4<UInt32>, _ v11: inout SIMD4<UInt32>,
        _ v12: inout SIMD4<UInt32>, _ v13: inout SIMD4<UInt32>, _ v14: inout SIMD4<UInt32>, _ v15: inout SIMD4<UInt32>,
        _ m0: UInt32, _ m1: UInt32, _ m2: UInt32, _ m3: UInt32,
        _ m4: UInt32, _ m5: UInt32, _ m6: UInt32, _ m7: UInt32,
        _ m8: UInt32, _ m9: UInt32, _ m10: UInt32, _ m11: UInt32,
        _ m12: UInt32, _ m13: UInt32, _ m14: UInt32, _ m15: UInt32
    ) {
        gSIMD4(&v0, &v4, &v8, &v12, SIMD4(repeating: m0), SIMD4(repeating: m1))
        gSIMD4(&v1, &v5, &v9, &v13, SIMD4(repeating: m2), SIMD4(repeating: m3))
        gSIMD4(&v2, &v6, &v10, &v14, SIMD4(repeating: m4), SIMD4(repeating: m5))
        gSIMD4(&v3, &v7, &v11, &v15, SIMD4(repeating: m6), SIMD4(repeating: m7))

        gSIMD4(&v0, &v5, &v10, &v15, SIMD4(repeating: m8), SIMD4(repeating: m9))
        gSIMD4(&v1, &v6, &v11, &v12, SIMD4(repeating: m10), SIMD4(repeating: m11))
        gSIMD4(&v2, &v7, &v8, &v13, SIMD4(repeating: m12), SIMD4(repeating: m13))
        gSIMD4(&v3, &v4, &v9, &v14, SIMD4(repeating: m14), SIMD4(repeating: m15))
    }

    @inline(__always)
    private static func loadBlockWords(
        from block: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)
    ) -> (
        UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32,
        UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32
    ) {
        (
            UInt32(truncatingIfNeeded: block.0), UInt32(truncatingIfNeeded: block.0 >> 32),
            UInt32(truncatingIfNeeded: block.1), UInt32(truncatingIfNeeded: block.1 >> 32),
            UInt32(truncatingIfNeeded: block.2), UInt32(truncatingIfNeeded: block.2 >> 32),
            UInt32(truncatingIfNeeded: block.3), UInt32(truncatingIfNeeded: block.3 >> 32),
            UInt32(truncatingIfNeeded: block.4), UInt32(truncatingIfNeeded: block.4 >> 32),
            UInt32(truncatingIfNeeded: block.5), UInt32(truncatingIfNeeded: block.5 >> 32),
            UInt32(truncatingIfNeeded: block.6), UInt32(truncatingIfNeeded: block.6 >> 32),
            UInt32(truncatingIfNeeded: block.7), UInt32(truncatingIfNeeded: block.7 >> 32)
        )
    }

    @inline(__always)
    private static func addLaneVec(
        _ dst: UnsafeMutablePointer<SIMD8<UInt16>>,
        _ idx: Int,
        _ w: SIMD4<UInt32>
    ) {
        dst[idx] &+= unsafeBitCast(w, to: SIMD8<UInt16>.self)
    }

    @inline(__always)
    private static func subLaneVec(
        _ dst: UnsafeMutablePointer<SIMD8<UInt16>>,
        _ idx: Int,
        _ w: SIMD4<UInt32>
    ) {
        dst[idx] &-= unsafeBitCast(w, to: SIMD8<UInt16>.self)
    }

    private mutating func applySingleChunkSIMD(
        path: borrowing String,
        cid: borrowing String,
        subtracting: Bool
    ) {
        var cv = (Self.iv0, Self.iv1, Self.iv2, Self.iv3, Self.iv4, Self.iv5, Self.iv6, Self.iv7)
        var block: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0)
        var bufLen = 0
        var blocksCompressed = 0

        @inline(__always)
        func feedBytes(_ src: UnsafePointer<UInt8>, count: Int) {
            var remaining = count
            var offset = 0
            while remaining > 0 {
                if bufLen == 64 {
                    let flags: UInt32 = blocksCompressed == 0 ? Self.flagChunkStart : 0
                    Self.compressInPlace(cv: &cv, block: block, flags: flags)
                    blocksCompressed &+= 1
                    bufLen = 0
                    block = (0, 0, 0, 0, 0, 0, 0, 0)
                }
                let take = min(64 &- bufLen, remaining)
                withUnsafeMutableBytes(of: &block) { dst in
                    dst.baseAddress!.advanced(by: bufLen).copyMemory(
                        from: src.advanced(by: offset),
                        byteCount: take
                    )
                }
                bufLen &+= take
                offset &+= take
                remaining &-= take
            }
        }

        if path.utf8.withContiguousStorageIfAvailable({ buf -> Bool in
            if let base = buf.baseAddress, !buf.isEmpty {
                feedBytes(base, count: buf.count)
            }
            return true
        }) == nil {
            var ownedPath = copy path
            ownedPath.withUTF8 { buf in
                if let base = buf.baseAddress, !buf.isEmpty {
                    feedBytes(base, count: buf.count)
                }
            }
        }

        var slash: UInt8 = 0x2F // '/'
        feedBytes(&slash, count: 1)

        if cid.utf8.withContiguousStorageIfAvailable({ buf -> Bool in
            if let base = buf.baseAddress, !buf.isEmpty {
                feedBytes(base, count: buf.count)
            }
            return true
        }) == nil {
            var ownedCID = copy cid
            ownedCID.withUTF8 { buf in
                if let base = buf.baseAddress, !buf.isEmpty {
                    feedBytes(base, count: buf.count)
                }
            }
        }

        let m = Self.loadBlockWords(from: block)
        let finalBlockLen = UInt32(bufLen)
        let rootFlags: UInt32 = (blocksCompressed == 0 ? Self.flagChunkStart : 0)
            | Self.flagChunkEnd
            | Self.flagRoot

        // Precompute Round-0 columns 1, 2, 3 once in scalar (counter-independent across all 32 XOF blocks).
        var r0s1 = cv.1, r0s5 = cv.5, r0s9 = Self.iv1, r0s13: UInt32 = 0
        Self.gScalar(&r0s1, &r0s5, &r0s9, &r0s13, m.2, m.3)
        var r0s2 = cv.2, r0s6 = cv.6, r0s10 = Self.iv2, r0s14 = finalBlockLen
        Self.gScalar(&r0s2, &r0s6, &r0s10, &r0s14, m.4, m.5)
        var r0s3 = cv.3, r0s7 = cv.7, r0s11 = Self.iv3, r0s15 = rootFlags
        Self.gScalar(&r0s3, &r0s7, &r0s11, &r0s15, m.6, m.7)

        let cv0 = SIMD4<UInt32>(repeating: cv.0)
        let cv1 = SIMD4<UInt32>(repeating: cv.1)
        let cv2 = SIMD4<UInt32>(repeating: cv.2)
        let cv3 = SIMD4<UInt32>(repeating: cv.3)
        let cv4 = SIMD4<UInt32>(repeating: cv.4)
        let cv5 = SIMD4<UInt32>(repeating: cv.5)
        let cv6 = SIMD4<UInt32>(repeating: cv.6)
        let cv7 = SIMD4<UInt32>(repeating: cv.7)

        let iv0Vec = SIMD4<UInt32>(repeating: Self.iv0)
        let initV1 = SIMD4<UInt32>(repeating: r0s1)
        let initV2 = SIMD4<UInt32>(repeating: r0s2)
        let initV3 = SIMD4<UInt32>(repeating: r0s3)
        let initV5 = SIMD4<UInt32>(repeating: r0s5)
        let initV6 = SIMD4<UInt32>(repeating: r0s6)
        let initV7 = SIMD4<UInt32>(repeating: r0s7)
        let initV9 = SIMD4<UInt32>(repeating: r0s9)
        let initV10 = SIMD4<UInt32>(repeating: r0s10)
        let initV11 = SIMD4<UInt32>(repeating: r0s11)
        let initV13 = SIMD4<UInt32>(repeating: r0s13)
        let initV14 = SIMD4<UInt32>(repeating: r0s14)
        let initV15 = SIMD4<UInt32>(repeating: r0s15)

        lanes.withUnsafeMutableBufferPointer { stateBuf in
            let dst = stateBuf.baseAddress!

            for group in 0 ..< 8 {
                let ctr = UInt32(group &* 4)
                var v0 = cv0, v4 = cv4, v8 = iv0Vec
                var v12 = SIMD4<UInt32>(ctr, ctr &+ 1, ctr &+ 2, ctr &+ 3)

                // Round 0: only column 0 depends on `ctr`; columns 1..3 are precomputed above.
                Self.gSIMD4(&v0, &v4, &v8, &v12, SIMD4(repeating: m.0), SIMD4(repeating: m.1))

                var v1 = initV1, v2 = initV2, v3 = initV3
                var v5 = initV5, v6 = initV6, v7 = initV7
                var v9 = initV9, v10 = initV10, v11 = initV11
                var v13 = initV13, v14 = initV14, v15 = initV15

                // Round 0 diagonals
                Self.gSIMD4(&v0, &v5, &v10, &v15, SIMD4(repeating: m.8), SIMD4(repeating: m.9))
                Self.gSIMD4(&v1, &v6, &v11, &v12, SIMD4(repeating: m.10), SIMD4(repeating: m.11))
                Self.gSIMD4(&v2, &v7, &v8, &v13, SIMD4(repeating: m.12), SIMD4(repeating: m.13))
                Self.gSIMD4(&v3, &v4, &v9, &v14, SIMD4(repeating: m.14), SIMD4(repeating: m.15))

                // Rounds 1...6
                Self.roundSIMD4(&v0, &v1, &v2, &v3, &v4, &v5, &v6, &v7, &v8, &v9, &v10, &v11, &v12, &v13, &v14, &v15,
                                m.2, m.6, m.3, m.10, m.7, m.0, m.4, m.13, m.1, m.11, m.12, m.5, m.9, m.14, m.15, m.8)
                Self.roundSIMD4(&v0, &v1, &v2, &v3, &v4, &v5, &v6, &v7, &v8, &v9, &v10, &v11, &v12, &v13, &v14, &v15,
                                m.3, m.4, m.10, m.12, m.13, m.2, m.7, m.14, m.6, m.5, m.9, m.0, m.11, m.15, m.8, m.1)
                Self.roundSIMD4(&v0, &v1, &v2, &v3, &v4, &v5, &v6, &v7, &v8, &v9, &v10, &v11, &v12, &v13, &v14, &v15,
                                m.10, m.7, m.12, m.9, m.14, m.3, m.13, m.15, m.4, m.0, m.11, m.2, m.5, m.8, m.1, m.6)
                Self.roundSIMD4(&v0, &v1, &v2, &v3, &v4, &v5, &v6, &v7, &v8, &v9, &v10, &v11, &v12, &v13, &v14, &v15,
                                m.12, m.13, m.9, m.11, m.15, m.10, m.14, m.8, m.7, m.2, m.5, m.3, m.0, m.1, m.6, m.4)
                Self.roundSIMD4(&v0, &v1, &v2, &v3, &v4, &v5, &v6, &v7, &v8, &v9, &v10, &v11, &v12, &v13, &v14, &v15,
                                m.9, m.14, m.11, m.5, m.8, m.12, m.15, m.1, m.13, m.3, m.0, m.10, m.2, m.6, m.4, m.7)
                Self.roundSIMD4(&v0, &v1, &v2, &v3, &v4, &v5, &v6, &v7, &v8, &v9, &v10, &v11, &v12, &v13, &v14, &v15,
                                m.11, m.15, m.5, m.0, m.1, m.9, m.8, m.6, m.14, m.10, m.2, m.12, m.3, m.4, m.7, m.13)

                let base = group &* 16
                if subtracting {
                    Self.subLaneVec(dst, base &+ 0, v0 ^ v8)
                    Self.subLaneVec(dst, base &+ 1, v1 ^ v9)
                    Self.subLaneVec(dst, base &+ 2, v2 ^ v10)
                    Self.subLaneVec(dst, base &+ 3, v3 ^ v11)
                    Self.subLaneVec(dst, base &+ 4, v4 ^ v12)
                    Self.subLaneVec(dst, base &+ 5, v5 ^ v13)
                    Self.subLaneVec(dst, base &+ 6, v6 ^ v14)
                    Self.subLaneVec(dst, base &+ 7, v7 ^ v15)
                    Self.subLaneVec(dst, base &+ 8, v8 ^ cv0)
                    Self.subLaneVec(dst, base &+ 9, v9 ^ cv1)
                    Self.subLaneVec(dst, base &+ 10, v10 ^ cv2)
                    Self.subLaneVec(dst, base &+ 11, v11 ^ cv3)
                    Self.subLaneVec(dst, base &+ 12, v12 ^ cv4)
                    Self.subLaneVec(dst, base &+ 13, v13 ^ cv5)
                    Self.subLaneVec(dst, base &+ 14, v14 ^ cv6)
                    Self.subLaneVec(dst, base &+ 15, v15 ^ cv7)
                } else {
                    Self.addLaneVec(dst, base &+ 0, v0 ^ v8)
                    Self.addLaneVec(dst, base &+ 1, v1 ^ v9)
                    Self.addLaneVec(dst, base &+ 2, v2 ^ v10)
                    Self.addLaneVec(dst, base &+ 3, v3 ^ v11)
                    Self.addLaneVec(dst, base &+ 4, v4 ^ v12)
                    Self.addLaneVec(dst, base &+ 5, v5 ^ v13)
                    Self.addLaneVec(dst, base &+ 6, v6 ^ v14)
                    Self.addLaneVec(dst, base &+ 7, v7 ^ v15)
                    Self.addLaneVec(dst, base &+ 8, v8 ^ cv0)
                    Self.addLaneVec(dst, base &+ 9, v9 ^ cv1)
                    Self.addLaneVec(dst, base &+ 10, v10 ^ cv2)
                    Self.addLaneVec(dst, base &+ 11, v11 ^ cv3)
                    Self.addLaneVec(dst, base &+ 12, v12 ^ cv4)
                    Self.addLaneVec(dst, base &+ 13, v13 ^ cv5)
                    Self.addLaneVec(dst, base &+ 14, v14 ^ cv6)
                    Self.addLaneVec(dst, base &+ 15, v15 ^ cv7)
                }
            }
        }
    }

    #endif

    // MARK: - Multi-Chunk / Portable Fallback

    private mutating func applyMultiChunkFallback(
        path: borrowing String,
        cid: borrowing String,
        subtracting: Bool
    ) {
        var hasher = petrel_blake3_hasher()
        petrel_blake3_hasher_init(&hasher)

        if path.utf8.withContiguousStorageIfAvailable({ src -> Bool in
            if let base = src.baseAddress {
                petrel_blake3_hasher_update(&hasher, base, src.count)
            }
            return true
        }) == nil {
            var ownedPath = copy path
            ownedPath.withUTF8 { src in
                if let base = src.baseAddress {
                    petrel_blake3_hasher_update(&hasher, base, src.count)
                }
            }
        }
        var slash: UInt8 = 0x2F // '/'
        petrel_blake3_hasher_update(&hasher, &slash, 1)
        if cid.utf8.withContiguousStorageIfAvailable({ src -> Bool in
            if let base = src.baseAddress {
                petrel_blake3_hasher_update(&hasher, base, src.count)
            }
            return true
        }) == nil {
            var ownedCID = copy cid
            ownedCID.withUTF8 { src in
                if let base = src.baseAddress {
                    petrel_blake3_hasher_update(&hasher, base, src.count)
                }
            }
        }

        withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 1024) { deltaBuf in
            petrel_blake3_hasher_finalize(&hasher, deltaBuf.baseAddress, 2048)
            let deltaSpan = deltaBuf.span
            #if _endian(little)
            lanes.withUnsafeMutableBufferPointer { stateBuf in
                for group in 0 ..< 8 {
                    let groupBase = group &* 16
                    for word in 0 ..< 16 {
                        let b0 = ((group &* 4 &+ 0) &* 32) &+ (word &* 2)
                        let b1 = ((group &* 4 &+ 1) &* 32) &+ (word &* 2)
                        let b2 = ((group &* 4 &+ 2) &* 32) &+ (word &* 2)
                        let b3 = ((group &* 4 &+ 3) &* 32) &+ (word &* 2)
                        let deltaVec = SIMD8<UInt16>(
                            deltaSpan[b0], deltaSpan[b0 &+ 1],
                            deltaSpan[b1], deltaSpan[b1 &+ 1],
                            deltaSpan[b2], deltaSpan[b2 &+ 1],
                            deltaSpan[b3], deltaSpan[b3 &+ 1]
                        )
                        if subtracting {
                            stateBuf[groupBase &+ word] &-= deltaVec
                        } else {
                            stateBuf[groupBase &+ word] &+= deltaVec
                        }
                    }
                }
            }
            #else
            lanes.withUnsafeMutableBufferPointer { stateBuf in
                var stateSpan = MutableSpan<UInt16>(_unsafeElements: stateBuf)
                if subtracting {
                    for i in 0 ..< 1024 {
                        let existing = UInt16(littleEndian: stateSpan[i])
                        let delta = UInt16(littleEndian: deltaSpan[i])
                        stateSpan[i] = (existing &- delta).littleEndian
                    }
                } else {
                    for i in 0 ..< 1024 {
                        let existing = UInt16(littleEndian: stateSpan[i])
                        let delta = UInt16(littleEndian: deltaSpan[i])
                        stateSpan[i] = (existing &+ delta).littleEndian
                    }
                }
            }
            #endif
        }
    }

    public var digest: Data {
        #if _endian(little)
        var sha = _PetrelFastSHA256.Streaming()
        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 64) { chunk in
            let chunkPtr = chunk.baseAddress!
            let chunkRaw = UnsafeRawBufferPointer(start: chunkPtr, count: 256)
            lanes.withUnsafeBufferPointer { stateBuf in
                for group in 0 ..< 8 {
                    let groupBase = group &* 16
                    for word in 0 ..< 16 {
                        let vec = unsafeBitCast(stateBuf[groupBase &+ word], to: SIMD4<UInt32>.self)
                        chunkPtr[0 &+ word] = vec[0]
                        chunkPtr[16 &+ word] = vec[1]
                        chunkPtr[32 &+ word] = vec[2]
                        chunkPtr[48 &+ word] = vec[3]
                    }
                    sha.update(chunkRaw)
                }
            }
        }
        return sha.finalizeData()
        #else
        lanes.withUnsafeBytes { rawBuf in
            _PetrelFastSHA256.hashData(rawBuf)
        }
        #endif
    }
}
