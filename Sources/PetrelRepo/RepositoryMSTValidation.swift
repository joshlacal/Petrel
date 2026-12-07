// The topology invariants in this file are based on
// bluesky-social/atproto@3f6c96d5d2d25438bd40fa89d6ecc37865f8e354
// packages/repo/src/mst/{mst,util}.ts, used under the repository's
// MIT OR Apache-2.0 notice policy recorded in THIRD_PARTY_NOTICES.md.
// The hostile-input checks are additions.

import Foundation
import Petrel

public enum RepositoryMSTValidationError: Error, Sendable, Equatable {
    case unsupportedCID
    case missingBlock
    case blockCIDMismatch
    case invalidNodeSchema
    case invalidEntrySchema
    case nonCanonicalNode
    case invalidCIDLink
    case invalidPrefixCompression
    case keysNotStrictlyIncreasing
    case invalidPath
    case leafLayerMismatch
    case subtreeOutOfRange
    case invalidLayer
    case invalidEmptyTopology
    case repeatedNode
    case missingRecordBlock
    case recordBlockCIDMismatch
    case recordBlockTooLarge
    case invalidRecordBlock
    case nodeLimitExceeded
    case entryLimitExceeded
    /// The repository presents more live records than the public read surface
    /// will admit. Distinct from ``nodeLimitExceeded``, which bounds one
    /// block's topology: this bounds the whole repository.
    case recordLimitExceeded
    case cborDepthLimitExceeded
    case invalidReachableRepositoryByteBudget
    case reachableRepositoryByteLimitExceeded
    /// A record contains a `cid-link` that is structurally a CID but in a
    /// format this library cannot represent as a value. The record's bytes
    /// are intact and can still be exported; only decoding it to a value
    /// fails.
    case unsupportedRecordLink
}

public struct ValidatedPublicRepositoryMST: Sendable, Equatable {
    public let rootCID: CID
    public let rootLayer: Int
    public let leaves: [RepositoryMSTLeaf]
    public let reachableMSTBlocks: [CID: Data]
    public let reachableRecordCIDs: Set<CID>
    public let reachableRepositoryByteCount: Int
    let orderedBlockCIDs: [CID]
}

public enum PublicRepositoryReachableBlockKind: String, Sendable, Equatable {
    case mst
    case record
}

/// Durable import validators use this sink to externalize the verified
/// projection. Calls carry identifiers only; block bodies remain in the
public protocol PublicRepositoryReachableProjectionSink: Sendable {
    func recordReachableBlock(
        cid: CID,
        kind: PublicRepositoryReachableBlockKind
    ) async throws
    func recordReachableBlock(
        cid: CID,
        kind: PublicRepositoryReachableBlockKind,
        bytes: Data?
    ) async throws
    func recordRepositoryIndex(path: PublicRepositoryPath, recordCID: CID) async throws
}

extension PublicRepositoryReachableProjectionSink {
    public func recordReachableBlock(
        cid: CID,
        kind: PublicRepositoryReachableBlockKind,
        bytes: Data?
    ) async throws {
        try await recordReachableBlock(cid: cid, kind: kind)
    }
}

public struct ValidatedPublicRepositoryProjection: Sendable, Equatable {
    public let rootCID: CID
    public let rootLayer: Int
    public let mstBlockCount: Int
    public let recordBlockCount: Int
    public let recordCount: Int
    public let reachableRepositoryByteCount: Int
}

public enum RepositoryMSTValidation {
    /// Applies the same canonical AT data-model and path `$type` validation
    /// used for every reachable MST record to a single public read result.
    public static func validateRecordBlock(
        _ bytes: Data,
        for path: PublicRepositoryPath,
        limits: PublicRepositoryLimits = .standard,
        policy: RepositoryReadPolicy = .strict
    ) throws {
        guard bytes.count <= limits.maximumRecordBlockBytes else {
            throw RepositoryMSTValidationError.recordBlockTooLarge
        }
        try RepositoryRecordBlockValidator.validate(
            bytes,
            expectedType: path.collection,
            maximumDepth: limits.maximumCBORNestingDepth,
            policy: policy
        )
    }

    /// Converts canonical repository DAG-CBOR directly into the AT data-model
    /// container used by generated XRPC outputs. The repository validator is
    /// the decoder, so no JSON bridge can stringify integers or rewrite
    /// links/bytes.
    public static func decodeRecordBlock(
        _ bytes: Data,
        for path: PublicRepositoryPath,
        limits: PublicRepositoryLimits = .standard,
        policy: RepositoryReadPolicy = .strict
    ) throws -> ATProtoData {
        guard bytes.count <= limits.maximumRecordBlockBytes else {
            throw RepositoryMSTValidationError.recordBlockTooLarge
        }
        return try RepositoryRecordBlockValidator.decode(
            bytes,
            expectedType: path.collection,
            maximumDepth: limits.maximumCBORNestingDepth,
            policy: policy
        )
    }

    /// Walks the whole tree from `rootCID`, checking every node and record,
    /// and returns the leaves and reachable blocks in memory.
    ///
    /// This holds every leaf and every MST node at once. For repositories
    /// with millions of records use ``Repository``, which verifies with
    /// memory proportional to the tree's depth.
    public static func validate(
        rootCID: CID, blocks: any PublicRepositoryBlockSource,
        limits: PublicRepositoryLimits = .standard,
        maximumReachableRepositoryBytes: Int? = nil,
        policy: RepositoryReadPolicy = .strict
    ) async throws -> ValidatedPublicRepositoryMST {
        let collector = ValidationCollector()
        let projection = try await validateProjection(rootCID: rootCID, blocks: blocks, projection: collector,
            limits: limits, maximumReachableRepositoryBytes: maximumReachableRepositoryBytes, policy: policy)
        let snapshot = await collector.snapshot()
        return .init(rootCID: projection.rootCID, rootLayer: projection.rootLayer,
            leaves: snapshot.leaves, reachableMSTBlocks: snapshot.mstBlocks,
            reachableRecordCIDs: snapshot.recordCIDs,
            reachableRepositoryByteCount: projection.reachableRepositoryByteCount,
            orderedBlockCIDs: snapshot.orderedCIDs)
    }

    static func validate(
        rootCID: CID, blocks: any PublicRepositoryBlockSource, limits: PublicRepositoryLimits,
        maximumReachableRepositoryBytes: Int? = nil,
        maximumMSTNodesOverride: Int? = nil,
        maximumMSTEntriesPerNodeOverride: Int? = nil,
        policy: RepositoryReadPolicy = .strict
    ) async throws -> ValidatedPublicRepositoryMST {
        let collector = ValidationCollector()
        let projection = try await run(rootCID: rootCID, blocks: blocks, projection: collector, limits: limits,
            policy: policy,
            maximumReachableRepositoryBytes: maximumReachableRepositoryBytes,
            maximumMSTNodes: maximumMSTNodesOverride ?? limits.maximumMSTNodes,
            maximumMSTEntries: maximumMSTEntriesPerNodeOverride ?? limits.maximumMSTEntriesPerNode)
        let snapshot = await collector.snapshot()
        return .init(rootCID: projection.rootCID, rootLayer: projection.rootLayer,
            leaves: snapshot.leaves, reachableMSTBlocks: snapshot.mstBlocks,
            reachableRecordCIDs: snapshot.recordCIDs,
            reachableRepositoryByteCount: projection.reachableRepositoryByteCount,
            orderedBlockCIDs: snapshot.orderedCIDs)
    }

    public static func validateProjection(
        rootCID: CID, blocks: any PublicRepositoryBlockSource,
        projection: any PublicRepositoryReachableProjectionSink,
        limits: PublicRepositoryLimits = .standard,
        maximumReachableRepositoryBytes: Int? = nil,
        policy: RepositoryReadPolicy = .strict
    ) async throws -> ValidatedPublicRepositoryProjection {
        try await run(rootCID: rootCID, blocks: blocks, projection: projection, limits: limits,
            policy: policy,
            maximumReachableRepositoryBytes: maximumReachableRepositoryBytes,
            maximumMSTNodes: limits.maximumMSTNodes,
            maximumMSTEntries: limits.maximumMSTEntriesPerNode)
    }

    private static func run(
        rootCID: CID, blocks: any PublicRepositoryBlockSource,
        projection: any PublicRepositoryReachableProjectionSink,
        limits: PublicRepositoryLimits, policy: RepositoryReadPolicy,
        maximumReachableRepositoryBytes: Int?,
        maximumMSTNodes: Int, maximumMSTEntries: Int
    ) async throws -> ValidatedPublicRepositoryProjection {
        let mstOptions = policy.mstOptions
        do { try PublicRepositoryCID.validate(rootCID) }
        catch { throw RepositoryMSTValidationError.unsupportedCID }
        guard limits.maximumCBORNestingDepth >= 3 else { throw RepositoryMSTValidationError.cborDepthLimitExceeded }
        let maximumBytes = maximumReachableRepositoryBytes ?? limits.maximumCARBytes
        guard maximumBytes >= 0, maximumBytes <= limits.maximumCARBytes else {
            throw RepositoryMSTValidationError.invalidReachableRepositoryByteBudget
        }
        struct WorkItem {
            let cid: CID; let lower: Data?; let upper: Data?
            let expectedLayer: Int?; let isRoot: Bool
        }
        var work = [WorkItem(cid: rootCID, lower: nil, upper: nil, expectedLayer: nil, isRoot: true)]
        var cursor = 0
        var referenced: Set<CID> = [rootCID], seen = Set<CID>()
        var leaves: [RepositoryMSTLeaf] = [], keys: [Data] = []
        var records = Set<CID>(), recordOrder: [CID] = []
        var bytesTotal = 0, rootLayer: Int?
        while cursor < work.count {
            try Task.checkCancellation()
            let item = work[cursor]; cursor += 1
            guard seen.insert(item.cid).inserted else { throw RepositoryMSTValidationError.repeatedNode }
            guard seen.count <= maximumMSTNodes else { throw RepositoryMSTValidationError.nodeLimitExceeded }
            let bytes = try await requiredBlock(item.cid, from: blocks)
            do { try PublicRepositoryCID.validate(item.cid, blockBytes: bytes) }
            catch PublicRepositoryDomainError.unsupportedCID { throw RepositoryMSTValidationError.unsupportedCID }
            catch { throw RepositoryMSTValidationError.blockCIDMismatch }
            bytesTotal = try adding(bytes.count, to: bytesTotal, maximum: maximumBytes)
            let (node, nodeLeaves) = try RepositoryMSTCodec.decodeWithLeaves(bytes, options: mstOptions)
            guard node.entries.count <= maximumMSTEntries else { throw RepositoryMSTValidationError.entryLimitExceeded }
            let layer: Int
            if let first = nodeLeaves.first {
                layer = first.path.keyDepth
                guard (0 ... 128).contains(layer) else { throw RepositoryMSTValidationError.invalidLayer }
                if let expected = item.expectedLayer, layer != expected { throw RepositoryMSTValidationError.invalidLayer }
                guard nodeLeaves.allSatisfy({ $0.path.keyDepth == layer }) else { throw RepositoryMSTValidationError.leafLayerMismatch }
            } else if item.isRoot {
                guard node.leftTreeCID == nil, bytes == PublicRepositoryGenesisCodec.canonicalEmptyMST else {
                    throw RepositoryMSTValidationError.invalidEmptyTopology
                }
                layer = 0
            } else {
                guard let expected = item.expectedLayer, expected > 0, node.leftTreeCID != nil else {
                    throw RepositoryMSTValidationError.invalidEmptyTopology
                }
                layer = expected
            }
            if item.isRoot { rootLayer = layer }
            try await projection.recordReachableBlock(cid: item.cid, kind: .mst, bytes: bytes)
            if nodeLeaves.isEmpty {
                if let left = node.leftTreeCID {
                    guard referenced.insert(left).inserted else { throw RepositoryMSTValidationError.repeatedNode }
                    work.append(.init(cid: left, lower: item.lower, upper: item.upper, expectedLayer: layer - 1, isRoot: false))
                }
                continue
            }
            for leaf in nodeLeaves {
                let key = leaf.path.mstKeyBytes
                guard isInside(key, lower: item.lower, upper: item.upper) else { throw RepositoryMSTValidationError.subtreeOutOfRange }
                guard leaves.count < limits.maximumRepositoryRecords else { throw RepositoryMSTValidationError.recordLimitExceeded }
                keys.append(key); leaves.append(leaf)
                // A leaf that links its record through a non-blessed CID is
                // retained as a link (the policy allowed it to be read), but
                // its block cannot be checked: SHA-256 DAG-CBOR is the only
                // record form this library can hash and decode.
                guard leaf.recordCID.blessedKind == .dagCBOR else { continue }
                if records.insert(leaf.recordCID).inserted { recordOrder.append(leaf.recordCID) }
            }
            guard layer > 0 || (node.leftTreeCID == nil && nodeLeaves.allSatisfy { $0.rightTreeCID == nil }) else {
                throw RepositoryMSTValidationError.invalidLayer
            }
            if let left = node.leftTreeCID {
                guard referenced.insert(left).inserted else { throw RepositoryMSTValidationError.repeatedNode }
                work.append(.init(cid: left, lower: item.lower, upper: nodeLeaves[0].path.mstKeyBytes, expectedLayer: layer - 1, isRoot: false))
            }
            for index in nodeLeaves.indices {
                guard let right = nodeLeaves[index].rightTreeCID else { continue }
                guard referenced.insert(right).inserted else { throw RepositoryMSTValidationError.repeatedNode }
                work.append(.init(cid: right, lower: nodeLeaves[index].path.mstKeyBytes,
                    upper: index + 1 < nodeLeaves.count ? nodeLeaves[index + 1].path.mstKeyBytes : item.upper,
                    expectedLayer: layer - 1, isRoot: false))
            }
        }
        var expected: [CID: Set<String>] = [:]
        for leaf in leaves where leaf.recordCID.blessedKind == .dagCBOR {
            expected[leaf.recordCID, default: []].insert(leaf.path.collection)
        }
        for cid in recordOrder {
            try Task.checkCancellation()
            guard let data = try await blocks.block(for: cid) else { throw RepositoryMSTValidationError.missingRecordBlock }
            do { try PublicRepositoryCID.validate(cid, blockBytes: data) }
            catch PublicRepositoryDomainError.unsupportedCID { throw RepositoryMSTValidationError.unsupportedCID }
            catch { throw RepositoryMSTValidationError.recordBlockCIDMismatch }
            guard data.count <= limits.maximumRecordBlockBytes else { throw RepositoryMSTValidationError.recordBlockTooLarge }
            bytesTotal = try adding(data.count, to: bytesTotal, maximum: maximumBytes)
            guard let collections = expected[cid] else { throw RepositoryMSTValidationError.missingRecordBlock }
            for collection in collections {
                do { try RepositoryRecordBlockValidator.validate(data, expectedType: collection, maximumDepth: limits.maximumCBORNestingDepth, policy: policy) }
                catch { throw RepositoryMSTValidationError.invalidRecordBlock }
            }
            try await projection.recordReachableBlock(cid: cid, kind: .record, bytes: data)
        }
        leaves = Self.sortedByMSTKey(leaves, keys: keys)
        for pair in zip(leaves, leaves.dropFirst()) {
            guard RepositoryMSTCodec.lexicographicallyPrecedes(pair.0.path.mstKeyBytes, pair.1.path.mstKeyBytes) else {
                throw RepositoryMSTValidationError.keysNotStrictlyIncreasing
            }
        }
        if let collector = projection as? ValidationCollector { await collector.setLeaves(leaves) }
        for leaf in leaves { try await projection.recordRepositoryIndex(path: leaf.path, recordCID: leaf.recordCID) }
        guard let rootLayer else { throw RepositoryMSTValidationError.missingBlock }
        return .init(rootCID: rootCID, rootLayer: rootLayer, mstBlockCount: seen.count,
            recordBlockCount: records.count, recordCount: leaves.count, reachableRepositoryByteCount: bytesTotal)
    }

    private static func requiredBlock(
        _ cid: CID,
        from blocks: any PublicRepositoryBlockSource
    ) async throws -> Data {
        guard let bytes = try await blocks.block(for: cid) else {
            throw RepositoryMSTValidationError.missingBlock
        }
        return bytes
    }

    /// Orders leaves by their canonical MST key without re-encoding a key on
    /// every comparison. The previous comparator built two `Data` values per
    /// comparison, so a repository-sized sort allocated on the order of
    /// `2 · n · log n` times; the keys are already known here.
    ///
    /// `keys[i]` must be the UTF-8 MST key of `leaves[i]`; both arrays are
    /// appended to together at the single call site in each validator.
    private static func sortedByMSTKey(
        _ leaves: [RepositoryMSTLeaf],
        keys: [Data]
    ) -> [RepositoryMSTLeaf] {
        precondition(leaves.count == keys.count)
        return zip(keys, leaves)
            .sorted { RepositoryMSTCodec.lexicographicallyPrecedes($0.0, $1.0) }
            .map(\.1)
    }

    private static func isInside(_ key: Data, lower: Data?, upper: Data?) -> Bool {
        if let lower, !RepositoryMSTCodec.lexicographicallyPrecedes(lower, key) { return false }
        if let upper, !RepositoryMSTCodec.lexicographicallyPrecedes(key, upper) { return false }
        return true
    }

    private static func adding(_ count: Int, to total: Int, maximum: Int) throws -> Int {
        let (result, overflow) = total.addingReportingOverflow(count)
        guard !overflow, count >= 0, result <= maximum else {
            throw RepositoryMSTValidationError.reachableRepositoryByteLimitExceeded
        }
        return result
    }
}

private actor ValidationCollector: PublicRepositoryReachableProjectionSink {
    struct Snapshot {
        var mstBlocks: [CID: Data] = [:]
        var recordCIDs = Set<CID>()
        var leaves: [RepositoryMSTLeaf] = []
        var orderedCIDs: [CID] = []
        var rootLayer: Int?
        var bytes = 0
    }
    private var state = Snapshot()

    func recordReachableBlock(cid: CID, kind: PublicRepositoryReachableBlockKind) async throws {
        state.orderedCIDs.append(cid)
        if kind == .record {
            state.recordCIDs.insert(cid)
        }
    }
    func recordReachableBlock(cid: CID, kind: PublicRepositoryReachableBlockKind, bytes: Data?) async throws {
        state.orderedCIDs.append(cid)
        if kind == .mst, let bytes {
            state.mstBlocks[cid] = bytes
        } else if kind == .record {
            state.recordCIDs.insert(cid)
        }
    }
    func setLeaves(_ leaves: [RepositoryMSTLeaf]) { state.leaves = leaves }
    func recordRepositoryIndex(path: PublicRepositoryPath, recordCID: CID) async throws {}
    func snapshot() -> Snapshot { state }
}

/// Strict, allocation-bounded validation of the AT data model as it appears
/// in a record block. Canonical DAG-CBOR (shortest integers and lengths,
/// definite lengths, sorted unique map keys, no floats, no tag but 42) is
/// always enforced; ``RepositoryReadPolicy`` decides the rest.
struct RepositoryRecordBlockValidator: ~Copyable, ~Sendable {
    /// Under the strict policy, keeps a single untrusted DAG-CBOR container
    /// from reserving a disproportionate amount of memory even when its
    /// declared count is consistent with the enclosing record's byte budget.
    /// The data-model policy has no such rule to apply (the data model does
    /// not limit container sizes), so there the count is bounded only by the
    /// bytes that remain in the block, which the block-size limit bounds.
    private static let strictMaximumContainerElementCount = 65_536

    private var maximumContainerElementCount: Int {
        policy.requiresSafeIntegers ? Self.strictMaximumContainerElementCount : Int.max
    }

    private let policy: RepositoryReadPolicy
    /// `false` while only checking validity: a link in a format `CID` cannot
    /// hold is then skipped instead of refused.
    private let materializes: Bool
    private var offset = 0
    private var topLevelType: String?
    private var topLevelTypeStart = -1
    private var topLevelTypeEnd = -1

    private init(policy: RepositoryReadPolicy, materializes: Bool) {
        self.policy = policy
        self.materializes = materializes
    }

    static func validate(
        _ data: Data,
        expectedType: String,
        maximumDepth: Int,
        policy: RepositoryReadPolicy
    ) throws {
        try validate(data.bytes, expectedType: expectedType, maximumDepth: maximumDepth, policy: policy)
    }

    static func validate(
        _ rawBytes: RawSpan,
        expectedType: String,
        maximumDepth: Int,
        policy: RepositoryReadPolicy
    ) throws {
        if try expectedType.utf8.withContiguousStorageIfAvailable({ buf -> Bool in
            try validate(
                rawBytes,
                expectedTypeBytes: buf.span,
                maximumDepth: maximumDepth,
                policy: policy
            )
            return true
        }) != nil {
            return
        }
        var owned = expectedType
        try owned.withUTF8 { buf in
            try validate(
                rawBytes,
                expectedTypeBytes: buf.span,
                maximumDepth: maximumDepth,
                policy: policy
            )
        }
    }

    /// Zero-allocation record block validator: validates canonical DAG-CBOR, UTF-8, and
    /// `$type == expectedTypeBytes` directly over raw bytes without allocating a `String`.
    static func validate(
        _ rawBytes: RawSpan,
        expectedTypeBytes: Span<UInt8>,
        maximumDepth: Int,
        policy: RepositoryReadPolicy
    ) throws {
        try rawBytes.withUnsafeBytes { rawBuf in
            guard !rawBuf.isEmpty else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            let bytes = Span<UInt8>(_unsafeElements: rawBuf.bindMemory(to: UInt8.self))
            var parser = Self(policy: policy, materializes: false)
            try parser.validateMapOnly(in: bytes, depth: 1, maximumDepth: maximumDepth, captureType: true)
            let typeLen = parser.topLevelTypeEnd - parser.topLevelTypeStart
            guard parser.offset == bytes.count, parser.topLevelTypeStart >= 0, typeLen > 0 else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            if policy.requiresRecordTypeToMatchCollection {
                guard typeLen == expectedTypeBytes.count else {
                    throw RepositoryMSTValidationError.invalidRecordBlock
                }
                let matches = expectedTypeBytes.withUnsafeBytes { expectedRaw in
                    guard let a = rawBuf.baseAddress, let b = expectedRaw.baseAddress else {
                        return typeLen == 0
                    }
                    return memcmp(a.advanced(by: parser.topLevelTypeStart), b, typeLen) == 0
                }
                guard matches else {
                    throw RepositoryMSTValidationError.invalidRecordBlock
                }
            }
        }
    }

    static func decode(
        _ data: Data,
        expectedType: String,
        maximumDepth: Int,
        policy: RepositoryReadPolicy
    ) throws -> ATProtoData {
        try run(
            data.bytes, expectedType: expectedType, maximumDepth: maximumDepth,
            policy: policy, materializes: true
        )
    }

    /// Decodes a DAG-CBOR map that is not a record: no `$type` is required.
    static func decodeObject(
        _ data: Data,
        maximumDepth: Int,
        policy: RepositoryReadPolicy
    ) throws -> ATProtoData {
        try data.bytes.withUnsafeBytes { rawBuf in
            guard !rawBuf.isEmpty else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            let bytes = Span<UInt8>(_unsafeElements: rawBuf.bindMemory(to: UInt8.self))
            var parser = Self(policy: policy, materializes: true)
            let value = try parser.readMap(in: bytes, depth: 1, maximumDepth: maximumDepth, captureType: false)
            guard parser.offset == bytes.count else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            return .object(value)
        }
    }

    /// Decodes a DAG-CBOR map directly into `PublicRecordValue.object` in one pass.
    static func decodePublicRecordObject(
        _ data: Data,
        maximumDepth: Int,
        policy: RepositoryReadPolicy
    ) throws -> PublicRecordValue {
        try data.bytes.withUnsafeBytes { rawBuf in
            guard !rawBuf.isEmpty else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            let bytes = Span<UInt8>(_unsafeElements: rawBuf.bindMemory(to: UInt8.self))
            var parser = Self(policy: policy, materializes: true)
            let fields = try parser.readPublicRecordMap(in: bytes, depth: 1, maximumDepth: maximumDepth)
            guard parser.offset == bytes.count else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            return .object(fields)
        }
    }

    private static func run(
        _ rawBytes: RawSpan,
        expectedType: String,
        maximumDepth: Int,
        policy: RepositoryReadPolicy,
        materializes: Bool
    ) throws -> ATProtoData {
        try rawBytes.withUnsafeBytes { rawBuf in
            guard !rawBuf.isEmpty else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            let bytes = Span<UInt8>(_unsafeElements: rawBuf.bindMemory(to: UInt8.self))
            var parser = Self(policy: policy, materializes: materializes)
            let value = try parser.readMap(
                in: bytes,
                depth: 1,
                maximumDepth: maximumDepth,
                captureType: true
            )
            guard parser.offset == bytes.count, let type = parser.topLevelType, !type.isEmpty else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            if policy.requiresRecordTypeToMatchCollection, type != expectedType {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            return .object(value)
        }
    }

    /// Whether `bytes` are exactly one binary CID, whatever its codec or
    /// hash.
    static func isStructurallyCID(_ bytes: Data) -> Bool {
        isStructurallyCID(bytes.bytes)
    }

    static func isStructurallyCID(_ bytes: RawSpan) -> Bool {
        cidPrefixLength(in: bytes) == bytes.byteCount
    }

    /// The length of the binary CID `bytes` begin with, or `nil` if they do
    /// not begin with one. Recognizes CIDv1 (`0x01`, codec varint, multihash)
    /// and CIDv0 (a bare SHA-256 multihash) without needing to know the
    /// codec or the hash function.
    static func cidPrefixLength(in bytes: Data) -> Int? {
        cidPrefixLength(in: bytes.bytes)
    }

    static func cidPrefixLength(in bytes: RawSpan) -> Int? {
        bytes.withUnsafeBytes { rawBuf in
            let span = Span<UInt8>(_unsafeElements: rawBuf.bindMemory(to: UInt8.self))
            return cidPrefixLength(in: span)
        }
    }

    static func cidPrefixLength(in bytes: Span<UInt8>) -> Int? {
        let scanCount = min(bytes.count, 1_100)
        func varint(_ offset: inout Int) -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while offset < scanCount, shift < 63 {
                let byte = bytes[offset]
                offset += 1
                value |= UInt64(byte & 0x7f) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
            }
            return nil
        }
        if scanCount >= 34, bytes[0] == 0x12, bytes[1] == 0x20 { return 34 }
        var offset = 0
        guard varint(&offset) == 1,
              varint(&offset) != nil,
              varint(&offset) != nil,
              let length = varint(&offset),
              length > 0, length <= 1_024,
              bytes.count - offset >= Int(length) else {
            return nil
        }
        return offset + Int(length)
    }

    private mutating func readValue(
        in bytes: Span<UInt8>,
        depth: Int,
        maximumDepth: Int
    ) throws -> ATProtoData {
        guard offset < bytes.count else { throw RepositoryMSTValidationError.invalidRecordBlock }
        switch bytes[offset] >> 5 {
        case 0:
            let value = try readArgument(in: bytes, major: 0)
            let maximum = policy.requiresSafeIntegers
                ? UInt64(PublicRepositoryRecordCodec.maximumSafeInteger)
                : UInt64(Int64.max)
            guard value <= maximum else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            return .integer(Int(value))
        case 1:
            let value = try readArgument(in: bytes, major: 1)
            let maximum = policy.requiresSafeIntegers
                ? UInt64(-PublicRepositoryRecordCodec.minimumSafeInteger) - 1
                : UInt64(Int64.max)
            guard value <= maximum else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            return .integer(-1 - Int(value))
        case 2:
            return .bytes(Bytes(data: try readData(in: bytes, major: 2)))
        case 3:
            return .string(try readText(in: bytes))
        case 4:
            guard depth < maximumDepth else { throw RepositoryMSTValidationError.invalidRecordBlock }
            let count = try readLength(in: bytes, major: 4)
            guard count <= maximumContainerElementCount,
                  count <= bytes.count - offset else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            var values: [ATProtoData] = []
            values.reserveCapacity(count)
            for _ in 0 ..< count {
                values.append(try readValue(
                    in: bytes,
                    depth: depth + 1,
                    maximumDepth: maximumDepth
                ))
            }
            return .array(values)
        case 5:
            guard depth < maximumDepth else { throw RepositoryMSTValidationError.invalidRecordBlock }
            return .object(try readMap(
                in: bytes,
                depth: depth + 1,
                maximumDepth: maximumDepth,
                captureType: false
            ))
        case 6:
            guard try readArgument(in: bytes, major: 6) == 42 else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            guard offset < bytes.count, bytes[offset] >> 5 == 2 else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            let payloadLen = try readLength(in: bytes, major: 2)
            guard payloadLen > 1, payloadLen <= bytes.count - offset, bytes[offset] == 0 else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            let cidSlice = bytes.extracting((offset + 1) ..< (offset + payloadLen))
            offset += payloadLen
            if let cid = cidSlice.withUnsafeBytes({ try? CID(bytes: RawSpan(_unsafeBytes: $0)) }) {
                guard cid.isBlessed || !policy.requiresBlessedLinksInRecords else {
                    throw RepositoryMSTValidationError.invalidRecordBlock
                }
                return .link(ATProtoLink(cid: cid))
            }
            guard !policy.requiresBlessedLinksInRecords,
                  Self.cidPrefixLength(in: cidSlice) == cidSlice.count else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            guard !materializes else {
                throw RepositoryMSTValidationError.unsupportedRecordLink
            }
            return .null
        case 7:
            let byte = bytes[offset]
            guard byte == 0xf4 || byte == 0xf5 || byte == 0xf6 else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            offset += 1
            switch byte {
            case 0xf4: return .bool(false)
            case 0xf5: return .bool(true)
            default: return .null
            }
        default:
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
    }

    private mutating func readMap(
        in bytes: Span<UInt8>,
        depth: Int,
        maximumDepth: Int,
        captureType: Bool
    ) throws -> [String: ATProtoData] {
        let count = try readLength(in: bytes, major: 5)
        guard count <= maximumContainerElementCount,
              count <= (bytes.count - offset) / 2 else {
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
        var prevKeyStart = -1
        var prevKeyEnd = -1
        var sawType = false
        var values: [String: ATProtoData] = [:]
        values.reserveCapacity(count)
        for _ in 0 ..< count {
            let (key, keyStart, keyEnd) = try readTextWithSpan(in: bytes)
            if prevKeyStart >= 0 {
                guard canonicalSpanPrecedes(in: bytes, prevKeyStart, prevKeyEnd, keyStart, keyEnd) else {
                    throw RepositoryMSTValidationError.invalidRecordBlock
                }
            }
            prevKeyStart = keyStart
            prevKeyEnd = keyEnd
            if captureType, key == "$type" {
                guard !sawType else { throw RepositoryMSTValidationError.invalidRecordBlock }
                let typeVal = try readText(in: bytes)
                topLevelType = typeVal
                values[key] = .string(typeVal)
                sawType = true
            } else {
                values[key] = try readValue(
                    in: bytes,
                    depth: depth,
                    maximumDepth: maximumDepth
                )
            }
        }
        if captureType, !sawType {
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
        return values
    }

    private mutating func readPublicRecordMap(
        in bytes: Span<UInt8>,
        depth: Int,
        maximumDepth: Int
    ) throws -> [String: PublicRecordValue] {
        let count = try readLength(in: bytes, major: 5)
        guard count <= maximumContainerElementCount,
              count <= (bytes.count - offset) / 2 else {
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
        var prevKeyStart = -1
        var prevKeyEnd = -1
        var values: [String: PublicRecordValue] = [:]
        values.reserveCapacity(count)
        for _ in 0 ..< count {
            let (key, keyStart, keyEnd) = try readTextWithSpan(in: bytes)
            if prevKeyStart >= 0 {
                guard canonicalSpanPrecedes(in: bytes, prevKeyStart, prevKeyEnd, keyStart, keyEnd) else {
                    throw RepositoryMSTValidationError.invalidRecordBlock
                }
            }
            prevKeyStart = keyStart
            prevKeyEnd = keyEnd
            values[key] = try readPublicRecordValue(in: bytes, depth: depth, maximumDepth: maximumDepth)
        }
        return values
    }

    private mutating func readPublicRecordValue(
        in bytes: Span<UInt8>,
        depth: Int,
        maximumDepth: Int
    ) throws -> PublicRecordValue {
        guard offset < bytes.count else { throw RepositoryMSTValidationError.invalidRecordBlock }
        switch bytes[offset] >> 5 {
        case 0:
            let value = try readArgument(in: bytes, major: 0)
            let maximum = policy.requiresSafeIntegers
                ? UInt64(PublicRepositoryRecordCodec.maximumSafeInteger)
                : UInt64(Int64.max)
            guard value <= maximum else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            return .integer(Int(value))
        case 1:
            let value = try readArgument(in: bytes, major: 1)
            let maximum = policy.requiresSafeIntegers
                ? UInt64(-PublicRepositoryRecordCodec.minimumSafeInteger) - 1
                : UInt64(Int64.max)
            guard value <= maximum else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            return .integer(-1 - Int(value))
        case 2:
            return .bytes(try readData(in: bytes, major: 2))
        case 3:
            return .string(try readText(in: bytes))
        case 4:
            guard depth < maximumDepth else { throw RepositoryMSTValidationError.invalidRecordBlock }
            let count = try readLength(in: bytes, major: 4)
            guard count <= maximumContainerElementCount,
                  count <= bytes.count - offset else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            var values: [PublicRecordValue] = []
            values.reserveCapacity(count)
            for _ in 0 ..< count {
                values.append(try readPublicRecordValue(in: bytes, depth: depth + 1, maximumDepth: maximumDepth))
            }
            return .array(values)
        case 5:
            guard depth < maximumDepth else { throw RepositoryMSTValidationError.invalidRecordBlock }
            return .object(try readPublicRecordMap(in: bytes, depth: depth + 1, maximumDepth: maximumDepth))
        case 6:
            guard try readArgument(in: bytes, major: 6) == 42 else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            guard offset < bytes.count, bytes[offset] >> 5 == 2 else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            let payloadLen = try readLength(in: bytes, major: 2)
            guard payloadLen > 1, payloadLen <= bytes.count - offset, bytes[offset] == 0 else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            let cidSlice = bytes.extracting((offset + 1) ..< (offset + payloadLen))
            offset += payloadLen
            if let cid = cidSlice.withUnsafeBytes({ try? CID(bytes: RawSpan(_unsafeBytes: $0)) }) {
                guard cid.isBlessed || !policy.requiresBlessedLinksInRecords else {
                    throw RepositoryMSTValidationError.invalidRecordBlock
                }
                return .link(cid)
            }
            guard !policy.requiresBlessedLinksInRecords,
                  Self.cidPrefixLength(in: cidSlice) == cidSlice.count else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            throw RepositoryMSTValidationError.unsupportedRecordLink
        case 7:
            let byte = bytes[offset]
            guard byte == 0xf4 || byte == 0xf5 || byte == 0xf6 else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            offset += 1
            switch byte {
            case 0xf4: return .bool(false)
            case 0xf5: return .bool(true)
            default: return .null
            }
        default:
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
    }

    private mutating func validateMapOnly(
        in bytes: Span<UInt8>,
        depth: Int,
        maximumDepth: Int,
        captureType: Bool
    ) throws {
        let count = try readLength(in: bytes, major: 5)
        guard count <= maximumContainerElementCount,
              count <= (bytes.count - offset) / 2 else {
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
        var prevKeyStart = -1
        var prevKeyEnd = -1
        var sawType = false
        for _ in 0 ..< count {
            let (keyStart, keyEnd) = try validateTextSpan(in: bytes)
            if prevKeyStart >= 0 {
                guard canonicalSpanPrecedes(in: bytes, prevKeyStart, prevKeyEnd, keyStart, keyEnd) else {
                    throw RepositoryMSTValidationError.invalidRecordBlock
                }
            }
            prevKeyStart = keyStart
            prevKeyEnd = keyEnd
            if captureType,
               keyEnd - keyStart == 5,
               bytes[keyStart] == 0x24,
               bytes[keyStart + 1] == 0x74,
               bytes[keyStart + 2] == 0x79,
               bytes[keyStart + 3] == 0x70,
               bytes[keyStart + 4] == 0x65
            {
                guard !sawType else { throw RepositoryMSTValidationError.invalidRecordBlock }
                let (typeStart, typeEnd) = try validateTextSpan(in: bytes)
                topLevelTypeStart = typeStart
                topLevelTypeEnd = typeEnd
                sawType = true
            } else {
                try validateValueOnly(in: bytes, depth: depth, maximumDepth: maximumDepth)
            }
        }
        if captureType, !sawType {
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
    }

    private mutating func validateValueOnly(
        in bytes: Span<UInt8>,
        depth: Int,
        maximumDepth: Int
    ) throws {
        guard offset < bytes.count else { throw RepositoryMSTValidationError.invalidRecordBlock }
        switch bytes[offset] >> 5 {
        case 0:
            let value = try readArgument(in: bytes, major: 0)
            let maximum = policy.requiresSafeIntegers
                ? UInt64(PublicRepositoryRecordCodec.maximumSafeInteger)
                : UInt64(Int64.max)
            guard value <= maximum else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
        case 1:
            let value = try readArgument(in: bytes, major: 1)
            let maximum = policy.requiresSafeIntegers
                ? UInt64(-PublicRepositoryRecordCodec.minimumSafeInteger) - 1
                : UInt64(Int64.max)
            guard value <= maximum else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
        case 2:
            let count = try readLength(in: bytes, major: 2)
            guard count <= bytes.count - offset else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            offset += count
        case 3:
            _ = try validateTextSpan(in: bytes)
        case 4:
            guard depth < maximumDepth else { throw RepositoryMSTValidationError.invalidRecordBlock }
            let count = try readLength(in: bytes, major: 4)
            guard count <= maximumContainerElementCount,
                  count <= bytes.count - offset else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            for _ in 0 ..< count {
                try validateValueOnly(in: bytes, depth: depth + 1, maximumDepth: maximumDepth)
            }
        case 5:
            guard depth < maximumDepth else { throw RepositoryMSTValidationError.invalidRecordBlock }
            try validateMapOnly(in: bytes, depth: depth + 1, maximumDepth: maximumDepth, captureType: false)
        case 6:
            guard try readArgument(in: bytes, major: 6) == 42 else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            guard offset < bytes.count, bytes[offset] >> 5 == 2 else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            let payloadLen = try readLength(in: bytes, major: 2)
            guard payloadLen > 1, payloadLen <= bytes.count - offset, bytes[offset] == 0 else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            let cidLen = payloadLen - 1
            let cidStart = offset + 1
            offset += payloadLen
            // Fast path for blessed 36-byte SHA-256 CIDv1 (raw 0x55 or dag-cbor 0x71): zero allocations!
            if cidLen == 36,
               bytes[cidStart] == 0x01,
               bytes[cidStart + 1] == 0x71 || bytes[cidStart + 1] == 0x55,
               bytes[cidStart + 2] == 0x12,
               bytes[cidStart + 3] == 0x20
            {
                return
            }
            let cidSlice = bytes.extracting(cidStart ..< (cidStart + cidLen))
            if let cid = cidSlice.withUnsafeBytes({ try? CID(bytes: RawSpan(_unsafeBytes: $0)) }) {
                guard cid.isBlessed || !policy.requiresBlessedLinksInRecords else {
                    throw RepositoryMSTValidationError.invalidRecordBlock
                }
                return
            }
            guard !policy.requiresBlessedLinksInRecords,
                  Self.cidPrefixLength(in: cidSlice) == cidSlice.count else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
        case 7:
            let byte = bytes[offset]
            guard byte == 0xf4 || byte == 0xf5 || byte == 0xf6 else {
                throw RepositoryMSTValidationError.invalidRecordBlock
            }
            offset += 1
        default:
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
    }

    @inline(__always)
    private func canonicalSpanPrecedes(in bytes: Span<UInt8>, _ lStart: Int, _ lEnd: Int, _ rStart: Int, _ rEnd: Int) -> Bool {
        let lLen = lEnd - lStart
        let rLen = rEnd - rStart
        if lLen != rLen { return lLen < rLen }
        for i in 0 ..< lLen {
            let lb = bytes[lStart + i]
            let rb = bytes[rStart + i]
            if lb != rb { return lb < rb }
        }
        return false
    }

    @inline(__always)
    private mutating func validateTextSpan(in bytes: Span<UInt8>) throws -> (Int, Int) {
        let count = try readLength(in: bytes, major: 3)
        guard count <= bytes.count - offset else {
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
        let start = offset
        let end = offset + count
        offset = end
        guard Self.isValidUTF8(bytes, from: start, to: end) else {
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
        return (start, end)
    }

    @inline(__always)
    private mutating func readTextWithSpan(in bytes: Span<UInt8>) throws -> (String, Int, Int) {
        let count = try readLength(in: bytes, major: 3)
        guard count <= bytes.count - offset else {
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
        let start = offset
        let end = offset + count
        offset = end
        guard Self.isValidUTF8(bytes, from: start, to: end) else {
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
        let value = bytes.extracting(start ..< end).withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
        return (value, start, end)
    }

    private static func isValidUTF8(_ bytes: Span<UInt8>, from start: Int, to end: Int) -> Bool {
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return start == end }
            var i = start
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
                } else if b0 >= 0xc2 && b0 <= 0xdf {
                    guard i + 1 < end, (bytes[i + 1] & 0xc0) == 0x80 else { return false }
                    i &+= 2
                } else if b0 >= 0xe0 && b0 <= 0xef {
                    guard i + 2 < end else { return false }
                    let b1 = bytes[i + 1]
                    let b2 = bytes[i + 2]
                    guard (b1 & 0xc0) == 0x80, (b2 & 0xc0) == 0x80 else { return false }
                    if b0 == 0xe0 && b1 < 0xa0 { return false }
                    if b0 == 0xed && b1 >= 0xa0 { return false }
                    i &+= 3
                } else if b0 >= 0xf0 && b0 <= 0xf4 {
                    guard i + 3 < end else { return false }
                    let b1 = bytes[i + 1]
                    let b2 = bytes[i + 2]
                    let b3 = bytes[i + 3]
                    guard (b1 & 0xc0) == 0x80, (b2 & 0xc0) == 0x80, (b3 & 0xc0) == 0x80 else { return false }
                    if b0 == 0xf0 && b1 < 0x90 { return false }
                    if b0 == 0xf4 && b1 >= 0x90 { return false }
                    i &+= 4
                } else {
                    return false
                }
            }
            return true
        }
    }

    private mutating func readText(in bytes: Span<UInt8>) throws -> String {
        try readTextWithSpan(in: bytes).0
    }

    private mutating func readData(in bytes: Span<UInt8>, major: UInt8) throws -> Data {
        let count = try readLength(in: bytes, major: major)
        guard count <= bytes.count - offset else {
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
        let value = count == 0 ? Data() : bytes.extracting(offset ..< (offset + count)).withUnsafeBytes { Data($0) }
        offset += count
        return value
    }

    private mutating func readLength(in bytes: Span<UInt8>, major: UInt8) throws -> Int {
        let value = try readArgument(in: bytes, major: major)
        guard value <= UInt64(Int.max) else {
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
        return Int(value)
    }

    private mutating func readArgument(in bytes: Span<UInt8>, major: UInt8) throws -> UInt64 {
        guard offset < bytes.count else { throw RepositoryMSTValidationError.invalidRecordBlock }
        let initial = bytes[offset]
        offset += 1
        guard initial >> 5 == major else { throw RepositoryMSTValidationError.invalidRecordBlock }
        switch initial & 0x1f {
        case 0 ... 23:
            return UInt64(initial & 0x1f)
        case 24:
            let value = try readFixed(in: bytes, 1)
            guard value >= 24 else { throw RepositoryMSTValidationError.invalidRecordBlock }
            return value
        case 25:
            let value = try readFixed(in: bytes, 2)
            guard value > UInt8.max else { throw RepositoryMSTValidationError.invalidRecordBlock }
            return value
        case 26:
            let value = try readFixed(in: bytes, 4)
            guard value > UInt16.max else { throw RepositoryMSTValidationError.invalidRecordBlock }
            return value
        case 27:
            let value = try readFixed(in: bytes, 8)
            guard value > UInt32.max else { throw RepositoryMSTValidationError.invalidRecordBlock }
            return value
        default:
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
    }

    private mutating func readFixed(in bytes: Span<UInt8>, _ count: Int) throws -> UInt64 {
        guard count <= bytes.count - offset else {
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
        var result: UInt64 = 0
        for i in offset ..< (offset + count) {
            result = (result << 8) | UInt64(bytes[i])
        }
        offset += count
        return result
    }
}
