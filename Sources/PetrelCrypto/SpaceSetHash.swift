import CPetrelBLAKE3
import Crypto
import Foundation

/// Spaces LtHash: 1,024 little-endian 16-bit lanes, added modulo 2^16.
public struct SpaceSetHash: Sendable {
    private var lanes = [UInt16](repeating: 0, count: 1024)

    public init() {}

    public mutating func add(path: String, cid: String) {
        apply(path: path, cid: cid, subtracting: false)
    }

    public mutating func remove(path: String, cid: String) {
        apply(path: path, cid: cid, subtracting: true)
    }

    private mutating func apply(path: String, cid: String, subtracting: Bool) {
        var hasher = petrel_blake3_hasher()
        petrel_blake3_hasher_init(&hasher)

        let pathLen = path.utf8.count
        let cidLen = cid.utf8.count
        let totalLen = pathLen + 1 + cidLen
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: totalLen) { buf in
            var idx = 0
            if let copied = path.utf8.withContiguousStorageIfAvailable({ src -> Int in
                buf.baseAddress!.update(from: src.baseAddress!, count: src.count)
                return src.count
            }) {
                idx = copied
            } else {
                for b in path.utf8 { buf[idx] = b; idx += 1 }
            }
            buf[idx] = 0x2F // '/'
            idx += 1
            if let copied = cid.utf8.withContiguousStorageIfAvailable({ src -> Int in
                (buf.baseAddress! + idx).update(from: src.baseAddress!, count: src.count)
                return src.count
            }) {
                idx += copied
            } else {
                for b in cid.utf8 { buf[idx] = b; idx += 1 }
            }
            petrel_blake3_hasher_update(&hasher, buf.baseAddress, idx)
        }

        withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 1024) { deltaBuf in
            petrel_blake3_hasher_finalize(&hasher, deltaBuf.baseAddress, 2048)
            lanes.withUnsafeMutableBufferPointer { stateBuf in
                guard let s = stateBuf.baseAddress, let d = deltaBuf.baseAddress else { return }
                if subtracting {
                    for i in 0 ..< 1024 {
                        let existing = UInt16(littleEndian: s[i])
                        let delta = UInt16(littleEndian: d[i])
                        s[i] = (existing &- delta).littleEndian
                    }
                } else {
                    for i in 0 ..< 1024 {
                        let existing = UInt16(littleEndian: s[i])
                        let delta = UInt16(littleEndian: d[i])
                        s[i] = (existing &+ delta).littleEndian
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
