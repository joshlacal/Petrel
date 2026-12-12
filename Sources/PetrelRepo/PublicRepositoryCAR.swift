// CAR framing and full-repository traversal in this file follow
// bluesky-social/atproto@3f6c96d5d2d25438bd40fa89d6ecc37865f8e354
// packages/repo/src/{car,sync/provider}.ts, used under the repository's
// MIT OR Apache-2.0 notice policy recorded in THIRD_PARTY_NOTICES.md.
// Strict canonical parsing and hostile-input limits are additions.

import Foundation
import Petrel
import PetrelCrypto

internal struct CARBlockRange: Sendable {
    let offset: Int
    let length: Int
}

internal struct IndexedInMemoryCAR: Sendable {
    let rootCID: CID
    let rootDigest: Digest32
    let backing: Data
    let index: [Digest32: CARBlockRange]
    let order: [Digest32]
    let totalBodyBytes: Int
    let totalBodyBytesOverflowed: Bool
}

public protocol PublicRepositoryCARByteSink: Sendable {
    func write(_ bytes: Data) async throws
}

public protocol PublicRepositoryCARBlockStream: Sendable {
    func nextBlock() async throws -> PublicRepositoryBlock?
}

public protocol PublicRepositoryCARByteSource: Sendable {
    /// Returns at most `maximumBytes`, or nil only at end of input.
    func read(maximumBytes: Int) async throws -> Data?
}

/// Storage-neutral receiver for the strict incremental CAR parser. A sink is
/// called with at most one complete block body at a time and may durably
/// persist it before the parser requests the next frame.
public protocol PublicRepositoryCARFrameSink: Sendable {
    func receiveHeader(rootCID: CID, receivedByteCount: Int) async throws
    func receiveBlock(
        _ block: PublicRepositoryBlock,
        receivedByteCount: Int,
        frameCount: Int
    ) async throws
    func flush() async throws
}

extension PublicRepositoryCARFrameSink {
    public func flush() async throws {}
}

/// What the streaming CAR parser saw.
public struct PublicRepositoryCARParseResult: Sendable, Equatable {
    /// The first root: the commit.
    public let rootCID: CID
    /// Bytes consumed from the source.
    public let receivedByteCount: Int
    /// Block frames delivered to the sink.
    public let frameCount: Int
    /// Roots after the first. The repository specification allows them and
    /// leaves their meaning undefined; they are reported, never interpreted.
    public let additionalRootCIDs: [CID]
    /// Block frames skipped because their CID is not a blessed DAG-CBOR CID
    /// (for example a blob included in the archive). Always 0 under
    /// ``RepositoryReadPolicy/strict``, which refuses such frames instead.
    public let ignoredFrameCount: Int
}

public enum PublicRepositoryCARError: Error, Sendable, Equatable {
    case invalidChunkSize
    case invalidRootCID
    case invalidBlockCID
    case blockCIDMismatch
    case blockBodyLimitExceeded
    case byteLimitExceeded
    case blockLimitExceeded
    case malformedVarint
    case nonCanonicalVarint
    case malformedHeader
    case unsupportedVersion
    case invalidRootCount
    case malformedFrame
    case duplicateBlockConflict
    case missingCommit
    case commit(PublicRepositoryCommitError)
    case repository(RepositoryMSTValidationError)
}

public struct PublicRepositoryCARWriteResult: Sendable, Equatable {
    public let byteCount: Int
    public let blockCount: Int
}

public struct VerifiedPublicRepositoryBlockProjection: Sendable, PublicRepositoryBlockSource {
    private let storage: [CID: Data]

    fileprivate init(storage: [CID: Data]) {
        self.storage = storage
    }

    public var cids: Set<CID> { Set(storage.keys) }
    public var count: Int { storage.count }

    public func block(for cid: CID) async throws -> Data? {
        storage[cid]
    }
}

public struct VerifiedPublicRepositoryCAR: Sendable {
    public let state: PublicRepositoryState
    public let signedCommit: VerifiedPublicRepositorySignedCommit
    public let repository: ValidatedPublicRepositoryMST
    public let reachableBlocks: VerifiedPublicRepositoryBlockProjection

    fileprivate init(
        state: PublicRepositoryState,
        signedCommit: VerifiedPublicRepositorySignedCommit,
        repository: ValidatedPublicRepositoryMST,
        reachableBlocks: VerifiedPublicRepositoryBlockProjection
    ) {
        self.state = state
        self.signedCommit = signedCommit
        self.repository = repository
        self.reachableBlocks = reachableBlocks
    }
}

public enum PublicRepositoryCAR {
    public static let defaultMaximumChunkBytes = 64 * 1_024

    public static func canonicalUnsignedVarint(_ value: UInt64) -> Data {
        withTemporaryAllocation(of: UInt8.self, capacity: 10) { (out: inout OutputSpan<UInt8>) in
            encodeCanonicalUnsignedVarint(value, into: &out)
            let span = out.span
            return span.withUnsafeBytes { Data($0) }
        }
    }

    @inline(__always)
    internal static func encodeCanonicalUnsignedVarint(_ value: UInt64, into output: inout OutputSpan<UInt8>) {
        var remaining = value
        repeat {
            var byte = UInt8(remaining & 0x7f)
            remaining >>= 7
            if remaining != 0 {
                byte |= 0x80
            }
            output.append(byte)
        } while remaining != 0
    }

    @inline(__always)
    internal static func canonicalUnsignedVarintByteCount(_ value: UInt64) -> Int {
        if value == 0 { return 1 }
        return (64 - value.leadingZeroBitCount + 6) / 7
    }

    /// Encodes the exact 58-byte canonical CARv1 header for one blessed 36-byte root CID
    /// without constructing an intermediate `OrderedCBORMap`.
    internal static func encodeCanonicalSingleRootHeader(_ rootCID: borrowing CID) -> Data {
        let cidBytes = rootCID.bytes
        precondition(cidBytes.count == 36)
        return withTemporaryAllocation(of: UInt8.self, capacity: 58) { (out: inout OutputSpan<UInt8>) in
            // map(2): "roots": [tag(42) bstr(37) 0x00 || cid(36)], "version": 1
            out.append(0xa2)
            out.append(0x65); out.append(0x72); out.append(0x6f); out.append(0x6f); out.append(0x74); out.append(0x73)
            out.append(0x81); out.append(0xd8); out.append(0x2a); out.append(0x58); out.append(0x25); out.append(0x00)
            cidBytes.bytes.withUnsafeBytes { raw in
                let src = Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self))
                for i in 0 ..< 36 {
                    out.append(src[i])
                }
            }
            out.append(0x67); out.append(0x76); out.append(0x65); out.append(0x72); out.append(0x73); out.append(0x69); out.append(0x6f); out.append(0x6e)
            out.append(0x01)
            let span = out.span
            return span.withUnsafeBytes { Data($0) }
        }
    }

    /// Writes a CAR archive with one root, pulling blocks from `blocks`.
    ///
    /// Every block is checked against its CID before it is written.
    public static func write(
        rootCID: CID,
        blocks: any PublicRepositoryCARBlockStream,
        to sink: any PublicRepositoryCARByteSink,
        limits: PublicRepositoryLimits = .standard,
        maximumChunkBytes: Int = defaultMaximumChunkBytes
    ) async throws -> PublicRepositoryCARWriteResult {
        let writer = try CARFrameWriter(
            sink: sink, limits: limits, maximumChunkBytes: maximumChunkBytes
        )
        try await writer.writeHeader(rootCID: rootCID)
        while let block = try await blocks.nextBlock() {
            try await writer.writeBlock(block)
        }
        return writer.result
    }

    /// Emits the pre-order full-repository layout recommended by the repository
    /// specification: signed commit, root MST node, then depth first for each
    /// node its block, its left subtree, and for each entry the record block
    /// followed by the entry's right subtree. A record linked twice is
    /// written once, at its first position.
    public static func export(
        signedCommit: PreparedPublicRepositorySignedCommit,
        blocks: any PublicRepositoryBlockSource,
        to sink: any PublicRepositoryCARByteSink,
        limits: PublicRepositoryLimits = .standard,
        maximumChunkBytes: Int = defaultMaximumChunkBytes,
        policy: RepositoryReadPolicy = .strict
    ) async throws -> PublicRepositoryCARWriteResult {
        try await export(
            commitCID: signedCommit.commitCID,
            signedCommitBytes: signedCommit.signedCommitBytes,
            dataCID: signedCommit.descriptor.dataCID,
            blocks: blocks,
            to: sink,
            limits: limits,
            maximumChunkBytes: maximumChunkBytes,
            policy: policy
        )
    }

    /// Re-exports a commit that crossed the strict verification boundary,
    /// allowing persisted/imported repositories to stream after restart
    /// without forging a locally prepared value.
    public static func export(
        signedCommit: VerifiedPublicRepositorySignedCommit,
        blocks: any PublicRepositoryBlockSource,
        to sink: any PublicRepositoryCARByteSink,
        limits: PublicRepositoryLimits = .standard,
        maximumChunkBytes: Int = defaultMaximumChunkBytes,
        policy: RepositoryReadPolicy = .strict
    ) async throws -> PublicRepositoryCARWriteResult {
        try await export(
            commitCID: signedCommit.commitCID,
            signedCommitBytes: signedCommit.signedCommitBytes,
            dataCID: signedCommit.descriptor.dataCID,
            blocks: blocks,
            to: sink,
            limits: limits,
            maximumChunkBytes: maximumChunkBytes,
            policy: policy
        )
    }

    /// Re-exports durable repository truth after its canonical commit/state
    /// linkage and complete MST projection have been checked by storage.
    /// This makes no signature-authenticity claim; it preserves the exact
    /// already-signed commit bytes.
    public static func export(
        signedCommit: StructurallyValidatedPublicRepositorySignedCommit,
        blocks: any PublicRepositoryBlockSource,
        to sink: any PublicRepositoryCARByteSink,
        limits: PublicRepositoryLimits = .standard,
        maximumChunkBytes: Int = defaultMaximumChunkBytes,
        policy: RepositoryReadPolicy = .strict
    ) async throws -> PublicRepositoryCARWriteResult {
        try await export(
            commitCID: signedCommit.commitCID,
            signedCommitBytes: signedCommit.signedCommitBytes,
            dataCID: signedCommit.descriptor.dataCID,
            blocks: blocks,
            to: sink,
            limits: limits,
            maximumChunkBytes: maximumChunkBytes,
            policy: policy
        )
    }

    private static func export(
        commitCID: CID,
        signedCommitBytes: Data,
        dataCID: CID,
        blocks: any PublicRepositoryBlockSource,
        to sink: any PublicRepositoryCARByteSink,
        limits: PublicRepositoryLimits,
        maximumChunkBytes: Int,
        policy: RepositoryReadPolicy
    ) async throws -> PublicRepositoryCARWriteResult {
        do {
            try PublicRepositoryCID.validate(
                commitCID,
                blockBytes: signedCommitBytes
            )
        } catch {
            throw PublicRepositoryCARError.blockCIDMismatch
        }

        let validated: ValidatedPublicRepositoryMST
        do {
            validated = try await RepositoryMSTValidation.validate(
                rootCID: dataCID,
                blocks: blocks,
                limits: limits,
                policy: policy
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as RepositoryMSTValidationError {
            throw PublicRepositoryCARError.repository(error)
        } catch {
            throw PublicRepositoryCARError.repository(.invalidNodeSchema)
        }

        _ = validated
        let collector = PreorderCIDCollector()
        do {
            try await RepositoryMSTWalker.walk(
                rootCID: dataCID,
                blocks: blocks,
                limits: limits,
                options: policy.mstOptions,
                onNode: { await collector.addNode($0.cid) }
            ) { leaf in
                if leaf.recordCID.blessedKind == .dagCBOR {
                    await collector.addRecord(leaf.recordCID)
                }
                return true
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as RepositoryMSTValidationError {
            throw PublicRepositoryCARError.repository(error)
        } catch {
            throw PublicRepositoryCARError.repository(.invalidNodeSchema)
        }
        let orderedCIDs = await collector.ordered

        return try await write(
            rootCID: commitCID,
            blocks: RepositoryExportBlockStream(
                commit: .init(
                    cid: commitCID,
                    bytes: signedCommitBytes
                ),
                orderedCIDs: orderedCIDs,
                source: blocks
            ),
            to: sink,
            limits: limits,
            maximumChunkBytes: maximumChunkBytes
        )
    }

    /// Reads a whole repository CAR into memory, verifies the commit and
    /// validates the tree.
    ///
    /// Everything is held in memory at once. For large repositories, or to
    /// keep the blocks on disk, use ``Repository``.
    public static func importRepository(
        from source: any PublicRepositoryCARByteSource,
        verifier: any PublicRepositoryCommitVerifier,
        limits: PublicRepositoryLimits = .standard,
        policy: RepositoryReadPolicy = .strict
    ) async throws -> VerifiedPublicRepositoryCAR {
        let collectingSink = InMemoryImportFrameSink()
        let parsed = try await parseIncrementally(
            from: source, to: collectingSink, limits: limits, policy: policy
        )
        let root = parsed.rootCID
        let allBlocks = await collectingSink.blocks

        guard let commitBytes = allBlocks[root] else {
            throw PublicRepositoryCARError.missingCommit
        }
        let verifiedCommit: VerifiedPublicRepositorySignedCommit
        do {
            verifiedCommit = try await PublicRepositoryCommitCodec.verify(
                signedCommitBytes: commitBytes,
                expectedCommitCID: root,
                verifier: verifier
            )
        } catch let error as PublicRepositoryCommitError {
            throw PublicRepositoryCARError.commit(error)
        } catch {
            throw PublicRepositoryCARError.commit(.invalidSchema)
        }

        let importedSource = ImportedBlockSource(storage: allBlocks)
        let repository: ValidatedPublicRepositoryMST
        do {
            repository = try await RepositoryMSTValidation.validate(
                rootCID: verifiedCommit.descriptor.dataCID,
                blocks: importedSource,
                limits: limits,
                policy: policy
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as RepositoryMSTValidationError {
            throw PublicRepositoryCARError.repository(error)
        } catch {
            throw PublicRepositoryCARError.repository(.invalidNodeSchema)
        }

        var reachable: [CID: Data] = [root: commitBytes]
        for cid in repository.reachableMSTBlocks.keys {
            guard let bytes = allBlocks[cid] else {
                throw PublicRepositoryCARError.repository(.missingBlock)
            }
            reachable[cid] = bytes
        }
        for cid in repository.reachableRecordCIDs {
            guard let bytes = allBlocks[cid] else {
                throw PublicRepositoryCARError.repository(.missingRecordBlock)
            }
            reachable[cid] = bytes
        }
        let state: PublicRepositoryState
        do {
            state = try PublicRepositoryState(
                did: verifiedCommit.descriptor.did,
                revision: verifiedCommit.descriptor.revision.value,
                commitCID: root,
                dataCID: verifiedCommit.descriptor.dataCID
            )
        } catch {
            throw PublicRepositoryCARError.commit(.invalidSchema)
        }
        return VerifiedPublicRepositoryCAR(
            state: state,
            signedCommit: verifiedCommit,
            repository: repository,
            reachableBlocks: .init(storage: reachable)
        )
    }

    /// Strictly parses CARv1 framing without retaining the CAR. Duplicate
    /// policy is deliberately owned by the sink because durable staging must
    /// compare against prior frames, including frames received before restart.
    ///
    /// Framing is always strict: canonical varints, a canonical header, and
    /// every delivered block re-hashed against its CID. `policy` decides the
    /// two things the repository specification asks readers to tolerate:
    /// roots after the first, and blocks that are not repository blocks.
    public static func parseIncrementally(
        from source: any PublicRepositoryCARByteSource,
        to sink: any PublicRepositoryCARFrameSink,
        limits: PublicRepositoryLimits = .standard,
        policy: RepositoryReadPolicy = .strict
    ) async throws -> PublicRepositoryCARParseResult {
        var reader = StreamingCARInput(source: source, maximumBytes: limits.maximumCARBytes)
        let headerLength = try await reader.readCanonicalVarint()
        guard headerLength <= UInt64(StreamingCARInput.maximumHeaderBytes) else {
            throw PublicRepositoryCARError.malformedHeader
        }
        let header = try await reader.readExactly(Int(headerLength))
        let roots = try parseHeader(header.bytes, policy: policy)
        let root = roots.commit
        try await sink.receiveHeader(
            rootCID: root,
            receivedByteCount: reader.receivedByteCount
        )

        var blockCount = 0
        var ignoredCount = 0
        // A foreign block's CID may be longer than the 36 bytes of a blessed
        // one, so allow for that when it is going to be skipped anyway.
        let maximumFrameBytes = UInt64(limits.maximumRecordBlockBytes)
            + (policy.rejectsForeignCARBlocks ? 36 : 1_100)
        while let frameLength = try await reader.readCanonicalVarintOrEOF() {
            try Task.checkCancellation()
            guard blockCount + ignoredCount < limits.maximumCARBlocks else {
                throw PublicRepositoryCARError.blockLimitExceeded
            }
            guard frameLength >= 2, frameLength <= maximumFrameBytes else {
                throw PublicRepositoryCARError.blockBodyLimitExceeded
            }
            let frame = try await reader.readExactly(Int(frameLength))
            let isRepositoryBlock = frame.count > 36 && frame.bytes.withUnsafeBytes { raw in
                let s = Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self))
                return s[0] == 0x01 && s[1] == 0x71 && s[2] == 0x12 && s[3] == 0x20
            }
            guard isRepositoryBlock else {
                // Anything else is not part of a repository: a blob, or a
                // block from another system. The specification says to
                // ignore it. It still has to be a well-formed frame.
                guard !policy.rejectsForeignCARBlocks else {
                    throw frame.count > 36
                        ? PublicRepositoryCARError.invalidBlockCID
                        : PublicRepositoryCARError.blockBodyLimitExceeded
                }
                guard RepositoryRecordBlockValidator.cidPrefixLength(in: frame.bytes) != nil else {
                    throw PublicRepositoryCARError.invalidBlockCID
                }
                ignoredCount += 1
                continue
            }
            let cid: CID
            do {
                cid = try CID(bytes: frame.bytes.extracting(0 ..< 36))
                try PublicRepositoryCID.validate(cid)
            } catch {
                throw PublicRepositoryCARError.invalidBlockCID
            }
            let bodyCount = frame.count - 36
            guard bodyCount <= limits.maximumRecordBlockBytes else {
                throw PublicRepositoryCARError.blockBodyLimitExceeded
            }
            do {
                try PublicRepositoryCID.validate(cid, blockBytes: frame.bytes.extracting(36 ..< frame.count))
            } catch {
                throw PublicRepositoryCARError.blockCIDMismatch
            }
            let body = Data(frame.dropFirst(36))
            blockCount += 1
            try await sink.receiveBlock(
                .init(cid: cid, bytes: body),
                receivedByteCount: reader.receivedByteCount,
                frameCount: blockCount
            )
        }
        try await sink.flush()
        return .init(
            rootCID: root,
            receivedByteCount: reader.receivedByteCount,
            frameCount: blockCount,
            additionalRootCIDs: roots.additional,
            ignoredFrameCount: ignoredCount
        )
    }

    /// Synchronous zero-copy in-memory CARv1 parser and indexer.
    ///
    /// Verifies identical framing, byte-budget, and SHA-256 integrity semantics to
    /// ``parseIncrementally``, indexing every blessed DAG-CBOR block directly into a single
    /// `[Digest32: CARBlockRange]` referencing `car` without per-block `Data` or `CID` copies.
    static func parseInMemoryIndexed(
        _ car: Data,
        limits: PublicRepositoryLimits,
        policy: RepositoryReadPolicy
    ) throws -> IndexedInMemoryCAR {
        let totalCount = car.count
        let maxBytes = limits.maximumCARBytes
        var offset = 0

        @inline(__always)
        func readByteOrEOF(_ bytes: Span<UInt8>) throws -> UInt8? {
            if offset >= maxBytes {
                if offset < totalCount {
                    throw PublicRepositoryCARError.byteLimitExceeded
                }
                return nil
            }
            guard offset < totalCount else { return nil }
            let b = bytes[offset]
            offset &+= 1
            return b
        }

        @inline(__always)
        func readCanonicalVarintOrEOF(_ bytes: Span<UInt8>) throws -> UInt64? {
            guard let first = try readByteOrEOF(bytes) else { return nil }
            if first & 0x80 == 0 {
                return UInt64(first)
            }
            var value = UInt64(first & 0x7f)
            var shift: UInt64 = 7
            var byte = first
            var bytesRead = 1
            while byte & 0x80 != 0 {
                guard bytesRead < 10, shift < 64 else {
                    throw PublicRepositoryCARError.malformedVarint
                }
                guard let next = try readByteOrEOF(bytes) else {
                    throw PublicRepositoryCARError.malformedVarint
                }
                byte = next
                bytesRead &+= 1
                let portion = UInt64(byte & 0x7f)
                guard shift < 63 || portion <= 1 else {
                    throw PublicRepositoryCARError.malformedVarint
                }
                value |= portion << shift
                shift &+= 7
            }
            if bytesRead > 1 && byte == 0x00 {
                throw PublicRepositoryCARError.nonCanonicalVarint
            }
            return value
        }

        @inline(__always)
        func consumeSpan(_ count: Int) throws -> Range<Int> {
            guard count >= 0 else {
                throw PublicRepositoryCARError.malformedFrame
            }
            let (end, overflow) = offset.addingReportingOverflow(count)
            if overflow || (end > maxBytes && totalCount > maxBytes) {
                throw PublicRepositoryCARError.byteLimitExceeded
            }
            guard end <= totalCount else {
                throw PublicRepositoryCARError.malformedFrame
            }
            let span = offset ..< end
            offset = end
            return span
        }

        return try car.bytes.withUnsafeBytes { rawBuf in
            guard !rawBuf.isEmpty, let basePtr = rawBuf.baseAddress else {
                throw PublicRepositoryCARError.malformedVarint
            }
            let bytes = Span<UInt8>(_unsafeElements: rawBuf.bindMemory(to: UInt8.self))
            guard let headerLength = try readCanonicalVarintOrEOF(bytes) else {
                throw PublicRepositoryCARError.malformedVarint
            }
            guard headerLength <= UInt64(StreamingCARInput.maximumHeaderBytes) else {
                throw PublicRepositoryCARError.malformedHeader
            }
            let headerRange = try consumeSpan(Int(headerLength))
            let headerRaw = RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: rawBuf[headerRange]))
            let roots = try parseHeader(headerRaw, policy: policy)
            let root = roots.commit
            guard let rootDigest = Digest32(data: root.multihash.digest) else {
                throw PublicRepositoryCARError.invalidRootCID
            }

            let estCount = min(limits.maximumCARBlocks, max(16, totalCount / 360))
            var index: [Digest32: CARBlockRange] = [:]
            index.reserveCapacity(estCount)
            var order: [Digest32] = []
            order.reserveCapacity(estCount)
            var totalBodyBytes = 0
            var totalBodyBytesOverflowed = false
            var blockCount = 0
            var ignoredCount = 0
            let maximumFrameBytes = UInt64(limits.maximumRecordBlockBytes)
                + (policy.rejectsForeignCARBlocks ? 36 : 1_100)

            while let frameLength = try readCanonicalVarintOrEOF(bytes) {
                if (blockCount & 0x3F) == 0 {
                    try Task.checkCancellation()
                }
                guard blockCount + ignoredCount < limits.maximumCARBlocks else {
                    throw PublicRepositoryCARError.blockLimitExceeded
                }
                guard frameLength >= 2, frameLength <= maximumFrameBytes else {
                    throw PublicRepositoryCARError.blockBodyLimitExceeded
                }
                let frameRange = try consumeSpan(Int(frameLength))
                let fStart = frameRange.lowerBound
                let fLen = frameRange.count
                let isRepositoryBlock = fLen > 36
                    && bytes[fStart] == 0x01 && bytes[fStart &+ 1] == 0x71
                    && bytes[fStart &+ 2] == 0x12 && bytes[fStart &+ 3] == 0x20
                guard isRepositoryBlock else {
                    guard !policy.rejectsForeignCARBlocks else {
                        throw fLen > 36
                            ? PublicRepositoryCARError.invalidBlockCID
                            : PublicRepositoryCARError.blockBodyLimitExceeded
                    }
                    let frameSpan = bytes.extracting(frameRange)
                    guard fLen >= (RepositoryRecordBlockValidator.cidPrefixLength(in: frameSpan) ?? Int.max) else {
                        throw PublicRepositoryCARError.invalidBlockCID
                    }
                    ignoredCount &+= 1
                    continue
                }

                let bodyOffset = fStart &+ 36
                let bodyLen = fLen &- 36
                guard bodyLen <= limits.maximumRecordBlockBytes else {
                    throw PublicRepositoryCARError.blockBodyLimitExceeded
                }
                let bodyRaw = UnsafeRawBufferPointer(start: basePtr.advanced(by: bodyOffset), count: bodyLen)
                let expectedDigest = Digest32(unsafeBytes: basePtr.advanced(by: fStart &+ 4))
                let computedDigest = _PetrelFastSHA256.digest32(bodyRaw)
                guard expectedDigest == computedDigest else {
                    throw PublicRepositoryCARError.blockCIDMismatch
                }

                blockCount &+= 1
                if index[expectedDigest] == nil {
                    index[expectedDigest] = CARBlockRange(offset: bodyOffset, length: bodyLen)
                    order.append(expectedDigest)
                    let (next, overflow) = totalBodyBytes.addingReportingOverflow(bodyLen)
                    if overflow {
                        totalBodyBytesOverflowed = true
                    } else {
                        totalBodyBytes = next
                    }
                }
            }

            return IndexedInMemoryCAR(
                rootCID: root,
                rootDigest: rootDigest,
                backing: car,
                index: index,
                order: order,
                totalBodyBytes: totalBodyBytes,
                totalBodyBytesOverflowed: totalBodyBytesOverflowed
            )
        }
    }

    /// Reads a CAR archive into a block store, one block at a time.
    ///
    /// Every block is re-hashed against its CID before it is stored. Nothing
    /// about the repository is verified; use ``Repository`` for that. This is
    /// the entry point for archives that hold only part of a tree, such as
    /// the `blocks` of a `#commit` firehose event.
    ///
    /// - Parameters:
    ///   - source: The archive bytes.
    ///   - store: Receives the blocks.
    ///   - limits: Bounds on the archive.
    ///   - policy: Whether extra roots and non-repository blocks are
    ///     tolerated (the default) or refused.
    /// - Returns: The root and frame counts.
    @discardableResult
    public static func load(
        from source: any PublicRepositoryCARByteSource,
        into store: any RepositoryBlockStore,
        limits: PublicRepositoryLimits = .networkScale,
        policy: RepositoryReadPolicy = .dataModel
    ) async throws -> PublicRepositoryCARParseResult {
        try await parseIncrementally(
            from: source,
            to: RepositoryStoreFrameSink(store: store),
            limits: limits,
            policy: policy
        )
    }

    /// Encodes a small set of blocks as one CAR archive in memory: a commit
    /// diff, or a record proof.
    ///
    /// - Parameters:
    ///   - rootCID: The single root (the commit).
    ///   - blocks: The blocks, written in the order given.
    ///   - limits: Bounds on the archive.
    public static func encode(
        rootCID: CID,
        blocks: [PublicRepositoryBlock],
        limits: PublicRepositoryLimits = .standard
    ) async throws -> Data {
        let sink = DataCARByteSink()
        _ = try await write(
            rootCID: rootCID,
            blocks: ArrayCARBlockStream(blocks),
            to: sink,
            limits: limits
        )
        return await sink.data
    }

    private static func parseHeader(
        _ header: RawSpan,
        policy: RepositoryReadPolicy
    ) throws -> (commit: CID, additional: [CID]) {
        // One blessed root is by far the common case and has a single exact
        // 58-byte encoding.
        if header.byteCount == 58 {
            return (try parseCanonicalHeader(header), [])
        }
        let rootPayloads = try header.withUnsafeBytes { raw in
            let span = Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self))
            var parser = CARHeaderParser()
            return try parser.parse(from: span)
        }
        guard let first = rootPayloads.first else {
            throw PublicRepositoryCARError.invalidRootCount
        }
        guard rootPayloads.count == 1 || !policy.requiresSingleCARRoot else {
            throw PublicRepositoryCARError.invalidRootCount
        }
        let commit: CID
        do {
            commit = try CID(bytes: first.bytes)
            try PublicRepositoryCID.validate(commit)
        } catch {
            throw PublicRepositoryCARError.invalidRootCID
        }
        var additional: [CID] = []
        for payload in rootPayloads.dropFirst() {
            if let cid = try? CID(bytes: payload.bytes) {
                additional.append(cid)
            } else if !RepositoryRecordBlockValidator.isStructurallyCID(payload.bytes) {
                throw PublicRepositoryCARError.invalidRootCID
            }
        }
        return (commit, additional)
    }

    private static func parseCanonicalHeader(_ header: RawSpan) throws -> CID {
        // The blessed CID tuple is fixed-width, making the canonical one-root
        // header a single exact 58-byte schema.
        guard header.byteCount == 58 else {
            throw PublicRepositoryCARError.invalidRootCount
        }
        return try header.withUnsafeBytes { raw in
            let b = Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self))
            guard b[0] == 0xa2,
                  b[1] == 0x65,
                  b[2] == 0x72, b[3] == 0x6f, b[4] == 0x6f, b[5] == 0x74, b[6] == 0x73, // "roots"
                  b[7] == 0x81,
                  b[8] == 0xd8,
                  b[9] == 0x2a,
                  b[10] == 0x58,
                  b[11] == 0x25,
                  b[12] == 0x00,
                  b[49] == 0x67,
                  b[50] == 0x76, b[51] == 0x65, b[52] == 0x72, b[53] == 0x73,
                  b[54] == 0x69, b[55] == 0x6f, b[56] == 0x6e // "version"
            else {
                throw PublicRepositoryCARError.malformedHeader
            }
            guard b[57] == 0x01 else {
                throw PublicRepositoryCARError.unsupportedVersion
            }
            let cidRaw = RawSpan(_unsafeBytes: UnsafeRawBufferPointer(rebasing: raw[13 ..< 49]))
            let cid: CID
            do {
                cid = try CID(bytes: cidRaw)
                try PublicRepositoryCID.validate(cid)
            } catch {
                throw PublicRepositoryCARError.invalidRootCID
            }
            return cid
        }
    }
}

/// Push-style CAR v1 writer: a header, then block frames, each checked
/// against its CID and against the archive limits as it is written.
final class CARFrameWriter {
    private let sink: any PublicRepositoryCARByteSink
    private let limits: PublicRepositoryLimits
    private let maximumChunkBytes: Int
    private var total = 0
    private var count = 0

    init(
        sink: any PublicRepositoryCARByteSink,
        limits: PublicRepositoryLimits,
        maximumChunkBytes: Int = PublicRepositoryCAR.defaultMaximumChunkBytes
    ) throws {
        guard maximumChunkBytes > 0 else {
            throw PublicRepositoryCARError.invalidChunkSize
        }
        self.sink = sink
        self.limits = limits
        self.maximumChunkBytes = maximumChunkBytes
    }

    var result: PublicRepositoryCARWriteResult {
        PublicRepositoryCARWriteResult(byteCount: total, blockCount: count)
    }

    func writeHeader(rootCID: CID) async throws {
        do {
            try PublicRepositoryCID.validate(rootCID)
        } catch {
            throw PublicRepositoryCARError.invalidRootCID
        }
        let header = PublicRepositoryCAR.encodeCanonicalSingleRootHeader(rootCID)
        try await writeSegment(PublicRepositoryCAR.canonicalUnsignedVarint(UInt64(header.count)))
        try await writeSegment(header)
    }

    func writeBlock(_ block: PublicRepositoryBlock) async throws {
        try Task.checkCancellation()
        guard count < limits.maximumCARBlocks else {
            throw PublicRepositoryCARError.blockLimitExceeded
        }
        do {
            try PublicRepositoryCID.validate(block.cid)
        } catch {
            throw PublicRepositoryCARError.invalidBlockCID
        }
        do {
            try PublicRepositoryCID.validate(block.cid, blockBytes: block.bytes)
        } catch {
            throw PublicRepositoryCARError.blockCIDMismatch
        }
        guard block.bytes.count <= limits.maximumRecordBlockBytes else {
            throw PublicRepositoryCARError.blockBodyLimitExceeded
        }
        let cidBytes = block.cid.bytes
        let (frameLength, overflow) = cidBytes.count.addingReportingOverflow(block.bytes.count)
        guard !overflow else {
            throw PublicRepositoryCARError.byteLimitExceeded
        }
        try await writeSegment(PublicRepositoryCAR.canonicalUnsignedVarint(UInt64(frameLength)))
        try await writeSegment(cidBytes)
        try await writeSegment(block.bytes)
        count += 1
    }

    private func writeSegment(_ bytes: Data) async throws {
        let (nextTotal, overflow) = total.addingReportingOverflow(bytes.count)
        guard !overflow, nextTotal <= limits.maximumCARBytes else {
            throw PublicRepositoryCARError.byteLimitExceeded
        }
        var offset = 0
        while offset < bytes.count {
            try Task.checkCancellation()
            let end = min(bytes.count, offset + maximumChunkBytes)
            try await sink.write(Data(bytes[(bytes.startIndex + offset) ..< (bytes.startIndex + end)]))
            offset = end
        }
        total = nextTotal
    }
}

/// Collects block CIDs in the order a pre-order MST walk reaches them.
private actor PreorderCIDCollector {
    private(set) var ordered: [CID] = []
    private var seen = Set<CID>()

    func addNode(_ cid: CID) {
        if seen.insert(cid).inserted { ordered.append(cid) }
    }

    func addRecord(_ cid: CID) {
        if seen.insert(cid).inserted { ordered.append(cid) }
    }
}

private actor RepositoryExportBlockStream: PublicRepositoryCARBlockStream {
    private var commit: PublicRepositoryBlock?
    private let orderedCIDs: [CID]
    private let source: any PublicRepositoryBlockSource
    private var index = 0

    init(
        commit: PublicRepositoryBlock,
        orderedCIDs: [CID],
        source: any PublicRepositoryBlockSource
    ) {
        self.commit = commit
        self.orderedCIDs = orderedCIDs
        self.source = source
    }

    func nextBlock() async throws -> PublicRepositoryBlock? {
        if let commit {
            self.commit = nil
            return commit
        }
        guard index < orderedCIDs.count else { return nil }
        let cid = orderedCIDs[index]
        defer { index += 1 }
        guard let bytes = try await source.block(for: cid) else {
            throw PublicRepositoryCARError.repository(.missingBlock)
        }
        return PublicRepositoryBlock(cid: cid, bytes: bytes)
    }
}

/// Yields a fixed list of blocks.
private actor ArrayCARBlockStream: PublicRepositoryCARBlockStream {
    private let blocks: [PublicRepositoryBlock]
    private var index = 0

    init(_ blocks: [PublicRepositoryBlock]) {
        self.blocks = blocks
    }

    func nextBlock() async throws -> PublicRepositoryBlock? {
        guard index < blocks.count else { return nil }
        defer { index += 1 }
        return blocks[index]
    }
}

/// Strict parser for a CARv1 header with any number of roots:
/// `{"roots": [link, ...], "version": 1}` in canonical DAG-CBOR.
private struct CARHeaderParser: ~Copyable, ~Sendable {
    private var offset = 0

    /// Returns the binary CID of each root, in order.
    mutating func parse(from bytes: Span<UInt8>) throws -> [Data] {
        guard try readLength(major: 5, from: bytes) == 2 else {
            throw PublicRepositoryCARError.malformedHeader
        }
        try expectRootsKey(from: bytes)
        let count = try readLength(major: 4, from: bytes)
        // Each root occupies at least four bytes, which bounds the count by
        // the header size before anything is allocated.
        guard count <= (bytes.count - offset) / 4 else {
            throw PublicRepositoryCARError.malformedHeader
        }
        var roots: [Data] = []
        roots.reserveCapacity(count)
        for _ in 0 ..< count {
            guard try readLength(major: 6, from: bytes) == 42 else {
                throw PublicRepositoryCARError.malformedHeader
            }
            let length = try readLength(major: 2, from: bytes)
            guard length > 1, length <= bytes.count - offset, bytes[offset] == 0 else {
                throw PublicRepositoryCARError.invalidRootCID
            }
            let cidData = bytes.extracting((offset + 1) ..< (offset + length)).withUnsafeBytes { Data($0) }
            roots.append(cidData)
            offset += length
        }
        try expectVersionKey(from: bytes)
        guard try readLength(major: 0, from: bytes) == 1 else {
            throw PublicRepositoryCARError.unsupportedVersion
        }
        guard offset == bytes.count else {
            throw PublicRepositoryCARError.malformedHeader
        }
        return roots
    }

    private mutating func expectRootsKey(from bytes: Span<UInt8>) throws {
        guard try readLength(major: 3, from: bytes) == 5,
              offset + 5 <= bytes.count,
              bytes[offset] == 0x72, bytes[offset + 1] == 0x6f, bytes[offset + 2] == 0x6f,
              bytes[offset + 3] == 0x74, bytes[offset + 4] == 0x73 else {
            throw PublicRepositoryCARError.malformedHeader
        }
        offset += 5
    }

    private mutating func expectVersionKey(from bytes: Span<UInt8>) throws {
        guard try readLength(major: 3, from: bytes) == 7,
              offset + 7 <= bytes.count,
              bytes[offset] == 0x76, bytes[offset + 1] == 0x65, bytes[offset + 2] == 0x72,
              bytes[offset + 3] == 0x73, bytes[offset + 4] == 0x69, bytes[offset + 5] == 0x6f,
              bytes[offset + 6] == 0x6e else {
            throw PublicRepositoryCARError.malformedHeader
        }
        offset += 7
    }

    /// Reads a canonical (shortest-form) CBOR argument of the given major
    /// type. A header is at most 1,024 bytes, so two-byte arguments suffice.
    private mutating func readLength(major: UInt8, from bytes: Span<UInt8>) throws -> Int {
        guard offset < bytes.count, bytes[offset] >> 5 == major else {
            throw PublicRepositoryCARError.malformedHeader
        }
        let info = bytes[offset] & 0x1f
        offset += 1
        switch info {
        case 0 ... 23:
            return Int(info)
        case 24:
            guard offset < bytes.count, bytes[offset] >= 24 else {
                throw PublicRepositoryCARError.malformedHeader
            }
            let val = Int(bytes[offset])
            offset += 1
            return val
        case 25:
            guard bytes.count - offset >= 2 else {
                throw PublicRepositoryCARError.malformedHeader
            }
            let value = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
            guard value > 255 else {
                throw PublicRepositoryCARError.malformedHeader
            }
            offset += 2
            return value
        default:
            throw PublicRepositoryCARError.malformedHeader
        }
    }
}

private struct ImportedBlockSource: PublicRepositoryBlockSource {
    let storage: [CID: Data]

    func block(for cid: CID) async throws -> Data? {
        storage[cid]
    }
}

private actor InMemoryImportFrameSink: PublicRepositoryCARFrameSink {
    private(set) var blocks: [CID: Data] = [:]
    private var rootCID: CID?

    func receiveHeader(rootCID: CID, receivedByteCount _: Int) async throws {
        if let existing = self.rootCID, existing != rootCID {
            throw PublicRepositoryCARError.malformedHeader
        }
        self.rootCID = rootCID
    }

    func receiveBlock(
        _ block: PublicRepositoryBlock,
        receivedByteCount _: Int,
        frameCount _: Int
    ) async throws {
        if let existing = blocks[block.cid] {
            guard existing == block.bytes else {
                throw PublicRepositoryCARError.duplicateBlockConflict
            }
        } else {
            blocks[block.cid] = block.bytes
        }
    }
}

private struct StreamingCARInput: ~Copyable, ~Sendable {
    static let maximumHeaderBytes = 1_024
    static let readChunkBytes = 64 * 1_024

    private let source: any PublicRepositoryCARByteSource
    private let maximumBytes: Int
    private var buffer = Data()
    private var offset = 0
    private var receivedBytes = 0
    private var reachedEnd = false

    init(source: any PublicRepositoryCARByteSource, maximumBytes: Int) {
        self.source = source
        self.maximumBytes = maximumBytes
    }

    var receivedByteCount: Int { receivedBytes }

    mutating func readCanonicalVarint() async throws -> UInt64 {
        guard let value = try await readCanonicalVarintOrEOF() else {
            throw PublicRepositoryCARError.malformedVarint
        }
        return value
    }

    mutating func readCanonicalVarintOrEOF() async throws -> UInt64? {
        guard let first = try await readByteOrEOF() else { return nil }
        var value = UInt64(first & 0x7f)
        var shift: UInt64 = 7
        var byte = first
        var bytesRead = 1
        while byte & 0x80 != 0 {
            guard bytesRead < 10, shift < 64 else {
                throw PublicRepositoryCARError.malformedVarint
            }
            guard let next = try await readByteOrEOF() else {
                throw PublicRepositoryCARError.malformedVarint
            }
            byte = next
            bytesRead += 1
            let portion = UInt64(byte & 0x7f)
            guard shift < 63 || portion <= 1 else {
                throw PublicRepositoryCARError.malformedVarint
            }
            value |= portion << shift
            shift += 7
        }
        if bytesRead > 1 && byte == 0x00 {
            throw PublicRepositoryCARError.nonCanonicalVarint
        }
        return value
    }

    mutating func readExactly(_ count: Int) async throws -> Data {
        guard count >= 0 else {
            throw PublicRepositoryCARError.malformedFrame
        }
        while availableBytes < count {
            guard try await fill(maximumBytes: min(Self.readChunkBytes, count - availableBytes)) else {
                throw PublicRepositoryCARError.malformedFrame
            }
        }
        let start = buffer.startIndex + offset
        let result = Data(buffer[start ..< start + count])
        offset += count
        compactIfNeeded()
        return result
    }

    private var availableBytes: Int { buffer.count - offset }

    private mutating func readByteOrEOF() async throws -> UInt8? {
        while availableBytes == 0 {
            guard try await fill(maximumBytes: 1) else { return nil }
        }
        let byte = buffer[buffer.startIndex + offset]
        offset += 1
        compactIfNeeded()
        return byte
    }

    private mutating func fill(maximumBytes requested: Int) async throws -> Bool {
        guard !reachedEnd else { return false }
        let remaining = maximumBytes - receivedBytes
        if remaining == 0 {
            guard let overflow = try await source.read(maximumBytes: 1) else {
                reachedEnd = true
                return false
            }
            guard !overflow.isEmpty, overflow.count <= 1 else {
                throw PublicRepositoryCARError.malformedFrame
            }
            throw PublicRepositoryCARError.byteLimitExceeded
        }
        let requested = max(1, min(requested, remaining))
        guard let chunk = try await source.read(maximumBytes: requested) else {
            reachedEnd = true
            return false
        }
        guard !chunk.isEmpty, chunk.count <= requested else {
            throw PublicRepositoryCARError.malformedFrame
        }
        let (newTotal, overflow) = receivedBytes.addingReportingOverflow(chunk.count)
        guard !overflow, newTotal <= maximumBytes else {
            throw PublicRepositoryCARError.byteLimitExceeded
        }
        if offset == buffer.count {
            buffer = chunk
            offset = 0
        } else {
            buffer.append(chunk)
        }
        receivedBytes = newTotal
        return true
    }

    private mutating func compactIfNeeded() {
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        } else if offset >= Self.readChunkBytes {
            buffer = Data(buffer[(buffer.startIndex + offset)...])
            offset = 0
        }
    }
}
