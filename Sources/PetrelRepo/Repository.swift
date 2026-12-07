import Foundation
import Petrel
import PetrelCrypto

// MARK: - Supporting types

/// How ``Repository`` establishes that a commit was signed by its account.
public enum RepositoryCommitVerification: Sendable {
    /// Check the commit signature against this key: the account's `#atproto`
    /// signing key, taken from its DID document. Either curve.
    case signingKey(ATProtoPublicKey)
    /// Ask a resolver for the key of the DID named in the commit, retrying
    /// once with a refreshed answer if the signature does not verify.
    case keyResolver(any RepositorySigningKeyResolver)
    /// Do not check the signature. The repository's structure and every block
    /// hash are still verified, but nothing ties the data to the account.
    /// Only for data whose origin is already trusted.
    case unauthenticated
}

/// Limits and tolerance for a ``Repository``.
public struct RepositoryOptions: Sendable, Equatable {
    /// Resource bounds. Defaults to ``PublicRepositoryLimits/networkScale``.
    public var limits: PublicRepositoryLimits
    /// What to tolerate in content the specification lets vary. Defaults to
    /// ``RepositoryReadPolicy/dataModel``.
    public var policy: RepositoryReadPolicy

    /// Creates options.
    public init(
        limits: PublicRepositoryLimits = .networkScale,
        policy: RepositoryReadPolicy = .dataModel
    ) {
        self.limits = limits
        self.policy = policy
    }

    /// Network-scale limits and the data-model read policy.
    public static let `default` = RepositoryOptions()
}

/// The commit a ``Repository`` is positioned at.
public struct RepositoryCommit: Sendable, Equatable {
    /// CID of the signed commit block.
    public let cid: CID
    /// The account DID.
    public let did: String
    /// The revision (`rev`).
    public let revision: PublicRepositoryTID
    /// CID of the MST root (`data`).
    public let dataCID: CID
    /// The `prev` link, or `nil` when the field is null.
    public let previousCommitCID: CID?
    /// The 64-byte signature.
    public let signature: Data
    /// The signed commit block.
    public let bytes: Data
    /// Whether the signature was checked against the account's key (or the
    /// commit was produced locally by the caller's signer).
    public let isSignatureVerified: Bool
}

/// What a full verification of a repository found.
public struct RepositoryStatistics: Sendable, Equatable {
    /// Number of records.
    public let recordCount: Int
    /// Number of MST nodes.
    public let mstNodeCount: Int
    /// Layer of the MST root.
    public let rootLayer: Int
    /// Records whose leaf link is not a blessed DAG-CBOR CID. Their links are
    /// retained; their blocks cannot be hashed or decoded by this library.
    /// Always 0 under ``RepositoryReadPolicy/strict``.
    public let unverifiableRecordCount: Int
}

/// Why a ``Repository`` operation failed.
public enum RepositoryError: Error, Sendable, Equatable {
    /// The CAR archive is malformed.
    case car(PublicRepositoryCARError)
    /// The commit object or its signature is invalid.
    case commit(PublicRepositoryCommitError)
    /// The MST or a record reachable from it is invalid.
    case tree(RepositoryMSTValidationError)
    /// The archive or store does not contain the commit block.
    case missingCommit
    /// The commit is for a different account than the caller expected.
    case didMismatch(expected: String, actual: String)
    /// The commit is version 2. Read it with
    /// ``PublicRepositoryCommitCodec/decodeLegacyV2(signedCommitBytes:expectedCommitCID:)``.
    case legacyCommitVersion
    /// A record named by the tree has no block in the store.
    case missingRecordBlock(path: String)
    /// A record block does not hash to the CID the tree names.
    case recordBlockCIDMismatch(path: String)
    /// A record block is not valid for its path under the read policy.
    case invalidRecord(path: String)
    /// The leaf link is not a blessed DAG-CBOR CID, so the record cannot be
    /// read (its link is still listed and preserved).
    case unsupportedRecordCID(path: String)
    /// A collection or record key is not valid.
    case invalidPath
    /// A write was refused.
    case write(PublicRepositoryEngineError)
    /// A write batch is malformed (too many writes, a repeated path).
    case invalidWrites(PublicRepositoryDomainError)
    /// A DID document does not carry a usable `#atproto` signing key.
    case signingKeyNotFound
    /// A commit would leave a repository that its own options refuse to
    /// verify, export or reopen: more records or MST nodes than allowed, a
    /// block over the block size limit, or an export over the CAR block or
    /// byte budget. Nothing was signed or written.
    case limitExceeded(RepositoryLimitKind, limit: Int)
}

/// One record read from a repository.
public struct RepositoryRecord: Sendable, Equatable {
    /// The record's path.
    public let path: PublicRepositoryPath
    /// CID of the record block.
    public let cid: CID
    /// The record block: canonical DAG-CBOR.
    public let bytes: Data

    private let limits: PublicRepositoryLimits
    private let policy: RepositoryReadPolicy

    init(
        path: PublicRepositoryPath, cid: CID, bytes: Data,
        limits: PublicRepositoryLimits, policy: RepositoryReadPolicy
    ) {
        self.path = path
        self.cid = cid
        self.bytes = bytes
        self.limits = limits
        self.policy = policy
    }

    /// The collection NSID.
    public var collection: String {
        path.collection
    }

    /// The record key.
    public var recordKey: String {
        path.recordKey
    }

    /// The record as a pure AT Protocol Data Model tree (``ATProtoData``).
    public func value() throws -> ATProtoData {
        try RepositoryMSTValidation.decodeRecordBlock(
            bytes, for: path, limits: limits, policy: policy
        )
    }

    /// The record as a plain data-model value.
    public func record() throws -> PublicRecord {
        guard case let .object(fields) = try PublicRecordValue(dataModel: value()) else {
            throw RepositoryMSTValidationError.invalidRecordBlock
        }
        return PublicRecord(fields)
    }

    /// The record's JSON representation.
    public func json() throws -> Data {
        try record().jsonData()
    }
}

/// The blocks that prove whether a record exists at a path: the body of a
/// `com.atproto.sync.getRecord` response.
public struct RepositoryRecordProof: Sendable, Equatable {
    /// The commit the proof is relative to.
    public let commitCID: CID
    /// The path the proof is about.
    public let path: PublicRepositoryPath
    /// The record's CID, or `nil` if the proof shows the path is empty.
    public let recordCID: CID?
    /// The commit, the MST nodes on the search path, and the record if it
    /// exists, in that order.
    public let blocks: [PublicRepositoryBlock]
    /// The limits of the repository that built the proof; ``car(limits:)``
    /// encodes under them unless told otherwise.
    let repositoryLimits: PublicRepositoryLimits

    /// The proof as a CAR archive whose root is the commit.
    ///
    /// - Parameter limits: Bounds on the archive. `nil` (the default) uses the
    ///   limits of the repository the proof came from, so any record that
    ///   repository holds can be proven.
    public func car(limits: PublicRepositoryLimits? = nil) async throws -> Data {
        try await PublicRepositoryCAR.encode(
            rootCID: commitCID,
            blocks: blocks,
            limits: limits ?? repositoryLimits
        )
    }
}

/// The outcome of checking a record proof.
public struct VerifiedRecordProof: Sendable, Equatable {
    /// The commit the proof is relative to, with its signature checked as
    /// requested.
    public let commit: RepositoryCommit
    /// The path the proof is about.
    public let path: PublicRepositoryPath
    /// The record, or `nil` if the proof shows that no record exists at the
    /// path in this commit.
    public let record: RepositoryRecord?
}

/// The order of blocks in an exported CAR archive.
public enum RepositoryCARBlockOrder: Sendable, Equatable {
    /// The specification's streamable order: the commit, then MST nodes in
    /// depth-first pre-order with each node's records interleaved in key
    /// order. Written with memory proportional to the tree's depth. A record
    /// shared by two paths is written once per path, which the format allows.
    case streamable
    /// The reference implementation's `getRepo` order: the commit, MST nodes
    /// breadth-first, then records. Holds the list of record CIDs in memory.
    case breadthFirst
    /// Every block in the store, in the order it was stored. For a store
    /// filled by one import this reproduces the imported archive byte for
    /// byte, including blocks that are not reachable from the commit.
    case stored
}

/// What ``Repository/commit(_:signer:revision:expectedCommitCID:)`` produced.
public struct RepositoryCommitResult: Sendable {
    /// The repository positioned at the new commit.
    public let repository: Repository
    /// The record operations, with previous CIDs for updates and deletes.
    public let operations: [RepositoryCommitOperation]
    /// CID of the commit this one replaced.
    public let previousCommitCID: CID
    /// MST root before the commit: `prevData` of the firehose event.
    public let previousDataCID: CID
    /// Revision of the commit this one replaced: `since` of the event.
    public let since: PublicRepositoryTID
    /// The blocks this commit added: the commit, new MST nodes, and created
    /// or updated records. Already written to the repository's store.
    public let newBlocks: [PublicRepositoryBlock]
    /// The commit's diff: ``newBlocks`` plus the unchanged MST nodes a
    /// consumer needs to verify the operations by inversion.
    public let diffBlocks: [PublicRepositoryBlock]

    /// The diff as a CAR archive whose root is the new commit: the `blocks`
    /// field of a `#commit` firehose event.
    public func diffCAR() async throws -> Data {
        try await PublicRepositoryCAR.encode(
            rootCID: repository.commit.cid,
            blocks: diffBlocks,
            limits: repository.options.limits
        )
    }
}

// MARK: - Repository

/// An account's repository at one commit: its records, the Merkle Search
/// Tree that indexes them, and the signed commit over the tree's root.
///
/// `Repository` is the one type to reach for when working with repositories.
/// It reads a `com.atproto.sync.getRepo` export and verifies it end to end,
/// looks up and enumerates records, produces and checks record proofs, applies
/// writes as new signed commits, and exports CAR archives.
///
/// A value is immutable and cheap to copy: it holds the head commit and a
/// reference to a ``RepositoryBlockStore``. Blocks are read from the store on
/// demand, so memory use is set by the store, not by the repository's size.
///
/// ```swift
/// let key = try ATProtoPublicKey(didKey: "did:key:zQ3sh…")
/// let repo = try await Repository.open(car: exportBytes, verification: .signingKey(key))
///
/// if let post = try await repo.record(collection: "app.bsky.feed.post", recordKey: "3k…") {
///     let json = try post.json()
/// }
/// ```
///
/// ## What `open` verifies
///
/// 1. CAR framing, and that every block hashes to its CID.
/// 2. The commit: canonical encoding, and its signature against the account's
///    key (unless you pass ``RepositoryCommitVerification/unauthenticated``).
/// 3. The whole tree: node encoding, key order, key depth per layer, and
///    that every record block is present, intact and a valid record.
public struct Repository: Sendable {
    /// The commit this value is positioned at.
    public let commit: RepositoryCommit
    /// Where the repository's blocks live.
    public let store: any RepositoryBlockStore
    /// The limits and read policy in force.
    public let options: RepositoryOptions
    /// Counts from the full verification done when the repository was
    /// opened. `nil` if it was opened without walking the tree.
    public let statistics: RepositoryStatistics?
    /// Exact whole-repository size, tracked across commits. `nil` until the
    /// tree has been walked once.
    let footprint: RepositoryFootprint?

    /// The account DID.
    public var did: String {
        commit.did
    }

    /// The current revision.
    public var revision: PublicRepositoryTID {
        commit.revision
    }

    init(
        commit: RepositoryCommit,
        store: any RepositoryBlockStore,
        options: RepositoryOptions,
        statistics: RepositoryStatistics?,
        footprint: RepositoryFootprint? = nil
    ) {
        self.commit = commit
        self.store = store
        self.options = options
        self.statistics = statistics
        self.footprint = footprint
    }

    // MARK: Opening

    /// Opens and fully verifies a repository from a CAR archive in memory.
    ///
    /// - Parameters:
    ///   - car: A `com.atproto.sync.getRepo` response body.
    ///   - verification: How to authenticate the commit.
    ///   - expectedDID: If given, the commit must be for this account.
    ///   - store: Where to put the blocks. An in-memory store by default.
    ///   - options: Limits and read policy.
    /// - Throws: ``RepositoryError``, or an error from the store.
    public static func open(
        car: Data,
        verification: RepositoryCommitVerification,
        expectedDID: String? = nil,
        store: any RepositoryBlockStore = InMemoryRepositoryBlockStore(),
        options: RepositoryOptions = .default
    ) async throws -> Repository {
        if let memStore = store as? InMemoryRepositoryBlockStore {
            let (isEmpty, maximumStoreBytes) = await memStore.emptyStateAndCapacity()
            if isEmpty {
                let indexed: IndexedInMemoryCAR
                do {
                    indexed = try PublicRepositoryCAR.parseInMemoryIndexed(
                        car,
                        limits: options.limits,
                        policy: options.policy
                    )
                } catch let error as PublicRepositoryCARError {
                    throw RepositoryError.car(error)
                }
                if indexed.totalBodyBytesOverflowed
                    || (maximumStoreBytes.map({ indexed.totalBodyBytes > $0 }) ?? false)
                {
                    throw RepositoryBlockStoreError.capacityExceeded
                }
                guard let commitRange = indexed.index[indexed.rootDigest] else {
                    throw RepositoryError.missingCommit
                }
                let base = indexed.backing.startIndex
                let commitBytes = Data(
                    indexed.backing[(base + commitRange.offset) ..< (base + commitRange.offset + commitRange.length)]
                )
                let commit = try await verifiedCommit(
                    bytes: commitBytes,
                    cid: indexed.rootCID,
                    verification: verification,
                    expectedDID: expectedDID
                )
                let measured = try measurePreverifiedIndexedCAR(
                    commit: commit,
                    indexed: indexed,
                    options: options
                )
                try await memStore.commitIndexedCAR(indexed)
                return Repository(
                    commit: commit,
                    store: store,
                    options: options,
                    statistics: measured.statistics,
                    footprint: measured.footprint
                )
            }
        }
        return try await open(
            from: DataCARByteSource(car),
            verification: verification,
            expectedDID: expectedDID,
            store: store,
            options: options
        )
    }

    /// Opens and fully verifies a repository from a CAR file, reading it as a
    /// stream.
    ///
    /// The file is never loaded whole. With a ``FileRepositoryBlockStore``
    /// the import, the verification and any later read use memory
    /// proportional to the number of blocks (for the index) and the depth of
    /// the tree, not to the size of the archive.
    ///
    /// - Parameters:
    ///   - carFile: Location of the archive.
    ///   - verification: How to authenticate the commit.
    ///   - expectedDID: If given, the commit must be for this account.
    ///   - store: Where to put the blocks.
    ///   - options: Limits and read policy.
    public static func open(
        carFile: URL,
        verification: RepositoryCommitVerification,
        expectedDID: String? = nil,
        store: any RepositoryBlockStore = InMemoryRepositoryBlockStore(),
        options: RepositoryOptions = .default
    ) async throws -> Repository {
        try await open(
            from: FileCARByteSource(url: carFile),
            verification: verification,
            expectedDID: expectedDID,
            store: store,
            options: options
        )
    }

    /// Opens and fully verifies a repository from any stream of CAR bytes,
    /// for example a network response body.
    public static func open(
        from source: any PublicRepositoryCARByteSource,
        verification: RepositoryCommitVerification,
        expectedDID: String? = nil,
        store: any RepositoryBlockStore = InMemoryRepositoryBlockStore(),
        options: RepositoryOptions = .default
    ) async throws -> Repository {
        if let fileStore = store as? FileRepositoryBlockStore {
            var checkpoint: FileRepositoryBlockStore.ImportCheckpoint? = try await fileStore.beginImportCheckpoint()
            defer {
                if let uncommitted = checkpoint.take() {
                    await uncommitted.rollback(on: fileStore)
                }
            }
            let parsed: PublicRepositoryCARParseResult
            do {
                parsed = try await PublicRepositoryCAR.parseIncrementally(
                    from: source,
                    to: RepositoryStoreFrameSink(store: fileStore),
                    limits: options.limits,
                    policy: options.policy
                )
            } catch let error as PublicRepositoryCARError {
                throw RepositoryError.car(error)
            }
            let repo = try await open(
                commitCID: parsed.rootCID,
                store: fileStore,
                verification: verification,
                expectedDID: expectedDID,
                options: options
            )
            try await fileStore.flush()
            checkpoint.take()?.commit()
            return repo
        }

        let stagingStore = InMemoryRepositoryBlockStore(maximumBytes: options.limits.maximumCARBytes)
        let parsed: PublicRepositoryCARParseResult
        do {
            parsed = try await PublicRepositoryCAR.parseIncrementally(
                from: source,
                to: RepositoryStoreFrameSink(store: stagingStore),
                limits: options.limits,
                policy: options.policy
            )
        } catch let error as PublicRepositoryCARError {
            throw RepositoryError.car(error)
        }
        let overlay = OverlayRepositoryBlockStore(staged: stagingStore, base: store)
        let verified = try await open(
            commitCID: parsed.rootCID,
            store: overlay,
            verification: verification,
            expectedDID: expectedDID,
            options: options
        )
        let stagedOrder = try await stagingStore.storedCIDs()
        let stagedMap = await stagingStore.snapshotStorage()
        if let memStore = store as? InMemoryRepositoryBlockStore {
            let stagedBlocks = stagedOrder.compactMap { cid in
                stagedMap[cid].map { PublicRepositoryBlock(cid: cid, bytes: $0) }
            }
            try await memStore.putVerified(stagedBlocks)
        } else {
            for cid in stagedOrder {
                if let bytes = stagedMap[cid] {
                    try await store.put(PublicRepositoryBlock(cid: cid, bytes: bytes))
                }
            }
        }
        try await store.flush()
        return Repository(
            commit: verified.commit,
            store: store,
            options: options,
            statistics: verified.statistics,
            footprint: verified.footprint
        )
    }

    /// Opens a repository whose blocks are already in a store.
    ///
    /// - Parameters:
    ///   - commitCID: The head commit.
    ///   - store: The store holding the commit, the tree and the records.
    ///   - verification: How to authenticate the commit.
    ///   - expectedDID: If given, the commit must be for this account.
    ///   - options: Limits and read policy.
    ///   - verifiesTree: Walk and check the whole tree and every record
    ///     (the default). Pass `false` only to reopen a store this process
    ///     already verified; reads still re-hash each block they touch.
    public static func open(
        commitCID: CID,
        store: any RepositoryBlockStore,
        verification: RepositoryCommitVerification,
        expectedDID: String? = nil,
        options: RepositoryOptions = .default,
        verifiesTree: Bool = true
    ) async throws -> Repository {
        guard let commitBytes = try await store.block(for: commitCID) else {
            throw RepositoryError.missingCommit
        }
        let commit = try await verifiedCommit(
            bytes: commitBytes,
            cid: commitCID,
            verification: verification,
            expectedDID: expectedDID
        )
        let unverified = Repository(commit: commit, store: store, options: options, statistics: nil)
        guard verifiesTree else { return unverified }
        let measured = try await unverified.measure()
        return Repository(
            commit: commit, store: store, options: options,
            statistics: measured.statistics, footprint: measured.footprint
        )
    }

    /// Creates a new, empty repository: an empty tree and a signed first
    /// commit, written to `store`.
    ///
    /// - Parameters:
    ///   - did: The account DID.
    ///   - signer: The account's signing key, on either curve.
    ///   - store: Where to put the blocks.
    ///   - revision: The first revision. The current time by default.
    ///   - options: Limits and read policy.
    /// - Throws: ``RepositoryError``;
    ///   ``RepositoryError/limitExceeded(_:limit:)`` before signing when
    ///   `options` could not export even the empty repository.
    public static func create(
        did: String,
        signer: any ATProtoSigner,
        store: any RepositoryBlockStore = InMemoryRepositoryBlockStore(),
        revision: PublicRepositoryTID? = nil,
        options: RepositoryOptions = .default
    ) async throws -> Repository {
        let emptyTree = PublicRepositoryGenesisCodec.canonicalEmptyMST
        let dataCID = CID.fromDAGCBOR(emptyTree)
        let footprint = RepositoryFootprint.empty(rootCID: dataCID, rootByteCount: emptyTree.count)
        let firstRevision = try (revision ?? PublicRepositoryTID.next(after: nil)).value
        let prepared: PreparedPublicRepositorySignedCommit
        do {
            // The same limits a later commit is held to, checked before the
            // signer runs and before anything is stored.
            let commitByteCount = try PublicRepositoryCommitCodec.preflightSignedCommitByteCount(
                did: did,
                revision: firstRevision,
                dataCID: dataCID,
                currentRevision: nil,
                signingAlgorithm: ATProtoRepositoryCommitSigner(signer).signingAlgorithm
            )
            let maximum = options.limits.maximumRecordBlockBytes
            guard commitByteCount <= maximum, emptyTree.count <= maximum else {
                throw RepositoryError.limitExceeded(.blockBytes, limit: maximum)
            }
            // Any CID of a repository block has the commit CID's length.
            try footprint.check(options.limits, commitCID: dataCID, commitByteCount: commitByteCount)
            prepared = try await PublicRepositoryCommitCodec.prepare(
                did: did,
                revision: firstRevision,
                dataCID: dataCID,
                signer: signer
            )
        } catch let error as PublicRepositoryCommitError {
            throw RepositoryError.commit(error)
        }
        try await store.put(PublicRepositoryBlock(cid: dataCID, bytes: emptyTree))
        try await store.put(PublicRepositoryBlock(
            cid: prepared.commitCID, bytes: prepared.signedCommitBytes
        ))
        try await store.flush()
        return Repository(
            commit: RepositoryCommit(
                cid: prepared.commitCID,
                did: prepared.descriptor.did,
                revision: prepared.descriptor.revision,
                dataCID: dataCID,
                previousCommitCID: nil,
                signature: prepared.signature,
                bytes: prepared.signedCommitBytes,
                isSignatureVerified: true
            ),
            store: store,
            options: options,
            statistics: RepositoryStatistics(
                recordCount: 0, mstNodeCount: 1, rootLayer: 0, unverifiableRecordCount: 0
            ),
            footprint: footprint
        )
    }

    /// Extracts an account's repository signing key from its DID document.
    ///
    /// The key is the verification method whose `id` ends in `#atproto`, as
    /// the DID specification for atproto defines. Both the `Multikey` form
    /// and the two legacy `EcdsaSecp256…VerificationKey2019` forms are read.
    ///
    /// - Parameters:
    ///   - json: The DID document, as served by the PLC directory or a
    ///     `did:web` host.
    ///   - did: The account DID; the document's `id` must equal it.
    /// - Throws: ``RepositoryError/signingKeyNotFound``.
    public static func signingKey(fromDIDDocument json: Data, did: String) throws -> ATProtoPublicKey {
        // The identity layer's rule: the first `#atproto` method this DID
        // controls that decodes to a key.
        guard let document = try? PetrelJSON.decode(DIDDocument.self, from: json),
              document.id == did,
              let key = try? document.atprotoSigningKey().publicKey()
        else {
            throw RepositoryError.signingKeyNotFound
        }
        return key
    }

    // MARK: Verifying

    /// Walks the whole tree and checks every node and every record.
    ///
    /// ``open(car:verification:expectedDID:store:options:)`` does this once.
    /// Call it again to re-check a store that may have changed underneath
    /// the repository. Memory use is proportional to the tree's depth.
    @discardableResult
    public func verify() async throws -> RepositoryStatistics {
        try await measure().statistics
    }

    /// ``verify()``, also measuring the tree as an export would write it.
    func measure() async throws -> (statistics: RepositoryStatistics, footprint: RepositoryFootprint) {
        var exported = 0
        var framedBytes = 0
        let summary = try await walk(range: .all, onNode: { node in
            framedBytes += RepositoryFootprint.framedSize(cid: node.cid, byteCount: node.bytes.count)
        }) { leaf in
            guard leaf.recordCID.blessedKind == .dagCBOR else { return }
            let record = try await self.loadRecord(at: leaf.path, cid: leaf.recordCID)
            exported += 1
            framedBytes += RepositoryFootprint.framedSize(cid: record.cid, byteCount: record.bytes.count)
        }
        let statistics = RepositoryStatistics(
            recordCount: summary.recordCount,
            mstNodeCount: summary.nodeCount,
            rootLayer: summary.rootLayer,
            unverifiableRecordCount: summary.recordCount - exported
        )
        let footprint = RepositoryFootprint(
            records: summary.recordCount,
            mstNodes: summary.nodeCount,
            exportedRecords: exported,
            framedBlockBytes: framedBytes
        )
        return (statistics, footprint)
    }

    /// Synchronous zero-allocation whole-tree + record verification directly over an
    /// indexed in-memory CAR whose block CIDs and SHA-256 digests were just verified by
    /// `parseInMemoryIndexed`.
    private static func measurePreverifiedIndexedCAR(
        commit: RepositoryCommit,
        indexed: IndexedInMemoryCAR,
        options: RepositoryOptions
    ) throws -> (statistics: RepositoryStatistics, footprint: RepositoryFootprint) {
        let rootCID = commit.dataCID
        guard rootCID.blessedKind == .dagCBOR,
              let rootDigest = Digest32(data: rootCID.multihash.digest) else {
            throw RepositoryError.tree(.unsupportedCID)
        }
        let limits = options.limits
        let policy = options.policy
        let mstOptions = policy.mstOptions
        let allowsNonBlessedLeafLinks = mstOptions.allowsNonBlessedLeafLinks
        let keySyntax = mstOptions.keySyntax
        let blockIndex = indexed.index

        struct KeySpan {
            let start: Int
            let length: Int
        }

        enum RecordLink {
            case blessedDagCBOR(Digest32)
            case nonBlessed
        }

        struct FlatEntry {
            let keyStart: Int
            let keyLength: Int
            let slashOffset: Int
            let depth: Int
            let recordLink: RecordLink
            let rightTree: Digest32?
        }

        struct RawEntry {
            let prefixLen: Int
            let suffixStart: Int
            let suffixLen: Int
            let recordLink: RecordLink
            let rightTree: Digest32?
        }

        struct FlatFrame {
            let entryStart: Int
            let entryCount: Int
            let keyArenaStart: Int
            let leftTree: Digest32?
            let layer: Int
            let lower: KeySpan?
            let upper: KeySpan?
            var step: Int
        }

        // Fast zero-allocation MST CBOR parser directly over a node's raw bytes.
        struct FastMSTNodeParser: ~Copyable, ~Sendable {
            let allowsNonBlessedLeafLinks: Bool
            var offset = 0

            mutating func parse(
                bytes: Span<UInt8>,
                rawBase: UnsafeRawPointer,
                into rawEntries: inout [RawEntry]
            ) throws -> Digest32? {
                guard try readLength(major: 5, from: bytes) == 2 else {
                    throw RepositoryMSTValidationError.invalidNodeSchema
                }
                guard let firstByte = try readSingleASCIIKey(from: bytes) else {
                    throw RepositoryMSTValidationError.invalidNodeSchema
                }
                guard firstByte == 0x65 /* 'e' */ else {
                    if firstByte == 0x6C /* 'l' */ { throw RepositoryMSTValidationError.nonCanonicalNode }
                    throw RepositoryMSTValidationError.invalidNodeSchema
                }
                let count = try readLength(major: 4, from: bytes)
                guard count <= PublicRepositoryLimits.maximumPermittedMSTEntriesPerNode else {
                    throw RepositoryMSTValidationError.entryLimitExceeded
                }
                rawEntries.removeAll(keepingCapacity: true)
                for _ in 0 ..< count {
                    guard try readLength(major: 5, from: bytes) == 4 else {
                        throw RepositoryMSTValidationError.invalidEntrySchema
                    }
                    guard try readSingleASCIIKey(from: bytes) == 0x6B /* 'k' */ else {
                        throw RepositoryMSTValidationError.invalidEntrySchema
                    }
                    let suffixLen = try readLength(major: 2, from: bytes)
                    guard suffixLen <= bytes.count - offset else {
                        throw RepositoryMSTValidationError.invalidNodeSchema
                    }
                    let suffixStart = offset
                    offset &+= suffixLen

                    guard try readSingleASCIIKey(from: bytes) == 0x70 /* 'p' */ else {
                        throw RepositoryMSTValidationError.invalidEntrySchema
                    }
                    let prefix = try readArgument(expectedMajor: 0, from: bytes)
                    guard prefix <= UInt64(PublicRepositoryPath.maximumMSTKeyBytes) else {
                        throw RepositoryMSTValidationError.invalidPrefixCompression
                    }

                    guard try readSingleASCIIKey(from: bytes) == 0x74 /* 't' */ else {
                        throw RepositoryMSTValidationError.invalidEntrySchema
                    }
                    let rightTree = try readOptionalBlessedLink(from: bytes, rawBase: rawBase)

                    guard try readSingleASCIIKey(from: bytes) == 0x76 /* 'v' */ else {
                        throw RepositoryMSTValidationError.invalidEntrySchema
                    }
                    let valueLink = try readRequiredLeafLink(from: bytes, rawBase: rawBase)
                    rawEntries.append(RawEntry(
                        prefixLen: Int(prefix),
                        suffixStart: suffixStart,
                        suffixLen: suffixLen,
                        recordLink: valueLink,
                        rightTree: rightTree
                    ))
                }
                guard try readSingleASCIIKey(from: bytes) == 0x6C /* 'l' */ else {
                    throw RepositoryMSTValidationError.invalidNodeSchema
                }
                let leftTree = try readOptionalBlessedLink(from: bytes, rawBase: rawBase)
                guard offset == bytes.count else {
                    throw RepositoryMSTValidationError.invalidNodeSchema
                }
                return leftTree
            }

            @inline(__always)
            private mutating func readSingleASCIIKey(from bytes: Span<UInt8>) throws -> UInt8? {
                let length = try readLength(major: 3, from: bytes)
                guard length <= bytes.count - offset else {
                    throw RepositoryMSTValidationError.invalidNodeSchema
                }
                let start = offset
                offset &+= length
                if length == 1 && bytes[start] < 0x80 {
                    return bytes[start]
                }
                return nil
            }

            @inline(__always)
            private mutating func readOptionalBlessedLink(
                from bytes: Span<UInt8>,
                rawBase: UnsafeRawPointer
            ) throws -> Digest32? {
                if offset < bytes.count && bytes[offset] == 0xF6 {
                    offset &+= 1
                    return nil
                }
                guard try readLength(major: 6, from: bytes) == 42 else {
                    throw RepositoryMSTValidationError.invalidCIDLink
                }
                let length = try readLength(major: 2, from: bytes)
                guard length <= bytes.count - offset else {
                    throw RepositoryMSTValidationError.invalidNodeSchema
                }
                let start = offset
                offset &+= length
                guard length == 37,
                      bytes[start] == 0x00,
                      bytes[start &+ 1] == 0x01,
                      bytes[start &+ 2] == 0x71,
                      bytes[start &+ 3] == 0x12,
                      bytes[start &+ 4] == 0x20 else {
                    throw RepositoryMSTValidationError.invalidCIDLink
                }
                return Digest32(unsafeBytes: rawBase.advanced(by: start &+ 5))
            }

            @inline(__always)
            private mutating func readRequiredLeafLink(
                from bytes: Span<UInt8>,
                rawBase: UnsafeRawPointer
            ) throws -> RecordLink {
                guard try readLength(major: 6, from: bytes) == 42 else {
                    throw RepositoryMSTValidationError.invalidCIDLink
                }
                let length = try readLength(major: 2, from: bytes)
                guard length <= bytes.count - offset else {
                    throw RepositoryMSTValidationError.invalidNodeSchema
                }
                let start = offset
                offset &+= length
                if length == 37,
                   bytes[start] == 0x00,
                   bytes[start &+ 1] == 0x01,
                   bytes[start &+ 2] == 0x71,
                   bytes[start &+ 3] == 0x12,
                   bytes[start &+ 4] == 0x20
                {
                    return .blessedDagCBOR(Digest32(unsafeBytes: rawBase.advanced(by: start &+ 5)))
                }
                guard allowsNonBlessedLeafLinks, length > 1, bytes[start] == 0x00 else {
                    throw RepositoryMSTValidationError.invalidCIDLink
                }
                let cidRaw = RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: rawBase.advanced(by: start &+ 1), count: length &- 1))
                do {
                    _ = try CID(bytes: cidRaw)
                    return .nonBlessed
                } catch {
                    throw RepositoryMSTValidationError.invalidCIDLink
                }
            }

            @inline(__always)
            private mutating func readLength(major: UInt8, from bytes: Span<UInt8>) throws -> Int {
                let arg = try readArgument(expectedMajor: major, from: bytes)
                guard arg <= UInt64(Int.max) else {
                    throw RepositoryMSTValidationError.invalidNodeSchema
                }
                return Int(arg)
            }

            @inline(__always)
            private mutating func readArgument(expectedMajor: UInt8, from bytes: Span<UInt8>) throws -> UInt64 {
                guard offset < bytes.count else {
                    throw RepositoryMSTValidationError.invalidNodeSchema
                }
                let initial = bytes[offset]
                offset &+= 1
                guard (initial >> 5) == expectedMajor else {
                    throw RepositoryMSTValidationError.invalidNodeSchema
                }
                let additional = initial & 0x1F
                if additional <= 23 {
                    return UInt64(additional)
                }
                switch additional {
                case 24:
                    let value = try readFixed(1, from: bytes)
                    guard value >= 24 else { throw RepositoryMSTValidationError.nonCanonicalNode }
                    return value
                case 25:
                    let value = try readFixed(2, from: bytes)
                    guard value > UInt8.max else { throw RepositoryMSTValidationError.nonCanonicalNode }
                    return value
                case 26:
                    let value = try readFixed(4, from: bytes)
                    guard value > UInt16.max else { throw RepositoryMSTValidationError.nonCanonicalNode }
                    return value
                case 27:
                    let value = try readFixed(8, from: bytes)
                    guard value > UInt32.max else { throw RepositoryMSTValidationError.nonCanonicalNode }
                    return value
                default:
                    throw RepositoryMSTValidationError.invalidNodeSchema
                }
            }

            @inline(__always)
            private mutating func readFixed(_ count: Int, from bytes: Span<UInt8>) throws -> UInt64 {
                guard count <= bytes.count - offset else {
                    throw RepositoryMSTValidationError.invalidNodeSchema
                }
                var result: UInt64 = 0
                for i in 0 ..< count {
                    result = (result << 8) | UInt64(bytes[offset &+ i])
                }
                offset &+= count
                return result
            }
        }

        return try indexed.backing.bytes.withUnsafeBytes { rawBuf in
            guard let carBase = rawBuf.baseAddress else {
                throw RepositoryError.tree(.missingBlock)
            }
            let carBytes = Span<UInt8>(_unsafeElements: rawBuf.bindMemory(to: UInt8.self))

            var keyArena: [UInt8] = []
            keyArena.reserveCapacity(4096)
            var entryArena: [FlatEntry] = []
            entryArena.reserveCapacity(128)
            var rawEntriesScratch: [RawEntry] = []
            rawEntriesScratch.reserveCapacity(16)
            var previousKey: [UInt8] = []
            previousKey.reserveCapacity(128)
            var hasPreviousKey = false

            var nodeCount = 0
            var recordCount = 0
            var exported = 0
            var framedBytes = 0

            @inline(__always)
            func arenaPrecedes(_ lhs: KeySpan, _ rhs: KeySpan) -> Bool {
                let minLen = min(lhs.length, rhs.length)
                if minLen > 0 {
                    let cmp: Int32 = keyArena.withUnsafeBufferPointer { buf in
                        let base = buf.baseAddress!
                        return memcmp(base.advanced(by: lhs.start), base.advanced(by: rhs.start), minLen)
                    }
                    if cmp != 0 { return cmp < 0 }
                }
                return lhs.length < rhs.length
            }

            @inline(__always)
            func prevPrecedes(_ rhs: KeySpan) -> Bool {
                let prevLen = previousKey.count
                let minLen = min(prevLen, rhs.length)
                if minLen > 0 {
                    let cmp: Int32 = previousKey.withUnsafeBufferPointer { prevBuf in
                        keyArena.withUnsafeBufferPointer { arenaBuf in
                            memcmp(prevBuf.baseAddress!, arenaBuf.baseAddress!.advanced(by: rhs.start), minLen)
                        }
                    }
                    if cmp != 0 { return cmp < 0 }
                }
                return prevLen < rhs.length
            }

            @inline(never)
            func materializePath(start: Int, length: Int) -> String {
                keyArena.withUnsafeBufferPointer { buf in
                    String(decoding: UnsafeBufferPointer(start: buf.baseAddress!.advanced(by: start), count: length), as: UTF8.self)
                }
            }

            func loadFrame(
                _ digest: Digest32,
                expectedLayer: Int?,
                isRoot: Bool,
                lower: KeySpan?,
                upper: KeySpan?
            ) throws -> FlatFrame {
                nodeCount &+= 1
                guard nodeCount <= limits.maximumMSTNodes else {
                    throw RepositoryError.tree(.nodeLimitExceeded)
                }
                guard let range = blockIndex[digest] else {
                    throw RepositoryError.tree(.missingBlock)
                }
                let nodeSpan = carBytes.extracting(range.offset ..< (range.offset + range.length))
                let nodeBase = carBase.advanced(by: range.offset)

                let leftTree: Digest32?
                do {
                    var parser = FastMSTNodeParser(allowsNonBlessedLeafLinks: allowsNonBlessedLeafLinks)
                    leftTree = try parser.parse(bytes: nodeSpan, rawBase: nodeBase, into: &rawEntriesScratch)
                } catch let error as RepositoryMSTValidationError {
                    throw RepositoryError.tree(error)
                }

                let entryCount = rawEntriesScratch.count
                let keyArenaStart = keyArena.count
                let entryArenaStart = entryArena.count

                var prevKeyStart = 0
                var prevKeyLen = 0
                var firstLayer = -1

                for idx in 0 ..< entryCount {
                    let raw = rawEntriesScratch[idx]
                    let p = raw.prefixLen
                    let suffixLen = raw.suffixLen
                    guard p >= 0, p <= prevKeyLen, suffixLen > 0, idx > 0 || p == 0 else {
                        throw RepositoryError.tree(.invalidPrefixCompression)
                    }
                    if idx > 0 && p < prevKeyLen {
                        let prevByte = keyArena[prevKeyStart &+ p]
                        let suffixFirst = nodeSpan[raw.suffixStart]
                        if prevByte == suffixFirst {
                            throw RepositoryError.tree(.invalidPrefixCompression)
                        }
                        if prevByte > suffixFirst {
                            throw RepositoryError.tree(.keysNotStrictlyIncreasing)
                        }
                    }
                    let newLen = p &+ suffixLen
                    guard newLen <= PublicRepositoryPath.maximumMSTKeyBytes else {
                        throw RepositoryError.tree(.invalidPath)
                    }

                    let newKeyStart = keyArena.count
                    keyArena.append(contentsOf: repeatElement(0, count: newLen))
                    keyArena.withUnsafeMutableBufferPointer { arenaBuf in
                        let dst = arenaBuf.baseAddress!.advanced(by: newKeyStart)
                        if p > 0 {
                            memcpy(dst, arenaBuf.baseAddress!.advanced(by: prevKeyStart), p)
                        }
                        memcpy(dst.advanced(by: p), nodeBase.advanced(by: raw.suffixStart), suffixLen)
                    }

                    // Validate key syntax directly on the reconstructed arena slice and compute SHA-256 depth.
                    let (slashIdx, depth): (Int, Int) = try keyArena.withUnsafeBufferPointer { arenaBuf in
                        let keyPtr = arenaBuf.baseAddress!.advanced(by: newKeyStart)
                        let keySlice = Span<UInt8>(_unsafeElements: UnsafeBufferPointer(start: keyPtr, count: newLen))
                        var slash = -1
                        for i in 0 ..< newLen {
                            let b = keySlice[i]
                            if b >= 0x80 {
                                throw RepositoryError.tree(.invalidPath)
                            }
                            if b == 0x2F {
                                if slash >= 0 {
                                    throw RepositoryError.tree(.invalidPath)
                                }
                                slash = i
                            }
                        }
                        guard slash >= 0 else {
                            throw RepositoryError.tree(.invalidPath)
                        }
                        let collSlice = keySlice.extracting(0 ..< slash)
                        let rkeySlice = keySlice.extracting((slash &+ 1) ..< newLen)
                        switch keySyntax {
                        case .repositoryPath:
                            guard PublicRepositoryPath.isValidCollection(collSlice),
                                  PublicRepositoryPath.isValidRecordKey(rkeySlice) else {
                                throw RepositoryError.tree(.invalidPath)
                            }
                        case .mstKey:
                            guard !collSlice.isEmpty, !rkeySlice.isEmpty else {
                                throw RepositoryError.tree(.invalidPath)
                            }
                            for i in 0 ..< newLen where !PublicRepositoryPath.isMSTKeyByte(keySlice[i]) {
                                throw RepositoryError.tree(.invalidPath)
                            }
                        }
                        let keyDepth = _PetrelFastSHA256.leadingZero2BitPairs(
                            UnsafeRawBufferPointer(start: keyPtr, count: newLen)
                        )
                        return (slash, keyDepth)
                    }

                    if idx == 0 {
                        firstLayer = depth
                    }
                    entryArena.append(FlatEntry(
                        keyStart: newKeyStart,
                        keyLength: newLen,
                        slashOffset: slashIdx,
                        depth: depth,
                        recordLink: raw.recordLink,
                        rightTree: raw.rightTree
                    ))
                    prevKeyStart = newKeyStart
                    prevKeyLen = newLen
                }

                guard entryCount <= limits.maximumMSTEntriesPerNode else {
                    throw RepositoryError.tree(.entryLimitExceeded)
                }

                let layer: Int
                if entryCount > 0 {
                    layer = firstLayer
                    guard (0 ... 128).contains(layer),
                          expectedLayer == nil || expectedLayer == layer else {
                        throw RepositoryError.tree(.invalidLayer)
                    }
                    for i in entryArenaStart ..< (entryArenaStart &+ entryCount) {
                        guard entryArena[i].depth == layer else {
                            throw RepositoryError.tree(.leafLayerMismatch)
                        }
                    }
                    if layer == 0 {
                        guard leftTree == nil else {
                            throw RepositoryError.tree(.invalidLayer)
                        }
                        for i in entryArenaStart ..< (entryArenaStart &+ entryCount) {
                            guard entryArena[i].rightTree == nil else {
                                throw RepositoryError.tree(.invalidLayer)
                            }
                        }
                    }
                } else if isRoot {
                    guard leftTree == nil else {
                        throw RepositoryError.tree(.invalidEmptyTopology)
                    }
                    layer = 0
                } else {
                    guard let expectedLayer, expectedLayer > 0, leftTree != nil else {
                        throw RepositoryError.tree(.invalidEmptyTopology)
                    }
                    layer = expectedLayer
                }

                framedBytes += RepositoryFootprint.framedSize(blessedByteCount: range.length)
                return FlatFrame(
                    entryStart: entryArenaStart,
                    entryCount: entryCount,
                    keyArenaStart: keyArenaStart,
                    leftTree: leftTree,
                    layer: layer,
                    lower: lower,
                    upper: upper,
                    step: 0
                )
            }

            let rootFrame = try loadFrame(rootDigest, expectedLayer: nil, isRoot: true, lower: nil, upper: nil)
            let rootLayer = rootFrame.layer
            var stack: [FlatFrame] = []
            stack.reserveCapacity(16)
            stack.append(rootFrame)

            var stepCounter = 0
            while !stack.isEmpty {
                stepCounter &+= 1
                if (stepCounter & 0xFF) == 0 {
                    try Task.checkCancellation()
                }
                let topIndex = stack.count &- 1
                let step = stack[topIndex].step
                let entryCount = stack[topIndex].entryCount
                if step > entryCount &* 2 {
                    let popped = stack.removeLast()
                    keyArena.removeSubrange(popped.keyArenaStart...)
                    entryArena.removeSubrange(popped.entryStart...)
                    continue
                }
                stack[topIndex].step = step &+ 1

                let childDigest: Digest32?
                let childLower: KeySpan?
                let childUpper: KeySpan?
                if step == 0 {
                    childDigest = stack[topIndex].leftTree
                    childLower = stack[topIndex].lower
                    if entryCount > 0 {
                        let firstEntry = entryArena[stack[topIndex].entryStart]
                        childUpper = KeySpan(start: firstEntry.keyStart, length: firstEntry.keyLength)
                    } else {
                        childUpper = stack[topIndex].upper
                    }
                } else if (step & 1) == 1 {
                    let entryIdx = stack[topIndex].entryStart &+ ((step &- 1) >> 1)
                    let entry = entryArena[entryIdx]
                    let key = KeySpan(start: entry.keyStart, length: entry.keyLength)
                    if let lower = stack[topIndex].lower, !arenaPrecedes(lower, key) {
                        throw RepositoryError.tree(.subtreeOutOfRange)
                    }
                    if let upper = stack[topIndex].upper, !arenaPrecedes(key, upper) {
                        throw RepositoryError.tree(.subtreeOutOfRange)
                    }
                    if hasPreviousKey, !prevPrecedes(key) {
                        throw RepositoryError.tree(.keysNotStrictlyIncreasing)
                    }
                    previousKey.removeAll(keepingCapacity: true)
                    previousKey.append(contentsOf: repeatElement(0, count: key.length))
                    previousKey.withUnsafeMutableBufferPointer { prevBuf in
                        keyArena.withUnsafeBufferPointer { arenaBuf in
                            _ = memcpy(prevBuf.baseAddress!, arenaBuf.baseAddress!.advanced(by: key.start), key.length)
                        }
                    }
                    hasPreviousKey = true

                    recordCount &+= 1
                    guard recordCount <= limits.maximumRepositoryRecords else {
                        throw RepositoryError.tree(.recordLimitExceeded)
                    }

                    if case let .blessedDagCBOR(recDigest) = entry.recordLink {
                        guard let recRange = blockIndex[recDigest] else {
                            throw RepositoryError.missingRecordBlock(
                                path: materializePath(start: entry.keyStart, length: entry.keyLength)
                            )
                        }
                        guard recRange.length <= limits.maximumRecordBlockBytes else {
                            throw RepositoryError.invalidRecord(
                                path: materializePath(start: entry.keyStart, length: entry.keyLength)
                            )
                        }
                        let recRaw = RawSpan(_unsafeBytes: UnsafeRawBufferPointer(
                            start: carBase.advanced(by: recRange.offset),
                            count: recRange.length
                        ))
                        do {
                            try keyArena.withUnsafeBufferPointer { arenaBuf in
                                let collSpan = Span<UInt8>(_unsafeElements: UnsafeBufferPointer(
                                    start: arenaBuf.baseAddress!.advanced(by: entry.keyStart),
                                    count: entry.slashOffset
                                ))
                                try RepositoryRecordBlockValidator.validate(
                                    recRaw,
                                    expectedTypeBytes: collSpan,
                                    maximumDepth: limits.maximumCBORNestingDepth,
                                    policy: policy
                                )
                            }
                        } catch {
                            throw RepositoryError.invalidRecord(
                                path: materializePath(start: entry.keyStart, length: entry.keyLength)
                            )
                        }
                        exported &+= 1
                        framedBytes += RepositoryFootprint.framedSize(blessedByteCount: recRange.length)
                    }
                    continue
                } else {
                    let index = (step >> 1) &- 1
                    let entryIdx = stack[topIndex].entryStart &+ index
                    let entry = entryArena[entryIdx]
                    childDigest = entry.rightTree
                    childLower = KeySpan(start: entry.keyStart, length: entry.keyLength)
                    if index &+ 1 < entryCount {
                        let nextEntry = entryArena[entryIdx &+ 1]
                        childUpper = KeySpan(start: nextEntry.keyStart, length: nextEntry.keyLength)
                    } else {
                        childUpper = stack[topIndex].upper
                    }
                }

                guard let childDigest else { continue }
                let childExpectedLayer = stack[topIndex].layer &- 1
                try stack.append(loadFrame(
                    childDigest,
                    expectedLayer: childExpectedLayer,
                    isRoot: false,
                    lower: childLower,
                    upper: childUpper
                ))
            }

            let statistics = RepositoryStatistics(
                recordCount: recordCount,
                mstNodeCount: nodeCount,
                rootLayer: rootLayer,
                unverifiableRecordCount: recordCount - exported
            )
            let footprint = RepositoryFootprint(
                records: recordCount,
                mstNodes: nodeCount,
                exportedRecords: exported,
                framedBlockBytes: framedBytes
            )
            return (statistics, footprint)
        }
    }

    /// Refuses a mutation that would write a block this repository's own
    /// read paths reject.
    ///
    /// Every block a commit writes is a record, a new MST node or the commit.
    /// Each must fit ``PublicRepositoryLimits/maximumRecordBlockBytes``,
    /// which every CAR this repository exports or proves enforces, and each
    /// record must pass the same validation ``verify()`` applies under
    /// ``RepositoryOptions/policy``. Blocks the tree keeps were checked when
    /// they were written or read. The commit's diff needs no separate
    /// check: its blocks are a subset of the repository's export, which
    /// ``RepositoryFootprint/check(_:commitCID:commitByteCount:)`` bounds.
    private func checkWrittenBlocks(of mutation: UnsignedPublicRepositoryMutation) throws {
        let limits = options.limits
        let maximum = limits.maximumRecordBlockBytes
        guard mutation.commitByteCount <= maximum,
              mutation.newNodes.orderedBlocks.allSatisfy({ $0.bytes.count <= maximum })
        else {
            throw RepositoryError.limitExceeded(.blockBytes, limit: maximum)
        }
        var recordBytes: [CID: Data] = [:]
        for block in mutation.recordBlocks {
            recordBytes[block.cid] = block.bytes
        }
        for change in mutation.recordResults {
            guard let cid = change.recordCID else { continue }
            guard let bytes = recordBytes[cid] else {
                throw RepositoryError.missingRecordBlock(path: change.path.mstKey)
            }
            guard bytes.count <= maximum else {
                throw RepositoryError.limitExceeded(.blockBytes, limit: maximum)
            }
            do {
                try RepositoryMSTValidation.validateRecordBlock(
                    bytes, for: change.path, limits: limits, policy: options.policy
                )
            } catch {
                throw RepositoryError.invalidRecord(path: change.path.mstKey)
            }
        }
    }

    /// The footprint after `mutation`, from the footprint before it.
    ///
    /// Work is proportional to the nodes the mutation replaced: new nodes
    /// are counted from the mutation, and the old nodes they replace are
    /// found by walking the old tree only below nodes absent from the new
    /// one. An old node stays in the new tree only as the new root or as the
    /// child of a new node, because a node's CID fixes its parent's content.
    private func footprint(
        after mutation: UnsignedPublicRepositoryMutation,
        from base: RepositoryFootprint
    ) async throws -> RepositoryFootprint {
        var result = base
        let mstOptions = options.policy.mstOptions
        func children(of bytes: Data) throws -> [CID] {
            let node: RepositoryMSTNode
            do {
                node = try RepositoryMSTCodec.decode(bytes, options: mstOptions)
            } catch let error as RepositoryMSTValidationError {
                throw RepositoryError.tree(error)
            }
            return ([node.leftTreeCID] + node.entries.map(\.rightTreeCID)).compactMap { $0 }
        }

        let newCIDs = mutation.newNodes.cids
        var kept: Set<CID> = []
        if !newCIDs.contains(mutation.rootCID) {
            kept.insert(mutation.rootCID)
        }
        for block in mutation.newNodes.orderedBlocks {
            result.mstNodes += 1
            result.framedBlockBytes += RepositoryFootprint.framedSize(cid: block.cid, byteCount: block.bytes.count)
            for child in try children(of: block.bytes) where !newCIDs.contains(child) {
                kept.insert(child)
            }
        }
        var removed = [commit.dataCID]
        while let cid = removed.popLast() {
            guard !kept.contains(cid) else { continue }
            guard let bytes = try await store.block(for: cid) else {
                throw RepositoryError.tree(.missingBlock)
            }
            result.mstNodes -= 1
            result.framedBlockBytes -= RepositoryFootprint.framedSize(cid: cid, byteCount: bytes.count)
            try removed.append(contentsOf: children(of: bytes))
        }

        var recordSizes: [CID: Int] = [:]
        for block in mutation.recordBlocks {
            recordSizes[block.cid] = block.bytes.count
        }
        for change in mutation.recordResults {
            switch change.action {
            case .create: result.records += 1
            case .delete: result.records -= 1
            case .update: break
            }
            // A streamable export writes one block per path with a blessed
            // link, so record blocks are counted per path.
            if let previous = change.previousRecordCID, previous.blessedKind == .dagCBOR {
                guard let bytes = try await store.block(for: previous) else {
                    throw RepositoryError.missingRecordBlock(path: change.path.mstKey)
                }
                result.exportedRecords -= 1
                result.framedBlockBytes -= RepositoryFootprint.framedSize(cid: previous, byteCount: bytes.count)
            }
            if let cid = change.recordCID {
                guard let size = recordSizes[cid] else {
                    throw RepositoryError.missingRecordBlock(path: change.path.mstKey)
                }
                result.exportedRecords += 1
                result.framedBlockBytes += RepositoryFootprint.framedSize(cid: cid, byteCount: size)
            }
        }
        return result
    }

    // MARK: Reading

    /// The CID of the record at a path, or `nil` if there is none.
    ///
    /// Reads only the MST nodes on the path to the key.
    public func recordCID(collection: String, recordKey: String) async throws -> CID? {
        let path = try Self.path(collection: collection, recordKey: recordKey)
        do {
            return try await RepositoryMSTProof.membership(
                rootCID: commit.dataCID,
                path: path,
                blocks: store,
                limits: options.limits,
                options: options.policy.mstOptions
            )
        } catch let error as RepositoryMSTValidationError {
            throw RepositoryError.tree(error)
        }
    }

    /// The record at a path, or `nil` if there is none.
    public func record(collection: String, recordKey: String) async throws -> RepositoryRecord? {
        let path = try Self.path(collection: collection, recordKey: recordKey)
        guard let cid = try await recordCID(collection: collection, recordKey: recordKey) else {
            return nil
        }
        return try await loadRecord(at: path, cid: cid)
    }

    /// Calls `body` with every record, in key order: collections in byte
    /// order, record keys in byte order within each.
    ///
    /// - Parameters:
    ///   - collection: Only this collection. All collections if `nil`.
    ///   - body: Receives each record. Records whose leaf link is not a
    ///     blessed DAG-CBOR CID are skipped; use
    ///     ``forEachRecordReference(collection:_:)`` to see their links.
    public func forEachRecord(
        collection: String? = nil,
        _ body: (RepositoryRecord) async throws -> Void
    ) async throws {
        try await walk(range: Self.range(collection: collection)) { leaf in
            guard leaf.recordCID.blessedKind == .dagCBOR else { return }
            try await body(self.loadRecord(at: leaf.path, cid: leaf.recordCID))
        }
    }

    /// Calls `body` with the path and CID of every record, in key order,
    /// without reading any record block.
    public func forEachRecordReference(
        collection: String? = nil,
        _ body: (PublicRepositoryPath, CID) async throws -> Void
    ) async throws {
        try await walk(range: Self.range(collection: collection)) { leaf in
            try await body(leaf.path, leaf.recordCID)
        }
    }

    /// Every record of one collection, in record-key order.
    ///
    /// Convenient for small collections. For large ones prefer
    /// ``forEachRecord(collection:_:)``, which does not accumulate.
    public func records(collection: String) async throws -> [RepositoryRecord] {
        var result: [RepositoryRecord] = []
        try await forEachRecord(collection: collection) { result.append($0) }
        return result
    }

    /// The collections that have at least one record, in byte order.
    public func collections() async throws -> [String] {
        var result: [String] = []
        try await forEachRecordReference { path, _ in
            if result.last != path.collection {
                result.append(path.collection)
            }
        }
        return result
    }

    /// The repository's MST, for operations this type does not wrap.
    public func tree() throws -> RepositoryMST {
        try RepositoryMST.load(
            rootCID: commit.dataCID,
            blocks: store,
            limits: options.limits,
            options: options.policy.mstOptions
        )
    }

    // MARK: Proofs

    /// Builds the proof that a record exists at a path, or that none does.
    ///
    /// The result is what a server returns from
    /// `com.atproto.sync.getRecord`: the signed commit, the MST nodes on the
    /// path to the key, and the record block if the key is present.
    public func recordProof(collection: String, recordKey: String) async throws -> RepositoryRecordProof {
        let path = try Self.path(collection: collection, recordKey: recordKey)
        let found: (nodes: [PublicRepositoryBlock], recordCID: CID?)
        do {
            found = try await RepositoryMSTProof.pathBlocks(
                rootCID: commit.dataCID,
                path: path,
                blocks: store,
                limits: options.limits,
                options: options.policy.mstOptions
            )
        } catch let error as RepositoryMSTValidationError {
            throw RepositoryError.tree(error)
        }
        var blocks = [PublicRepositoryBlock(cid: commit.cid, bytes: commit.bytes)]
        blocks.append(contentsOf: found.nodes)
        if let recordCID = found.recordCID {
            let record = try await loadRecord(at: path, cid: recordCID)
            blocks.append(PublicRepositoryBlock(cid: record.cid, bytes: record.bytes))
        }
        return RepositoryRecordProof(
            commitCID: commit.cid,
            path: path,
            recordCID: found.recordCID,
            blocks: blocks,
            repositoryLimits: options.limits
        )
    }

    /// Checks a record proof: the body of a `com.atproto.sync.getRecord`
    /// response.
    ///
    /// The proof is accepted only if the commit is for `did` and is signed
    /// as `verification` requires, and every MST node from the commit's root
    /// to the key is present and hashes to the link that names it. A proof
    /// with a node missing throws; it is never read as "no such record".
    ///
    /// - Parameters:
    ///   - car: The proof archive.
    ///   - did: The account the record is claimed to belong to.
    ///   - collection: The record's collection.
    ///   - recordKey: The record's key.
    ///   - verification: How to authenticate the commit.
    ///   - options: Limits and read policy.
    /// - Returns: The record, or a result whose `record` is `nil` when the
    ///   proof shows the path is empty in this commit.
    public static func verifyRecordProof(
        car: Data,
        did: String,
        collection: String,
        recordKey: String,
        verification: RepositoryCommitVerification,
        options: RepositoryOptions = .default
    ) async throws -> VerifiedRecordProof {
        let path = try Self.path(collection: collection, recordKey: recordKey)
        let store = InMemoryRepositoryBlockStore()
        let parsed: PublicRepositoryCARParseResult
        do {
            parsed = try await PublicRepositoryCAR.parseIncrementally(
                from: DataCARByteSource(car),
                to: RepositoryStoreFrameSink(store: store),
                limits: options.limits,
                policy: options.policy
            )
        } catch let error as PublicRepositoryCARError {
            throw RepositoryError.car(error)
        }
        // A proof holds only part of the tree, so the tree is not walked.
        let repository = try await open(
            commitCID: parsed.rootCID,
            store: store,
            verification: verification,
            expectedDID: did,
            options: options,
            verifiesTree: false
        )
        let record = try await repository.record(collection: collection, recordKey: recordKey)
        return VerifiedRecordProof(commit: repository.commit, path: path, record: record)
    }

    // MARK: Writing

    /// Applies record writes and signs a new commit.
    ///
    /// The new blocks are written to the repository's store and the returned
    /// result carries a `Repository` positioned at the new commit. This value
    /// is unchanged and still describes the previous commit.
    ///
    /// An empty `writes` array produces a new commit over the unchanged tree,
    /// which is what an account publishes after rotating its signing key.
    ///
    /// - Parameters:
    ///   - writes: Creates, updates and deletes. A path may appear once.
    ///   - signer: The account's signing key, on either curve.
    ///   - revision: The new revision. By default the current time, or one
    ///     microsecond after the current revision if the clock has not
    ///     advanced past it; revisions never repeat or go backwards.
    ///   - expectedCommitCID: Refuse to write unless the repository is at
    ///     this commit (compare-and-swap).
    /// - Throws: ``RepositoryError``;
    ///   ``RepositoryError/limitExceeded(_:limit:)`` before signing when the
    ///   resulting repository would break a limit in
    ///   ``RepositoryOptions/limits``, and
    ///   ``RepositoryError/invalidRecord(path:)`` when a written record would
    ///   fail validation under ``RepositoryOptions/policy``. The check costs time proportional to
    ///   the nodes the commit replaces, except on a repository opened without
    ///   walking its tree, where the first commit walks it once.
    public func commit(
        _ writes: [PublicRepositoryWrite],
        signer: any ATProtoSigner,
        revision: PublicRepositoryTID? = nil,
        expectedCommitCID: CID? = nil
    ) async throws -> RepositoryCommitResult {
        let batch: PublicRepositoryWriteBatch
        let state: PublicRepositoryState
        let nextRevision: PublicRepositoryTID
        do {
            batch = writes.isEmpty
                ? try .empty(expectedCommitCID: expectedCommitCID)
                : try PublicRepositoryWriteBatch(
                    writes: writes,
                    expectedCommitCID: expectedCommitCID,
                    limits: options.limits
                )
            state = try PublicRepositoryState(
                did: commit.did,
                revision: commit.revision.value,
                commitCID: commit.cid,
                dataCID: commit.dataCID
            )
            nextRevision = try revision ?? PublicRepositoryTID.next(after: commit.revision)
        } catch let error as PublicRepositoryDomainError {
            throw RepositoryError.invalidWrites(error)
        }

        // Every whole-repository limit the read paths enforce is checked on
        // the finished tree before the signer runs: a commit that its own
        // options could not verify, export or reopen is never signed or
        // persisted.
        let base: RepositoryFootprint
        if let footprint {
            base = footprint
        } else {
            base = try await measure().footprint
        }
        var nextFootprint = base

        let mutation: PreparedPublicRepositoryMutation
        do {
            mutation = try await PublicRepositoryEngine.apply(
                repositoryDID: commit.did,
                currentState: state,
                blocks: store,
                revision: nextRevision.value,
                batch: batch,
                limits: options.limits,
                signer: ATProtoRepositoryCommitSigner(signer),
                signingGeneration: 1,
                mstOptions: options.policy.mstOptions
            ) { unsigned in
                try self.checkWrittenBlocks(of: unsigned)
                nextFootprint = try await self.footprint(after: unsigned, from: base)
                try nextFootprint.check(
                    options.limits, commitCID: commit.cid, commitByteCount: unsigned.commitByteCount
                )
            }
        } catch let error as PublicRepositoryEngineError {
            throw RepositoryError.write(error)
        }

        let newBlocks = mutation.newBlocks.orderedBlocks
        try await store.put(newBlocks)
        try await store.flush()

        // The commit leads the diff, as it must lead a CAR slice.
        let commitBlock = PublicRepositoryBlock(
            cid: mutation.signedCommit.commitCID,
            bytes: mutation.signedCommit.signedCommitBytes
        )
        let diffBlocks = [commitBlock]
            + mutation.relevantBlocks.orderedBlocks.filter { $0.cid != commitBlock.cid }

        let next = Repository(
            commit: RepositoryCommit(
                cid: mutation.signedCommit.commitCID,
                did: commit.did,
                revision: mutation.signedCommit.descriptor.revision,
                dataCID: mutation.signedCommit.descriptor.dataCID,
                previousCommitCID: nil,
                signature: mutation.signedCommit.signature,
                bytes: mutation.signedCommit.signedCommitBytes,
                isSignatureVerified: true
            ),
            store: store,
            options: options,
            // Counts are exact; the root layer is not tracked across writes.
            // Call `verify()` for a fresh root layer.
            statistics: statistics.map {
                RepositoryStatistics(
                    recordCount: nextFootprint.records,
                    mstNodeCount: nextFootprint.mstNodes,
                    rootLayer: $0.rootLayer,
                    unverifiableRecordCount: nextFootprint.records - nextFootprint.exportedRecords
                )
            },
            footprint: nextFootprint
        )
        return RepositoryCommitResult(
            repository: next,
            operations: mutation.operations,
            previousCommitCID: commit.cid,
            previousDataCID: mutation.previousDataCID,
            since: commit.revision,
            newBlocks: newBlocks,
            diffBlocks: diffBlocks
        )
    }

    // MARK: Exporting

    /// Writes the repository as a CAR archive.
    ///
    /// - Parameters:
    ///   - sink: Receives the archive bytes as they are produced.
    ///   - order: Block order. ``RepositoryCARBlockOrder/streamable`` by
    ///     default, which needs the least memory.
    /// - Returns: The number of bytes and blocks written.
    @discardableResult
    public func exportCAR(
        to sink: any PublicRepositoryCARByteSink,
        order: RepositoryCARBlockOrder = .streamable
    ) async throws -> PublicRepositoryCARWriteResult {
        do {
            switch order {
            case .streamable:
                let writer = try CARFrameWriter(sink: sink, limits: options.limits)
                try await writer.writeHeader(rootCID: commit.cid)
                try await writer.writeBlock(PublicRepositoryBlock(cid: commit.cid, bytes: commit.bytes))
                try await walk(range: .all, onNode: { try await writer.writeBlock($0) }) { leaf in
                    guard leaf.recordCID.blessedKind == .dagCBOR else { return }
                    let record = try await self.loadRecord(at: leaf.path, cid: leaf.recordCID)
                    try await writer.writeBlock(PublicRepositoryBlock(cid: record.cid, bytes: record.bytes))
                }
                return writer.result
            case .breadthFirst:
                let structural = try PublicRepositoryCommitCodec.structurallyValidate(
                    signedCommitBytes: commit.bytes,
                    expectedCommitCID: commit.cid
                )
                return try await PublicRepositoryCAR.export(
                    signedCommit: structural,
                    blocks: store,
                    to: sink,
                    limits: options.limits,
                    policy: options.policy
                )
            case .stored:
                let writer = try CARFrameWriter(sink: sink, limits: options.limits)
                try await writer.writeHeader(rootCID: commit.cid)
                for cid in try await store.storedCIDs() {
                    guard let bytes = try await store.block(for: cid) else {
                        throw RepositoryError.tree(.missingBlock)
                    }
                    try await writer.writeBlock(PublicRepositoryBlock(cid: cid, bytes: bytes))
                }
                return writer.result
            }
        } catch let error as PublicRepositoryCARError {
            throw RepositoryError.car(error)
        } catch let error as PublicRepositoryCommitError {
            throw RepositoryError.commit(error)
        }
    }

    /// The repository as a CAR archive in memory.
    public func exportCAR(order: RepositoryCARBlockOrder = .streamable) async throws -> Data {
        let sink = DataCARByteSink()
        try await exportCAR(to: sink, order: order)
        return await sink.data
    }

    // MARK: Internals

    private static func path(collection: String, recordKey: String) throws -> PublicRepositoryPath {
        do {
            return try PublicRepositoryPath(collection: collection, recordKey: recordKey)
        } catch {
            throw RepositoryError.invalidPath
        }
    }

    private static func range(collection: String?) throws -> RepositoryMSTWalker.KeyRange {
        guard let collection else { return .all }
        // Validate the NSID by building a path with a placeholder key.
        _ = try path(collection: collection, recordKey: "self")
        return .collection(collection)
    }

    @discardableResult
    private func walk(
        range: RepositoryMSTWalker.KeyRange,
        onNode: ((PublicRepositoryBlock) async throws -> Void)? = nil,
        _ onLeaf: (RepositoryMSTLeaf) async throws -> Void
    ) async throws -> RepositoryMSTWalkSummary {
        do {
            return try await RepositoryMSTWalker.walk(
                rootCID: commit.dataCID,
                blocks: store,
                limits: options.limits,
                options: options.policy.mstOptions,
                range: range,
                onNode: onNode
            ) { leaf in
                try await onLeaf(leaf)
                return true
            }
        } catch let error as RepositoryMSTValidationError {
            throw RepositoryError.tree(error)
        }
    }

    /// Reads one record block, re-hashes it, and checks it is a valid record
    /// for its path.
    private func loadRecord(at path: PublicRepositoryPath, cid: CID) async throws -> RepositoryRecord {
        guard cid.blessedKind == .dagCBOR else {
            throw RepositoryError.unsupportedRecordCID(path: path.mstKey)
        }
        guard let bytes = try await store.block(for: cid) else {
            throw RepositoryError.missingRecordBlock(path: path.mstKey)
        }
        guard cid.matchesContent(bytes) else {
            throw RepositoryError.recordBlockCIDMismatch(path: path.mstKey)
        }
        do {
            try RepositoryMSTValidation.validateRecordBlock(
                bytes, for: path, limits: options.limits, policy: options.policy
            )
        } catch {
            throw RepositoryError.invalidRecord(path: path.mstKey)
        }
        return RepositoryRecord(
            path: path, cid: cid, bytes: bytes,
            limits: options.limits, policy: options.policy
        )
    }

    private static func verifiedCommit(
        bytes: Data,
        cid: CID,
        verification: RepositoryCommitVerification,
        expectedDID: String?
    ) async throws -> RepositoryCommit {
        do {
            guard try PublicRepositoryCommitCodec.commitVersion(ofSignedCommitBytes: bytes) == 3 else {
                throw RepositoryError.legacyCommitVersion
            }
            let descriptor: PublicRepositoryCommitDescriptor
            let signature: Data
            let isVerified: Bool
            switch verification {
            case let .signingKey(key):
                let verified = try PublicRepositoryCommitCodec.verify(
                    signedCommitBytes: bytes, expectedCommitCID: cid, publicKey: key
                )
                (descriptor, signature, isVerified) = (verified.descriptor, verified.signature, true)
            case let .keyResolver(resolver):
                let verified = try await PublicRepositoryCommitCodec.verify(
                    signedCommitBytes: bytes, expectedCommitCID: cid, keyResolver: resolver
                )
                (descriptor, signature, isVerified) = (verified.descriptor, verified.signature, true)
            case .unauthenticated:
                let structural = try PublicRepositoryCommitCodec.structurallyValidate(
                    signedCommitBytes: bytes, expectedCommitCID: cid
                )
                (descriptor, signature, isVerified) = (structural.descriptor, structural.signature, false)
            }
            if let expectedDID, expectedDID != descriptor.did {
                throw RepositoryError.didMismatch(expected: expectedDID, actual: descriptor.did)
            }
            return RepositoryCommit(
                cid: cid,
                did: descriptor.did,
                revision: descriptor.revision,
                dataCID: descriptor.dataCID,
                previousCommitCID: descriptor.previousCommitCID,
                signature: signature,
                bytes: bytes,
                isSignatureVerified: isVerified
            )
        } catch let error as PublicRepositoryCommitError {
            throw RepositoryError.commit(error)
        }
    }
}
