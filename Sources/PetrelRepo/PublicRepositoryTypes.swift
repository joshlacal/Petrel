import Foundation
import Petrel

public enum PublicRepositoryDomainError: Error, Sendable, Equatable {
    case invalidCollection
    case invalidRecordKey
    case pathTooLong
    case invalidRevision
    case invalidDID
    case unsupportedCID
    case blockCIDMismatch
    case invalidRecordType
    case invalidRecordLink
    case invalidRecordInteger
    case recordNestingTooDeep
    case recordTooLarge
    case duplicateBlockConflict
    case relevantBlockBudgetExceeded
    case emptyWriteBatch
    case tooManyWrites
    case duplicateWritePath
}

/// A repository path: `<collection>/<record-key>`, the key of one record in
/// the MST.
public struct PublicRepositoryPath: Hashable, Sendable, CustomStringConvertible {
    public static let maximumCollectionCharacters = 317
    public static let maximumRecordKeyCharacters = 512
    public static let maximumMSTKeyBytes = 1_024

    public let collection: String
    public let recordKey: String
    public let mstKey: String
    public let mstKeyBytes: Data
    public let keyDepth: Int

    public init(collection: String, recordKey: String) throws {
        guard Self.isValidCollection(collection) else {
            throw PublicRepositoryDomainError.invalidCollection
        }
        guard Self.isValidRecordKey(recordKey) else {
            throw PublicRepositoryDomainError.invalidRecordKey
        }
        let key = "\(collection)/\(recordKey)"
        let bytes = Data(key.utf8)
        guard bytes.count <= Self.maximumMSTKeyBytes else {
            throw PublicRepositoryDomainError.pathTooLong
        }
        self.collection = collection
        self.recordKey = recordKey
        self.mstKey = key
        self.mstKeyBytes = bytes
        self.keyDepth = RepositoryMSTCodec.keyDepth(forASCIIBytes: bytes)
    }

    /// Parses an MST key (`<collection>/<record-key>`).
    ///
    /// - Parameters:
    ///   - mstKey: The whole key.
    ///   - syntax: `.repositoryPath` (the default) requires a valid NSID and
    ///     record key. `.mstKey` applies only the reference implementation's
    ///     tree-level rule, for trees that are not repositories (such as the
    ///     official MST test vectors).
    public init(mstKey: String, syntax: RepositoryMSTKeySyntax = .repositoryPath) throws {
        var mutable = mstKey
        self = try mutable.withUTF8 { buf in
            let span = Span<UInt8>(_unsafeElements: buf)
            return try Self(mstKeySpan: span, existingString: mstKey, syntax: syntax)
        }
    }

    internal init(mstKeySpan span: Span<UInt8>, syntax: RepositoryMSTKeySyntax = .repositoryPath) throws {
        try self.init(mstKeySpan: span, existingString: nil, syntax: syntax)
    }

    private init(mstKeySpan span: Span<UInt8>, existingString: String?, syntax: RepositoryMSTKeySyntax) throws {
        var slashIndex = -1
        for i in 0 ..< span.count {
            let b = span[i]
            if b >= 0x80 {
                throw PublicRepositoryDomainError.invalidCollection
            }
            if b == 0x2f {
                if slashIndex >= 0 {
                    throw PublicRepositoryDomainError.invalidCollection
                }
                slashIndex = i
            }
        }
        guard slashIndex >= 0 else {
            throw PublicRepositoryDomainError.invalidCollection
        }
        let collectionSpan = span.extracting(0 ..< slashIndex)
        let recordKeySpan = span.extracting((slashIndex + 1) ..< span.count)
        switch syntax {
        case .repositoryPath:
            guard Self.isValidCollection(collectionSpan) else {
                throw PublicRepositoryDomainError.invalidCollection
            }
            guard Self.isValidRecordKey(recordKeySpan) else {
                throw PublicRepositoryDomainError.invalidRecordKey
            }
            guard span.count <= Self.maximumMSTKeyBytes else {
                throw PublicRepositoryDomainError.pathTooLong
            }
            let collection = collectionSpan.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
            let recordKey = recordKeySpan.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
            let key = existingString ?? span.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
            let bytes = span.withUnsafeBytes { Data($0) }
            self = Self(
                uncheckedCollection: collection,
                recordKey: recordKey,
                mstKey: key,
                mstKeyBytes: bytes
            )
        case .mstKey:
            guard !collectionSpan.isEmpty, !recordKeySpan.isEmpty else {
                throw PublicRepositoryDomainError.invalidRecordKey
            }
            for i in 0 ..< span.count {
                if !Self.isMSTKeyByte(span[i]) {
                    throw PublicRepositoryDomainError.invalidRecordKey
                }
            }
            guard span.count <= Self.maximumMSTKeyBytes else {
                throw PublicRepositoryDomainError.pathTooLong
            }
            let collection = collectionSpan.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
            let recordKey = recordKeySpan.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
            let key = existingString ?? span.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
            let bytes = span.withUnsafeBytes { Data($0) }
            self = Self(
                uncheckedCollection: collection,
                recordKey: recordKey,
                mstKey: key,
                mstKeyBytes: bytes
            )
        }
    }

    private init(
        uncheckedCollection collection: String,
        recordKey: String,
        mstKey: String,
        mstKeyBytes: Data
    ) {
        self.collection = collection
        self.recordKey = recordKey
        self.mstKey = mstKey
        self.mstKeyBytes = mstKeyBytes
        keyDepth = RepositoryMSTCodec.keyDepth(forASCIIBytes: mstKeyBytes)
    }

    private static func isMSTKeyByte(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte)
            || (48...57).contains(byte)
            || byte == 95 || byte == 126 || byte == 46
            || byte == 58 || byte == 45 || byte == 47
    }

    public var description: String { mstKey }

    public static func == (lhs: PublicRepositoryPath, rhs: PublicRepositoryPath) -> Bool {
        lhs.mstKey == rhs.mstKey
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(mstKey)
    }

    /// Mirrors the human-readable validator in pinned `@atproto/syntax`.
    private static func isValidCollection(_ value: String) -> Bool {
        var mutable = value
        return mutable.withUTF8 { buf in
            isValidCollection(Span<UInt8>(_unsafeElements: buf))
        }
    }

    private static func isValidCollection(_ bytes: Span<UInt8>) -> Bool {
        let count = bytes.count
        guard count > 0, count <= maximumCollectionCharacters else { return false }
        var segmentCount = 0
        var segStart = 0
        var firstSegFirstByte: UInt8 = 0
        var lastSegStart = 0
        var lastSegEnd = 0

        for i in 0 ... count {
            let isEnd = (i == count)
            let b: UInt8 = isEnd ? 0x2e : bytes[i]
            if !isEnd {
                let ok = (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
                    || (b >= 48 && b <= 57) || b == 45 || b == 46
                if !ok { return false }
            }
            if b == 0x2e {
                let segLen = i - segStart
                guard segLen >= 1, segLen <= 63 else { return false }
                guard bytes[segStart] != 45, bytes[i - 1] != 45 else { return false }
                if segmentCount == 0 {
                    firstSegFirstByte = bytes[segStart]
                }
                lastSegStart = segStart
                lastSegEnd = i
                segmentCount += 1
                segStart = i + 1
            }
        }
        guard segmentCount >= 3 else { return false }
        guard !(firstSegFirstByte >= 48 && firstSegFirstByte <= 57) else { return false }
        let nameFirst = bytes[lastSegStart]
        guard !(nameFirst >= 48 && nameFirst <= 57) else { return false }
        for i in lastSegStart ..< lastSegEnd {
            if bytes[i] == 45 { return false }
        }
        return true
    }

    private static func isValidRecordKey(_ value: String) -> Bool {
        var mutable = value
        return mutable.withUTF8 { buf in
            isValidRecordKey(Span<UInt8>(_unsafeElements: buf))
        }
    }

    private static func isValidRecordKey(_ bytes: Span<UInt8>) -> Bool {
        let count = bytes.count
        guard count >= 1, count <= maximumRecordKeyCharacters else { return false }
        if count == 1 && bytes[0] == 46 { return false }
        if count == 2 && bytes[0] == 46 && bytes[1] == 46 { return false }
        for i in 0 ..< count {
            let b = bytes[i]
            let ok = (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
                || (b >= 48 && b <= 57)
                || b == 95 || b == 126 || b == 46
                || b == 58 || b == 45
            if !ok { return false }
        }
        return true
    }
}

/// The CID rule for repository structure: commits, MST nodes, and records
/// written by this library must use the blessed DAG-CBOR CID (CIDv1,
/// `dag-cbor`, SHA-256).
///
/// The rule itself is `CID.blessedKind` in `PetrelCore`; this type only
/// applies it and reports in the repository error vocabulary. `CID` is the
/// one CID type in Petrel: ``PetrelCID`` is a deprecated alias for it.
public enum PublicRepositoryCID {
    /// Requires `cid` to be a blessed DAG-CBOR CID.
    public static func validate(_ cid: CID) throws {
        guard cid.blessedKind == .dagCBOR else {
            throw PublicRepositoryDomainError.unsupportedCID
        }
    }

    /// Strictly parses the canonical string form of a blessed DAG-CBOR CID.
    public static func parse(_ string: String) throws -> CID {
        do {
            return try CID.parseBlessed(string, kind: .dagCBOR)
        } catch {
            throw PublicRepositoryDomainError.unsupportedCID
        }
    }

    /// Requires `cid` to be a blessed DAG-CBOR CID and `blockBytes` to hash
    /// to it.
    public static func validate(_ cid: CID, blockBytes: Data) throws {
        try validate(cid, blockBytes: blockBytes.bytes)
    }

    /// Zero-copy `RawSpan` overload for validating a blessed DAG-CBOR block digest.
    public static func validate(_ cid: CID, blockBytes: RawSpan) throws {
        try validate(cid)
        guard cid.matchesContent(blockBytes) else {
            throw PublicRepositoryDomainError.blockCIDMismatch
        }
    }
}

public struct PublicRepositoryState: Sendable, Equatable {
    public let did: String
    public let revision: String
    public let commitCID: CID
    public let dataCID: CID

    public init(did: String, revision: String, commitCID: CID, dataCID: CID) throws {
        guard (try? DID(didString: did)) != nil else {
            throw PublicRepositoryDomainError.invalidDID
        }
        _ = try PublicRepositoryTID(revision)
        try PublicRepositoryCID.validate(commitCID)
        try PublicRepositoryCID.validate(dataCID)
        self.did = did
        self.revision = revision
        self.commitCID = commitCID
        self.dataCID = dataCID
    }
}

public enum PublicRepositoryWrite: Sendable, Equatable {
    case create(path: PublicRepositoryPath, record: PublicRecord)
    case update(path: PublicRepositoryPath, record: PublicRecord, expectedRecordCID: CID?)
    case delete(path: PublicRepositoryPath, expectedRecordCID: CID?)

    public var path: PublicRepositoryPath {
        switch self {
        case let .create(path, _), let .update(path, _, _), let .delete(path, _):
            return path
        }
    }

    public var expectedRecordCID: CID? {
        switch self {
        case .create:
            return nil
        case let .update(_, _, expected), let .delete(_, expected):
            return expected
        }
    }
}

/// Shape-only validation performed before record encoding or MST reads.
public struct PublicRepositoryWriteBatch: Sendable, Equatable {
    public let writes: [PublicRepositoryWrite]
    public let expectedCommitCID: CID?

    public init(
        writes: [PublicRepositoryWrite],
        expectedCommitCID: CID? = nil,
        limits: PublicRepositoryLimits = .standard
    ) throws {
        guard !writes.isEmpty else { throw PublicRepositoryDomainError.emptyWriteBatch }
        guard writes.count <= limits.maximumWrites else { throw PublicRepositoryDomainError.tooManyWrites }
        var paths = Set<PublicRepositoryPath>()
        for write in writes {
            guard paths.insert(write.path).inserted else {
                throw PublicRepositoryDomainError.duplicateWritePath
            }
            if let cid = write.expectedRecordCID {
                try PublicRepositoryCID.validate(cid)
            }
        }
        if let expectedCommitCID {
            try PublicRepositoryCID.validate(expectedCommitCID)
        }
        self.writes = writes
        self.expectedCommitCID = expectedCommitCID
    }

    private init(emptyWithExpectedCommitCID expectedCommitCID: CID?) {
        writes = []
        self.expectedCommitCID = expectedCommitCID
    }

    /// A batch with no writes. Applying it produces a new signed commit over
    /// the unchanged tree: what an account publishes after rotating its
    /// signing key.
    public static func empty(expectedCommitCID: CID? = nil) throws -> Self {
        if let expectedCommitCID {
            try PublicRepositoryCID.validate(expectedCommitCID)
        }
        return Self(emptyWithExpectedCommitCID: expectedCommitCID)
    }
}
