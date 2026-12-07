#if canImport(CommonCrypto)
import CommonCrypto
#endif
import Crypto
import Foundation

/// Inline 32-byte SHA-256 digest (value type, 0 heap allocations) for hot hash-table keys
/// and zero-allocation digest comparisons across `PetrelCrypto`, `PetrelCore`, and `PetrelRepo`.
package struct Digest32: Hashable, Equatable, Sendable {
    package let w0: UInt64
    package let w1: UInt64
    package let w2: UInt64
    package let w3: UInt64

    @inline(__always)
    package init(w0: UInt64, w1: UInt64, w2: UInt64, w3: UInt64) {
        self.w0 = w0
        self.w1 = w1
        self.w2 = w2
        self.w3 = w3
    }

    @inline(__always)
    package init(unsafeBytes ptr: UnsafeRawPointer) {
        self.w0 = ptr.loadUnaligned(fromByteOffset: 0, as: UInt64.self)
        self.w1 = ptr.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
        self.w2 = ptr.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
        self.w3 = ptr.loadUnaligned(fromByteOffset: 24, as: UInt64.self)
    }

    @inline(__always)
    package init?(data: Data) {
        guard data.count == 32 else { return nil }
        self = data.withUnsafeBytes { raw in
            Digest32(unsafeBytes: raw.baseAddress!)
        }
    }

    @inline(__always)
    package func matches(unsafeBytes ptr: UnsafeRawPointer) -> Bool {
        w0 == ptr.loadUnaligned(fromByteOffset: 0, as: UInt64.self)
            && w1 == ptr.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
            && w2 == ptr.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
            && w3 == ptr.loadUnaligned(fromByteOffset: 24, as: UInt64.self)
    }

    @inline(__always)
    package func toData() -> Data {
        var tuple = (w0, w1, w2, w3)
        return withUnsafeBytes(of: &tuple) { Data($0) }
    }

    @inline(__always)
    package func hash(into hasher: inout Hasher) {
        // Mix all 256 bits in two XORs before SipHash so lookup cost stays minimal
        // while remaining collision-resistant across every word of the digest.
        hasher.combine(w0 ^ w2)
        hasher.combine(w1 ^ w3)
    }

    @inline(__always)
    package static func == (lhs: Digest32, rhs: Digest32) -> Bool {
        lhs.w0 == rhs.w0 && lhs.w1 == rhs.w1 && lhs.w2 == rhs.w2 && lhs.w3 == rhs.w3
    }
}

/// Zero-allocation SHA-256 helper backed by CommonCrypto (`CC_SHA256`) on Apple platforms
/// and `Crypto.SHA256` elsewhere. Avoids CryptoKit's per-call heap allocations and
/// `timingsafe_enable`/`timingsafe_restore` overhead on non-secret content-addressed data.
package enum _PetrelFastSHA256 {
    @inline(__always)
    package static func hash(_ bytes: UnsafeRawBufferPointer, into out: UnsafeMutablePointer<UInt8>) {
        #if canImport(CommonCrypto)
        let count = bytes.count
        if count == 0 {
            var empty: UInt8 = 0
            CC_SHA256(&empty, 0, out)
        } else if count <= Int(UInt32.max) {
            CC_SHA256(bytes.baseAddress!, CC_LONG(count), out)
        } else {
            var ctx = CC_SHA256_CTX()
            CC_SHA256_Init(&ctx)
            var remaining = count
            var ptr = bytes.baseAddress!
            let maxChunk = Int(UInt32.max)
            while remaining > 0 {
                let chunk = min(remaining, maxChunk)
                CC_SHA256_Update(&ctx, ptr, CC_LONG(chunk))
                ptr = ptr.advanced(by: chunk)
                remaining -= chunk
            }
            CC_SHA256_Final(out, &ctx)
        }
        #else
        let digest = SHA256.hash(data: bytes)
        digest.withUnsafeBytes { src in
            if let base = src.baseAddress {
                out.update(from: base.assumingMemoryBound(to: UInt8.self), count: 32)
            }
        }
        #endif
    }

    @inline(__always)
    package static func digest32(_ bytes: UnsafeRawBufferPointer) -> Digest32 {
        var raw = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        withUnsafeMutableBytes(of: &raw) { dst in
            hash(bytes, into: dst.baseAddress!.assumingMemoryBound(to: UInt8.self))
        }
        return Digest32(w0: raw.0, w1: raw.1, w2: raw.2, w3: raw.3)
    }

    @inline(__always)
    package static func digest32(_ data: borrowing Data) -> Digest32 {
        data.withUnsafeBytes { digest32($0) }
    }

    @inline(__always)
    package static func hashData(_ bytes: UnsafeRawBufferPointer) -> Data {
        var out = Data(count: 32)
        out.withUnsafeMutableBytes { dst in
            hash(bytes, into: dst.baseAddress!.assumingMemoryBound(to: UInt8.self))
        }
        return out
    }

    @inline(__always)
    package static func hashData(_ data: borrowing Data) -> Data {
        data.withUnsafeBytes { hashData($0) }
    }

    @inline(__always)
    package static func hashEquals(_ bytes: UnsafeRawBufferPointer, expected32: UnsafeRawPointer) -> Bool {
        digest32(bytes).matches(unsafeBytes: expected32)
    }

    /// Computes ATProto MST key depth (number of leading `00` 2-bit pairs in SHA-256(key))
    /// with zero heap allocations.
    @inline(__always)
    package static func leadingZero2BitPairs(_ bytes: UnsafeRawBufferPointer) -> Int {
        let d = digest32(bytes)
        let b0 = UInt64(bigEndian: d.w0)
        if b0 != 0 { return b0.leadingZeroBitCount >> 1 }
        let b1 = UInt64(bigEndian: d.w1)
        if b1 != 0 { return 32 + (b1.leadingZeroBitCount >> 1) }
        let b2 = UInt64(bigEndian: d.w2)
        if b2 != 0 { return 64 + (b2.leadingZeroBitCount >> 1) }
        let b3 = UInt64(bigEndian: d.w3)
        if b3 != 0 { return 96 + (b3.leadingZeroBitCount >> 1) }
        return 128
    }

    /// Zero-allocation streaming SHA-256 hasher (for chunked digest finalization).
    package struct Streaming: ~Copyable {
        #if canImport(CommonCrypto)
        private var ctx = CC_SHA256_CTX()
        #else
        private var hasher = SHA256()
        #endif

        @inline(__always)
        package init() {
            #if canImport(CommonCrypto)
            CC_SHA256_Init(&ctx)
            #endif
        }

        @inline(__always)
        package mutating func update(_ bytes: UnsafeRawBufferPointer) {
            guard !bytes.isEmpty, let base = bytes.baseAddress else { return }
            #if canImport(CommonCrypto)
            var remaining = bytes.count
            var ptr = base
            let maxChunk = Int(UInt32.max)
            while remaining > 0 {
                let chunk = min(remaining, maxChunk)
                CC_SHA256_Update(&ctx, ptr, CC_LONG(chunk))
                ptr = ptr.advanced(by: chunk)
                remaining -= chunk
            }
            #else
            hasher.update(bufferPointer: bytes)
            #endif
        }

        @inline(__always)
        package consuming func finalizeData() -> Data {
            #if canImport(CommonCrypto)
            var out = Data(count: 32)
            out.withUnsafeMutableBytes { dst in
                _ = CC_SHA256_Final(dst.baseAddress!.assumingMemoryBound(to: UInt8.self), &ctx)
            }
            return out
            #else
            return Data(hasher.finalize())
            #endif
        }
    }
}

/// Curve-agnostic entry points for AT Protocol cryptography: one-call
/// signature verification, key generation and import, and the hash and
/// random helpers the protocol uses.
///
/// ```swift
/// let keypair = ATProtoCrypto.generateKeypair()            // K-256 by default
/// let signature = try await keypair.sign(bytes)
/// let ok = try ATProtoCrypto.verifySignature(
///     didKey: keypair.didKey, data: bytes, signature: signature
/// )
/// ```
public enum ATProtoCrypto {
    // MARK: Verification

    /// Verifies `signature` over `SHA-256(data)` against a `did:key`.
    ///
    /// The curve is taken from the `did:key`. Verification is strict by
    /// default: only a 64-byte compact low-S signature can return `true`.
    /// Pass ``ATProtoSignatureVerificationOptions/jwt`` when checking a JWT
    /// signature, which the specification exempts from the low-S rule.
    ///
    /// - Parameters:
    ///   - didKey: The signer's public key as `did:key:z…`.
    ///   - data: The signed bytes, unhashed.
    ///   - signature: The signature bytes.
    ///   - options: Encoding policy; defaults to strict.
    ///   - expectedJWTAlgorithm: If set (`ES256` / `ES256K`), the key must be
    ///     on the matching curve.
    /// - Returns: `false` for a wrong, malformed or non-canonical signature.
    /// - Throws: ``PetrelCryptoError/invalidIdentifier(_:)`` if `didKey` is
    ///   not a P-256 or K-256 `did:key`;
    ///   ``PetrelCryptoError/unsupportedAlgorithm(_:)`` if the key's curve
    ///   does not match `expectedJWTAlgorithm`.
    public static func verifySignature(
        didKey: String,
        data: Data,
        signature: Data,
        options: ATProtoSignatureVerificationOptions = .strict,
        expectedJWTAlgorithm: String? = nil
    ) throws -> Bool {
        let key = try ATProtoPublicKey(didKey: didKey)
        if let expectedJWTAlgorithm, expectedJWTAlgorithm != key.jwtAlgorithm {
            throw PetrelCryptoError.unsupportedAlgorithm(
                "expected key algorithm \(expectedJWTAlgorithm), got \(key.jwtAlgorithm)"
            )
        }
        return key.isValidSignature(signature, for: data, options: options)
    }

    // MARK: Keys

    /// Generates a new in-memory keypair. Defaults to K-256, like the
    /// reference implementation.
    public static func generateKeypair(curve: ATProtoKeyCurve = .k256) -> any ATProtoExportableKeypair {
        switch curve {
        case .p256: return P256Keypair.generate()
        case .k256: return K256Keypair.generate()
        }
    }

    /// Imports a keypair from its 32-byte private scalar.
    ///
    /// - Throws: ``PetrelCryptoError/malformed(_:)`` unless `0 < d < n`.
    public static func importKeypair(
        curve: ATProtoKeyCurve,
        rawRepresentation: Data
    ) throws -> any ATProtoExportableKeypair {
        switch curve {
        case .p256: return try P256Keypair(rawRepresentation: rawRepresentation)
        case .k256: return try K256Keypair(rawRepresentation: rawRepresentation)
        }
    }

    /// Imports a keypair from 64 hex characters.
    ///
    /// - Throws: ``PetrelCryptoError/malformed(_:)``.
    public static func importKeypair(
        curve: ATProtoKeyCurve,
        hex: String
    ) throws -> any ATProtoExportableKeypair {
        try importKeypair(curve: curve, rawRepresentation: PrivateKeyEncoding.decode(hex: hex))
    }

    /// Imports a keypair from a private multikey (`z` + base58btc of the
    /// `p256-priv` or `secp256k1-priv` multicodec prefix and the scalar),
    /// choosing the curve from the prefix.
    ///
    /// - Throws: ``PetrelCryptoError/malformed(_:)`` if the value has no
    ///   multicodec prefix — a bare scalar does not say which curve it is
    ///   for; use ``P256Keypair/init(multibase:)`` or
    ///   ``K256Keypair/init(multibase:)`` for those.
    public static func importKeypair(privateMultibase: String) throws -> any ATProtoExportableKeypair {
        let (curve, scalar) = try PrivateKeyEncoding.decode(multibase: privateMultibase)
        guard let curve else {
            throw PetrelCryptoError.malformed("private key multibase has no multicodec prefix naming its curve")
        }
        return try importKeypair(curve: curve, rawRepresentation: scalar)
    }

    // MARK: Hashing and randomness

    /// SHA-256 of `data`, as 32 raw bytes.
    public static func sha256(_ data: Data) -> Data {
        _PetrelFastSHA256.hashData(data)
    }

    /// SHA-256 of `data`, as 64 lowercase hex characters.
    public static func sha256Hex(_ data: Data) -> String {
        let d = _PetrelFastSHA256.digest32(data)
        var tuple = (d.w0, d.w1, d.w2, d.w3)
        return withUnsafeBytes(of: &tuple) { raw in
            Hex.encode(RawSpan(_unsafeBytes: raw))
        }
    }

    /// `count` bytes from the platform's cryptographically secure generator
    /// (`SystemRandomNumberGenerator`: `arc4random_buf` on Apple platforms,
    /// `getrandom(2)` on Linux).
    public static func randomBytes(count: Int) -> Data {
        precondition(count >= 0, "byte count must not be negative")
        var generator = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: count)
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: .min ... .max, using: &generator)
        }
        return Data(bytes)
    }
}
