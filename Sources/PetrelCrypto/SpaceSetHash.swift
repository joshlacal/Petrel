import CPetrelBLAKE3
import Crypto
import Foundation

/// Spaces LtHash: 1,024 little-endian 16-bit lanes, added modulo 2^16.
public struct SpaceSetHash: Sendable {
    private var lanes = [UInt16](repeating: 0, count: 1024)

    public init() {}

    public mutating func add(path: borrowing String, cid: borrowing String) {
        apply(path: path, cid: cid, subtracting: false)
    }

    public mutating func remove(path: borrowing String, cid: borrowing String) {
        apply(path: path, cid: cid, subtracting: true)
    }

    private mutating func apply(path: borrowing String, cid: borrowing String, subtracting: Bool) {
        var hasher = petrel_blake3_hasher()
        petrel_blake3_hasher_init(&hasher)

        // Feed BLAKE3 incrementally without allocating a combined `"path/cid"` buffer.
        if path.utf8.withContiguousStorageIfAvailable({ src -> Bool in
            if let base = src.baseAddress {
                petrel_blake3_hasher_update(&hasher, base, src.count)
            }
            return true
        }) == nil {
            let pathBytes = Array(path.utf8)
            pathBytes.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    petrel_blake3_hasher_update(&hasher, base, raw.count)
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
            let cidBytes = Array(cid.utf8)
            cidBytes.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    petrel_blake3_hasher_update(&hasher, base, raw.count)
                }
            }
        }

        withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 1024) { deltaBuf in
            petrel_blake3_hasher_finalize(&hasher, deltaBuf.baseAddress, 2048)
            let deltaSpan = deltaBuf.span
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
        }
    }

    public var digest: Data {
        lanes.withUnsafeBytes { rawBuf in
            Data(SHA256.hash(data: rawBuf))
        }
    }
}
