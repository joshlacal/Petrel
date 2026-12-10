// File: CID.swift
// Description: Implements CID handling and canonical DAG-CBOR encoding
//              according to AT Protocol specifications.

import Foundation
import PetrelCrypto
import SwiftCBOR

// MARK: - ================== Core Protocols ==================

/// Basic interface for DAG-CBOR encoding
public protocol DAGCBOREncodable {
    func toCBORValue() throws -> Any
    func encodedDAGCBOR() throws -> Data
}

/// Basic interface for DAG-CBOR decoding
public protocol DAGCBORDecodable {
    static func decodedFromDAGCBOR(_ data: Data) throws -> Self
}

/// Protocol for types that can be encoded to and decoded from DAG-CBOR
public typealias DAGCBORCodable = DAGCBORDecodable & DAGCBOREncodable

/// Error types for DAG-CBOR operations
public enum DAGCBORError: Error, Equatable {
    case encodingFailed(String)
    case decodingFailed(String)
    case unsupportedType(String)
    case invalidCIDEncoding(String)
    case invalidMapKey
    case floatingPointNotAllowed
    case depthLimitExceeded
    case nodeLimitExceeded
    case unconsumedTrailingBytes
    case invalidLength
}

// MARK: - ================== CIDAsLink Wrapper ==================

/// Carries a CID's string-vs-link wire representation through CBOR conversion.
///
/// Public because it is what `toCBORValue()` hands to callers: `ATProtoLink`
/// yields `.link` (DAG-CBOR tag 42, spelled `$link` in JSON) and a bare `CID`
/// yields `.string` (a StrongRef's `cid` field). Any consumer that encodes
/// Petrel values itself — a PDS writing canonical record bytes, for instance —
/// has to be able to tell those two apart. While this type was internal, such
/// a consumer could only see an opaque value it had no case for, and so could
/// not encode any record carrying a blob or a StrongRef: every like, repost,
/// reply, quote and image post.
public struct CIDAsLink {
    public enum Representation {
        case link
        case string
    }

    public let cid: CID
    public let representation: Representation

    public init(cid: CID, representation: Representation) {
        self.cid = cid
        self.representation = representation
    }
}

// MARK: - ================== CID Implementation ==================

/// Represents the codec type for Content Identifiers
public enum CIDCodec: UInt8, Codable, Equatable, Hashable, Sendable, DAGCBOREncodable {
    public func toCBORValue() throws -> Any {
        return rawValue
    }

    case raw = 0x55
    case dagPB = 0x70
    case dagCBOR = 0x71
    case gitRaw = 0x78
    case identity = 0x00

    var name: String {
        switch self {
        case .raw: return "raw"
        case .dagPB: return "dag-pb"
        case .dagCBOR: return "dag-cbor"
        case .gitRaw: return "git-raw"
        case .identity: return "identity"
        }
    }
}

/// Represents a multihash structure as used in IPFS and AT Protocol
public struct Multihash: Codable, Equatable, Hashable, Sendable, DAGCBOREncodable {
    public func toCBORValue() throws -> Any {
        return bytes
    }

    // Common hash algorithm codes (from multihash table)
    public static let sha1Code: UInt8 = 0x11
    public static let sha1Length: UInt8 = 0x14 // 20 bytes
    public static let sha256Code: UInt8 = 0x12
    public static let sha256Length: UInt8 = 0x20 // 32 bytes
    public static let sha512Code: UInt8 = 0x13
    public static let sha512Length: UInt8 = 0x40 // 64 bytes
    /// Not the BLAKE2b-256 multicodec: that code is the two-byte varint
    /// `0xb220`, which this single-byte field cannot hold. Nothing in Petrel
    /// reads the constant.
    @available(*, deprecated, message: "0xB2 is not the BLAKE2b-256 multihash code (0xb220); this constant matches nothing")
    public static let blake2b256Code: UInt8 = 0xB2
    @available(*, deprecated, message: "Unused; see blake2b256Code")
    public static let blake2b256Length: UInt8 = 0x20 // 32 bytes
    /// Get a human-readable name for the hash algorithm
    public var algorithmName: String {
        switch algorithm {
        case Multihash.sha1Code:
            return "SHA-1"
        case Multihash.sha256Code:
            return "SHA-256"
        case Multihash.sha512Code:
            return "SHA-512"
        default:
            return "Unknown (0x\(String(format: "%02X", algorithm)))"
        }
    }

    public let algorithm: UInt8
    public let length: UInt8
    public let digest: Data

    public init(algorithm: UInt8, length: UInt8, digest: Data) {
        self.algorithm = algorithm
        self.length = length
        self.digest = digest
    }

    public var bytes: Data {
        var out = Data(capacity: 2 + digest.count)
        out.append(algorithm)
        out.append(length)
        out.append(digest)
        return out
    }

    public static func sha256(_ data: Data) -> Multihash {
        Multihash(
            algorithm: sha256Code,
            length: sha256Length,
            digest: _PetrelFastSHA256.hashData(data)
        )
    }

    @inline(__always)
    package static func sha256(_ bytes: UnsafeRawBufferPointer) -> Multihash {
        Multihash(
            algorithm: sha256Code,
            length: sha256Length,
            digest: _PetrelFastSHA256.hashData(bytes)
        )
    }
}

// MARK: $link

public struct ATProtoLink: Codable, DAGCBORCodable, Hashable, Equatable, Sendable {
    /// Store the actual CID object
    public let cid: CID

    /// JSON Coding Keys
    enum CodingKeys: String, CodingKey {
        case cidString = "$link" // Map JSON "$link" to a temporary string property
    }

    // --- Initializers ---

    /// Initialize with a CID struct
    public init(cid: CID) {
        self.cid = cid
    }

    /// Initialize by parsing a CID string (e.g., "bafy...")
    public init(cidString: String) throws {
        let cid = try CID.parse(cidString)
        try Self.validate(cid)
        self.cid = cid
    }

    // --- Codable Conformance ---

    private struct AnyLinkKey: CodingKey {
        var stringValue: String
        var intValue: Int? {
            nil
        }

        init?(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue _: Int) {
            nil
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let cidString = try container.decode(String.self, forKey: .cidString)
        self = try ATProtoLink(cidString: cidString)
        if let box = _PetrelPureDecodeScope.current, box.isPure {
            if (try? decoder.container(keyedBy: AnyLinkKey.self).allKeys.count) != 1 {
                box.isPure = false
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        try Self.validate(cid)
        var container = encoder.container(keyedBy: CodingKeys.self)
        // Encode back to the string representation for JSON compatibility
        try container.encode(cid.string, forKey: .cidString)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(cid)
    }

    // --- DAGCBOREncodable Conformance ---

    /// **IMPORTANT:** For DAG-CBOR, a CID struct needs to encode differently based on context:
    /// - When used in a data model like StrongRef, it should encode as a simple string
    /// - When used through ATProtoLink, it needs Tag 42 encoding
    public func toCBORValue() throws -> Any {
        try Self.validate(cid)
        return CIDAsLink(cid: cid, representation: .link)
    }

    public static func validate(_ cid: CID) throws {
        // The blessed-format rule lives in `CID.blessedKind`; this only maps
        // its verdict onto the encoder's error vocabulary.
        guard cid.codec == .raw || cid.codec == .dagCBOR else {
            throw DAGCBORError.invalidCIDEncoding(
                "ATProtoLink requires raw or dag-cbor codec, received \(cid.codec.name)"
            )
        }
        guard cid.multihash.algorithm == Multihash.sha256Code else {
            throw DAGCBORError.invalidCIDEncoding(
                "ATProtoLink requires SHA-256 multihash algorithm"
            )
        }
        guard cid.multihash.length == Multihash.sha256Length else {
            throw DAGCBORError.invalidCIDEncoding(
                "ATProtoLink requires a declared multihash length of 32 bytes"
            )
        }
        guard cid.blessedKind != nil else {
            throw DAGCBORError.invalidCIDEncoding(
                "ATProtoLink requires a 32-byte multihash digest"
            )
        }
    }
}

/// Content Identifier (CID) implementation for AT Protocol (v1, SHA-256)
public struct CID: Equatable, Hashable, Codable, Sendable, CustomStringConvertible, DAGCBORCodable {
    private enum CodingKeys: String, CodingKey {
        case link = "$link"
    }

    static let version: UInt8 = 0x01
    public let codec: CIDCodec
    public let multihash: Multihash

    public init(codec: CIDCodec, multihash: Multihash) {
        self.codec = codec
        self.multihash = multihash
    }

    /// Returns the full binary representation of the CID (version + codec + multihash)
    public var bytes: Data {
        var out = Data(capacity: 4 + multihash.digest.count)
        out.append(CID.version)
        out.append(codec.rawValue)
        out.append(multihash.algorithm)
        out.append(multihash.length)
        out.append(multihash.digest)
        return out
    }

    /// Writes `'b'` + lowercase unpadded base32 CID characters into `out` (which must have capacity
    /// `>= 1 + ((4 + multihash.digest.count) * 8 + 4) / 5`) and returns the number of bytes written.
    @usableFromInline
    internal func writeUTF8Base32(to out: UnsafeMutablePointer<UInt8>) -> Int {
        let digestCount = multihash.digest.count
        let table = base32LowerStatic.utf8Start
        out[0] = 0x62 // 'b'

        if digestCount == 32 {
            // Fast unrolled 5-byte (40-bit -> 8 base32 chars) path for blessed 32-byte digests (59 chars total).
            return multihash.digest.withUnsafeBytes { rawBuf in
                let ptr = rawBuf.baseAddress!.assumingMemoryBound(to: UInt8.self)
                // Chunk 0: 4 header bytes + digest[0]
                let c0: UInt64 = (UInt64(CID.version) << 32)
                    | (UInt64(codec.rawValue) << 24)
                    | (UInt64(multihash.algorithm) << 16)
                    | (UInt64(multihash.length) << 8)
                    | UInt64(ptr[0])
                out[1] = table[Int((c0 >> 35) & 0x1F)]
                out[2] = table[Int((c0 >> 30) & 0x1F)]
                out[3] = table[Int((c0 >> 25) & 0x1F)]
                out[4] = table[Int((c0 >> 20) & 0x1F)]
                out[5] = table[Int((c0 >> 15) & 0x1F)]
                out[6] = table[Int((c0 >> 10) & 0x1F)]
                out[7] = table[Int((c0 >> 5) & 0x1F)]
                out[8] = table[Int(c0 & 0x1F)]

                // Chunks 1...6: digest[1...30] (6 × 5 bytes -> 48 chars at out[9...56])
                var inOff = 1
                var outOff = 9
                for _ in 0 ..< 6 {
                    let chunk: UInt64 = (UInt64(ptr[inOff]) << 32)
                        | (UInt64(ptr[inOff &+ 1]) << 24)
                        | (UInt64(ptr[inOff &+ 2]) << 16)
                        | (UInt64(ptr[inOff &+ 3]) << 8)
                        | UInt64(ptr[inOff &+ 4])
                    out[outOff] = table[Int((chunk >> 35) & 0x1F)]
                    out[outOff &+ 1] = table[Int((chunk >> 30) & 0x1F)]
                    out[outOff &+ 2] = table[Int((chunk >> 25) & 0x1F)]
                    out[outOff &+ 3] = table[Int((chunk >> 20) & 0x1F)]
                    out[outOff &+ 4] = table[Int((chunk >> 15) & 0x1F)]
                    out[outOff &+ 5] = table[Int((chunk >> 10) & 0x1F)]
                    out[outOff &+ 6] = table[Int((chunk >> 5) & 0x1F)]
                    out[outOff &+ 7] = table[Int(chunk & 0x1F)]
                    inOff &+= 5
                    outOff &+= 8
                }

                // Trailing byte digest[31] (8 bits -> 2 base32 chars at out[57...58])
                let last = ptr[31]
                out[57] = table[Int(last >> 3)]
                out[58] = table[Int((last & 0x07) << 2)]
                return 59
            }
        }

        var value: UInt32 = (UInt32(CID.version) << 24)
            | (UInt32(codec.rawValue) << 16)
            | (UInt32(multihash.algorithm) << 8)
            | UInt32(multihash.length)
        out[1] = table[Int((value >> 27) & 0x1F)]
        out[2] = table[Int((value >> 22) & 0x1F)]
        out[3] = table[Int((value >> 17) & 0x1F)]
        out[4] = table[Int((value >> 12) & 0x1F)]
        out[5] = table[Int((value >> 7) & 0x1F)]
        out[6] = table[Int((value >> 2) & 0x1F)]
        var outIdx = 7
        var bits = 2
        value &= 0x03
        multihash.digest.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0 ..< digestCount {
                value = (value << 8) | UInt32(ptr[i])
                bits += 8
                while bits >= 5 {
                    bits -= 5
                    out[outIdx] = table[Int((value >> bits) & 0x1F)]
                    outIdx += 1
                }
            }
        }
        if bits > 0 {
            out[outIdx] = table[Int((value << (5 - bits)) & 0x1F)]
            outIdx += 1
        }
        return outIdx
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @usableFromInline
    internal func writeUTF8Base32(into buf: inout InlineArray<112, UInt8>) -> Int {
        var span = buf.mutableSpan
        return span.withUnsafeMutableBufferPointer { raw in
            writeUTF8Base32(to: raw.baseAddress!)
        }
    }

    /// Returns the base32 string representation (e.g., "bafy...")
    public var string: String {
        let outLen = utf8StringByteCount
        return String(unsafeUninitializedCapacity: outLen) { out in
            writeUTF8Base32(to: out.baseAddress!)
        }
    }

    /// Appends `'b'` + lowercase unpadded base32 CID characters directly into a UTF-8 buffer.
    @inline(__always)
    package func appendUTF8String(to buffer: inout [UInt8]) {
        let outLen = utf8StringByteCount
        let oldCount = buffer.count
        buffer.append(contentsOf: repeatElement(0, count: outLen))
        buffer.withUnsafeMutableBufferPointer { dst in
            _ = writeUTF8Base32(to: dst.baseAddress!.advanced(by: oldCount))
        }
    }

    /// UTF-8 byte length of `string` (`1 + ceil((4 + digest.count) * 8 / 5)`).
    @inline(__always)
    package var utf8StringByteCount: Int {
        1 + ((4 + multihash.digest.count) * 8 + 4) / 5
    }

    public var description: String {
        string
    }

    /// Creates a CID by hashing DAG-CBOR encoded data
    public static func fromDAGCBOR(_ cborData: Data) -> CID {
        CID(codec: .dagCBOR, multihash: Multihash.sha256(cborData))
    }

    /// Creates a CID by hashing raw blob data
    public static func fromBlob(_ blobData: Data) -> CID {
        CID(codec: .raw, multihash: Multihash.sha256(blobData))
    }

    /// --- Parsing ---
    public enum CIDParseError: Error {
        case invalidPrefix(String)
        case invalidBase32Encoding, insufficientLength
        case
            invalidVersion(UInt8)
        case unsupportedCodec(UInt8)
        case invalidHashAlgorithm(UInt8, UInt8)
        /// The string decodes to a CID but is not its canonical spelling
        /// (mixed case, surplus characters, non-zero padding bits).
        case nonCanonicalEncoding
        /// The CID is well formed but not in a blessed AT Protocol format.
        case notBlessed
    }

    public static func parse(_ cidString: borrowing String) throws -> CID {
        guard !cidString.isEmpty else {
            throw CIDParseError.invalidPrefix("CID string cannot be empty")
        }

        // Single-pass contiguous UTF-8 path; falls back to Character-exact prefix/length
        // checks ONLY on error when a non-ASCII byte is present.
        if let result = try cidString.utf8.withContiguousStorageIfAvailable({ bytes -> CID? in
            try Self.parseSinglePassASCIIOrNil(bytes.span)
        }) {
            if let cid = result {
                return cid
            }
            try Self.throwNonASCIIError(for: cidString)
        }

        var owned = copy cidString
        if let cid = try owned.withUTF8({ try Self.parseSinglePassASCIIOrNil($0.span) }) {
            return cid
        }
        try Self.throwNonASCIIError(for: cidString)
    }

    @inline(never)
    private static func throwNonASCIIError(for cidString: borrowing String) throws -> Never {
        guard cidString.hasPrefix("b") else {
            throw CIDParseError.invalidPrefix("Requires 'b' prefix")
        }
        guard cidString.count >= 10 && cidString.count <= 110 else {
            throw CIDParseError.invalidPrefix("CID string length out of valid range")
        }
        throw CIDParseError.invalidBase32Encoding
    }

    /// Zero-allocation UTF-8 span CID parser (used by `NewCodable` decoding and `PetrelRepo`).
    @usableFromInline
    package static func parse(utf8 bytes: Span<UInt8>) throws -> CID {
        guard !bytes.isEmpty else {
            throw CIDParseError.invalidPrefix("CID string cannot be empty")
        }
        if let cid = try Self.parseSinglePassASCIIOrNil(bytes) {
            return cid
        }
        guard bytes[0] == 0x62 else {
            throw CIDParseError.invalidPrefix("Requires 'b' prefix")
        }
        throw CIDParseError.invalidBase32Encoding
    }

    /// Single-pass ASCII CID parser. Returns `nil` ONLY if a non-ASCII byte (`>= 0x80`) was
    /// encountered and the caller should emit the non-ASCII error variant.
    @inline(__always)
    private static func parseSinglePassASCIIOrNil(_ bytes: Span<UInt8>) throws -> CID? {
        let count = bytes.count
        guard bytes[0] == 0x62 else {
            throw CIDParseError.invalidPrefix("Requires 'b' prefix")
        }
        // A blessed CID is 59 characters. The longest CID this type can hold
        // (a 64-byte digest) is 110; anything outside 10...110 cannot be valid ASCII.
        if count < 10 || count > 110 {
            for i in 1 ..< count where bytes[i] >= 0x80 {
                return nil
            }
            throw CIDParseError.invalidPrefix("CID string length out of valid range")
        }

        return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 72) { raw -> CID? in
            var bits = 0
            var value: UInt32 = 0
            var sawUppercase = false
            var rawCount = 0

            for i in 1 ..< count {
                let b = bytes[i]
                let sextet: UInt8
                if (b &- 0x61) < 26 {
                    sextet = b &- 0x61
                } else if (b &- 0x32) < 6 {
                    sextet = b &- 0x32 &+ 26
                } else if (b &- 0x41) < 26 {
                    sextet = b &- 0x41
                    sawUppercase = true
                } else if b >= 0x80 {
                    return nil
                } else {
                    // Check whether a later byte is non-ASCII before throwing? Wait: ASCII invalid
                    // byte throws invalidBase32Encoding either way (except if prefix was `"b\u{0301}"`
                    // where byte 1 is >= 0x80, which already returned nil above!).
                    throw CIDParseError.invalidBase32Encoding
                }

                value = (value << 5) | UInt32(sextet)
                bits += 5
                if bits >= 8 {
                    bits -= 8
                    raw[rawCount] = UInt8((value >> bits) & 0xFF)
                    rawCount += 1
                }
            }

            guard rawCount >= 4 else {
                throw CIDParseError.insufficientLength
            }
            guard raw[0] == CID.version else {
                throw CIDParseError.invalidVersion(raw[0])
            }
            guard let codec = CIDCodec(rawValue: raw[1]) else {
                throw CIDParseError.unsupportedCodec(raw[1])
            }
            let hashAlgorithm = raw[2]
            let hashLength = raw[3]
            guard hashLength > 0, hashLength <= 64, rawCount == 4 + Int(hashLength) else {
                throw CIDParseError.insufficientLength
            }

            // Multibase `b` is lower-case, unpadded RFC 4648 base32: reject mixed case,
            // surplus trailing characters (`bits >= 5`), and non-zero padding bits.
            guard !sawUppercase, bits < 5, (value & ((1 << bits) - 1)) == 0 else {
                throw CIDParseError.nonCanonicalEncoding
            }

            let digestBytes = Data(bytes: raw.baseAddress!.advanced(by: 4), count: Int(hashLength))
            return CID(
                codec: codec,
                multihash: Multihash(algorithm: hashAlgorithm, length: hashLength, digest: digestBytes)
            )
        }
    }

    // MARK: Blessed format (the single home of the rule)

    /// The CID shapes the AT Protocol data model blesses: CIDv1, SHA-256 with
    /// a 32-byte digest, and one of two content codecs.
    ///
    /// Every "is this CID acceptable here" decision in Petrel's repository,
    /// CAR, MST, commit and `cid-link` code is derived from ``blessedKind``;
    /// there is no second copy of the rule.
    public enum BlessedKind: Sendable, Hashable {
        /// `dag-cbor` (0x71): commits, MST nodes, records.
        case dagCBOR
        /// `raw` (0x55): blobs.
        case raw
    }

    /// The blessed shape this CID has, or `nil` if it is well formed but not
    /// one of the blessed formats (another hash, another codec, a truncated
    /// digest).
    public var blessedKind: BlessedKind? {
        guard multihash.algorithm == Multihash.sha256Code,
              multihash.length == Multihash.sha256Length,
              multihash.digest.count == Int(Multihash.sha256Length)
        else {
            return nil
        }
        switch codec {
        case .dagCBOR: return .dagCBOR
        case .raw: return .raw
        default: return nil
        }
    }

    /// Whether this CID is in one of the blessed formats.
    public var isBlessed: Bool {
        blessedKind != nil
    }

    /// Strictly parses the canonical string form of a blessed CID.
    ///
    /// Use this for CIDs that name repository structure (commits, MST nodes,
    /// records) or blobs. It accepts exactly the lower-case base32 multibase
    /// spelling of a CIDv1 with SHA-256 and the requested codec, and nothing
    /// else. The looser, syntax-level check Lexicon applies to `format: cid`
    /// strings is a separate validator and is deliberately not this one.
    ///
    /// - Parameters:
    ///   - cidString: The CID in string form.
    ///   - kind: Require this blessed shape. `nil` accepts either.
    /// - Throws: ``CIDParseError`` — `.notBlessed` when the string is a valid
    ///   CID of another shape.
    public static func parseBlessed(_ cidString: String, kind: BlessedKind? = nil) throws -> CID {
        let cid = try parse(cidString)
        guard let actual = cid.blessedKind, kind == nil || kind == actual else {
            throw CIDParseError.notBlessed
        }
        return cid
    }

    /// Checks that `bytes` hash to this CID.
    ///
    /// Only blessed CIDs can be checked, because SHA-256 is the only hash the
    /// data model requires implementations to compute. Returns `false` for a
    /// non-blessed CID rather than guessing.
    public func matchesContent(_ bytes: RawSpan) -> Bool {
        guard isBlessed else { return false }
        return bytes.withUnsafeBytes { rawBuf in
            multihash.digest.withUnsafeBytes { expectedPtr in
                guard let b = expectedPtr.baseAddress, expectedPtr.count == 32 else {
                    return false
                }
                return _PetrelFastSHA256.hashEquals(rawBuf, expected32: b)
            }
        }
    }

    public func matchesContent(_ bytes: borrowing Data) -> Bool {
        matchesContent(bytes.bytes)
    }

    /// Initialize CID from its raw binary representation (`RawSpan` of version + codec + multihash).
    public init(bytes cidBytes: RawSpan) throws {
        let count = cidBytes.byteCount
        guard count >= 4 else {
            throw CIDParseError.insufficientLength
        }

        let parsed: (CIDCodec, UInt8, UInt8, Data) = try cidBytes.withUnsafeBytes { rawBuf in
            let span = Span<UInt8>(_unsafeElements: rawBuf.bindMemory(to: UInt8.self))
            guard span[0] == CID.version else {
                throw CIDParseError.invalidVersion(span[0])
            }
            guard let codec = CIDCodec(rawValue: span[1]) else {
                throw CIDParseError.unsupportedCodec(span[1])
            }
            let hashAlgorithm = span[2]
            let hashLength = span[3]
            guard hashLength > 0, hashLength <= 64 else {
                throw CIDParseError.insufficientLength
            }
            let expectedTotalLength = 4 + Int(hashLength)
            guard count == expectedTotalLength else {
                throw CIDParseError.insufficientLength
            }
            let digestBytes = span.extracting(4 ..< expectedTotalLength).withUnsafeBytes { Data($0) }
            return (codec, hashAlgorithm, hashLength, digestBytes)
        }

        codec = parsed.0
        multihash = Multihash(algorithm: parsed.1, length: parsed.2, digest: parsed.3)
    }

    /// Initialize CID from its raw binary representation (version + codec + multihash)
    public init(bytes cidBytes: borrowing Data) throws {
        try self.init(bytes: cidBytes.bytes)
    }

    /// --- Codable Conformance ---
    public init(from decoder: Decoder) throws {
        if let container = try? decoder.singleValueContainer(),
           let cidString = try? container.decode(String.self)
        {
            self = try CID.parse(cidString)
            return
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        let cidString = try container.decode(String.self, forKey: .link)
        self = try CID.parse(cidString)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(string)
    }

    /// --- DAGCBOREncodable Conformance ---
    /// Lexicon `format: cid` values remain CBOR strings. `ATProtoLink` selects
    /// the distinct Tag 42 representation used by Lexicon `cid-link` values.
    public func toCBORValue() throws -> Any {
        return CIDAsLink(cid: self, representation: .string)
    }
}

public class DAGCBOR {
    private static let cidTagValue: UInt64 = 42

    /// Encode a DAGCBOREncodable value to canonical DAG-CBOR bytes.
    public static func encode(_ value: DAGCBOREncodable) throws -> Data {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            if let fast = value as? any _PetrelFastDAGCBOREncodable,
               let data = try fast._petrelFastEncodeDAGCBOR()
            {
                return data
            }
            if let nc = value as? any PetrelCBOREncodable {
                return try PetrelDAGCBOR._openEncode(nc)
            }
        }
        let intermediateValue = try value.toCBORValue()
        return try encodeValue(intermediateValue)
    }

    /// Encode a standard Swift value (Int, String, Array, Dictionary, CID, etc.)
    /// to canonical DAG-CBOR bytes.
    public static func encodeValue(_ value: Any) throws -> Data {
        var buffer: [UInt8] = []
        buffer.reserveCapacity(256)
        try encodeValueInto(value, buffer: &buffer)
        return Data(buffer)
    }

    @inline(__always)
    package static func appendMajorHeader(major: UInt8, argument: UInt64, to buffer: inout [UInt8]) {
        let prefix = major << 5
        switch argument {
        case 0 ..< 24:
            buffer.append(prefix | UInt8(argument))
        case 24 ... UInt64(UInt8.max):
            buffer.append(prefix | 24)
            buffer.append(UInt8(argument))
        case (UInt64(UInt8.max) + 1) ... UInt64(UInt16.max):
            buffer.append(prefix | 25)
            buffer.append(UInt8(truncatingIfNeeded: argument >> 8))
            buffer.append(UInt8(truncatingIfNeeded: argument))
        case (UInt64(UInt16.max) + 1) ... UInt64(UInt32.max):
            buffer.append(prefix | 26)
            buffer.append(UInt8(truncatingIfNeeded: argument >> 24))
            buffer.append(UInt8(truncatingIfNeeded: argument >> 16))
            buffer.append(UInt8(truncatingIfNeeded: argument >> 8))
            buffer.append(UInt8(truncatingIfNeeded: argument))
        default:
            buffer.append(prefix | 27)
            buffer.append(UInt8(truncatingIfNeeded: argument >> 56))
            buffer.append(UInt8(truncatingIfNeeded: argument >> 48))
            buffer.append(UInt8(truncatingIfNeeded: argument >> 40))
            buffer.append(UInt8(truncatingIfNeeded: argument >> 32))
            buffer.append(UInt8(truncatingIfNeeded: argument >> 24))
            buffer.append(UInt8(truncatingIfNeeded: argument >> 16))
            buffer.append(UInt8(truncatingIfNeeded: argument >> 8))
            buffer.append(UInt8(truncatingIfNeeded: argument))
        }
    }

    @inline(__always)
    package static func appendSignedInt64(_ value: Int64, to buffer: inout [UInt8]) {
        if value < 0 {
            appendMajorHeader(major: 1, argument: UInt64(bitPattern: ~value), to: &buffer)
        } else {
            appendMajorHeader(major: 0, argument: UInt64(value), to: &buffer)
        }
    }

    @inline(__always)
    package static func appendUTF8Text(_ string: String, to buffer: inout [UInt8]) {
        let utf8 = string.utf8
        appendMajorHeader(major: 3, argument: UInt64(utf8.count), to: &buffer)
        buffer.append(contentsOf: utf8)
    }

    @inline(__always)
    package static func appendCIDTag42(_ cid: CID, to buffer: inout [UInt8]) {
        // Tag 42 header: 0xd8, 0x2a
        buffer.append(0xD8)
        buffer.append(0x2A)
        let payloadLen = 1 + 4 + cid.multihash.digest.count
        appendMajorHeader(major: 2, argument: UInt64(payloadLen), to: &buffer)
        buffer.append(0x00)
        buffer.append(CID.version)
        buffer.append(cid.codec.rawValue)
        buffer.append(cid.multihash.algorithm)
        buffer.append(cid.multihash.length)
        buffer.append(contentsOf: cid.multihash.digest)
    }

    @inline(__always)
    public static func canonicalKeyPrecedes(_ lhs: String, _ rhs: String) -> Bool {
        let lu = lhs.utf8
        let ru = rhs.utf8
        let lc = lu.count
        let rc = ru.count
        if lc != rc { return lc < rc }
        return lu.lexicographicallyPrecedes(ru)
    }

    private static func encodeOrderedMap(_ entries: [(key: String, value: Any)], to buffer: inout [UInt8]) throws {
        let count = entries.count
        if count == 0 {
            buffer.append(0xA0)
            return
        }
        if count == 1 {
            appendMajorHeader(major: 5, argument: 1, to: &buffer)
            appendUTF8Text(entries[0].key, to: &buffer)
            try encodeValueInto(entries[0].value, buffer: &buffer)
            return
        }

        // Check if any key contains non-ASCII bytes; if so, deduplicate via Swift String equality first
        // (matching CBOR.utf8String dictionary semantics) while still validating overwritten values.
        var hasNonASCIIKey = false
        for i in 0 ..< count where !entries[i].key.utf8.allSatisfy({ $0 < 0x80 }) {
            hasNonASCIIKey = true
            break
        }

        if hasNonASCIIKey {
            var dedup: [String: Any] = [:]
            dedup.reserveCapacity(count)
            var scratch: [UInt8] = []
            for (k, v) in entries {
                if let overwritten = dedup.updateValue(v, forKey: k) {
                    scratch.removeAll(keepingCapacity: true)
                    try encodeValueInto(overwritten, buffer: &scratch)
                }
            }
            try encodeStringDict(dedup, to: &buffer)
            return
        }

        try withUnsafeTemporaryAllocation(of: Int.self, capacity: count) { rawIndices in
            var indices = rawIndices
            for i in 0 ..< count {
                indices[i] = i
            }
            indices.sort { ia, ib in
                let ka = entries[ia].key.utf8
                let kb = entries[ib].key.utf8
                let ca = ka.count
                let cb = kb.count
                if ca != cb { return ca < cb }
                var pa = ka.startIndex
                var pb = kb.startIndex
                while pa < ka.endIndex {
                    let ba = ka[pa]
                    let bb = kb[pb]
                    if ba != bb { return ba < bb }
                    pa = ka.index(after: pa)
                    pb = kb.index(after: pb)
                }
                return ia < ib
            }

            // Detect adjacent duplicate ASCII keys; last occurrence wins (matching dictionary insertion).
            var duplicateCount = 0
            for i in 0 ..< (count - 1) where entries[indices[i]].key == entries[indices[i + 1]].key {
                duplicateCount += 1
            }

            if duplicateCount == 0 {
                appendMajorHeader(major: 5, argument: UInt64(count), to: &buffer)
                for i in 0 ..< count {
                    let idx = indices[i]
                    appendUTF8Text(entries[idx].key, to: &buffer)
                    try encodeValueInto(entries[idx].value, buffer: &buffer)
                }
            } else {
                appendMajorHeader(major: 5, argument: UInt64(count - duplicateCount), to: &buffer)
                var scratch: [UInt8] = []
                for i in 0 ..< count {
                    let idx = indices[i]
                    if i + 1 < count, entries[idx].key == entries[indices[i + 1]].key {
                        // Validate overwritten value so error behavior is preserved, then skip emitting it.
                        scratch.removeAll(keepingCapacity: true)
                        try encodeValueInto(entries[idx].value, buffer: &scratch)
                        continue
                    }
                    appendUTF8Text(entries[idx].key, to: &buffer)
                    try encodeValueInto(entries[idx].value, buffer: &buffer)
                }
            }
        }
    }

    private static func encodeStringDict(_ dict: [String: Any], to buffer: inout [UInt8]) throws {
        let count = dict.count
        if count == 0 {
            buffer.append(0xA0)
            return
        }
        if count == 1, let first = dict.first {
            buffer.append(0xA1)
            appendUTF8Text(first.key, to: &buffer)
            try encodeValueInto(first.value, buffer: &buffer)
            return
        }
        if count == 2 {
            var it = dict.makeIterator()
            let a = it.next()!
            let b = it.next()!
            buffer.append(0xA2)
            if canonicalKeyPrecedes(a.key, b.key) {
                appendUTF8Text(a.key, to: &buffer)
                try encodeValueInto(a.value, buffer: &buffer)
                appendUTF8Text(b.key, to: &buffer)
                try encodeValueInto(b.value, buffer: &buffer)
            } else {
                appendUTF8Text(b.key, to: &buffer)
                try encodeValueInto(b.value, buffer: &buffer)
                appendUTF8Text(a.key, to: &buffer)
                try encodeValueInto(a.value, buffer: &buffer)
            }
            return
        }
        var pairs = Array(dict)
        pairs.sort { canonicalKeyPrecedes($0.key, $1.key) }
        appendMajorHeader(major: 5, argument: UInt64(count), to: &buffer)
        for (key, val) in pairs {
            appendUTF8Text(key, to: &buffer)
            try encodeValueInto(val, buffer: &buffer)
        }
    }

    private static func encodeValueInto(_ value: Any, buffer: inout [UInt8]) throws {
        switch value {
        case let link as ATProtoLink:
            try encodeValueInto(link.toCBORValue(), buffer: &buffer)
        case let cidValue as CIDAsLink:
            switch cidValue.representation {
            case .link:
                appendCIDTag42(cidValue.cid, to: &buffer)
            case .string:
                appendMajorHeader(major: 3, argument: UInt64(cidValue.cid.utf8StringByteCount), to: &buffer)
                cidValue.cid.appendUTF8String(to: &buffer)
            }
        case let cid as CID:
            appendMajorHeader(major: 3, argument: UInt64(cid.utf8StringByteCount), to: &buffer)
            cid.appendUTF8String(to: &buffer)
        case let orderedMap as OrderedCBORMap:
            try encodeOrderedMap(orderedMap.entries, to: &buffer)
        case let string as String:
            appendUTF8Text(string, to: &buffer)
        case let bool as Bool:
            buffer.append(bool ? 0xF5 : 0xF4)
        case let data as Data:
            appendMajorHeader(major: 2, argument: UInt64(data.count), to: &buffer)
            buffer.append(contentsOf: data)
        case let int as Int:
            appendSignedInt64(Int64(int), to: &buffer)
        case let uint as UInt:
            // The data model's integer is a signed 64-bit value.
            guard UInt64(uint) <= UInt64(Int64.max) else {
                throw DAGCBORError.encodingFailed("Unsigned integer exceeds the signed 64-bit range")
            }
            appendMajorHeader(major: 0, argument: UInt64(uint), to: &buffer)
        case let int8 as Int8:
            appendSignedInt64(Int64(int8), to: &buffer)
        case let uint8 as UInt8:
            appendMajorHeader(major: 0, argument: UInt64(uint8), to: &buffer)
        case let int16 as Int16:
            appendSignedInt64(Int64(int16), to: &buffer)
        case let uint16 as UInt16:
            appendMajorHeader(major: 0, argument: UInt64(uint16), to: &buffer)
        case let int32 as Int32:
            appendSignedInt64(Int64(int32), to: &buffer)
        case let uint32 as UInt32:
            appendMajorHeader(major: 0, argument: UInt64(uint32), to: &buffer)
        case let int64 as Int64:
            appendSignedInt64(int64, to: &buffer)
        case let uint64 as UInt64:
            guard uint64 <= UInt64(Int64.max) else {
                throw DAGCBORError.encodingFailed("Unsigned integer exceeds the signed 64-bit range")
            }
            appendMajorHeader(major: 0, argument: uint64, to: &buffer)
        case let array as [Any]:
            appendMajorHeader(major: 4, argument: UInt64(array.count), to: &buffer)
            for item in array {
                try encodeValueInto(item, buffer: &buffer)
            }
        case let dict as [String: Any]:
            try encodeStringDict(dict, to: &buffer)
        case Optional<Any>.none:
            buffer.append(0xF6)
        case is NSNull:
            buffer.append(0xF6)
        case is Float, is Double, is CGFloat:
            throw DAGCBORError.floatingPointNotAllowed
        default:
            if let encodableValue = value as? DAGCBOREncodable {
                let intermediateValue = try encodableValue.toCBORValue()
                try encodeValueInto(intermediateValue, buffer: &buffer)
            } else {
                throw DAGCBORError.unsupportedType(String(describing: type(of: value)))
            }
        }
    }

    /// --- Decoding ---
    public static func decode<T: DAGCBORDecodable>(_ data: Data) throws -> T {
        return try T.decodedFromDAGCBOR(data)
    }

    /// Decode a CBOR item (recursive helper for DAGCBORDecodable extension)
    public static func decodeCBORItem(_ item: CBOR) throws -> Any {
        switch item {
        case let .utf8String(string): return string
        case let .unsignedInt(uint): return uint // Consider conversion to Int if needed
        case let .negativeInt(argument):
            guard argument <= UInt64(Int64.max) else {
                throw DAGCBORError.decodingFailed(
                    "CBOR negative integer argument exceeds the Int64 decoding boundary"
                )
            }
            return -Int64(argument) - 1
        case let .boolean(bool): return bool
        case let .array(array): return try array.map { try decodeCBORItem($0) }
        case let .map(dict):
            var decodedDict = [String: Any]()
            for (key, value) in dict {
                guard case let .utf8String(keyString) = key else { throw DAGCBORError.invalidMapKey }
                decodedDict[keyString] = try decodeCBORItem(value)
            }
            return decodedDict
        case let .byteString(bytes): return Data(bytes)
        case .null: return NSNull()
        case let .tagged(tag, value):
            if tag.rawValue == cidTagValue {
                guard case let .byteString(bytes) = value, bytes.count > 0, bytes[0] == 0x00 else {
                    throw DAGCBORError.invalidCIDEncoding("Tag 42 payload must be bytes starting with 0x00")
                }
                let cidBytes = Data(bytes.dropFirst())
                // Return the raw CID bytes - let the specific type handle parsing if needed
                // OR parse it into a CID struct here if ATProtocolValueContainer expects it
                // Option 1: Return raw bytes
                // return cidBytes
                // Option 2: Return CID struct
                return try CID(bytes: cidBytes)
            } else {
                throw DAGCBORError.unsupportedType("Unsupported CBOR tag: \(tag.rawValue)")
            }
        // Handle unsupported types explicitly
        case .simple, .date, .half, .float, .double, .break, .undefined:
            throw DAGCBORError.unsupportedType(
                "Unsupported CBOR type encountered during decoding: \(item)"
            )
        }
    }

    // MARK: - Preflight Scanner

    public struct PreflightLimits: Sendable, Equatable {
        public var maximumDepth: Int
        public var maximumNodes: Int
        public var maximumContainerElements: Int

        public static let standard = PreflightLimits(
            maximumDepth: 64,
            maximumNodes: 10000,
            maximumContainerElements: 65536
        )

        /// Limits for one repository block (a record or an MST node).
        ///
        /// ``standard`` caps a document at 10,000 values, which a legal record
        /// can exceed: a 1 MB record made of small values holds several
        /// hundred thousand of them. Every value occupies at least one byte,
        /// so one million nodes admits any block the 1 MB record limit
        /// admits while still bounding work.
        public static let repositoryBlock = PreflightLimits(
            maximumDepth: 64,
            maximumNodes: 1_000_000,
            maximumContainerElements: 1_000_000
        )

        public init(
            maximumDepth: Int = 64,
            maximumNodes: Int = 10000,
            maximumContainerElements: Int = 65536
        ) {
            self.maximumDepth = maximumDepth
            self.maximumNodes = maximumNodes
            self.maximumContainerElements = maximumContainerElements
        }
    }

    /// Scans raw bytes according to DAG-CBOR rules, enforcing depth, node count, container bounds,
    /// key ordering/uniqueness, canonical integers, and exact consumption before allocating CBOR data structures.
    public static func decodeCBORPreflight(
        _ bytes: RawSpan,
        limits: PreflightLimits = .standard,
        allowTrailingBytes: Bool = false
    ) throws {
        guard !bytes.isEmpty else {
            throw DAGCBORError.decodingFailed("Cannot decode empty data")
        }
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            try PetrelDAGCBOR.validateDAGCBOR(bytes, limits: limits, allowTrailingBytes: allowTrailingBytes)
            return
        }
        try _validateWithPetrelLimits(bytes, limits: limits, allowTrailingBytes: allowTrailingBytes)
    }

    // A Petrel node is a logical value. A map key and the byte string inside a CID tag do
    // not consume a separate node. Depth is the distance of a value from the root.
    @usableFromInline
    static func _validateWithPetrelLimits(
        _ bytes: RawSpan, limits: PreflightLimits, allowTrailingBytes: Bool
    ) throws {
        try bytes.withUnsafeBytes { rawBuf in
            let span = Span<UInt8>(_unsafeElements: rawBuf.bindMemory(to: UInt8.self))
            var scanner = PreflightScanner(limits: limits)
            try scanner.scanItem(span, depth: 0)
            if !allowTrailingBytes {
                guard scanner.offset == span.count else {
                    throw DAGCBORError.unconsumedTrailingBytes
                }
            }
        }
    }

    /// Scans raw bytes according to DAG-CBOR rules, enforcing depth, node count, container bounds,
    /// key ordering/uniqueness, canonical integers, and exact consumption before allocating CBOR data structures.
    public static func decodeCBORPreflight(
        _ data: borrowing Data,
        limits: PreflightLimits = .standard,
        allowTrailingBytes: Bool = false
    ) throws {
        try decodeCBORPreflight(data.bytes, limits: limits, allowTrailingBytes: allowTrailingBytes)
    }

    private struct PreflightScanner: ~Copyable, ~Sendable {
        var offset = 0
        var nodeCount = 0
        let limits: PreflightLimits

        mutating func scanItem(_ bytes: Span<UInt8>, depth: Int) throws {
            guard depth <= limits.maximumDepth else {
                throw DAGCBORError.depthLimitExceeded
            }
            nodeCount += 1
            guard nodeCount <= limits.maximumNodes else {
                throw DAGCBORError.nodeLimitExceeded
            }
            guard offset < bytes.count else {
                throw DAGCBORError.decodingFailed("Unexpected end of CBOR bytes")
            }

            let initialByte = bytes[offset]
            let major = initialByte >> 5

            switch major {
            case 0: // unsigned int
                _ = try readArgument(bytes, major: 0)
            case 1: // negative int
                _ = try readArgument(bytes, major: 1)
            case 2: // byte string
                let length = try readLength(bytes, major: 2)
                guard bytes.count - offset >= length else {
                    throw DAGCBORError.invalidLength
                }
                offset += length
            case 3: // text string
                let length = try readLength(bytes, major: 3)
                guard bytes.count - offset >= length else {
                    throw DAGCBORError.invalidLength
                }
                let textStart = offset
                let textEnd = offset + length
                if !Self.isValidUTF8(bytes, start: textStart, end: textEnd) {
                    throw DAGCBORError.decodingFailed("Invalid UTF-8 string")
                }
                offset = textEnd
            case 4: // array
                let count = try readLength(bytes, major: 4)
                guard count <= limits.maximumContainerElements,
                      count <= bytes.count - offset
                else {
                    throw DAGCBORError.invalidLength
                }
                for _ in 0 ..< count {
                    try scanItem(bytes, depth: depth + 1)
                }
            case 5: // map
                let count = try readLength(bytes, major: 5)
                guard count <= limits.maximumContainerElements,
                      count <= (bytes.count - offset) / 2
                else {
                    throw DAGCBORError.invalidLength
                }
                let mapBodyStart = offset
                var prevRawStart = -1
                var prevRawEnd = -1
                // Pure-ASCII maps (99.99% of objects) cannot collide once byte-strictly sorted,
                // so avoid allocating any key array or Set unless a non-ASCII key byte appears.
                var sawNonASCIIKey = false
                var keyStrings: Set<String> = []
                for entryIndex in 0 ..< count {
                    guard offset < bytes.count else {
                        throw DAGCBORError.decodingFailed("Unexpected end of CBOR map key")
                    }
                    let keyMajor = bytes[offset] >> 5
                    guard keyMajor == 3 else {
                        throw DAGCBORError.invalidMapKey
                    }
                    let rawKeyStart = offset
                    let keyLength = try readLength(bytes, major: 3)
                    guard bytes.count - offset >= keyLength else {
                        throw DAGCBORError.invalidLength
                    }
                    let textStart = offset
                    let textEnd = offset + keyLength
                    offset = textEnd

                    var isASCII = true
                    for i in textStart ..< textEnd {
                        if bytes[i] >= 0x80 {
                            isASCII = false
                            break
                        }
                    }
                    if !isASCII, !Self.isValidUTF8(bytes, start: textStart, end: textEnd) {
                        throw DAGCBORError.decodingFailed("Invalid UTF-8 string")
                    }

                    if prevRawStart >= 0 {
                        let prevLen = prevRawEnd - prevRawStart
                        let curLen = textEnd - rawKeyStart
                        let isCanonical: Bool
                        if prevLen == curLen {
                            isCanonical = Self.spanPrecedes(bytes, lhsStart: prevRawStart, rhsStart: rawKeyStart, count: prevLen)
                        } else {
                            isCanonical = prevLen < curLen
                        }
                        guard isCanonical else {
                            throw DAGCBORError.decodingFailed("Map keys are not strictly increasing or canonical")
                        }
                    }
                    prevRawStart = rawKeyStart
                    prevRawEnd = textEnd

                    if !sawNonASCIIKey {
                        if !isASCII {
                            sawNonASCIIKey = true
                            keyStrings.reserveCapacity(count)
                            // Retroactively collect prior ASCII keys from `mapBodyStart` without allocating on the 99.99% ASCII fast path.
                            var replay = PreflightScanner(offset: mapBodyStart, limits: limits)
                            for _ in 0 ..< entryIndex {
                                let kLen = try replay.readLength(bytes, major: 3)
                                let kStart = replay.offset
                                let kEnd = kStart + kLen
                                replay.offset = kEnd
                                let kStr = bytes.extracting(kStart ..< kEnd).withUnsafeBytes {
                                    String(decoding: $0, as: UTF8.self)
                                }
                                _ = keyStrings.insert(kStr)
                                try replay.skipValidatedItem(bytes)
                            }
                            let curStr = bytes.extracting(textStart ..< textEnd).withUnsafeBytes {
                                String(decoding: $0, as: UTF8.self)
                            }
                            guard keyStrings.insert(curStr).inserted else {
                                throw DAGCBORError.decodingFailed("Map keys are canonically equivalent Unicode strings")
                            }
                        }
                    } else {
                        let curStr = bytes.extracting(textStart ..< textEnd).withUnsafeBytes {
                            String(decoding: $0, as: UTF8.self)
                        }
                        guard keyStrings.insert(curStr).inserted else {
                            throw DAGCBORError.decodingFailed("Map keys are canonically equivalent Unicode strings")
                        }
                    }

                    // Scan value
                    try scanItem(bytes, depth: depth + 1)
                }
            case 6: // tag
                let tag = try readArgument(bytes, major: 6)
                guard tag == 42 else {
                    throw DAGCBORError.unsupportedType("Unsupported CBOR tag \(tag)")
                }
                // Tag 42 payload must be byte string starting with 0x00
                guard offset < bytes.count, (bytes[offset] >> 5) == 2 else {
                    throw DAGCBORError.invalidCIDEncoding("Tag 42 must contain byte string")
                }
                let length = try readLength(bytes, major: 2)
                guard bytes.count - offset >= length else {
                    throw DAGCBORError.invalidLength
                }
                guard length > 1, bytes[offset] == 0x00 else {
                    throw DAGCBORError.invalidCIDEncoding("Tag 42 payload must start with 0x00")
                }
                offset += length
            case 7: // simple/float/null/bool
                let info = bytes[offset] & 0x1F
                offset += 1
                switch info {
                case 20, 21, 22: // false, true, null
                    break
                default:
                    throw DAGCBORError.floatingPointNotAllowed
                }
            default:
                throw DAGCBORError.unsupportedType("Unsupported major type \(major)")
            }
        }

        private mutating func skipValidatedItem(_ bytes: Span<UInt8>) throws {
            let major = bytes[offset] >> 5
            switch major {
            case 0, 1:
                _ = try readArgument(bytes, major: major)
            case 2, 3:
                let length = try readLength(bytes, major: major)
                offset += length
            case 4:
                let count = try readLength(bytes, major: 4)
                for _ in 0 ..< count {
                    try skipValidatedItem(bytes)
                }
            case 5:
                let count = try readLength(bytes, major: 5)
                for _ in 0 ..< count {
                    try skipValidatedItem(bytes)
                    try skipValidatedItem(bytes)
                }
            case 6:
                _ = try readArgument(bytes, major: 6)
                let length = try readLength(bytes, major: 2)
                offset += length
            case 7:
                offset += 1
            default:
                break
            }
        }

        @inline(__always)
        private static func spanPrecedes(_ bytes: Span<UInt8>, lhsStart: Int, rhsStart: Int, count: Int) -> Bool {
            for i in 0 ..< count {
                let a = bytes[lhsStart &+ i]
                let b = bytes[rhsStart &+ i]
                if a != b { return a < b }
            }
            return false
        }

        private static func isValidUTF8(_ bytes: Span<UInt8>, start: Int, end: Int) -> Bool {
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return start == end }
                var i = start
                // SIMD16 fast-skip for pure-ASCII runs (4 NEON instructions, 0 calls).
                while i &+ 16 <= end {
                    let v = base.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
                    let m = unsafeBitCast(v, to: SIMD2<UInt64>.self)
                    if ((m[0] | m[1]) & 0x8080_8080_8080_8080) == 0 {
                        i &+= 16
                        continue
                    }
                    break
                }
                while i < end {
                    let b0 = bytes[i]
                    if b0 < 0x80 {
                        i &+= 1
                        while i &+ 16 <= end {
                            let v = base.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
                            let m = unsafeBitCast(v, to: SIMD2<UInt64>.self)
                            if ((m[0] | m[1]) & 0x8080_8080_8080_8080) == 0 {
                                i &+= 16
                                continue
                            }
                            break
                        }
                    } else if b0 >= 0xC2 && b0 <= 0xDF {
                        guard i + 1 < end, (bytes[i + 1] & 0xC0) == 0x80 else { return false }
                        i &+= 2
                    } else if b0 >= 0xE0 && b0 <= 0xEF {
                        guard i + 2 < end else { return false }
                        let b1 = bytes[i + 1]
                        let b2 = bytes[i + 2]
                        guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return false }
                        if b0 == 0xE0 && b1 < 0xA0 { return false }
                        if b0 == 0xED && b1 >= 0xA0 { return false }
                        i &+= 3
                    } else if b0 >= 0xF0 && b0 <= 0xF4 {
                        guard i + 3 < end else { return false }
                        let b1 = bytes[i + 1]
                        let b2 = bytes[i + 2]
                        let b3 = bytes[i + 3]
                        guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return false }
                        if b0 == 0xF0 && b1 < 0x90 { return false }
                        if b0 == 0xF4 && b1 >= 0x90 { return false }
                        i &+= 4
                    } else {
                        return false
                    }
                }
                return true
            }
        }

        private mutating func readArgument(_ bytes: Span<UInt8>, major: UInt8) throws -> UInt64 {
            guard offset < bytes.count else { throw DAGCBORError.decodingFailed("Unexpected EOF") }
            let info = bytes[offset] & 0x1F
            guard (bytes[offset] >> 5) == major else {
                throw DAGCBORError.decodingFailed("Unexpected major type")
            }
            offset += 1
            switch info {
            case 0 ..< 24:
                return UInt64(info)
            case 24:
                guard offset < bytes.count else { throw DAGCBORError.decodingFailed("Unexpected EOF") }
                let val = bytes[offset]
                guard val >= 24 else { throw DAGCBORError.decodingFailed("Non-canonical integer") }
                offset += 1
                return UInt64(val)
            case 25:
                guard bytes.count - offset >= 2 else { throw DAGCBORError.decodingFailed("Unexpected EOF") }
                let val = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
                guard val > UInt16(UInt8.max) else { throw DAGCBORError.decodingFailed("Non-canonical integer") }
                offset += 2
                return UInt64(val)
            case 26:
                guard bytes.count - offset >= 4 else { throw DAGCBORError.decodingFailed("Unexpected EOF") }
                var val: UInt32 = 0
                for i in 0 ..< 4 {
                    val = (val << 8) | UInt32(bytes[offset + i])
                }
                guard val > UInt32(UInt16.max) else { throw DAGCBORError.decodingFailed("Non-canonical integer") }
                offset += 4
                return UInt64(val)
            case 27:
                guard bytes.count - offset >= 8 else { throw DAGCBORError.decodingFailed("Unexpected EOF") }
                var val: UInt64 = 0
                for i in 0 ..< 8 {
                    val = (val << 8) | UInt64(bytes[offset + i])
                }
                guard val > UInt64(UInt32.max) else { throw DAGCBORError.decodingFailed("Non-canonical integer") }
                offset += 8
                return val
            default:
                throw DAGCBORError.decodingFailed("Invalid CBOR argument info \(info)")
            }
        }

        private mutating func readLength(_ bytes: Span<UInt8>, major: UInt8) throws -> Int {
            let arg = try readArgument(bytes, major: major)
            guard arg <= UInt64(Int.max) else {
                throw DAGCBORError.invalidLength
            }
            return Int(arg)
        }
    }

    // MARK: - Generic Any Decoding (No SwiftCBOR)

    /// Decodes a canonical DAG-CBOR item directly from `bytes` into Cocoa/Swift dynamic values
    /// (`[String: Any]`, `[Any]`, `String`, `Data`, `UInt64`, `Int64`, `Bool`, `NSNull`, `CID`),
    /// enforcing `limits` and canonical DAG-CBOR rules in a single pass on OS 26+.
    public static func decodeAny(
        _ bytes: RawSpan,
        limits: PreflightLimits = .standard,
        allowTrailingBytes: Bool = false
    ) throws -> Any {
        guard !bytes.isEmpty else {
            throw DAGCBORError.decodingFailed("Cannot decode empty data")
        }
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           limits.maximumDepth >= 0, limits.maximumContainerElements >= 0
        {
            var opts = NewCBORDecoder.Options.dagCBOR
            opts.maximumRecursionDepth = limits.maximumDepth
            opts.maximumNodeCount = limits.maximumNodes
            opts.maximumContainerElements = limits.maximumContainerElements
            opts.allowTrailingBytes = allowTrailingBytes
            do {
                return try NewCBORDecoder(options: opts).decode(_DAGCBORAnyBox.self, from: bytes).value
            } catch {
                let reason = _petrelBridgeCBORDecodingError(error)
                guard reason == .nodeLimitExceeded || reason == .depthLimitExceeded else { throw reason }
            }
        }

        try _validateWithPetrelLimits(bytes, limits: limits, allowTrailingBytes: allowTrailingBytes)
        return try bytes.withUnsafeBytes { rawBuf in
            let span = Span<UInt8>(_unsafeElements: rawBuf.bindMemory(to: UInt8.self))
            var reader = _ValidatedSpanAnyReader()
            return try reader.readItem(span)
        }
    }

    /// Convenience `Data` overload for `decodeAny(_:limits:allowTrailingBytes:)`.
    public static func decodeAny(
        _ data: borrowing Data,
        limits: PreflightLimits = .standard,
        allowTrailingBytes: Bool = false
    ) throws -> Any {
        try decodeAny(data.bytes, limits: limits, allowTrailingBytes: allowTrailingBytes)
    }

    private struct _ValidatedSpanAnyReader: ~Copyable, ~Sendable {
        var offset = 0

        mutating func readArgument(_ bytes: Span<UInt8>) throws -> UInt64 {
            let info = bytes[offset] & 0x1F
            offset += 1
            switch info {
            case 0 ..< 24:
                return UInt64(info)
            case 24:
                let v = UInt64(bytes[offset])
                offset += 1
                return v
            case 25:
                let v = (UInt64(bytes[offset]) << 8) | UInt64(bytes[offset + 1])
                offset += 2
                return v
            case 26:
                let v = (UInt64(bytes[offset]) << 24)
                    | (UInt64(bytes[offset + 1]) << 16)
                    | (UInt64(bytes[offset + 2]) << 8)
                    | UInt64(bytes[offset + 3])
                offset += 4
                return v
            case 27:
                var v: UInt64 = 0
                for i in 0 ..< 8 {
                    v = (v << 8) | UInt64(bytes[offset + i])
                }
                offset += 8
                return v
            default:
                throw DAGCBORError.decodingFailed("Invalid CBOR argument info \(info)")
            }
        }

        mutating func readItem(_ bytes: Span<UInt8>) throws -> Any {
            let major = bytes[offset] >> 5
            switch major {
            case 0:
                return try readArgument(bytes)
            case 1:
                let arg = try readArgument(bytes)
                guard arg <= UInt64(Int64.max) else {
                    throw DAGCBORError.decodingFailed(
                        "CBOR negative integer argument exceeds the Int64 decoding boundary"
                    )
                }
                return -Int64(arg) - 1
            case 2:
                let length = Int(try readArgument(bytes))
                let start = offset
                offset += length
                return bytes.withUnsafeBufferPointer { buf in
                    Data(bytes: buf.baseAddress!.advanced(by: start), count: length)
                }
            case 3:
                let length = Int(try readArgument(bytes))
                let start = offset
                offset += length
                return bytes.withUnsafeBufferPointer { buf in
                    let sub = UnsafeBufferPointer(start: buf.baseAddress!.advanced(by: start), count: length)
                    return String(decoding: sub, as: UTF8.self)
                }
            case 4:
                let count = Int(try readArgument(bytes))
                var result: [Any] = []
                result.reserveCapacity(min(count, 4096))
                for _ in 0 ..< count {
                    result.append(try readItem(bytes))
                }
                return result
            case 5:
                let count = Int(try readArgument(bytes))
                var result: [String: Any] = [:]
                result.reserveCapacity(min(count, 4096))
                for _ in 0 ..< count {
                    let keyLen = Int(try readArgument(bytes))
                    let keyStart = offset
                    offset += keyLen
                    let key = bytes.withUnsafeBufferPointer { buf in
                        let sub = UnsafeBufferPointer(start: buf.baseAddress!.advanced(by: keyStart), count: keyLen)
                        return String(decoding: sub, as: UTF8.self)
                    }
                    result[key] = try readItem(bytes)
                }
                return result
            case 6:
                let tag = try readArgument(bytes)
                guard tag == 42 else {
                    throw DAGCBORError.unsupportedType("Unsupported CBOR tag: \(tag)")
                }
                let length = Int(try readArgument(bytes))
                let start = offset
                offset += length
                return try bytes.withUnsafeBufferPointer { buf in
                    let ptr = buf.baseAddress!.advanced(by: start)
                    let cidSpan = RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: ptr + 1, count: length - 1))
                    return try CID(bytes: cidSpan)
                }
            case 7:
                let info = bytes[offset] & 0x1F
                offset += 1
                switch info {
                case 20: return false
                case 21: return true
                case 22: return NSNull()
                default: throw DAGCBORError.floatingPointNotAllowed
                }
            default:
                throw DAGCBORError.unsupportedType("Unsupported major type \(major)")
            }
        }
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
private struct _DAGCBORAnyBox: CBORDecodable {
    let value: Any

    static func decode<D: CBORDecoderProtocol & ~Escapable>(
        from decoder: inout D
    ) throws(CodingError.Decoding) -> _DAGCBORAnyBox {
        _DAGCBORAnyBox(value: try decoder.decodeAny(_DAGCBORAnyVisitor()))
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
private struct _DAGCBORAnyTag42Visitor: DecodingBytesVisitor {
    typealias DecodedValue = Any

    func visitBytes(_ span: RawSpan) throws(CodingError.Decoding) -> Any {
        guard span.byteCount > 1 else {
            throw CodingError.dataCorrupted(debugDescription: "Tag 42 payload must start with 0x00 and length > 1")
        }
        return try span.withUnsafeBytes { rawBuf throws(CodingError.Decoding) in
            guard rawBuf[0] == 0x00 else {
                throw CodingError.dataCorrupted(debugDescription: "Tag 42 payload must start with 0x00")
            }
            let slice = UnsafeRawBufferPointer(rebasing: rawBuf.dropFirst())
            do {
                return try CID(bytes: RawSpan(_unsafeBytes: slice))
            } catch {
                throw CodingError.dataCorrupted(debugDescription: "Invalid CID bytes in Tag 42: \(error)")
            }
        }
    }

    func visitBytes(_ array: [UInt8]) throws(CodingError.Decoding) -> Any {
        try visitBytes(array.span.bytes)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
private struct _DAGCBORAnyVisitor: CBORDecodingVisitor {
    typealias DecodedValue = Any

    func visit(_ bool: Bool) throws(CodingError.Decoding) -> Any { bool }
    func visit(_ integer: Int64) throws(CodingError.Decoding) -> Any { integer }
    func visit(_ integer: Int128) throws(CodingError.Decoding) -> Any {
        throw CodingError.dataCorrupted(debugDescription: "CBOR negative integer argument exceeds the Int64 decoding boundary")
    }
    func visit(_ integer: UInt64) throws(CodingError.Decoding) -> Any { integer }
    func visit(_ integer: UInt128) throws(CodingError.Decoding) -> Any {
        throw CodingError.dataCorrupted(debugDescription: "CBOR unsigned integer exceeds UInt64 range")
    }
    func visit(_ double: Double) throws(CodingError.Decoding) -> Any {
        throw CodingError.dataCorrupted(debugDescription: "Floating-point values are not allowed in DAG-CBOR")
    }
    func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> Any { String(copying: buffer) }
    func visitString(_ string: String) throws(CodingError.Decoding) -> Any { string }
    func visitBytes(_ span: RawSpan) throws(CodingError.Decoding) -> Any {
        span.withUnsafeBytes { Data($0) }
    }
    func visitBytes(_ array: [UInt8]) throws(CodingError.Decoding) -> Any { Data(array) }
    func visitNone() throws(CodingError.Decoding) -> Any { NSNull() }

    func visitTag(_ tag: UInt64, decoder: inout some CBORDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> Any {
        guard tag == 42 else {
            throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "Disallowed CBOR tag \(tag)")
        }
        return try decoder.decodeBytes(visitor: _DAGCBORAnyTag42Visitor())
    }

    func visit(decoder: inout some CBORArrayDecoder & ~Escapable) throws(CodingError.Decoding) -> Any {
        var result: [Any] = []
        if let hint = decoder.sizeHint {
            result.reserveCapacity(min(hint, 4096))
        }
        try decoder.decodeEachElement { elem throws(CodingError.Decoding) in
            result.append(try elem.decodeAny(_DAGCBORAnyVisitor()))
        }
        return result
    }

    func visit(decoder: inout some CBORDictionaryDecoder & ~Escapable) throws(CodingError.Decoding) -> Any {
        var result: [String: Any] = [:]
        if let hint = decoder.sizeHint {
            result.reserveCapacity(min(hint, 4096))
        }
        try decoder.decodeEachKeyAndValue { key, val throws(CodingError.Decoding) in
            result[key] = try val.decodeAny(_DAGCBORAnyVisitor())
        }
        return result
    }
}

/// Default implementation for DAGCBORDecodable using standard Decodable
/// Assumes the CBOR decodes to a structure representable as JSON first.
/// Might need customization if direct CBOR -> Struct mapping is required.
public extension DAGCBORDecodable where Self: Decodable {
    static func decodedFromDAGCBOR(_ data: Data) throws -> Self {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            if let fastType = Self.self as? any _PetrelFastDAGCBORDecodable.Type,
               let decoded = try fastType._petrelFastDecodeDAGCBOR(from: data) as? Self
            {
                return decoded
            }
            if let ncType = Self.self as? any PetrelCBORDecodable.Type {
                return try PetrelDAGCBOR._openAndDecode(ncType, from: data, as: Self.self)
            }
        }
        try DAGCBOR.decodeCBORPreflight(data)
        guard let cborItem = try? CBOR.decode([UInt8](data)) else {
            throw DAGCBORError.decodingFailed("Failed to decode CBOR data")
        }
        let intermediateValue = try DAGCBOR.decodeCBORItem(cborItem)
        let jsonData = try DAGCBORJSONBridge.jsonData(from: intermediateValue)
        return try JSONCoders.decode(Self.self, from: jsonData)
    }
}

// MARK: - ================== Default Protocol Implementations ==================

/// Default implementation of DAGCBOREncodable
public extension DAGCBOREncodable {
    func encodedDAGCBOR() throws -> Data {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            if let fast = self as? any _PetrelFastDAGCBOREncodable,
               let data = try fast._petrelFastEncodeDAGCBOR()
            {
                return data
            }
            if let nc = self as? any PetrelCBOREncodable {
                return try PetrelDAGCBOR._openEncode(nc)
            }
        }
        let value = try toCBORValue()
        return try DAGCBOR.encodeValue(value)
    }
}

// MARK: - ================== Base32 ==================

/// Character set for Base32 encoding (RFC 4648, lowercase) - ATProto uses lowercase
private let base32LowerStatic: StaticString = "abcdefghijklmnopqrstuvwxyz234567"

/// Encodes raw bytes to a Base32 string (lowercase, no padding)
public func base32Encode(_ bytes: RawSpan) -> String {
    let byteCount = bytes.byteCount
    if byteCount == 0 { return "" }
    let outLen = (byteCount * 8 + 4) / 5
    let table = base32LowerStatic.utf8Start
    return bytes.withUnsafeBytes { rawBuf in
        let span = Span<UInt8>(_unsafeElements: rawBuf.bindMemory(to: UInt8.self))
        return String(unsafeUninitializedCapacity: outLen) { out in
            var outIdx = 0
            var bits = 0
            var value: UInt32 = 0
            for i in 0 ..< byteCount {
                value = (value << 8) | UInt32(span[i])
                bits += 8
                while bits >= 5 {
                    bits -= 5
                    out[outIdx] = table[Int((value >> bits) & 0x1F)]
                    outIdx += 1
                }
            }
            if bits > 0 {
                out[outIdx] = table[Int((value << (5 - bits)) & 0x1F)]
                outIdx += 1
            }
            return outIdx
        }
    }
}

/// Encodes data to a Base32 string (lowercase, no padding)
public func base32Encode(_ data: borrowing Data) -> String {
    base32Encode(data.bytes)
}

/// Decodes a Base32 string (lowercase or uppercase, no padding) to data
public func base32Decode(_ string: borrowing String) -> Data? {
    let utf8Count = string.utf8.count
    guard utf8Count > 0, utf8Count <= 200 else {
        return nil
    }
    func decodeSpan(_ span: Span<UInt8>) -> Data? {
        withTemporaryAllocation(of: UInt8.self, capacity: (span.count * 5) / 8 + 1) { (out: inout OutputSpan<UInt8>) -> Data? in
            var bits = 0
            var value: UInt32 = 0
            for i in 0 ..< span.count {
                let charCode = span[i]
                let charValue: UInt8
                if charCode >= 0x61, charCode <= 0x7A {
                    charValue = charCode &- 0x61
                } else if charCode >= 0x32, charCode <= 0x37 {
                    charValue = charCode &- 0x32 &+ 26
                } else if charCode >= 0x41, charCode <= 0x5A {
                    charValue = charCode &- 0x41
                } else {
                    return nil
                }
                value = (value << 5) | UInt32(charValue)
                bits += 5
                if bits >= 8 {
                    bits -= 8
                    out.append(UInt8((value >> bits) & 0xFF))
                }
            }
            return out.span.withUnsafeBytes { Data($0) }
        }
    }
    if let decoded = string.utf8.withContiguousStorageIfAvailable({ decodeSpan($0.span) }) {
        return decoded
    }
    var owned = copy string
    return owned.withUTF8 { decodeSpan($0.span) }
}

// MARK: - ================== Helpers & Extensions ==================

extension CBOR {
    /// Helper to create CBOR Int/NegativeInt from Swift Int
    static func fromInt(_ value: Int) -> CBOR {
        if value < 0 {
            // Formula from RFC 8949 Section 3.3.1: -1 - value
            return .negativeInt(UInt64(~Int64(value))) // Use bitwise NOT for correct negative mapping
        } else {
            return .unsignedInt(UInt64(value))
        }
    }

    /// Helper to create CBOR Int/NegativeInt from Swift Int64
    static func fromInt64(_ value: Int64) -> CBOR {
        if value < 0 {
            return .negativeInt(UInt64(~value))
        } else {
            return .unsignedInt(UInt64(value))
        }
    }
}

public extension Data {
    /// Dumps data as a formatted hex string for debugging
    func hexDump() -> String {
        let hexChars = Array("0123456789abcdef")
        var result = ""
        result += "Hex dump (\(count) bytes):\n"
        for offset in stride(from: 0, to: count, by: 16) {
            result += String(format: "%08x: ", offset)
            var hexSegment = ""
            var asciiSegment = ""
            for byteIndex in 0 ..< 16 {
                if offset + byteIndex < count {
                    let byte = self[offset + byteIndex]
                    hexSegment += String(hexChars[Int(byte >> 4)]) + String(hexChars[Int(byte & 0x0F)]) + " "
                    if byteIndex == 7 { hexSegment += " " } // Add extra space in middle
                    asciiSegment += (0x20 ... 0x7E).contains(byte) ? String(UnicodeScalar(byte)) : "."
                } else {
                    hexSegment += "   "
                    if byteIndex == 7 { hexSegment += " " }
                    asciiSegment += " "
                }
            }
            result += "\(hexSegment) |\(asciiSegment)|\n"
        }
        return result
    }
}
