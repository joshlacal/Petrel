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

    /// `witnessed_at` for the public event; nil when the column is zero (unset).
    var witnessedAtOrNil: Int64? {
        witnessedAtUS != 0 ? witnessedAtUS : nil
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
                    recordJSON: recordJSON,
                    witnessedAtUS: witnessedAtOrNil,
                    legacyCursor: nil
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
                    recordJSON: recordJSON,
                    witnessedAtUS: witnessedAtOrNil,
                    legacyCursor: nil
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
                    recordJSON: nil,
                    witnessedAtUS: witnessedAtOrNil,
                    legacyCursor: nil
                )
            )
        case 4:
            let identity = try decodePayloadDetailStrict(ComAtprotoSyncSubscribeRepos.Identity.self, from: payload)
            return .identity(
                JetstreamIdentityEvent(
                    seq: seq,
                    did: did,
                    timeUS: timeUS,
                    identity: identity,
                    witnessedAtUS: witnessedAtOrNil,
                    legacyCursor: nil
                )
            )
        case 5:
            let account = try decodePayloadDetailStrict(ComAtprotoSyncSubscribeRepos.Account.self, from: payload)
            return .account(
                JetstreamAccountEvent(
                    seq: seq,
                    did: did,
                    timeUS: timeUS,
                    account: account,
                    witnessedAtUS: witnessedAtOrNil,
                    legacyCursor: nil
                )
            )
        case 6:
            let sync = try decodePayloadDetailStrict(ComAtprotoSyncSubscribeRepos.Sync.self, from: payload)
            return .sync(
                JetstreamSyncEvent(
                    seq: seq,
                    did: did,
                    timeUS: timeUS,
                    sync: sync,
                    witnessedAtUS: witnessedAtOrNil,
                    legacyCursor: nil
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

/// Validated zero-copy columnar view over an uncompressed Jetstream v2 segment block.
/// Enables filtering rows by `(seq, kind, did, collection)` directly on `Span<UInt8>`
/// before materializing `String`s or copying CBOR `Data` payloads.
struct SegmentBlockView: Sendable {
    let data: Data
    let eventCount: Int
    private let collectionsBase: Int
    private let didsBase: Int
    private let rkeysBase: Int
    private let revsBase: Int
    private let payloadsBase: Int

    init(uncompressed data: Data) throws {
        guard data.count >= 4 else {
            throw SegmentBlockError.truncated
        }
        let n = Int(data.withUnsafeBytes { ptr in
            UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
        })
        guard n <= SegmentBlockDecoder.maxEventCount else {
            throw SegmentBlockError.invalidHeader("event_count \(n) exceeds maximum \(SegmentBlockDecoder.maxEventCount)")
        }
        if n == 0 {
            guard data.count == 4 else {
                throw SegmentBlockError.invalidHeader("trailing bytes after zero-event block")
            }
            self.data = data
            self.eventCount = 0
            self.collectionsBase = 4
            self.didsBase = 4
            self.rkeysBase = 4
            self.revsBase = 4
            self.payloadsBase = 4
            return
        }

        let fixedTotal = 4 + 34 * n
        guard data.count >= fixedTotal else {
            throw SegmentBlockError.truncated
        }

        let bases: (Int, Int, Int, Int, Int) = try data.withUnsafeBytes { ptr in
            let kindOffset = 4 + 24 * n
            let collectionLenOffset = kindOffset + n
            let didLenOffset = collectionLenOffset + n
            let rkeyLenOffset = didLenOffset + 2 * n
            let revLenOffset = rkeyLenOffset + n
            let eventLenOffset = revLenOffset + n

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

            let cBase = fixedTotal
            let dBase = cBase + totalCollectionLen
            let rBase = dBase + totalDidLen
            let rvBase = rBase + totalRkeyLen
            let pBase = rvBase + totalRevLen
            return (cBase, dBase, rBase, rvBase, pBase)
        }

        self.data = data
        self.eventCount = n
        self.collectionsBase = bases.0
        self.didsBase = bases.1
        self.rkeysBase = bases.2
        self.revsBase = bases.3
        self.payloadsBase = bases.4
    }

    /// Walks every columnar row without allocating `String`/`Data` unless `shouldMaterialize`
    /// returns `true`. Calls `onRow` for each row (with `event == nil` when skipped).
    func filterAndMaterialize(
        shouldMaterialize: (_ seq: Int64, _ kind: UInt8, _ did: Span<UInt8>, _ collection: Span<UInt8>) -> Bool
    ) -> [(seq: Int64, event: SegmentEvent?)] {
        guard eventCount > 0 else { return [] }
        let n = eventCount
        return data.withUnsafeBytes { ptr in
            let byteSpan = Span<UInt8>(_unsafeElements: ptr.bindMemory(to: UInt8.self))
            let seqOffset = 4
            let witnessedOffset = seqOffset + 8 * n
            let indexedOffset = witnessedOffset + 8 * n
            let kindOffset = indexedOffset + 8 * n
            let collectionLenOffset = kindOffset + n
            let didLenOffset = collectionLenOffset + n
            let rkeyLenOffset = didLenOffset + 2 * n
            let revLenOffset = rkeyLenOffset + n
            let eventLenOffset = revLenOffset + n

            var curColl = collectionsBase
            var curDid = didsBase
            var curRkey = rkeysBase
            var curRev = revsBase
            var curPayload = payloadsBase

            var results: [(seq: Int64, event: SegmentEvent?)] = []
            results.reserveCapacity(Swift.min(n, 256))

            for i in 0 ..< n {
                let seq = Int64(bitPattern: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: seqOffset + 8 * i, as: UInt64.self)))
                let kind = ptr.loadUnaligned(fromByteOffset: kindOffset + i, as: UInt8.self)
                let collLen = Int(ptr.loadUnaligned(fromByteOffset: collectionLenOffset + i, as: UInt8.self))
                let didLen = Int(UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: didLenOffset + 2 * i, as: UInt16.self)))
                let rkeyLen = Int(ptr.loadUnaligned(fromByteOffset: rkeyLenOffset + i, as: UInt8.self))
                let revLen = Int(ptr.loadUnaligned(fromByteOffset: revLenOffset + i, as: UInt8.self))
                let evLen = Int(UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: eventLenOffset + 4 * i, as: UInt32.self)))

                let collSpan = byteSpan.extracting(curColl ..< (curColl + collLen))
                let didSpan = byteSpan.extracting(curDid ..< (curDid + didLen))

                if shouldMaterialize(seq, kind, didSpan, collSpan) {
                    let witnessedAtUS = Int64(bitPattern: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: witnessedOffset + 8 * i, as: UInt64.self)))
                    let indexedAtUS = Int64(bitPattern: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: indexedOffset + 8 * i, as: UInt64.self)))
                    let collection = collSpan.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
                    let did = didSpan.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
                    let rkey = byteSpan.extracting(curRkey ..< (curRkey + rkeyLen)).withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
                    let rev = byteSpan.extracting(curRev ..< (curRev + revLen)).withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
                    let payloadData = evLen > 0
                        ? byteSpan.extracting(curPayload ..< (curPayload + evLen)).withUnsafeBytes { Data($0) }
                        : Data()
                    results.append((
                        seq: seq,
                        event: SegmentEvent(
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
                    ))
                } else {
                    results.append((seq: seq, event: nil))
                }

                curColl += collLen
                curDid += didLen
                curRkey += rkeyLen
                curRev += revLen
                curPayload += evLen
            }
            return results
        }
    }

    func materializeAll() -> [SegmentEvent] {
        guard eventCount > 0 else { return [] }
        let n = eventCount
        return data.withUnsafeBytes { ptr in
            let byteSpan = Span<UInt8>(_unsafeElements: ptr.bindMemory(to: UInt8.self))
            let seqOffset = 4
            let witnessedOffset = seqOffset + 8 * n
            let indexedOffset = witnessedOffset + 8 * n
            let kindOffset = indexedOffset + 8 * n
            let collectionLenOffset = kindOffset + n
            let didLenOffset = collectionLenOffset + n
            let rkeyLenOffset = didLenOffset + 2 * n
            let revLenOffset = rkeyLenOffset + n
            let eventLenOffset = revLenOffset + n

            var curColl = collectionsBase
            var curDid = didsBase
            var curRkey = rkeysBase
            var curRev = revsBase
            var curPayload = payloadsBase

            var events = [SegmentEvent]()
            events.reserveCapacity(n)
            for i in 0 ..< n {
                let seq = Int64(bitPattern: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: seqOffset + 8 * i, as: UInt64.self)))
                let witnessedAtUS = Int64(bitPattern: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: witnessedOffset + 8 * i, as: UInt64.self)))
                let indexedAtUS = Int64(bitPattern: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: indexedOffset + 8 * i, as: UInt64.self)))
                let kind = ptr.loadUnaligned(fromByteOffset: kindOffset + i, as: UInt8.self)
                let collLen = Int(ptr.loadUnaligned(fromByteOffset: collectionLenOffset + i, as: UInt8.self))
                let didLen = Int(UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: didLenOffset + 2 * i, as: UInt16.self)))
                let rkeyLen = Int(ptr.loadUnaligned(fromByteOffset: rkeyLenOffset + i, as: UInt8.self))
                let revLen = Int(ptr.loadUnaligned(fromByteOffset: revLenOffset + i, as: UInt8.self))
                let evLen = Int(UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: eventLenOffset + 4 * i, as: UInt32.self)))

                let collection = byteSpan.extracting(curColl ..< (curColl + collLen)).withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
                let did = byteSpan.extracting(curDid ..< (curDid + didLen)).withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
                let rkey = byteSpan.extracting(curRkey ..< (curRkey + rkeyLen)).withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
                let rev = byteSpan.extracting(curRev ..< (curRev + revLen)).withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
                let payloadData = evLen > 0
                    ? byteSpan.extracting(curPayload ..< (curPayload + evLen)).withUnsafeBytes { Data($0) }
                    : Data()

                curColl += collLen
                curDid += didLen
                curRkey += rkeyLen
                curRev += revLen
                curPayload += evLen

                events.append(SegmentEvent(
                    seq: seq,
                    witnessedAtUS: witnessedAtUS,
                    indexedAtUS: indexedAtUS,
                    kind: kind,
                    collection: collection,
                    did: did,
                    rkey: rkey,
                    rev: rev,
                    payload: payloadData
                ))
            }
            return events
        }
    }

    struct RowIterator: IteratorProtocol {
        private let view: SegmentBlockView
        private var index = 0
        private var curColl: Int
        private var curDid: Int
        private var curRkey: Int
        private var curRev: Int
        private var curPayload: Int

        init(_ view: SegmentBlockView) {
            self.view = view
            self.curColl = view.collectionsBase
            self.curDid = view.didsBase
            self.curRkey = view.rkeysBase
            self.curRev = view.revsBase
            self.curPayload = view.payloadsBase
        }

        mutating func next() -> SegmentEvent? {
            guard index < view.eventCount else { return nil }
            let i = index
            index += 1
            let n = view.eventCount
            return view.data.withUnsafeBytes { ptr in
                let byteSpan = Span<UInt8>(_unsafeElements: ptr.bindMemory(to: UInt8.self))
                let seqOffset = 4
                let witnessedOffset = seqOffset + 8 * n
                let indexedOffset = witnessedOffset + 8 * n
                let kindOffset = indexedOffset + 8 * n
                let collectionLenOffset = kindOffset + n
                let didLenOffset = collectionLenOffset + n
                let rkeyLenOffset = didLenOffset + 2 * n
                let revLenOffset = rkeyLenOffset + n
                let eventLenOffset = revLenOffset + n

                let seq = Int64(bitPattern: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: seqOffset + 8 * i, as: UInt64.self)))
                let witnessedAtUS = Int64(bitPattern: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: witnessedOffset + 8 * i, as: UInt64.self)))
                let indexedAtUS = Int64(bitPattern: UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: indexedOffset + 8 * i, as: UInt64.self)))
                let kind = ptr.loadUnaligned(fromByteOffset: kindOffset + i, as: UInt8.self)
                let collLen = Int(ptr.loadUnaligned(fromByteOffset: collectionLenOffset + i, as: UInt8.self))
                let didLen = Int(UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: didLenOffset + 2 * i, as: UInt16.self)))
                let rkeyLen = Int(ptr.loadUnaligned(fromByteOffset: rkeyLenOffset + i, as: UInt8.self))
                let revLen = Int(ptr.loadUnaligned(fromByteOffset: revLenOffset + i, as: UInt8.self))
                let evLen = Int(UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: eventLenOffset + 4 * i, as: UInt32.self)))

                let collection = byteSpan.extracting(curColl ..< (curColl + collLen)).withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
                let did = byteSpan.extracting(curDid ..< (curDid + didLen)).withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
                let rkey = byteSpan.extracting(curRkey ..< (curRkey + rkeyLen)).withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
                let rev = byteSpan.extracting(curRev ..< (curRev + revLen)).withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
                let payloadData = evLen > 0
                    ? byteSpan.extracting(curPayload ..< (curPayload + evLen)).withUnsafeBytes { Data($0) }
                    : Data()

                curColl += collLen
                curDid += didLen
                curRkey += rkeyLen
                curRev += revLen
                curPayload += evLen

                return SegmentEvent(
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
            }
        }
    }
}

@available(macOS 27, iOS 27, tvOS 27, *)
extension SegmentBlockView: Sequence, Iterable {
    typealias Element = SegmentEvent
    typealias Iterator = RowIterator
    typealias BorrowingIterator = BorrowingIteratorAdapter<RowIterator>

    func makeIterator() -> RowIterator {
        RowIterator(self)
    }
}

/// Decodes columnar Jetstream v2 segment blocks.
enum SegmentBlockDecoder {
    fileprivate static let maxEventCount = 262_144

    /// Decompresses a standalone zstd frame and decodes its columnar events.
    static func decodeFrame(_ frame: Data) throws -> [SegmentEvent] {
        let uncompressed = try JetstreamZstd.decompress(
            frame.bytes,
            maxDecompressedSize: JetstreamZstd.maxSegmentBlockDecompressedBytes
        )
        return try decodeUncompressed(uncompressed)
    }

    static func decodeFrameView(_ frame: RawSpan) throws -> SegmentBlockView {
        let uncompressed = try JetstreamZstd.decompress(
            frame,
            maxDecompressedSize: JetstreamZstd.maxSegmentBlockDecompressedBytes
        )
        return try SegmentBlockView(uncompressed: uncompressed)
    }

    /// Decodes uncompressed columnar block bytes.
    static func decodeUncompressed(_ data: Data) throws -> [SegmentEvent] {
        try SegmentBlockView(uncompressed: data).materializeAll()
    }
}

/// Uniquely-owned `FileHandle` wrapper closed deterministically on `deinit`.
struct OwnedFileHandle: ~Copyable, ~Sendable {
    let handle: FileHandle
    private var closed = false

    init(forReadingFrom url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
    }

    mutating func close() {
        guard !closed else { return }
        closed = true
        try? handle.close()
    }

    deinit {
        if !closed {
            try? handle.close()
        }
    }
}

/// Sequential `.jss` archive segment file reader.
/// Noncopyable RAII type owning its `FileHandle` and a reusable `ZstdDecompressionContext`
/// across all blocks in the segment (eliminating per-block 128 KB `ZSTD_DCtx` allocation
/// and manual error-path `close()` calls).
struct SegmentFileReader: ~Copyable, ~Sendable {
    private static let maxBlocksPerSegment = 1_048_576

    let blockCount: Int
    private var file: OwnedFileHandle
    private var zstdContext: ZstdDecompressionContext
    private let footerOffset: UInt64
    private var currentOffset: UInt64 = 256
    private var blocksRead: Int = 0
    private var isClosed: Bool = false

    init(fileURL: URL, expectedChecksum: String? = nil) throws {
        let ownedFile = try OwnedFileHandle(forReadingFrom: fileURL)
        let handle = ownedFile.handle
        let fileSize: UInt64
        do {
            fileSize = try handle.seekToEnd()
            try handle.seek(toOffset: 0)
        } catch {
            throw SegmentBlockError.truncated
        }

        guard fileSize >= 256,
              let header = try handle.read(upToCount: 256),
              header.count == 256
        else {
            throw SegmentBlockError.truncated
        }

        guard header[0] == 0x6A, header[1] == 0x73, header[2] == 0x73, header[3] == 0x30 else {
            throw SegmentBlockError.badMagic
        }

        let checksum = header.withUnsafeBytes { ptr in
            UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 4, as: UInt64.self))
        }
        guard checksum != 0 else {
            throw SegmentBlockError.notSealed
        }

        let version = header.withUnsafeBytes { ptr in
            UInt16(littleEndian: ptr.loadUnaligned(fromByteOffset: 12, as: UInt16.self))
        }
        guard version == 1 else {
            throw SegmentBlockError.unsupportedVersion(version)
        }

        let blockCountU32 = header.withUnsafeBytes { ptr in
            UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 14, as: UInt32.self))
        }
        guard Int(blockCountU32) <= Self.maxBlocksPerSegment else {
            throw SegmentBlockError.invalidHeader("block_count \(blockCountU32) exceeds maximum")
        }
        let parsedBlockCount = Int(blockCountU32)

        let minSeq = header.withUnsafeBytes { ptr in
            UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 26, as: UInt64.self))
        }
        let maxSeq = header.withUnsafeBytes { ptr in
            UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 34, as: UInt64.self))
        }
        if blockCountU32 > 0, minSeq > maxSeq {
            throw SegmentBlockError.invalidHeader("header min_seq \(minSeq) > max_seq \(maxSeq)")
        }

        let footerOffset = header.withUnsafeBytes { ptr in
            UInt64(littleEndian: ptr.loadUnaligned(fromByteOffset: 58, as: UInt64.self))
        }
        guard footerOffset >= 256, footerOffset <= fileSize else {
            throw SegmentBlockError.invalidHeader("footer_offset \(footerOffset) out of bounds for file size \(fileSize)")
        }

        if let expectedChecksum {
            try Self.verifyChecksum(
                expectedChecksum,
                headerChecksum: checksum,
                handle: handle,
                fileSize: fileSize
            )
            try handle.seek(toOffset: 256)
        }

        let ctx = try ZstdDecompressionContext()
        self.blockCount = parsedBlockCount
        self.zstdContext = ctx
        self.file = ownedFile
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

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func hexString(_ bytes: UnsafeRawBufferPointer) -> String {
        let table = Self.hexDigits
        return String(unsafeUninitializedCapacity: bytes.count * 2) { buf in
            var out = MutableSpan<UInt8>(_unsafeElements: buf)
            var idx = 0
            for b in bytes {
                out[idx] = table[Int(b >> 4)]
                out[idx + 1] = table[Int(b & 0x0f)]
                idx += 2
            }
            return idx
        }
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
            var bigEndian = headerChecksum.bigEndian
            let actualHex = withUnsafeBytes(of: &bigEndian) { Self.hexString($0) }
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
        let actualHex = hasher.finalize().withUnsafeBytes { Self.hexString($0) }
        guard actualHex == expected else {
            throw SegmentBlockError.checksumMismatch(expected: expected, actual: actualHex)
        }
    }

    /// Reads and decompresses the next columnar block as a validated zero-copy `SegmentBlockView`,
    /// reusing this reader's `ZstdDecompressionContext`.
    mutating func nextBlockView() throws -> SegmentBlockView? {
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

        try file.handle.seek(toOffset: current)
        guard let prefixData = try file.handle.read(upToCount: 8), prefixData.count == 8 else {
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
            guard let readBytes = try file.handle.read(upToCount: frameByteCount),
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
        let uncompressed = try zstdContext.decompress(
            frameData,
            maxDecompressedSize: JetstreamZstd.maxSegmentBlockDecompressedBytes
        )
        return try SegmentBlockView(uncompressed: uncompressed)
    }

    /// Reads and decodes the next zstd-compressed block frame from the file.
    /// Returns `nil` when the reader reaches `footer_offset`.
    mutating func nextBlock() throws -> [SegmentEvent]? {
        try nextBlockView()?.materializeAll()
    }

    mutating func close() {
        if !isClosed {
            isClosed = true
            file.close()
        }
    }
}
