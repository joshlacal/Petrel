import Foundation
import Petrel
import PetrelFirehose

/// One record mutation from the Jetstream v2 stream or archive.
public struct JetstreamCommitEvent: Sendable {
    /// Jetstream's monotonic per-event sequence number; the stream cursor. On the legacy
    /// `/subscribe` API, which has no sequence numbers, this is the event's `time_us`, and that
    /// is the value ``JetstreamSubscription`` sends back as `cursor` when it resumes.
    public let seq: Int64
    public let did: String
    /// Display timestamp, unix microseconds.
    public let timeUS: Int64
    /// When Jetstream witnessed the event, unix microseconds: the v2 payload's `witnessedAt`, or
    /// the `witnessed_at` column of an archive row. `timeUS` can differ from it after an operator
    /// timestamp import; v2 timestamp cursors translate against this value. Nil on the legacy
    /// API and when the field is absent or not a valid RFC 3339 time.
    public let witnessedAtUS: Int64?
    /// The separate integer `cursor` field some legacy `/subscribe` hosts add to each event.
    /// Informational only: resume uses ``seq`` (`time_us`), the cursor the legacy API documents.
    /// Nil on the v2 API, where ``seq`` is the cursor, and when a host omits it.
    public let legacyCursor: Int64?
    /// Repo rev of the commit that produced this op.
    public let rev: String
    public let operation: RelayRepoAction
    public let collection: String
    public let rkey: String
    /// CID of the record; absent for deletes and for archive rows.
    public let cid: String?
    /// Raw JSON bytes of the record; nil on deletes or when record decoding
    /// from an archive payload failed.
    public let recordJSON: Data?

    public init(
        seq: Int64, did: String, timeUS: Int64, rev: String, operation: RelayRepoAction,
        collection: String, rkey: String, cid: String? = nil, recordJSON: Data? = nil
    ) {
        self.init(
            seq: seq, did: did, timeUS: timeUS, rev: rev, operation: operation,
            collection: collection, rkey: rkey, cid: cid, recordJSON: recordJSON,
            witnessedAtUS: nil, legacyCursor: nil
        )
    }

    public init(
        seq: Int64, did: String, timeUS: Int64, rev: String, operation: RelayRepoAction,
        collection: String, rkey: String, cid: String?, recordJSON: Data?,
        witnessedAtUS: Int64?, legacyCursor: Int64?
    ) {
        self.seq = seq
        self.did = did
        self.timeUS = timeUS
        self.rev = rev
        self.operation = operation
        self.collection = collection
        self.rkey = rkey
        self.cid = cid
        self.recordJSON = recordJSON
        self.witnessedAtUS = witnessedAtUS
        self.legacyCursor = legacyCursor
    }

    /// Decode `recordJSON` into Petrel's `ATProtocolUnknown` record slot.
    public func decodedRecord() -> ATProtocolUnknown? {
        guard let recordJSON else { return nil }
        return try? JSONCoders.decode(ATProtocolUnknown.self, from: recordJSON)
    }
}

public struct JetstreamIdentityEvent: Sendable {
    /// Jetstream's monotonic per-event sequence number; the stream cursor. On the legacy
    /// `/subscribe` API, which has no sequence numbers, this is the event's `time_us`, and that
    /// is the value ``JetstreamSubscription`` sends back as `cursor` when it resumes.
    public let seq: Int64
    public let did: String
    /// Display timestamp, unix microseconds.
    public let timeUS: Int64
    /// When Jetstream witnessed the event, unix microseconds: the v2 payload's `witnessedAt`, or
    /// the `witnessed_at` column of an archive row. `timeUS` can differ from it after an operator
    /// timestamp import; v2 timestamp cursors translate against this value. Nil on the legacy
    /// API and when the field is absent or not a valid RFC 3339 time.
    public let witnessedAtUS: Int64?
    /// The separate integer `cursor` field some legacy `/subscribe` hosts add to each event.
    /// Informational only: resume uses ``seq`` (`time_us`), the cursor the legacy API documents.
    /// Nil on the v2 API, where ``seq`` is the cursor, and when a host omits it.
    public let legacyCursor: Int64?
    /// Wrapped upstream event; nil when its decode failed (envelope fields remain valid).
    public let identity: ComAtprotoSyncSubscribeRepos.Identity?

    public init(seq: Int64, did: String, timeUS: Int64, identity: ComAtprotoSyncSubscribeRepos.Identity?) {
        self.init(seq: seq, did: did, timeUS: timeUS, identity: identity, witnessedAtUS: nil, legacyCursor: nil)
    }

    public init(
        seq: Int64, did: String, timeUS: Int64, identity: ComAtprotoSyncSubscribeRepos.Identity?,
        witnessedAtUS: Int64?, legacyCursor: Int64?
    ) {
        self.seq = seq
        self.did = did
        self.timeUS = timeUS
        self.identity = identity
        self.witnessedAtUS = witnessedAtUS
        self.legacyCursor = legacyCursor
    }
}

public struct JetstreamAccountEvent: Sendable {
    /// Jetstream's monotonic per-event sequence number; the stream cursor. On the legacy
    /// `/subscribe` API, which has no sequence numbers, this is the event's `time_us`, and that
    /// is the value ``JetstreamSubscription`` sends back as `cursor` when it resumes.
    public let seq: Int64
    public let did: String
    /// Display timestamp, unix microseconds.
    public let timeUS: Int64
    /// When Jetstream witnessed the event, unix microseconds: the v2 payload's `witnessedAt`, or
    /// the `witnessed_at` column of an archive row. `timeUS` can differ from it after an operator
    /// timestamp import; v2 timestamp cursors translate against this value. Nil on the legacy
    /// API and when the field is absent or not a valid RFC 3339 time.
    public let witnessedAtUS: Int64?
    /// The separate integer `cursor` field some legacy `/subscribe` hosts add to each event.
    /// Informational only: resume uses ``seq`` (`time_us`), the cursor the legacy API documents.
    /// Nil on the v2 API, where ``seq`` is the cursor, and when a host omits it.
    public let legacyCursor: Int64?
    /// Wrapped upstream event; nil when its decode failed (envelope fields remain valid).
    public let account: ComAtprotoSyncSubscribeRepos.Account?

    public init(seq: Int64, did: String, timeUS: Int64, account: ComAtprotoSyncSubscribeRepos.Account?) {
        self.init(seq: seq, did: did, timeUS: timeUS, account: account, witnessedAtUS: nil, legacyCursor: nil)
    }

    public init(
        seq: Int64, did: String, timeUS: Int64, account: ComAtprotoSyncSubscribeRepos.Account?,
        witnessedAtUS: Int64?, legacyCursor: Int64?
    ) {
        self.seq = seq
        self.did = did
        self.timeUS = timeUS
        self.account = account
        self.witnessedAtUS = witnessedAtUS
        self.legacyCursor = legacyCursor
    }
}

public struct JetstreamSyncEvent: Sendable {
    /// Jetstream's monotonic per-event sequence number; the stream cursor. On the legacy
    /// `/subscribe` API, which has no sequence numbers, this is the event's `time_us`, and that
    /// is the value ``JetstreamSubscription`` sends back as `cursor` when it resumes.
    public let seq: Int64
    public let did: String
    /// Display timestamp, unix microseconds.
    public let timeUS: Int64
    /// When Jetstream witnessed the event, unix microseconds: the v2 payload's `witnessedAt`, or
    /// the `witnessed_at` column of an archive row. `timeUS` can differ from it after an operator
    /// timestamp import; v2 timestamp cursors translate against this value. Nil on the legacy
    /// API and when the field is absent or not a valid RFC 3339 time.
    public let witnessedAtUS: Int64?
    /// The separate integer `cursor` field some legacy `/subscribe` hosts add to each event.
    /// Informational only: resume uses ``seq`` (`time_us`), the cursor the legacy API documents.
    /// Nil on the v2 API, where ``seq`` is the cursor, and when a host omits it.
    public let legacyCursor: Int64?
    /// Wrapped upstream event; nil when its decode failed (envelope fields remain valid).
    public let sync: ComAtprotoSyncSubscribeRepos.Sync?

    public init(seq: Int64, did: String, timeUS: Int64, sync: ComAtprotoSyncSubscribeRepos.Sync?) {
        self.init(seq: seq, did: did, timeUS: timeUS, sync: sync, witnessedAtUS: nil, legacyCursor: nil)
    }

    public init(
        seq: Int64, did: String, timeUS: Int64, sync: ComAtprotoSyncSubscribeRepos.Sync?,
        witnessedAtUS: Int64?, legacyCursor: Int64?
    ) {
        self.seq = seq
        self.did = did
        self.timeUS = timeUS
        self.sync = sync
        self.witnessedAtUS = witnessedAtUS
        self.legacyCursor = legacyCursor
    }
}

/// Advisory, non-fatal notice; carries no seq and does not advance the cursor.
public struct JetstreamInfoEvent: Sendable {
    public let name: String
    public let message: String?

    public init(name: String, message: String? = nil) {
        self.name = name
        self.message = message
    }
}

public enum JetstreamEvent: Sendable {
    case commit(JetstreamCommitEvent)
    case identity(JetstreamIdentityEvent)
    case account(JetstreamAccountEvent)
    case sync(JetstreamSyncEvent)
    case info(JetstreamInfoEvent)

    public var seq: Int64? {
        switch self {
        case let .commit(e): return e.seq
        case let .identity(e): return e.seq
        case let .account(e): return e.seq
        case let .sync(e): return e.seq
        case .info: return nil
        }
    }

    public var did: String? {
        switch self {
        case let .commit(e): return e.did
        case let .identity(e): return e.did
        case let .account(e): return e.did
        case let .sync(e): return e.did
        case .info: return nil
        }
    }
}

/// Event kinds; raw values are the wire filter values and message `$type`
/// fragment names.
public enum JetstreamKind: String, Sendable, Equatable, CaseIterable {
    case commit
    case identity
    case account
    case sync
}

/// The independent, ANDed filter predicates of subscribeEvents/planSnapshot.
/// Each dimension is match-all when empty.
public struct JetstreamFilter: Sendable, Equatable {
    public var kinds: [JetstreamKind]
    public var dids: [String]
    /// Collection NSIDs or `<prefix>.*` wildcards; constrains commit events ONLY.
    public var collections: [String]

    public init(
        kinds: [JetstreamKind] = [], dids: [String] = [], collections: [String] = []
    ) {
        self.kinds = kinds
        self.dids = dids
        self.collections = collections
    }

    /// Exact predicate re-applied to decoded rows (the server planner is
    /// one-sided and may over-select). `collections` never drops non-commit
    /// events; excluding markers is exclusively `kinds`' job. `.info` frames
    /// always pass.
    public func matches(_ event: JetstreamEvent) -> Bool {
        let kind: JetstreamKind
        switch event {
        case .info:
            return true
        case .commit: kind = .commit
        case .identity: kind = .identity
        case .account: kind = .account
        case .sync: kind = .sync
        }
        if !kinds.isEmpty, !kinds.contains(kind) {
            return false
        }
        if !dids.isEmpty, let did = event.did, !dids.contains(did) {
            return false
        }
        if case let .commit(commit) = event, !collections.isEmpty {
            if !collections.contains(where: { Self.collectionMatches(pattern: $0, collection: commit.collection) }) {
                return false
            }
        }
        return true
    }

    /// Evaluates the filter directly on columnar segment metadata before decoding CBOR payloads.
    func matchesColumnar(rawKind: UInt8, did: String, collection: String) -> Bool {
        let kind: JetstreamKind
        switch rawKind {
        case 1, 2, 3, 7: kind = .commit
        case 4: kind = .identity
        case 5: kind = .account
        case 6: kind = .sync
        default: return false
        }
        if !kinds.isEmpty, !kinds.contains(kind) {
            return false
        }
        if !dids.isEmpty, !dids.contains(did) {
            return false
        }
        if kind == .commit, !collections.isEmpty {
            if !collections.contains(where: { Self.collectionMatches(pattern: $0, collection: collection) }) {
                return false
            }
        }
        return true
    }

    /// Zero-allocation filter evaluation directly over columnar `Span<UInt8>` slices
    /// before materializing Swift `String` or `Data` fields.
    func matchesColumnarSpan(rawKind: UInt8, did: Span<UInt8>, collection: Span<UInt8>) -> Bool {
        let kind: JetstreamKind
        switch rawKind {
        case 1, 2, 3, 7: kind = .commit
        case 4: kind = .identity
        case 5: kind = .account
        case 6: kind = .sync
        default: return false
        }
        if !kinds.isEmpty, !kinds.contains(kind) {
            return false
        }
        if !dids.isEmpty {
            var didMatched = false
            for candidate in dids {
                if Self.utf8Equals(candidate, did) {
                    didMatched = true
                    break
                }
            }
            if !didMatched { return false }
        }
        if kind == .commit, !collections.isEmpty {
            var collMatched = false
            for pattern in collections {
                if Self.collectionMatchesSpan(pattern: pattern, collection: collection) {
                    collMatched = true
                    break
                }
            }
            if !collMatched { return false }
        }
        return true
    }

    private static func utf8Equals(_ string: String, _ span: Span<UInt8>) -> Bool {
        let utf8 = string.utf8
        guard utf8.count == span.count else { return false }
        var idx = 0
        for b in utf8 {
            if b != span[idx] { return false }
            idx += 1
        }
        return true
    }

    private static func collectionMatchesSpan(pattern: String, collection: Span<UInt8>) -> Bool {
        let utf8 = pattern.utf8
        let count = utf8.count
        if count >= 2 {
            let lastIdx = utf8.index(before: utf8.endIndex)
            let prevIdx = utf8.index(before: lastIdx)
            if utf8[prevIdx] == 0x2e && utf8[lastIdx] == 0x2a { // ".*"
                let prefixLen = count - 1 // keep trailing "."
                guard collection.count >= prefixLen else { return false }
                var idx = 0
                for b in utf8[..<lastIdx] {
                    if b != collection[idx] { return false }
                    idx += 1
                }
                return true
            }
        }
        return utf8Equals(pattern, collection)
    }

    static func collectionMatches(pattern: String, collection: String) -> Bool {
        if pattern.hasSuffix(".*") {
            return collection.hasPrefix(pattern.dropLast(1)) // keep the trailing "."
        }
        return pattern == collection
    }
}
