#if ExperimentalPQC
import Crypto
import Foundation

/// Experimental P-384 (`0x1201` / `ES384`) multikey & `did:key` readiness behind the
/// `ExperimentalPQC` Swift Package trait. Kept separate from `ATProtoKeyCurve` so default
/// builds remain strictly 2-curve (`P-256`, `secp256k1`).
public enum ExperimentalP384KeyError: Error, Equatable, Sendable {
    case invalidMultibasePrefix
    case invalidKeyLength(Int)
    case unsupportedMulticodecPrefix
    case invalidPublicKey
    case invalidSignature
}

public struct ExperimentalP384PublicKey: Sendable, Equatable {
    public static let multicodecPrefix: [UInt8] = [0x81, 0x24]
    public static let compressedByteCount: Int = 49
    public static let compactSignatureByteCount: Int = 96

    public let rawPublicKey: P384.Signing.PublicKey

    public init(_ publicKey: P384.Signing.PublicKey) {
        self.rawPublicKey = publicKey
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rawPublicKey.compressedRepresentation == rhs.rawPublicKey.compressedRepresentation
    }

    public func multikeyBytes() -> Data {
        var bytes = Data(Self.multicodecPrefix)
        bytes.append(rawPublicKey.compressedRepresentation)
        return bytes
    }

    public func toMultikey() -> String {
        "z" + Base58BTC.encode(multikeyBytes())
    }

    public func toDIDKey() -> String {
        "did:key:" + toMultikey()
    }

    public static func fromMultikeyBytes(_ data: Data) throws -> Self {
        guard data.count == 2 + compressedByteCount else {
            throw ExperimentalP384KeyError.invalidKeyLength(data.count)
        }
        guard data[data.startIndex] == multicodecPrefix[0],
              data[data.startIndex + 1] == multicodecPrefix[1]
        else {
            throw ExperimentalP384KeyError.unsupportedMulticodecPrefix
        }
        let body = Data(data.dropFirst(2))
        guard let pk = try? P384.Signing.PublicKey(compressedRepresentation: body) else {
            throw ExperimentalP384KeyError.invalidPublicKey
        }
        return Self(pk)
    }

    public static func fromMultikey(_ multikey: String) throws -> Self {
        guard multikey.hasPrefix("z") else {
            throw ExperimentalP384KeyError.invalidMultibasePrefix
        }
        let raw = try Base58BTC.decode(String(multikey.dropFirst()))
        return try fromMultikeyBytes(raw)
    }

    public static func fromDIDKey(_ didKey: String) throws -> Self {
        guard didKey.hasPrefix("did:key:") else {
            throw ExperimentalP384KeyError.invalidMultibasePrefix
        }
        return try fromMultikey(String(didKey.dropFirst("did:key:".count)))
    }

    /// Strict ES384 verification (compact 96-byte raw `r || s`, SHA-384).
    public func isValidSignature(_ signature: Data, for message: Data) -> Bool {
        guard signature.count == Self.compactSignatureByteCount,
              let sig = try? P384.Signing.ECDSASignature(rawRepresentation: signature)
        else {
            return false
        }
        return rawPublicKey.isValidSignature(sig, for: message)
    }
}
#endif
