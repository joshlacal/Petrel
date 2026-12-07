// CARReader.swift
// Petrel
//
// Reads CAR v1 (Content Addressable aRchive) files.
// Spec: https://ipld.io/specs/transport/car/carv1/

import Crypto
import Foundation
import PetrelCrypto
import SwiftCBOR

// MARK: - CARReaderError

public enum CARReaderError: LocalizedError, Equatable {
    case invalidHeader(String)
    case invalidVarint
    case unexpectedEOF
    case invalidCID(String)
    case blockNotFound(String)
    case decodingFailed(String)
    case blockCIDMismatch(String)
    case duplicateBlockConflict(String)
    public var errorDescription: String? {
        switch self {
        case let .invalidHeader(msg): return "Invalid CAR header: \(msg)"
        case .invalidVarint: return "Invalid varint encoding"
        case .unexpectedEOF: return "Unexpected end of data"
        case let .invalidCID(msg): return "Invalid CID: \(msg)"
        case let .blockNotFound(key): return "Block not found for key: \(key)"
        case let .decodingFailed(msg): return "Decoding failed: \(msg)"
        case let .blockCIDMismatch(msg): return "Block CID mismatch: \(msg)"
        case let .duplicateBlockConflict(msg): return "Duplicate block conflict: \(msg)"
        }
    }
}

// MARK: - CARReader

public class CARReader {
    // MARK: - Types

    public struct BlockLocation {
        public let dataOffset: Int
        public let dataLength: Int
    }

    // MARK: - Properties

    private let data: Data
    private var offset: Int = 0

    /// Raw byte-keyed index mapping raw CID bytes → block location in the data
    public let rawBlockIndex: [Data: BlockLocation]

    /// Maps CID hex string → block location in the data (public compatibility view)
    public var blockIndex: [String: BlockLocation] {
        Dictionary(uniqueKeysWithValues: rawBlockIndex.map { (key, value) in
            (key.hexEncodedString(), value)
        })
    }

    /// CID roots from the CAR header
    public let roots: [CID]

    /// Decode limits applied by `decodeBlock(for:)`. The default is
    /// `DAGCBOR.PreflightLimits.repositoryBlock`, sized so that any block
    /// the protocol allows (records are capped near 1 MB) decodes.
    public var blockDecodeLimits: DAGCBOR.PreflightLimits = .repositoryBlock

    // MARK: - Init

    public init(data: Data) throws {
        self.data = data
        var cursor = 0
        self.roots = try Self.parseHeader(from: data, offset: &cursor)
        self.rawBlockIndex = try Self.indexBlocks(from: data, offset: &cursor)
        self.offset = cursor
    }

    public convenience init(fileURL: URL) throws {
        let data = try Data(contentsOf: fileURL, options: .alwaysMapped)
        try self.init(data: data)
    }

    // MARK: - Varint

    private static func readVarint(from bytes: Span<UInt8>, offset: inout Int) throws -> Int {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var bytesRead = 0

        while offset < bytes.count {
            let byte = bytes[offset]
            offset += 1
            bytesRead += 1

            // Reject oversized varint encodings (max 9 bytes for 64-bit varint)
            guard bytesRead <= 9 else {
                throw CARReaderError.invalidVarint
            }

            let valueBits = UInt64(byte & 0x7F)
            if shift >= 64 || (shift == 63 && valueBits > 1) {
                throw CARReaderError.invalidVarint
            }

            result |= valueBits << shift

            if byte & 0x80 == 0 {
                // Reject non-canonical zero padding in multi-byte varints (e.g. 0x80 0x00, 0x81 0x00)
                if bytesRead > 1 && byte == 0x00 {
                    throw CARReaderError.invalidVarint
                }
                guard result <= UInt64(Int.max) else {
                    throw CARReaderError.invalidVarint
                }
                return Int(result)
            }

            shift += 7
        }

        throw CARReaderError.unexpectedEOF
    }

    /// Reads an unsigned LEB128 varint from the current offset.
    @discardableResult
    public func readVarint() throws -> Int {
        try data.bytes.withUnsafeBytes { raw in
            let span = Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self))
            return try Self.readVarint(from: span, offset: &offset)
        }
    }

    // MARK: - Header

    private static func parseHeader(from data: Data, offset: inout Int) throws -> [CID] {
        let headerLength = try data.bytes.withUnsafeBytes { raw in
            let span = Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self))
            return try Self.readVarint(from: span, offset: &offset)
        }

        guard data.count - offset >= headerLength else {
            throw CARReaderError.unexpectedEOF
        }
        let headerStart = offset
        offset += headerLength

        let headerSpan = data.bytes.extracting(headerStart ..< (headerStart + headerLength))
        do {
            try DAGCBOR.decodeCBORPreflight(headerSpan)
        } catch {
            throw CARReaderError.invalidHeader("CBOR preflight failed for header: \(error.localizedDescription)")
        }

        let headerBytes = headerSpan.withUnsafeBytes { Array($0) }
        guard let cbor = try? CBOR.decode(headerBytes) else {
            throw CARReaderError.invalidHeader("Failed to decode CBOR header")
        }

        guard case let .map(map) = cbor else {
            throw CARReaderError.invalidHeader("Header is not a CBOR map")
        }

        // CARv1 requires both header fields: `version` (1) and a non-empty
        // `roots` array of CID links. A header missing either, or carrying a
        // root that is not a tag-42 link, is malformed; it is never read as an
        // archive with no roots.
        guard let versionCBOR = map[.utf8String("version")] else {
            throw CARReaderError.invalidHeader("Missing version field")
        }
        switch versionCBOR {
        case let .unsignedInt(v):
            guard v == 1 else {
                throw CARReaderError.invalidHeader("Unsupported CAR version: \(v)")
            }
        default:
            throw CARReaderError.invalidHeader("Invalid version field type")
        }

        guard let rootsCBOR = map[.utf8String("roots")] else {
            throw CARReaderError.invalidHeader("Missing roots field")
        }
        guard case let .array(rootArray) = rootsCBOR else {
            throw CARReaderError.invalidHeader("Roots is not an array")
        }
        guard !rootArray.isEmpty else {
            throw CARReaderError.invalidHeader("Roots array is empty")
        }
        var parsedRoots: [CID] = []
        parsedRoots.reserveCapacity(rootArray.count)
        for rootItem in rootArray {
            guard case let .tagged(tag, value) = rootItem, tag.rawValue == 42,
                  case let .byteString(bytes) = value, bytes.count > 1, bytes[0] == 0x00 else {
                throw CARReaderError.invalidHeader("Root is not a CID link")
            }
            do {
                let cid = try bytes.withUnsafeBytes { raw in
                    try CID(bytes: RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: raw.dropFirst())))
                }
                parsedRoots.append(cid)
            } catch {
                throw CARReaderError.invalidHeader("Root is not a parseable CID")
            }
        }
        return parsedRoots
    }

    // MARK: - Block Indexing

    /// Indexes every block in the CAR body directly over a zero-copy `Span<UInt8>`.
    private static func indexBlocks(from data: Data, offset: inout Int) throws -> [Data: BlockLocation] {
        var index: [Data: BlockLocation] = [:]
        try data.bytes.withUnsafeBytes { raw in
            let bytes = Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self))
            let totalBytes = bytes.count
            while offset < totalBytes {
                let totalLength = try Self.readVarint(from: bytes, offset: &offset)

                guard totalLength > 0 else {
                    throw CARReaderError.invalidVarint
                }
                guard totalBytes - offset >= totalLength else {
                    throw CARReaderError.unexpectedEOF
                }

                let blockDataStart = offset
                let blockEnd = blockDataStart + totalLength

                guard offset < blockEnd else { throw CARReaderError.unexpectedEOF }
                let version = bytes[offset]
                offset += 1

                let codec: CIDCodec
                let algoByte: UInt8
                let hashLen: UInt8
                let digestStart: Int
                let digestLen: Int

                if version == 0x12 {
                    // CIDv0 (starts with sha2-256 multihash directly)
                    guard offset < blockEnd else { throw CARReaderError.unexpectedEOF }
                    hashLen = bytes[offset]
                    offset += 1
                    digestLen = Int(hashLen)
                    guard digestLen == 32, blockEnd - offset >= digestLen else { throw CARReaderError.unexpectedEOF }
                    codec = .dagPB
                    algoByte = 0x12
                    digestStart = offset
                    offset += digestLen
                } else if version == 0x01 {
                    // CIDv1
                    guard offset < blockEnd else { throw CARReaderError.unexpectedEOF }
                    let codecByte = bytes[offset]
                    offset += 1
                    guard let parsedCodec = CIDCodec(rawValue: codecByte) else {
                        throw CARReaderError.invalidCID("Unsupported codec \(codecByte)")
                    }
                    codec = parsedCodec

                    guard offset < blockEnd else { throw CARReaderError.unexpectedEOF }
                    algoByte = bytes[offset]
                    offset += 1

                    guard offset < blockEnd else { throw CARReaderError.unexpectedEOF }
                    hashLen = bytes[offset]
                    offset += 1

                    digestLen = Int(hashLen)
                    guard digestLen > 0, digestLen <= 64, blockEnd - offset >= digestLen else { throw CARReaderError.unexpectedEOF }
                    digestStart = offset
                    offset += digestLen
                } else {
                    throw CARReaderError.invalidCID("Unsupported CID version \(version)")
                }

                // Fail closed for all non-sha2-256 algorithms before hashing.
                guard algoByte == Multihash.sha256Code, hashLen == Multihash.sha256Length else {
                    throw CARReaderError.invalidCID(
                        "Unsupported or unverifiable multihash algorithm 0x\(String(format: "%02X", algoByte))"
                    )
                }

                let dataOffset = offset
                let dataLength = totalLength - (offset - blockDataStart)
                let bodySpan = bytes.extracting(dataOffset ..< (dataOffset + dataLength))
                let expectedDigestSpan = bytes.extracting(digestStart ..< (digestStart + digestLen))

                let computedDigest = bodySpan.withUnsafeBytes { SHA256.hash(data: $0) }
                let digestMatches = computedDigest.withUnsafeBytes { computedPtr in
                    expectedDigestSpan.withUnsafeBytes { expectedPtr in
                        guard let a = computedPtr.baseAddress, let b = expectedPtr.baseAddress else {
                            return false
                        }
                        return computedPtr.count == expectedPtr.count && memcmp(a, b, computedPtr.count) == 0
                    }
                }
                guard digestMatches else {
                    let digestData = expectedDigestSpan.withUnsafeBytes { Data($0) }
                    let cid = CID(codec: codec, multihash: Multihash(algorithm: algoByte, length: hashLen, digest: digestData))
                    throw CARReaderError.blockCIDMismatch(
                        "Claimed CID \(cid.string) does not match body digest"
                    )
                }

                let cidData: Data
                if version == 0x01 {
                    cidData = bytes.extracting(blockDataStart ..< dataOffset).withUnsafeBytes { Data($0) }
                } else {
                    let digestData = expectedDigestSpan.withUnsafeBytes { Data($0) }
                    cidData = CID(codec: codec, multihash: Multihash(algorithm: algoByte, length: hashLen, digest: digestData)).bytes
                }

                if let existing = index[cidData] {
                    let existingMatches = existing.dataLength == dataLength &&
                        bytes.extracting(existing.dataOffset ..< (existing.dataOffset + existing.dataLength)).withUnsafeBytes { a in
                            bodySpan.withUnsafeBytes { b in
                                guard let pa = a.baseAddress, let pb = b.baseAddress else { return a.count == 0 && b.count == 0 }
                                return memcmp(pa, pb, a.count) == 0
                            }
                        }
                    guard existingMatches else {
                        let digestData = expectedDigestSpan.withUnsafeBytes { Data($0) }
                        let cid = CID(codec: codec, multihash: Multihash(algorithm: algoByte, length: hashLen, digest: digestData))
                        throw CARReaderError.duplicateBlockConflict(
                            "Conflicting duplicate block for CID \(cid.string)"
                        )
                    }
                } else {
                    index[cidData] = BlockLocation(dataOffset: dataOffset, dataLength: dataLength)
                }

                offset = blockEnd
            }
        }
        return index
    }

    // MARK: - Block Access

    /// Retrieves and decodes the CBOR block for a given CID bytes key.
    public func decodeBlock(for cidBytes: Data) throws -> Any? {
        try decodeBlock(for: cidBytes, limits: blockDecodeLimits)
    }

    /// Retrieves and decodes a block under explicit decode limits.
    ///
    /// - Parameters:
    ///   - cidBytes: The binary CID of the block.
    ///   - limits: Depth, node-count and container bounds for this block.
    public func decodeBlock(for cidBytes: Data, limits: DAGCBOR.PreflightLimits) throws -> Any? {
        guard let location = rawBlockIndex[cidBytes] else {
            throw CARReaderError.blockNotFound(cidBytes.hexEncodedString())
        }

        let blockSpan = data.bytes.extracting(location.dataOffset ..< (location.dataOffset + location.dataLength))

        do {
            try DAGCBOR.decodeCBORPreflight(blockSpan, limits: limits)
        } catch {
            throw CARReaderError.decodingFailed("CBOR preflight failed for block \(cidBytes.hexEncodedString()): \(error.localizedDescription)")
        }

        let blockBytes = blockSpan.withUnsafeBytes { Array($0) }
        guard let cbor = try? CBOR.decode(blockBytes) else {
            throw CARReaderError.decodingFailed("Failed to decode CBOR for block \(cidBytes.hexEncodedString())")
        }

        return try DAGCBOR.decodeCBORItem(cbor)
    }

    /// Retrieves and decodes the CBOR block for a given CID.
    public func decodeBlock(for cid: CID) throws -> Any? {
        try decodeBlock(for: cid.bytes)
    }

    /// Retrieves and decodes the CBOR block for a given CID hex string key (compatibility entry point).
    public func decodeBlock(for key: String) throws -> Any? {
        if let hexData = Data(hexString: key) {
            return try decodeBlock(for: hexData)
        }
        throw CARReaderError.blockNotFound(key)
    }

    /// Zero-copy borrowed access to the raw bytes of an indexed block.
    public func withBlockBytes<R>(for cidBytes: Data, _ body: (RawSpan) throws -> R) throws -> R {
        guard let location = rawBlockIndex[cidBytes] else {
            throw CARReaderError.blockNotFound(cidBytes.hexEncodedString())
        }
        return try body(data.bytes.extracting(location.dataOffset ..< (location.dataOffset + location.dataLength)))
    }

    /// Zero-copy borrowed access to the raw bytes of an indexed block by CID.
    public func withBlockBytes<R>(for cid: borrowing CID, _ body: (RawSpan) throws -> R) throws -> R {
        try withBlockBytes(for: cid.bytes, body)
    }

    /// Returns raw block data for a given CID bytes key.
    public func rawBlockData(for cidBytes: Data) throws -> Data {
        guard let location = rawBlockIndex[cidBytes] else {
            throw CARReaderError.blockNotFound(cidBytes.hexEncodedString())
        }
        return Data(data[location.dataOffset ..< (location.dataOffset + location.dataLength)])
    }

    /// Returns raw block data for a given CID.
    public func rawBlockData(for cid: CID) throws -> Data {
        try rawBlockData(for: cid.bytes)
    }

    /// Returns raw block data for a given CID hex string key (compatibility entry point).
    public func rawBlockData(for key: String) throws -> Data {
        if let hexData = Data(hexString: key), let location = rawBlockIndex[hexData] {
            return Data(data[location.dataOffset ..< (location.dataOffset + location.dataLength)])
        }
        throw CARReaderError.blockNotFound(key)
    }

    /// Returns the CID hex string for a CID struct by encoding its bytes into a single preallocated buffer.
    public static func cidHex(from cid: CID) -> String {
        cid.bytes.hexEncodedString()
    }
}

// MARK: - Fast Hex Helpers

extension Data {
    func hexEncodedString() -> String {
        Hex.encode(bytes)
    }

    init?(hexString: String) {
        guard let decoded = Hex.decode(hexString) else { return nil }
        self = decoded
    }
}
