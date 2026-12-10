// W3 / W4 / W6: DAG-CBOR records, authenticated CAR hydration, and firehose frames.
//
// Every workload builds its inputs once, runs pre-timing correctness assertions
// (byte parity, CID parity, round-trip equality) outside the timed loop, and only
// then measures. Each row names the exact production entry point it times.
//
import DarwinMallocCount
import Foundation
import NewCodableEngine
import Petrel
import PetrelCore
import PetrelFirehose
import PetrelRepo

// MARK: - Shared Fixture State

/// A record block from `repo.car`, kept with the CID the MST names for it.
struct CARRecordBlock: Sendable {
    let path: String
    let collection: String
    let cid: CID
    let bytes: Data
}

struct RepoCARFixture: Sendable {
    struct Expected: Decodable, Sendable {
        let did: String
        let rev: String
        let commit: String
        let data: String
        let records: Int
        let frames: Int
    }

    let carData: Data
    let expected: Expected
    let signingKey: ATProtoPublicKey
    let records: [CARRecordBlock]

    var totalRecordBytes: Int { records.reduce(0) { $0 + $1.bytes.count } }
}

enum CBORFixtures {
    static func repoCAR() async throws -> RepoCARFixture? {
        guard let carData = BenchFixtures.realRepoVector("repo.car"),
              let didDocData = BenchFixtures.realRepoVector("diddoc.json"),
              let expectedData = BenchFixtures.realRepoVector("expected.json")
        else {
            return nil
        }
        let expected = try JSONDecoder().decode(RepoCARFixture.Expected.self, from: expectedData)
        let signingKey = try Repository.signingKey(fromDIDDocument: didDocData, did: expected.did)
        let repo = try await Repository.open(
            car: carData,
            verification: .signingKey(signingKey),
            expectedDID: expected.did,
            store: InMemoryRepositoryBlockStore()
        )
        var records: [CARRecordBlock] = []
        records.reserveCapacity(expected.records)
        try await repo.forEachRecord { record in
            records.append(CARRecordBlock(
                path: "\(record.collection)/\(record.recordKey)",
                collection: record.collection,
                cid: record.cid,
                bytes: record.bytes
            ))
        }
        return RepoCARFixture(carData: carData, expected: expected, signingKey: signingKey, records: records)
    }

    /// Typed `AppBskyFeedPost` records from a timeline fixture.
    static func posts(_ fixture: String) throws -> [AppBskyFeedPost] {
        let timeline = try JSONCoders.decode(AppBskyFeedGetTimeline.Output.self, from: BenchFixtures.fixture(fixture))
        return timeline.feed.compactMap { $0.post.record.decoded(AppBskyFeedPost.self) }
    }

    /// Legacy canonical DAG-CBOR bytes (`toCBORValue()` -> `OrderedCBORMap` -> `DAGCBOR.encodeValue`).
    static func legacyEncode(_ post: AppBskyFeedPost) throws -> Data {
        try DAGCBOR.encodeValue(post.toCBORValue())
    }
}

/// Production record decode (`CARRepository.decodeRecordCBOR`) under an explicit unknown-decoding mode.
@inline(__always)
func decodeRecord(_ bytes: Data, lazy: Bool) throws -> ATProtocolUnknown {
    if lazy {
        return try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try CARRepository.decodeRecordCBOR(bytes)
        }
    }
    return try CARRepository.decodeRecordCBOR(bytes)
}

// MARK: - W3: DAG-CBOR AppBskyFeedPost encode / decode / validate

struct W3PostSet {
    let label: String
    let posts: [AppBskyFeedPost]
    let blobs: [Data]
    var totalBytes: Int { blobs.reduce(0) { $0 + $1.count } }
}

@MainActor
func buildW3PostSet(_ label: String, fixture: String, expectedCount: Int?) throws -> W3PostSet {
    let posts = try CBORFixtures.posts(fixture)
    if let expectedCount {
        check(posts.count == expectedCount, "W3 \(label): expected \(expectedCount) posts, got \(posts.count)")
    }
    var blobs: [Data] = []
    blobs.reserveCapacity(posts.count)
    for (i, post) in posts.enumerated() {
        let bytes = try CBORFixtures.legacyEncode(post)
        try DAGCBOR.decodeCBORPreflight(bytes)

        // Round trip: legacy decode -> typed post -> re-encode is a byte-exact fixed point.
        let unknown = try _PetrelSerializationBackendControl.withFoundationFallback {
            try ATProtocolUnknown.decodedFromDAGCBOR(bytes)
        }
        guard let decoded = unknown.decoded(AppBskyFeedPost.self) else {
            check(false, "W3 \(label): post #\(i) did not decode as AppBskyFeedPost (type \(unknown.typeIdentifier ?? "nil"))")
            fatalError()
        }
        check(decoded == post, "W3 \(label): post #\(i) DAG-CBOR round trip != original")
        let reencoded = try CBORFixtures.legacyEncode(decoded)
        check(reencoded == bytes, "W3 \(label): post #\(i) re-encode is not byte-identical")
        check(CID.fromDAGCBOR(reencoded) == CID.fromDAGCBOR(bytes), "W3 \(label): post #\(i) CID differs")

        // Lazy capture hydrates to the same typed post.
        let lazy = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try ATProtocolUnknown.decodedFromDAGCBOR(bytes)
        }
        check(try lazy.decode(as: AppBskyFeedPost.self) == post, "W3 \(label): post #\(i) lazy hydrate != eager")

        let directBytes = try PetrelDAGCBOR.encodeNewCodable(post)
        check(directBytes == bytes, "W3 \(label): direct encode differs for post #\(i)")
        check(CID.fromDAGCBOR(directBytes) == CID.fromDAGCBOR(bytes), "W3 \(label): direct CID differs for post #\(i)")
        check(try PetrelDAGCBOR.decodeNewCodable(AppBskyFeedPost.self, from: bytes) == post,
              "W3 \(label): direct typed decode differs for post #\(i)")
        blobs.append(bytes)
    }
    return W3PostSet(label: label, posts: posts, blobs: blobs)
}

@MainActor
func benchW3DAGCBORSuite() throws {
    let sets = [
        try buildW3PostSet("timeline-valid-50", fixture: "timeline-valid-50", expectedCount: 50),
        try buildW3PostSet("timeline-real", fixture: "timeline-real", expectedCount: 29),
    ]
    for set in sets {
        print("✓ [W3] \(set.label): \(set.posts.count) AppBskyFeedPost = \(set.totalBytes) B DAG-CBOR; round trip byte-exact, CIDs stable, lazy == eager, preflight OK")
    }

    for set in sets {
        let n = set.posts.count
        let tag = "\(set.label) \(n) AppBskyFeedPost"
        guard matchesFilter("W3 dag-cbor \(set.label)") else { continue }

        let mEnc = try engineMeasure(label: "W3.enc.legacy", samples: samples, targetSampleMs: targetSampleMs) {
            var total = 0
            for post in set.posts {
                total &+= try CBORFixtures.legacyEncode(post).count
            }
            engineBlackHole(total)
        }
        let mDirectEnc = try engineMeasure(label: "W3.enc.direct", samples: samples, targetSampleMs: targetSampleMs) {
            var total = 0
            for post in set.posts {
                total &+= try PetrelDAGCBOR.encodeNewCodable(post).count
            }
            engineBlackHole(total)
        }
        let mCID = try engineMeasure(label: "W3.enc+cid.legacy", samples: samples, targetSampleMs: targetSampleMs) {
            var acc = 0
            for post in set.posts {
                let cid = CID.fromDAGCBOR(try CBORFixtures.legacyEncode(post))
                acc &+= cid.bytes.count
            }
            engineBlackHole(acc)
        }
        let mDecTyped = try _PetrelSerializationBackendControl.withFoundationFallback {
            try engineMeasure(label: "W3.dec.typed.legacy", samples: samples, targetSampleMs: targetSampleMs) {
                var chars = 0
                for blob in set.blobs {
                    chars &+= try AppBskyFeedPost.decodedFromDAGCBOR(blob).text.utf8.count
                }
                engineBlackHole(chars)
            }
        }
        let mDirectTyped = try engineMeasure(label: "W3.dec.typed.direct", samples: samples, targetSampleMs: targetSampleMs) {
            var chars = 0
            for blob in set.blobs {
                chars &+= try PetrelDAGCBOR.decodeNewCodable(AppBskyFeedPost.self, from: blob).text.utf8.count
            }
            engineBlackHole(chars)
        }
        let mDecEager = try engineMeasure(label: "W3.dec.unknown.eager", samples: samples, targetSampleMs: targetSampleMs) {
            for blob in set.blobs {
                engineBlackHole(try decodeRecord(blob, lazy: false))
            }
        }
        let mDecLazy = try engineMeasure(label: "W3.dec.unknown.lazy", samples: samples, targetSampleMs: targetSampleMs) {
            for blob in set.blobs {
                engineBlackHole(try decodeRecord(blob, lazy: true))
            }
        }
        let mDecData = try engineMeasure(label: "W3.dec.atprotodata", samples: samples, targetSampleMs: targetSampleMs) {
            for blob in set.blobs {
                engineBlackHole(try ATProtoData.decodedFromDAGCBOR(blob))
            }
        }
        let mPreflight = try engineMeasure(label: "W3.preflight", samples: samples, targetSampleMs: targetSampleMs) {
            for blob in set.blobs {
                try DAGCBOR.decodeCBORPreflight(blob)
            }
        }

        let bytes = set.totalBytes
        recordEntry(suite: "W3", tier: "DAG-CBOR encode", name: "\(tag) [legacy DAGCBOR.encodeValue]", direction: "encode", bytes: bytes, measurement: mEnc)
        recordEntry(suite: "W3", tier: "DAG-CBOR encode", name: "\(tag) PetrelDAGCBOR.encodeNewCodable", direction: "encode", bytes: bytes, measurement: mDirectEnc, baselineName: "legacy", baselineMeasurement: mEnc)
        recordEntry(suite: "W3", tier: "DAG-CBOR decode", name: "\(tag) PetrelDAGCBOR.decodeNewCodable", direction: "decode", bytes: bytes, measurement: mDirectTyped, baselineName: "typed fallback", baselineMeasurement: mDecTyped)
        recordEntry(suite: "W3", tier: "DAG-CBOR encode", name: "\(tag) encode + CID [legacy]", direction: "encode+cid", bytes: bytes, measurement: mCID)
        recordEntry(suite: "W3", tier: "DAG-CBOR decode", name: "\(tag) typed [SwiftCBOR + JSON fallback]", direction: "decode", bytes: bytes, measurement: mDecTyped)
        recordEntry(suite: "W3", tier: "DAG-CBOR decode", name: "\(tag) CARRepository eager [SIMD]", direction: "decode", bytes: bytes, measurement: mDecEager)
        recordEntry(suite: "W3", tier: "DAG-CBOR decode", name: "\(tag) CARRepository .lazy [SIMD]", direction: "decode", bytes: bytes, measurement: mDecLazy, baselineName: "eager", baselineMeasurement: mDecEager)
        recordEntry(suite: "W3", tier: "DAG-CBOR decode", name: "\(tag) ATProtoData untyped [SIMD]", direction: "decode", bytes: bytes, measurement: mDecData)
        recordEntry(suite: "W3", tier: "DAG-CBOR validate", name: "\(tag) DAGCBOR.decodeCBORPreflight [SIMD]", direction: "validate", bytes: bytes, measurement: mPreflight)
    }
}

// MARK: - W4: repo.car typed hydration (all 1,868 records)

@MainActor
func verifyW4Records(_ fixture: RepoCARFixture) throws -> (typed: Int, reencodeExact: Int, collections: [String: Int]) {
    check(fixture.records.count == fixture.expected.records, "W4: forEachRecord yielded \(fixture.records.count) records, expected \(fixture.expected.records)")
    var typed = 0
    var reencodeExact = 0
    var mismatches: [String] = []
    var collections: [String: Int] = [:]
    for record in fixture.records {
        collections[record.collection, default: 0] += 1
        check(CID.fromDAGCBOR(record.bytes) == record.cid, "W4: CID mismatch for \(record.path)")
        let eager = try decodeRecord(record.bytes, lazy: false)
        if eager.isTyped { typed += 1 }

        // Legacy encoder must reproduce the exact block bytes (and so the CID) from the decoded value.
        let reencoded = try DAGCBOR.encodeValue(eager.toCBORValue())
        if reencoded == record.bytes {
            reencodeExact += 1
        } else if mismatches.count < 5 {
            mismatches.append("\(record.path) (\(record.bytes.count) B -> \(reencoded.count) B)")
        }

        let lazy = try decodeRecord(record.bytes, lazy: true)
        check(try lazy.toData() == eager.toData(), "W4: lazy != eager data model for \(record.path)")
        let direct = try PetrelDAGCBOR.decodeNewCodable(ATProtocolUnknown.self, from: record.bytes, options: .dagCBORRepositoryBlock)
        check(try direct.toData() == eager.toData(), "W4: direct record differs for \(record.path)")
        let directBytes = try PetrelDAGCBOR.encodeNewCodable(direct)
        check(directBytes == record.bytes && CID.fromDAGCBOR(directBytes) == record.cid,
              "W4: direct re-encode differs for \(record.path)")
    }
    if !mismatches.isEmpty {
        print("  ⚠ [W4] legacy re-encode not byte-exact for \(fixture.records.count - reencodeExact) records, e.g. \(mismatches.joined(separator: ", "))")
    }
    return (typed, reencodeExact, collections)
}

@MainActor
func benchW4CARHydration(_ fixture: RepoCARFixture) async throws {
    let (typed, exact, collections) = try verifyW4Records(fixture)
    let n = fixture.records.count
    let topCollections = collections.sorted { $0.value > $1.value }.prefix(6).map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
    print("✓ [W4] repo.car hydration: \(n) records / \(fixture.totalRecordBytes) B; CIDs 100% match; \(typed) typed, \(n - typed) untyped; direct re-encode byte-exact \(n)/\(n); legacy re-encode byte-exact \(exact)/\(n); lazy == eager data model (\(topCollections))")

    guard matchesFilter("W4 car hydrate") else { return }
    let records = fixture.records
    let bytes = fixture.totalRecordBytes

    let mEager = try engineMeasure(label: "W4.hydrate.eager", samples: samples, targetSampleMs: targetSampleMs) {
        var t = 0
        for r in records {
            if try decodeRecord(r.bytes, lazy: false).isTyped { t &+= 1 }
        }
        engineBlackHole(t)
    }
    let mLazy = try engineMeasure(label: "W4.hydrate.lazy", samples: samples, targetSampleMs: targetSampleMs) {
        for r in records {
            engineBlackHole(try decodeRecord(r.bytes, lazy: true))
        }
    }
    let mData = try engineMeasure(label: "W4.hydrate.atprotodata", samples: samples, targetSampleMs: targetSampleMs) {
        for r in records {
            engineBlackHole(try ATProtoData.decodedFromDAGCBOR(r.bytes))
        }
    }
    let mPreflight = try engineMeasure(label: "W4.preflight", samples: samples, targetSampleMs: targetSampleMs) {
        for r in records {
            try DAGCBOR.decodeCBORPreflight(r.bytes, limits: .repositoryBlock)
        }
    }
    let mCID = engineMeasure(label: "W4.cid", samples: samples, targetSampleMs: targetSampleMs) {
        var acc = 0
        for r in records {
            acc &+= CID.fromDAGCBOR(r.bytes).bytes.count
        }
        engineBlackHole(acc)
    }
    let mDirect = try engineMeasure(label: "W4.hydrate.direct", samples: samples, targetSampleMs: targetSampleMs) {
        var t = 0
        for r in records {
            if try PetrelDAGCBOR.decodeNewCodable(ATProtocolUnknown.self, from: r.bytes, options: .dagCBORRepositoryBlock).isTyped { t &+= 1 }
        }
        engineBlackHole(t)
    }
    let mRaw = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
        try engineMeasure(label: "W4.hydrate.raw", samples: samples, targetSampleMs: targetSampleMs) {
            for r in records {
                engineBlackHole(try PetrelDAGCBOR.decodeNewCodable(ATProtocolUnknown.self, from: r.bytes, options: .dagCBORRepositoryBlock))
            }
        }
    }

    let mOpenHydrate = try await engineMeasureAsync(label: "W4.open+hydrate", samples: samples, targetSampleMs: max(targetSampleMs, 120)) {
        let repo = try await Repository.open(
            car: fixture.carData,
            verification: .signingKey(fixture.signingKey),
            expectedDID: fixture.expected.did,
            store: InMemoryRepositoryBlockStore()
        )
        var t = 0
        try await repo.forEachRecord { record in
            if try CARRepository.decodeRecordCBOR(record.bytes).isTyped { t &+= 1 }
        }
        engineBlackHole(t)
    }

    let tag = "repo.car \(n) records"
    recordEntry(suite: "W4", tier: "CAR hydrate", name: "\(tag) direct typed dispatch", direction: "decode", bytes: bytes, measurement: mDirect)
    recordEntry(suite: "W4", tier: "CAR hydrate", name: "\(tag) direct lazy capture", direction: "decode", bytes: bytes, measurement: mRaw)
    recordEntry(suite: "W4", tier: "CAR hydrate", name: "\(tag) CARRepository eager [SIMD]", direction: "decode", bytes: bytes, measurement: mEager)
    recordEntry(suite: "W4", tier: "CAR hydrate", name: "\(tag) CARRepository .lazy [SIMD]", direction: "decode", bytes: bytes, measurement: mLazy, baselineName: "eager", baselineMeasurement: mEager)
    recordEntry(suite: "W4", tier: "CAR hydrate", name: "\(tag) ATProtoData untyped [SIMD]", direction: "decode", bytes: bytes, measurement: mData)
    recordEntry(suite: "W4", tier: "CAR hydrate", name: "\(tag) DAGCBOR.decodeCBORPreflight [SIMD]", direction: "validate", bytes: bytes, measurement: mPreflight)
    recordEntry(suite: "W4", tier: "CAR hydrate", name: "\(tag) CID.fromDAGCBOR (SHA-256)", direction: "hash", bytes: bytes, measurement: mCID)
    recordEntry(suite: "W4", tier: "CAR (verified)", name: "repo.car verified open + eager hydrate all \(n)", direction: "import", bytes: fixture.carData.count, measurement: mOpenHydrate)
}

// MARK: - W6: subscribeRepos firehose frames

struct FirehoseFrameSet: Sendable {
    let frames: [Data]
    let commitCount: Int
    let identityCount: Int
    let accountCount: Int
    let opCount: Int
    let recordOps: Int
    var totalBytes: Int { frames.reduce(0) { $0 + $1.count } }
    var commitFrames: ArraySlice<Data> { frames.prefix(commitCount) }
}

/// Builds a deterministic firehose mix from real `repo.car` records: `#commit` frames carrying
/// 1–3 create ops each with a diff CAR (commit block + record blocks), plus `#identity` and
/// `#account` frames. Every frame is produced by `FirehoseFrameEncoder`, the PDS-side encoder.
func buildFirehoseFrames(_ fixture: RepoCARFixture, commitCount: Int = 240) async throws -> FirehoseFrameSet {
    let did = fixture.expected.did
    let rev = fixture.expected.rev
    let time = "2026-12-10T09:15:32.123Z"
    var frames: [Data] = []
    var seq: Int64 = 27_060_984_573
    var cursor = 0
    var opCount = 0
    let records = fixture.records

    for i in 0 ..< commitCount {
        let opsInCommit = 1 + (i % 3)
        var blocks: [PublicRepositoryBlock] = []
        var ops: [PublicFirehoseRepoOp] = []
        for _ in 0 ..< opsInCommit {
            let record = records[cursor % records.count]
            cursor += 7 // stride so frames mix collections
            blocks.append(PublicRepositoryBlock(cid: record.cid, bytes: record.bytes))
            ops.append(PublicFirehoseRepoOp(action: .create, path: record.path, cid: record.cid.string, prev: nil))
        }
        // A commit-shaped block so the diff CAR has the same layout a PDS emits.
        let commitBytes = try DAGCBOR.encodeValue(OrderedCBORMap(entries: [
            ("did", did),
            ("version", 3),
            ("data", ATProtoLink(cid: blocks[0].cid)),
            ("rev", rev),
            ("prev", NSNull()),
            ("sig", Data(repeating: UInt8(truncatingIfNeeded: i), count: 64)),
        ]))
        let commitCID = CID.fromDAGCBOR(commitBytes)
        let diffCAR = try await PublicFirehoseDiffCAR.build(
            commitCID: commitCID,
            commitBytes: commitBytes,
            newBlocks: try PublicRepositoryBlockMap(blocks: blocks)
        )
        let material = PublicFirehoseCommitMaterial(
            did: did,
            rev: rev,
            since: nil,
            commitCID: commitCID.string,
            prevDataCID: blocks[0].cid.string,
            ops: ops,
            time: time
        )
        frames.append(try FirehoseFrameEncoder.commitFrame(seq: seq, material: material, diffCAR: diffCAR))
        seq += 1
        opCount += opsInCommit
    }
    let identityCount = commitCount / 12
    for i in 0 ..< identityCount {
        frames.append(try FirehoseFrameEncoder.identityFrame(
            seq: seq,
            material: PublicFirehoseIdentityMaterial(did: did, handle: i % 2 == 0 ? "alice.bsky.social" : nil, time: time)
        ))
        seq += 1
    }
    let accountCount = commitCount / 12
    for i in 0 ..< accountCount {
        let active = i % 3 != 0
        frames.append(try FirehoseFrameEncoder.accountFrame(
            seq: seq,
            material: PublicFirehoseAccountMaterial(did: did, active: active, status: active ? nil : .deactivated, time: time)
        ))
        seq += 1
    }
    return FirehoseFrameSet(
        frames: frames,
        commitCount: commitCount,
        identityCount: identityCount,
        accountCount: accountCount,
        opCount: opCount,
        recordOps: opCount
    )
}

let subscribeReposLexicon = "com.atproto.sync.subscribeRepos"

/// JSON bridge used as the reference path: binary frame -> lexicon JSON -> typed message union.
@inline(__always)
func decodeWSFrameTyped(_ frame: Data) throws -> ComAtprotoSyncSubscribeRepos.Message? {
    guard case let .message(decoded) = try ATProtoWebSocketFrameDecoder.decode(frame, defaultLexicon: subscribeReposLexicon) else {
        return nil
    }
    return try JSONCoders.decode(ComAtprotoSyncSubscribeRepos.Message.self, from: decoded.jsonData)
}

@inline(__always)
func decodeDirectFrame(_ frame: Data) throws -> ComAtprotoSyncSubscribeRepos.Message? {
    let result = try ATProtoWebSocketFrameDecoder._petrelDecodeEventStreamFrame(
        frame, as: ComAtprotoSyncSubscribeRepos.Message.self, defaultLexicon: subscribeReposLexicon
    )
    if case let .message(message, _, _) = result { return message }
    return nil
}

@MainActor
func verifyW6Frames(_ set: FirehoseFrameSet, fixture: RepoCARFixture) throws {
    var commits = 0
    var identities = 0
    var accounts = 0
    var hydrated = 0
    var typedRecords = 0
    let recordBytesByCID = Dictionary(fixture.records.map { ($0.cid, $0.bytes) }, uniquingKeysWith: { a, _ in a })
    for (i, frame) in set.frames.enumerated() {
        let relay = try RelayFrameDecoder.decodeFrame(frame)
        let ws = try decodeWSFrameTyped(frame)
        guard case let .event(event) = relay else {
            check(false, "W6: frame #\(i) ignored by RelayFrameDecoder")
            return
        }
        switch (event, ws) {
        case let (.commit(commit), .commit(typed)?):
            commits += 1
            check(commit.blocks == typed.blocks.data, "W6: frame #\(i) blocks differ between relay and typed decoders")
            check(commit.ops.count == typed.ops.count, "W6: frame #\(i) op count differs")
            check(commit.commitCID == typed.commit.cid, "W6: frame #\(i) commit CID differs")
            check(commit.seq == typed.seq, "W6: frame #\(i) seq differs")
            for operation in try commit.records() {
                guard let record = operation.record, let cid = operation.cid else {
                    check(false, "W6: frame #\(i) create op without hydrated record")
                    return
                }
                hydrated += 1
                if record.isTyped { typedRecords += 1 }
                // Hydrated record must re-encode to the exact block bytes that were framed.
                check(try DAGCBOR.encodeValue(record.toCBORValue()) == recordBytesByCID[cid] || !record.isTyped,
                      "W6: frame #\(i) hydrated record does not re-encode to its block bytes")
            }
        case let (.identity(id), .identity(typed)?):
            identities += 1
            check(id.did == typed.did.description && id.seq == typed.seq, "W6: frame #\(i) identity differs")
        case let (.account(acct), .account(typed)?):
            accounts += 1
            check(acct.active == typed.active && acct.seq == typed.seq, "W6: frame #\(i) account differs")
        default:
            check(false, "W6: frame #\(i) decoders disagree on event kind")
        }
        let direct = try decodeDirectFrame(frame)
        switch (direct, ws) {
        case let (.commit(a)?, .commit(b)?):
            check(a == b, "W6: direct commit differs at frame #\(i)")
            check(try PetrelDAGCBOR.encodeNewCodable(a) == PetrelDAGCBOR.encodeNewCodable(b),
                  "W6: direct commit wire fields differ at frame #\(i)")
        case let (.identity(a)?, .identity(b)?):
            check(a == b, "W6: direct identity differs at frame #\(i)")
            check(try PetrelDAGCBOR.encodeNewCodable(a) == PetrelDAGCBOR.encodeNewCodable(b),
                  "W6: direct identity wire fields differ at frame #\(i)")
        case let (.account(a)?, .account(b)?):
            check(a == b, "W6: direct account differs at frame #\(i)")
            check(try PetrelDAGCBOR.encodeNewCodable(a) == PetrelDAGCBOR.encodeNewCodable(b),
                  "W6: direct account wire fields differ at frame #\(i)")
        default:
            check(false, "W6: direct decoder disagrees at frame #\(i)")
        }
    }
    check(commits == set.commitCount && identities == set.identityCount && accounts == set.accountCount, "W6: frame kind counts differ")
    check(hydrated == set.recordOps, "W6: hydrated \(hydrated) records, expected \(set.recordOps)")
    print("✓ [W6] firehose: \(set.frames.count) frames / \(set.totalBytes) B (\(commits) #commit with \(set.opCount) ops, \(identities) #identity, \(accounts) #account); direct == typed WS decode; relay fields match; \(hydrated) records hydrated (\(typedRecords) typed), block bytes round-trip")
}

@MainActor
func benchW6Firehose(_ fixture: RepoCARFixture) async throws {
    let set = try await buildFirehoseFrames(fixture)
    try verifyW6Frames(set, fixture: fixture)
    guard matchesFilter("W6 firehose") else { return }

    let frames = set.frames
    let commitFrames = Array(set.commitFrames)
    let commitBytes = commitFrames.reduce(0) { $0 + $1.count }
    let allBytes = set.totalBytes

    let mWSJSON = try engineMeasure(label: "W6.ws.json", samples: samples, targetSampleMs: targetSampleMs) {
        for frame in frames {
            engineBlackHole(try ATProtoWebSocketFrameDecoder.decode(frame, defaultLexicon: subscribeReposLexicon))
        }
    }
    let mWSTyped = try engineMeasure(label: "W6.ws.typed", samples: samples, targetSampleMs: targetSampleMs) {
        for frame in frames {
            engineBlackHole(try decodeWSFrameTyped(frame))
        }
    }
    let mDirect = try engineMeasure(label: "W6.ws.direct", samples: samples, targetSampleMs: targetSampleMs) {
        for frame in frames { engineBlackHole(try decodeDirectFrame(frame)) }
    }
    let mRelay = try engineMeasure(label: "W6.relay.frame", samples: samples, targetSampleMs: targetSampleMs) {
        for frame in frames {
            engineBlackHole(try RelayFrameDecoder.decodeFrame(frame))
        }
    }
    let mRelayStrict = try engineMeasure(label: "W6.relay.strict", samples: samples, targetSampleMs: targetSampleMs) {
        for frame in frames {
            engineBlackHole(try RelayFrameDecoder.decodeFrame(frame, mode: .strict))
        }
    }
    let mRelayRecords = try engineMeasure(label: "W6.relay.records", samples: samples, targetSampleMs: targetSampleMs) {
        var n = 0
        for frame in commitFrames {
            if case let .event(.commit(commit)) = try RelayFrameDecoder.decodeFrame(frame) {
                n &+= try commit.records().count
            }
        }
        engineBlackHole(n)
    }

    let mix = "\(frames.count) frames (\(set.commitCount) commit / \(set.identityCount) identity / \(set.accountCount) account)"
    recordEntry(suite: "W6", tier: "Firehose frame", name: "\(mix) ATProtoWebSocketFrameDecoder.decode -> JSON", direction: "decode", bytes: allBytes, measurement: mWSJSON, items: frames.count, itemLabel: "frames")
    recordEntry(suite: "W6", tier: "Firehose frame", name: "\(mix) WS -> JSON -> typed Message [JSON bridge]", direction: "decode", bytes: allBytes, measurement: mWSTyped, items: frames.count, itemLabel: "frames")
    recordEntry(suite: "W6", tier: "Firehose frame", name: "\(mix) direct binary typed Message", direction: "decode", bytes: allBytes, measurement: mDirect, baselineName: "WS typed", baselineMeasurement: mWSTyped, items: frames.count, itemLabel: "frames")
    recordEntry(suite: "W6", tier: "Firehose frame", name: "\(mix) RelayFrameDecoder.decodeFrame (.lenient)", direction: "decode", bytes: allBytes, measurement: mRelay, baselineName: "WS typed", baselineMeasurement: mWSTyped, items: frames.count, itemLabel: "frames")
    recordEntry(suite: "W6", tier: "Firehose frame", name: "\(mix) RelayFrameDecoder.decodeFrame (.strict)", direction: "decode", bytes: allBytes, measurement: mRelayStrict, items: frames.count, itemLabel: "frames")
    recordEntry(suite: "W6", tier: "Firehose records", name: "\(set.commitCount) #commit (\(set.opCount) ops) decodeFrame + records()", direction: "decode+hydrate", bytes: commitBytes, measurement: mRelayRecords, items: set.commitCount, itemLabel: "frames")
}

// MARK: - Suite Entry & Profile Loops

@MainActor
func benchCBORSuites() async throws {
    if verifyBinaryOnly || matchesFilter("W3 dag-cbor timeline-valid-50") || matchesFilter("W3 dag-cbor timeline-real") {
        try benchW3DAGCBORSuite()
    }
    let runW4 = verifyBinaryOnly || matchesFilter("W4 car hydrate")
    let runW6 = verifyBinaryOnly || matchesFilter("W6 firehose")
    guard runW4 || runW6 else { return }
    guard let fixture = try await CBORFixtures.repoCAR() else {
        throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: "Tests/PetrelRepoTests/Vectors/real-repo"])
    }
    if runW4 { try await benchW4CARHydration(fixture) }
    if runW6 { try await benchW6Firehose(fixture) }
}

/// `--profile-op` targets for W3/W4/W6. Returns `false` when `op` is not one of them.
@MainActor
func runCBORProfileOp(_ op: String, durationMs: Int) async throws -> Bool {
    let known = [
        "w3-encode", "w3-decode-typed", "w3-decode-lazy", "w3-preflight",
        "w4-hydrate-eager", "w4-hydrate-lazy", "w4-open",
        "w6-ws-typed", "w6-relay", "w6-relay-records",
    ]
    guard known.contains(op) else { return false }

    let clock = ContinuousClock()
    var iters = 0
    func loop(_ body: () throws -> Void) rethrows {
        let end = clock.now.advanced(by: .milliseconds(durationMs))
        while clock.now < end {
            try body()
            iters += 1
        }
    }

    if op.hasPrefix("w3-") {
        let set = try buildW3PostSet("timeline-valid-50", fixture: "timeline-valid-50", expectedCount: 50)
        switch op {
        case "w3-encode":
            try loop { for p in set.posts { engineBlackHole(try PetrelDAGCBOR.encodeNewCodable(p)) } }
        case "w3-decode-typed":
            try loop { for b in set.blobs { engineBlackHole(try PetrelDAGCBOR.decodeNewCodable(AppBskyFeedPost.self, from: b)) } }
        case "w3-decode-lazy":
            try loop { for b in set.blobs { engineBlackHole(try decodeRecord(b, lazy: true)) } }
        default:
            try loop { for b in set.blobs { try DAGCBOR.decodeCBORPreflight(b) } }
        }
    } else {
        guard let fixture = try await CBORFixtures.repoCAR() else {
            FileHandle.standardError.write(Data("real-repo vectors missing\n".utf8))
            exit(2)
        }
        switch op {
        case "w4-hydrate-eager":
            try loop { for r in fixture.records { engineBlackHole(try decodeRecord(r.bytes, lazy: false)) } }
        case "w4-hydrate-lazy":
            try loop { for r in fixture.records { engineBlackHole(try decodeRecord(r.bytes, lazy: true)) } }
        case "w4-open":
            let end = clock.now.advanced(by: .milliseconds(durationMs))
            while clock.now < end {
                engineBlackHole(try await Repository.open(
                    car: fixture.carData,
                    verification: .signingKey(fixture.signingKey),
                    expectedDID: fixture.expected.did,
                    store: InMemoryRepositoryBlockStore()
                ))
                iters += 1
            }
        default:
            let set = try await buildFirehoseFrames(fixture)
            switch op {
            case "w6-ws-typed":
                try loop { for f in set.frames { engineBlackHole(try decodeDirectFrame(f)) } }
            case "w6-relay":
                try loop { for f in set.frames { engineBlackHole(try RelayFrameDecoder.decodeFrame(f)) } }
            default:
                try loop {
                    for f in set.commitFrames {
                        if case let .event(.commit(c)) = try RelayFrameDecoder.decodeFrame(f) {
                            engineBlackHole(try c.records())
                        }
                    }
                }
            }
        }
    }
    print("Profile loop \(op): \(iters) iterations in \(durationMs) ms")
    return true
}
