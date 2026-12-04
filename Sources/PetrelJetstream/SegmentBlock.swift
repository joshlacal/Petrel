import Crypto
import Foundation
import Petrel
import PetrelCore
import PetrelFirehose
import SwiftCBOR

/// One decoded columnar row from a Jetstream v2 segment block.
struct SegmentEvent: Sendable {
    private static let maxEventPayloadBytes = 2 * 1024 * 1024
    private static let eventPayloadPreflightLimits = DAGCBOR.PreflightLimits(
        maximumDepth: 64,
        maximumNodes: 262_144,
        maximumContainerElements: 65536
    )

    let seq: Int64
    let witnessedAtUS: Int64
    let indexedAtUS: Int64
    /// Kind value 1...7 (1=Create, 2=Update, 3=Delete, 4=Identity, 5=Account, 6=Sync, 7=CreateResync).
    let kind: UInt8
    let collection: String
    let did: String
    let rkey: String
    let rev: String
    /// Raw DAG-CBOR payload; empty when event_len == 0 (e.g. deletes).
    let payload: Data

    /// Display timestamp in unix microseconds (indexed_at if non-zero, else witnessed_at).
    var timeUS: Int64 {
        indexedAtUS != 0 ? indexedAtUS : witnessedAtUS
    }

    /// Converts this raw segment row into a high-level `JetstreamEvent`, validating
    /// DAG-CBOR depth, node count, canonical encoding, and container cardinality first.
    /// Throws `SegmentBlockError.malformedEventPayload` if non-empty CBOR fails validation.
    func toJetstreamEventDecoded() throws -> JetstreamEvent? {
        switch kind {
        case 1, 7:
            let recordJSON = try decodePayloadJSONStrict(payload)
            return .commit(
                JetstreamCommitEvent(
                    seq: seq,
                    did: did,
                    timeUS: timeUS,
                    rev: rev,
                    operation: .create,
                    collection: collection,
                    rkey: rkey,
                    cid: nil,
                    recordJSON: recordJSON
                )
            )
        case 2:
            let recordJSON = try decodePayloadJSONStrict(payload)
            return .commit(
                JetstreamCommitEvent(
                    seq: seq,
                    did: did,
                    timeUS: timeUS,
                    rev: rev,
                    operation: .update,
                    collection: collection,
                    rkey: rkey,
                    cid: nil,
                    recordJSON: recordJSON
                )
            )
        case 3:
            guard payload.isEmpty else {
                throw SegmentBlockError.malformedEventPayload(seq: seq, "delete commit row must have empty payload")
            }
            return .commit(
                JetstreamCommitEvent(
                    seq: seq,
                    did: did,
                    timeUS: timeUS,
                    rev: rev,
                    operation: .delete,
                    collection: collection,
                    rkey: rkey,
                    cid: nil,
                    recordJSON: nil
                )
            )
        case 4:
            let identity = try decodePayloadDetailStrict(ComAtprotoSyncSubscribeRepos.Identity.self, from: payload)
            return .identity(
                JetstreamIdentityEvent(
                    seq: seq,
                    did: did,
                    timeUS: timeUS,
                    identity: identity
                )
            )
        case 5:
            let account = try decodePayloadDetailStrict(ComAtprotoSyncSubscribeRepos.Account.self, from: payload)
            return .account(
                JetstreamAccountEvent(
                    seq: seq,
                    did: did,
                    timeUS: timeUS,
                    account: account
                )
            )
        case 6:
            let sync = try decodePayloadDetailStrict(ComAtprotoSyncSubscribeRepos.Sync.self, from: payload)
            return .sync(
                JetstreamSyncEvent(
                    seq: seq,
                    did: did,
                    timeUS: timeUS,
                    sync: sync
                )
            )
        default:
            return nil
        }
    }

    /// Convenience wrapper returning `nil` for unknown kinds or malformed payloads.
    func toJetstreamEvent() -> JetstreamEvent? {
        try? toJetstreamEventDecoded()
    }

    private func decodePayloadJSONStrict(_ data: Data) throws -> Data? {
        guard !data.isEmpty else { return nil }
        guard data.count <= Self.maxEventPayloadBytes else {
            throw SegmentBlockError.malformedEventPayload(
                seq: seq,
                "event payload size \(data.count) exceeds \(Self.maxEventPayloadBytes) bytes"
            )
        }
        do {
            try DAGCBOR.decodeCBORPreflight(data, limits: Self.eventPayloadPreflightLimits)
        } catch {
            throw SegmentBlockError.malformedEventPayload(
                seq: seq,
                "DAG-CBOR preflight failed: \(error)"
            )
        }
        guard let cborItem = try? CBOR.decode([UInt8](data)) else {
            throw SegmentBlockError.malformedEventPayload(seq: seq, "CBOR decode failed")
        }
        let intermediateValue: Any
        do {
            intermediateValue = try DAGCBOR.decodeCBORItem(cborItem)
        } catch {
            throw SegmentBlockError.malformedEventPayload(seq: seq, "DAG-CBOR item decode failed: \(error)")
        }
        do {
            return try DAGCBORJSONBridge.jsonData(from: intermediateValue)
        } catch {
            throw SegmentBlockError.malformedEventPayload(seq: seq, "DAG-CBOR JSON bridge failed: \(error)")
        }
    }

    private func decodePayloadDetailStrict<T: Decodable>(_ type: T.Type, from data: Data) throws -> T? {
        guard let jsonData = try decodePayloadJSONStrict(data) else { return nil }
        return try? JSONCoders.decode(type, from: jsonData)
    }
}

enum SegmentBlockError: Error, Sendable, Equatable {
    case truncated
    case invalidHeader(String)
    case notSealed
    case unsupportedVersion(UInt16)
    case badMagic
    case checksumMismatch(expected: String, actual: String)
    case malformedEventPayload(seq: Int64, String)
}

/// Decodes columnar Jetstream v2 segment blocks.
enum SegmentBlockDecoder {
    private static let maxEventCount = 262_144

    /// Decompresses a standalone zstd frame and decodes its columnar events.
    static func decodeFrame(_ frame: Data) throws -> [SegmentEvent] {
        let uncompressed = try JetstreamZstd.decompress(
            frame,
            maxDecompressedSize: JetstreamZstd.maxSegmentBlockDecompressedBytes
        )
        return try decodeUncompressed(uncompressed)
    }

    /// Decodes uncompressed columnar block bytes.
    static func decodeUncompressed(_ data: Data) throws -> [SegmentEvent] {
        guard data.count >= 4 else {
            throw SegmentBlockError.truncated
        }

        let eventCount = Int(data.withUnsafeBytes { ptr in
            UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
        })

        guard eventCount <= maxEventCount else {
            throw SegmentBlockError.invalidHeader("event_count \(eventCount) exceeds maximum \(maxEventCount)")
        }

        if eventCount == 0 {
            guard data.count == 4 else {
                throw SegmentBlockError.invalidHeader("trailing bytes after zero-event block")
            }
            return []
        }

        let fixedColumnsSize = 34 * eventCount
        let fixedTotal = 4 + fixedColumnsSize
        guard data.count >= fixedTotal else {
            throw SegmentBlockError.truncated
        }

        let n = eventCount
        let base = 4

        return try data.withUnsafeBytes { ptr in
            let seqOffset = base
            let witnessedOffset = seqOffset + 8 * n
            let indexedOffset = witnessedOffset + 8 * n
            let kindOffset = indexedOffset + 8 * n
            let collectionLenOffset = kindOffset + 1 * n
            let didLenOffset = collectionLenOffset + 1 * n
            let rkeyLenOffset = didLenOffset + 2 * n
            let revLenOffset = rkeyLenOffset + 1 * n
            let eventLenOffset = revLenOffset + 1 * n

            // Validate kinds and compute length sums
            var totalCollectionLen = 0
            var totalDidLen = 0
            var totalRkeyLen = 0
            var totalRevLen = 0
            var totalEventLen = 0

            func checkedAdd(_ lhs: Int, _ rhs: Int) throws -> Int {
                let (sum, overflow) = lhs.addingReportingOverflow(rhs)
                if overflow {
                    throw SegmentBlockError.invalidHeader("columnar byte length overflow")
                }
                return sum
            }

            for i in 0 ..< n {
                let kind = ptr.loadUnaligned(fromByteOffset: kindOffset + i, as: UInt8.self)
                guard (1 ... 7).contains(kind) else {
                    throw SegmentBlockError.invalidHeader("invalid event kind: \(kind)")
                }

                let collLen = Int(ptr.loadUnaligned(fromByteOffset: collectionLenOffset + i, as: UInt8.self))
                let didLen = Int(UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: didLenOffset + 2 * i, as: UInt16.self)))
                let rkeyLen = Int(ptr.loadUnaligned(fromByteOffset: rkeyLenOffset + i, as: UInt8.self))
                let revLen = Int(ptr.loadUnaligned(fromByteOffset: revLenOffset + i, as: UInt8.self))
                let evLen = Int(UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: eventLenOffset + 4 * i, as: UInt32.self)))

                totalCollectionLen = try checkedAdd(totalCollectionLen, collLen)
                totalDidLen = try checkedAdd(totalDidLen, didLen)
                totalRkeyLen = try checkedAdd(totalRkeyLen, rkeyLen)
                totalRevLen = try checkedAdd(totalRevLen, revLen)
                totalEventLen = try checkedAdd(totalEventLen, evLen)
            }

            var totalVarLen = try checkedAdd(totalCollectionLen, totalDidLen)
            totalVarLen = try checkedAdd(totalVarLen, totalRkeyLen)
            totalVarLen = try checkedAdd(totalVarLen, totalRevLen)
            totalVarLen = try checkedAdd(totalVarLen, totalEventLen)
            let expectedTotal = try checkedAdd(fixedTotal, totalVarLen)

            guard data.count >= expectedTotal else {
                throw SegmentBlockError.truncated
            }
            guard data.count == expectedTotal else {
                throw SegmentBlockError.invalidHeader("trailing bytes after var region: expected \(expectedTotal), got \(data.count)")
            }

            var currentVarOffset = fixedTotal
            let collectionsBase = currentVarOffset
            currentVarOffset += totalCollectionLen
            let didsBase = currentVarOffset
            currentVarOffset += totalDidLen
            let rkeysBase = currentVarOffset
            currentVarOffset += totalRkeyLen
            let revsBase = currentVarOffset
            currentVarOffset += totalRevLen
            let payloadsBase = currentVarOffset

            var currentCollectionOffset = collectionsBase
            var currentDidOffset = didsBase
            var currentRkeyOffset = rkeysBase
            var currentRevOffset = revsBase
            var currentPayloadOffset = payloadsBase

            var events = [SegmentEvent]()
            events.reserveCapacity(n)

            for i in 0 ..< n {
                let rawSeq = ptr.loadUnaligned(fromByteOffset: seqOffset + 8 * i, as: UInt64.self)
                let seq = Int64(bitPattern: UInt64(littleEndian: rawSeq))

                let rawWitnessed = ptr.loadUnaligned(fromByteOffset: witnessedOffset + 8 * i, as: UInt64.self)
                let witnessedAtUS = Int64(bitPattern: UInt64(littleEndian: rawWitnessed))

                let rawIndexed = ptr.loadUnaligned(fromByteOffset: indexedOffset + 8 * i, as: UInt64.self)
                let indexedAtUS = Int64(bitPattern: UInt64(littleEndian: rawIndexed))

                let kind = ptr.loadUnaligned(fromByteOffset: kindOffset + i, as: UInt8.self)

                let collectionLen = Int(ptr.loadUnaligned(fromByteOffset: collectionLenOffset + i, as: UInt8.self))
                let didLen = Int(UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: didLenOffset + 2 * i, as: UInt16.self)))
                let rkeyLen = Int(ptr.loadUnaligned(fromByteOffset: rkeyLenOffset + i, as: UInt8.self))
                let revLen = Int(ptr.loadUnaligned(fromByteOffset: revLenOffset + i, as: UInt8.self))
                let eventLen = Int(UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: eventLenOffset + 4 * i, as: UInt32.self)))

                let collectionBytes = ptr.baseAddress!.advanced(by: currentCollectionOffset)
                let collection = String(decoding: UnsafeRawBufferPointer(start: collectionBytes, count: collectionLen), as: UTF8.self)
                currentCollectionOffset += collectionLen

                let didBytes = ptr.baseAddress!.advanced(by: currentDidOffset)
                let did = String(decoding: UnsafeRawBufferPointer(start: didBytes, count: didLen), as: UTF8.self)
                currentDidOffset += didLen

                let rkeyBytes = ptr.baseAddress!.advanced(by: currentRkeyOffset)
                let rkey = String(decoding: UnsafeRawBufferPointer(start: rkeyBytes, count: rkeyLen), as: UTF8.self)
                currentRkeyOffset += rkeyLen

                let revBytes = ptr.baseAddress!.advanced(by: currentRevOffset)
                let rev = String(decoding: UnsafeRawBufferPointer(start: revBytes, count: revLen), as: UTF8.self)
                currentRevOffset += revLen

                let payloadData: Data
                if eventLen > 0 {
                    let payloadBytes = ptr.baseAddress!.advanced(by: currentPayloadOffset)
                    payloadData = Data(bytes: payloadBytes, count: eventLen)
                    currentPayloadOffset += eventLen
                } else {
                    payloadData = Data()
                }

                events.append(
                    SegmentEvent(
                        seq: seq,
                        witnessedAtUS: witnessedAtUS,
                        indexedAtUS: indexedAtUS,
                        kind: kind,
                        collection: collection,
                        did: did,
                        rkey: rkey,
                        rev: rev,
                        payload: payloadData
                    )
                )
            }

            return events
        }
    }
}

/// Sequential `.jss` archive segment file reader.
final class SegmentFileReader: @unchecked Sendable {
    private static let maxBlocksPerSegment = 1_048_576

    let blockCount: Int
    private let fileHandle: FileHandle
    private let footerOffset: UInt64
    private var currentOffset: UInt64 = 256
    private var blocksRead: Int = 0
    private var isClosed: Bool = false
    private let lock = NSLock()

    init(fileURL: URL, expectedChecksum: String? = nil) throws {
        let handle = try FileHandle(forReadingFrom: fileURL)
        let fileSize: UInt64
        do {
            fileSize = try handle.seekToEnd()
            try handle.seek(toOffset: 0)
        } catch {
            try? handle.close()
            throw SegmentBlockError.truncated
        }

        guard fileSize >= 256,
              let header = try handle.read(upToCount: 256),
              header.count == 256
        else {
            try? handle.close()
            throw SegmentBlockError.truncated
        }

        guard header[0] == 0x6A, header[1] == 0x73, header[2] == 0x73, header[3] == 0x30 else {
            try? handle.close()
            throw SegmentBlockError.badMagic
        }

        let checksum = header.withUnsafeBytes { ptr in
            UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 4, as: UInt64.self))
        }
        guard checksum != 0 else {
            try? handle.close()
            throw SegmentBlockError.notSealed
        }

        let version = header.withUnsafeBytes { ptr in
            UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: 12, as: UInt16.self))
        }
        guard version == 1 else {
            try? handle.close()
            throw SegmentBlockError.unsupportedVersion(version)
        }

        let blockCountU32 = header.withUnsafeBytes { ptr in
            UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 14, as: UInt32.self))
        }
        guard Int(blockCountU32) <= Self.maxBlocksPerSegment else {
            try? handle.close()
            throw SegmentBlockError.invalidHeader("block_count \(blockCountU32) exceeds maximum")
        }
        blockCount = Int(blockCountU32)

        let minSeq = header.withUnsafeBytes { ptr in
            UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 26, as: UInt64.self))
        }
        let maxSeq = header.withUnsafeBytes { ptr in
            UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 34, as: UInt64.self))
        }
        if blockCountU32 > 0, minSeq > maxSeq {
            try? handle.close()
            throw SegmentBlockError.invalidHeader("header min_seq \(minSeq) > max_seq \(maxSeq)")
        }

        let footerOffset = header.withUnsafeBytes { ptr in
            UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 58, as: UInt64.self))
        }
        guard footerOffset >= 256, footerOffset <= fileSize else {
            try? handle.close()
            throw SegmentBlockError.invalidHeader("footer_offset \(footerOffset) out of bounds for file size \(fileSize)")
        }

        if let expectedChecksum {
            do {
                try Self.verifyChecksum(
                    expectedChecksum,
                    headerChecksum: checksum,
                    handle: handle,
                    fileSize: fileSize
                )
                try handle.seek(toOffset: 256)
            } catch {
                try? handle.close()
                throw error
            }
        }

        fileHandle = handle
        self.footerOffset = footerOffset
    }

    static func isValidChecksumFormat(_ raw: String) -> Bool {
        let normalized = normalizeChecksum(raw)
        guard normalized.count == 16 || normalized.count == 64 else { return false }
        let allHex = normalized.utf8.allSatisfy { b in
            (0x30 ... 0x39).contains(b) || (0x61 ... 0x66).contains(b)
        }
        guard allHex else { return false }
        if normalized.count == 16 {
            return UInt64(normalized, radix: 16) != 0
        }
        return true
    }

    private static func normalizeChecksum(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("sha256:") {
            return String(lower.dropFirst("sha256:".count))
        }
        if lower.hasPrefix("xxh64:") {
            return String(lower.dropFirst("xxh64:".count))
        }
        if lower.hasPrefix("0x") {
            return String(lower.dropFirst(2))
        }
        return lower
    }

    private static func verifyChecksum(
        _ rawExpected: String,
        headerChecksum: UInt64,
        handle: FileHandle,
        fileSize: UInt64
    ) throws {
        let expected = normalizeChecksum(rawExpected)
        guard isValidChecksumFormat(rawExpected) else {
            throw SegmentBlockError.invalidHeader("invalid segment checksum format")
        }
        if expected.count == 16 {
            let actualHex = String(format: "%016llx", headerChecksum)
            guard actualHex == expected else {
                throw SegmentBlockError.checksumMismatch(expected: expected, actual: actualHex)
            }
            return
        }
        try handle.seek(toOffset: 0)
        var hasher = SHA256()
        var remaining = fileSize
        while remaining > 0 {
            let toRead = Int(min(remaining, 64 * 1024))
            guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
                throw SegmentBlockError.truncated
            }
            hasher.update(data: chunk)
            remaining -= UInt64(chunk.count)
        }
        let actualHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard actualHex == expected else {
            throw SegmentBlockError.checksumMismatch(expected: expected, actual: actualHex)
        }
    }

    deinit {
        close()
    }

    /// Reads and decodes the next zstd-compressed block frame from the file.
    /// Returns `nil` when the reader reaches `footer_offset`.
    func nextBlock() throws -> [SegmentEvent]? {
        lock.lock()
        defer { lock.unlock() }

        if isClosed {
            return nil
        }

        let current = currentOffset
        if current >= footerOffset {
            return nil
        }
        guard blocksRead < blockCount else {
            throw SegmentBlockError.invalidHeader("more block frames present before footer_offset than declared block_count \(blockCount)")
        }

        guard footerOffset - current >= 8 else {
            throw SegmentBlockError.truncated
        }

        try fileHandle.seek(toOffset: current)
        guard let prefixData = try fileHandle.read(upToCount: 8), prefixData.count == 8 else {
            throw SegmentBlockError.truncated
        }

        let compressedLength = prefixData.withUnsafeBytes { ptr in
            UInt64(littleEndian: ptr.loadUnaligned(as: UInt64.self))
        }

        let remainingAfterPrefix = footerOffset - current - 8
        guard compressedLength <= remainingAfterPrefix else {
            throw SegmentBlockError.truncated
        }
        guard compressedLength <= UInt64(JetstreamZstd.maxSegmentBlockDecompressedBytes),
              let frameByteCount = Int(exactly: compressedLength)
        else {
            throw SegmentBlockError.invalidHeader("compressed block size \(compressedLength) exceeds limit")
        }

        let frameData: Data
        if frameByteCount == 0 {
            frameData = Data()
        } else {
            guard let readBytes = try fileHandle.read(upToCount: frameByteCount),
                  readBytes.count == frameByteCount
            else {
                throw SegmentBlockError.truncated
            }
            frameData = readBytes
        }

        currentOffset = current + 8 + compressedLength
        blocksRead += 1
        if currentOffset == footerOffset, blocksRead != blockCount {
            throw SegmentBlockError.invalidHeader("reached footer_offset after \(blocksRead) blocks, expected \(blockCount)")
        }
        return try SegmentBlockDecoder.decodeFrame(frameData)
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }

        if !isClosed {
            isClosed = true
            try? fileHandle.close()
        }
    }
}
