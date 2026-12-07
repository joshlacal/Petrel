import Foundation

/// Canonical unpadded Base64URL encoding and decoding used by JOSE and ATProto.
public enum JWTBase64URL {
    private static let alphabet: StaticString = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

    private static let decodeTable: [Int8] = {
        var table = [Int8](repeating: -1, count: 256)
        let ptr = alphabet.utf8Start
        for i in 0 ..< 64 {
            table[Int(ptr[i])] = Int8(i)
        }
        return table
    }()

    /// Encodes raw bytes to canonical unpadded Base64URL text.
    public static func encode(_ bytes: RawSpan) -> String {
        bytes.withUnsafeBytes { raw in
            encode(Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self)))
        }
    }

    /// Encodes a byte span to canonical unpadded Base64URL text.
    public static func encode(_ bytes: Span<UInt8>) -> String {
        let count = bytes.count
        guard count > 0 else { return "" }
        let fullGroups = count / 3
        let remainder = count % 3
        let outLen = fullGroups * 4 + (remainder == 0 ? 0 : remainder + 1)
        let table = alphabet.utf8Start
        return String(unsafeUninitializedCapacity: outLen) { out in
            var inIdx = 0
            var outIdx = 0
            for _ in 0 ..< fullGroups {
                let b0 = Int(bytes[inIdx])
                let b1 = Int(bytes[inIdx &+ 1])
                let b2 = Int(bytes[inIdx &+ 2])
                out[outIdx] = table[b0 >> 2]
                out[outIdx &+ 1] = table[((b0 & 0x03) << 4) | (b1 >> 4)]
                out[outIdx &+ 2] = table[((b1 & 0x0F) << 2) | (b2 >> 6)]
                out[outIdx &+ 3] = table[b2 & 0x3F]
                inIdx &+= 3
                outIdx &+= 4
            }
            if remainder == 1 {
                let b0 = Int(bytes[inIdx])
                out[outIdx] = table[b0 >> 2]
                out[outIdx &+ 1] = table[(b0 & 0x03) << 4]
                outIdx &+= 2
            } else if remainder == 2 {
                let b0 = Int(bytes[inIdx])
                let b1 = Int(bytes[inIdx &+ 1])
                out[outIdx] = table[b0 >> 2]
                out[outIdx &+ 1] = table[((b0 & 0x03) << 4) | (b1 >> 4)]
                out[outIdx &+ 2] = table[(b1 & 0x0F) << 2]
                outIdx &+= 3
            }
            return outIdx
        }
    }

    /// Encodes data to canonical unpadded Base64URL text.
    public static func encode(_ data: borrowing Data) -> String {
        encode(data.bytes)
    }

    /// Decodes canonical unpadded Base64URL UTF-8 bytes in a single pass,
    /// checking character validity, size bounds, and canonical zero trailing bits.
    public static func decode(_ utf8: Span<UInt8>, maxBytes: Int = 16_384) throws -> Data {
        let len = utf8.count
        let rem = len & 3
        guard len > 0, rem != 1 else {
            throw PetrelCryptoError.malformed("invalid base64url value")
        }
        let fullGroups = len >> 2
        let outLen = fullGroups * 3 + (rem == 0 ? 0 : rem - 1)
        guard outLen <= maxBytes else {
            throw PetrelCryptoError.malformed("invalid base64url value")
        }

        var result = Data(count: outLen)
        let ok = result.withUnsafeMutableBytes { raw -> Bool in
            var dst = MutableSpan<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self))
            return decodeTable.withUnsafeBufferPointer { tbl -> Bool in
                var inIdx = 0
                var outIdx = 0
                for _ in 0 ..< fullGroups {
                    let v0 = Int(tbl[Int(utf8[inIdx])])
                    let v1 = Int(tbl[Int(utf8[inIdx &+ 1])])
                    let v2 = Int(tbl[Int(utf8[inIdx &+ 2])])
                    let v3 = Int(tbl[Int(utf8[inIdx &+ 3])])
                    if (v0 | v1 | v2 | v3) < 0 { return false }
                    dst[outIdx] = UInt8((v0 << 2) | (v1 >> 4))
                    dst[outIdx &+ 1] = UInt8(((v1 & 0x0F) << 4) | (v2 >> 2))
                    dst[outIdx &+ 2] = UInt8(((v2 & 0x03) << 6) | v3)
                    inIdx &+= 4
                    outIdx &+= 3
                }
                if rem == 2 {
                    let v0 = Int(tbl[Int(utf8[inIdx])])
                    let v1 = Int(tbl[Int(utf8[inIdx &+ 1])])
                    // Bottom 4 bits of v1 are unused padding bits and must be zero for canonical encoding.
                    if (v0 | v1) < 0 || (v1 & 0x0F) != 0 { return false }
                    dst[outIdx] = UInt8((v0 << 2) | (v1 >> 4))
                } else if rem == 3 {
                    let v0 = Int(tbl[Int(utf8[inIdx])])
                    let v1 = Int(tbl[Int(utf8[inIdx &+ 1])])
                    let v2 = Int(tbl[Int(utf8[inIdx &+ 2])])
                    // Bottom 2 bits of v2 are unused padding bits and must be zero for canonical encoding.
                    if (v0 | v1 | v2) < 0 || (v2 & 0x03) != 0 { return false }
                    dst[outIdx] = UInt8((v0 << 2) | (v1 >> 4))
                    dst[outIdx &+ 1] = UInt8(((v1 & 0x0F) << 4) | (v2 >> 2))
                }
                return true
            }
        }
        guard ok else {
            throw PetrelCryptoError.malformed("invalid base64url value")
        }
        return result
    }

    /// Decodes only canonical unpadded base64url text. Accepting permissive
    /// Base64 variants would make signatures and digests ambiguous.
    public static func decode(_ value: borrowing String, maxBytes: Int = 16_384) throws -> Data {
        if let decoded = try value.utf8.withContiguousStorageIfAvailable({ try decode($0.span, maxBytes: maxBytes) }) {
            return decoded
        }
        let contiguous = Array(value.utf8)
        return try contiguous.withUnsafeBufferPointer { try decode($0.span, maxBytes: maxBytes) }
    }
}

extension Data {
    func base64URLEncodedString() -> String {
        JWTBase64URL.encode(self)
    }

    init?(base64URLEncoded value: String) {
        guard let decoded = try? JWTBase64URL.decode(value, maxBytes: 16_384 * 1024) else {
            return nil
        }
        self = decoded
    }
}
