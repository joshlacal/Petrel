import Crypto
import Foundation
import Petrel
@testable import PetrelRepo
import XCTest

final class ReferenceRepositorySurfaceTests: XCTestCase {
    func testSyncEnumerationIsBoundedAndCursorStable() async throws {
        let blocks = try makeBlocks(count: 3)
        let surface = try PublicRepositoryReferenceSurface(
            did: "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa",
            revision: "3jzfc6r5bqg2a",
            blocks: blocks,
            records: [
                .init(path: .init(collection: "app.bsky.feed.post", recordKey: "a"), cid: blocks[0].cid),
                .init(path: .init(collection: "app.bsky.feed.post", recordKey: "b"), cid: blocks[1].cid),
            ],
            repositories: [
                .init(did: "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa", head: blocks[0].cid, rev: "3jzfc6r5bqg2a"),
                .init(did: "did:plc:bbbbbbbbbbbbbbbbbbbbbbbb", head: blocks[1].cid, rev: "3jzfc6r5bqg2a"),
            ],
            maximumPageSize: 3
        )

        let first = try await surface.listRepos(limit: 1)
        XCTAssertEqual(first.repos.count, 1)
        XCTAssertNotNil(first.cursor)
        let second = try await surface.listRepos(limit: 1, cursor: XCTUnwrap(first.cursor))
        XCTAssertEqual(second.repos.map(\.did), ["did:plc:bbbbbbbbbbbbbbbbbbbbbbbb"])

        let blockPage = try await surface.getBlocks([blocks[0].cid, blocks[1].cid, blocks[2].cid], limit: 3)
        XCTAssertEqual(blockPage.blocks.count, 3)
        XCTAssertFalse(blockPage.car.isEmpty)

        let records = try await surface.listRecords(collection: "app.bsky.feed.post", limit: 1, reverse: true)
        XCTAssertEqual(records.records.count, 1)
        XCTAssertNotNil(records.cursor)
    }

    func testListBlobsHonorsSinceRevisionAndUsesCIDKeysetCursor() async throws {
        let blocks = try makeBlocks(count: 3)
        let surface = try PublicRepositoryReferenceSurface(
            did: "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa", revision: "3jzfc6r5bqg2a",
            blocks: blocks, records: [], blobs: blocks.map(\.cid),
            blobRevisions: [blocks[0].cid: "3jzfc6r5bqg2b", blocks[1].cid: "3jzfc6r5bqg2c", blocks[2].cid: "3jzfc6r5bqg2d"], maximumPageSize: 2
        )
        let page = try await surface.listBlobs(limit: 2, since: "3jzfc6r5bqg2a")
        XCTAssertEqual(page.blobs.count, 2)
        let next = try await surface.listBlobs(limit: 2, since: "3jzfc6r5bqg2a", cursor: XCTUnwrap(page.cursor))
        XCTAssertEqual(next.blobs.count, 1)
    }

    func testMissingBlobListingIsPaginatedAndDoesNotMaterializeUnboundedInput() async throws {
        let cid = CID.fromDAGCBOR(Data([0xA0]))
        _ = try PublicRepositoryReferenceSurface(
            did: "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa",
            revision: "3jzfc6r5bqg2a",
            blocks: [], records: [], maximumPageSize: 2
        )
        let store = TestMissingBlobStore()
        let surfaceWithStore = try PublicRepositoryReferenceSurface(did: "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa", revision: "3jzfc6r5bqg2a", blocks: [], records: [], missingBlobStore: store, maximumPageSize: 2)
        let page = try await surfaceWithStore.listMissingBlobs(accountDID: "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa", limit: 1)
        XCTAssertEqual(page.blobs.map(\.cid), [cid])
        XCTAssertNil(page.cursor)
    }

    func testImportVerifiesRootAndSignatureBeforeTransactionalCommit() async throws {
        let bytes = Data([0xA0])
        let root = CID.fromDAGCBOR(bytes)
        let committer = RecordingImportCommitter()
        let verifier = try PublicRepositoryReferenceImportVerifier(maximumBlocks: 2, maximumBytes: 32)
        let envelope = try PublicRepositoryImportEnvelope.make(
            did: "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa",
            rootCID: root,
            expectedExistingRootCID: root,
            blocks: [.init(cid: root, bytes: bytes)], signature: Data([1]), requestID: "import-1"
        )
        _ = try await verifier.verifyAndCommit(envelope, committer: committer, fullVerifier: FullVerifier(), existingBlobResolver: nil) { did, cid, signature in
            did == "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa" && cid == root && signature == Data([1])
        }
        let committed = await committer.states
        XCTAssertEqual(committed.count, 1)
        XCTAssertEqual(committed[0].rootCID, root)
    }

    /// The digest's domain-separation prefix is a compatibility constant: stored digests depend
    /// on its exact bytes, so renaming it in code must never change the value.
    func testImportRequestDigestDomainIsStable() throws {
        XCTAssertEqual(PublicRepositoryReferenceImportVerifier.requestDigestDomain, "swan.repo.import.v1")
        let bytes = Data([0xA0])
        let root = CID.fromDAGCBOR(bytes)
        let envelope = try PublicRepositoryImportEnvelope.make(
            did: "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa", rootCID: root,
            blocks: [.init(cid: root, bytes: bytes)], signature: Data([1]), requestID: "import-1"
        )
        var expected = Data("swan.repo.import.v1\0".utf8)
        func append(_ data: Data) {
            var count = UInt64(data.count).bigEndian
            expected.append(Data(bytes: &count, count: 8))
            expected.append(data)
        }
        append(Data("did:plc:aaaaaaaaaaaaaaaaaaaaaaaa".utf8))
        append(Data(root.bytes))
        append(Data([1]))
        append(Data([0]))
        append(Data(root.bytes))
        append(bytes)
        XCTAssertEqual(
            PublicRepositoryReferenceImportVerifier.canonicalRequestDigest(for: envelope),
            Data(SHA256.hash(data: expected))
        )
    }

    func testImportSupportsBoundedReferencedBlobPayloadAndIdempotentRetry() async throws {
        let rootBytes = Data([0xA0])
        let blobBytes = Data([0xA1, 0x61, 0x78, 0x01])
        let root = CID.fromDAGCBOR(rootBytes)
        let blob = CID.fromDAGCBOR(blobBytes)
        let committer = RecordingImportCommitter()
        let verifier = try PublicRepositoryReferenceImportVerifier(maximumBlocks: 3, maximumBytes: 64)
        let envelope = try PublicRepositoryImportEnvelope.make(did: "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa", rootCID: root, blocks: [.init(cid: root, bytes: rootBytes)], referencedBlobs: [blob], blobPayloads: [.init(cid: blob, bytes: blobBytes)], signature: Data([1]), requestID: "import-2")
        _ = try await verifier.verifyAndCommit(envelope, committer: committer, fullVerifier: FullVerifier()) { _, _, _ in true }
        _ = try await verifier.verifyAndCommit(envelope, committer: committer, fullVerifier: FullVerifier()) { _, _, _ in true }
        let states = await committer.states
        XCTAssertEqual(states.count, 1)
    }

    func testImportRejectsInvalidSignatureWithoutCallingCommitter() async throws {
        let bytes = Data([0xA0])
        let root = CID.fromDAGCBOR(bytes)
        let committer = RecordingImportCommitter()
        let verifier = try PublicRepositoryReferenceImportVerifier(maximumBlocks: 2, maximumBytes: 32)
        let envelope = try PublicRepositoryImportEnvelope.make(
            did: "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa",
            rootCID: root,
            blocks: [.init(cid: root, bytes: bytes)], signature: Data([9]), requestID: "import-invalid"
        )
        do {
            _ = try await verifier.verifyAndCommit(envelope, committer: committer, fullVerifier: FullVerifier()) { _, _, _ in false }
            XCTFail("invalid signature unexpectedly committed")
        } catch let error as PublicRepositoryReferenceImportError {
            XCTAssertEqual(error, .invalidSignature)
        }
        let states = await committer.states
        XCTAssertEqual(states.count, 0)
    }

    func testImportRejectsUnassembledCommitterBeforeMutation() async throws {
        let bytes = Data([0xA0])
        let root = CID.fromDAGCBOR(bytes)
        let committer = RecordingImportCommitter(durable: false)
        let verifier = try PublicRepositoryReferenceImportVerifier(maximumBlocks: 2, maximumBytes: 32)
        let envelope = try PublicRepositoryImportEnvelope.make(did: "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa", rootCID: root, blocks: [.init(cid: root, bytes: bytes)], signature: Data([1]), requestID: "unassembled")
        do {
            _ = try await verifier.verifyAndCommit(envelope, committer: committer, fullVerifier: FullVerifier()) { _, _, _ in true }
            XCTFail("unassembled committer unexpectedly accepted import")
        } catch let error as PublicRepositoryReferenceImportError {
            XCTAssertEqual(error, .unassembled)
        }
    }

    func testImportRejectsDuplicateAndOversizedReferencedBlobInventory() async throws {
        let bytes = Data([0xA0])
        let root = CID.fromDAGCBOR(bytes)
        let blob = CID.fromDAGCBOR(Data([0xA1, 0x61, 0x78, 0x01]))
        let committer = RecordingImportCommitter()
        let verifier = try PublicRepositoryReferenceImportVerifier(
            maximumBlocks: 3,
            maximumBytes: 64,
            maximumReferencedBlobs: 2,
            maximumReferenceBytes: 128
        )
        let duplicate = try PublicRepositoryImportEnvelope.make(
            did: "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa", rootCID: root,
            blocks: [.init(cid: root, bytes: bytes)], referencedBlobs: [blob, blob],
            signature: Data([1]), requestID: "duplicate-blobs"
        )
        do {
            _ = try await verifier.verifyAndCommit(
                duplicate, committer: committer, fullVerifier: FullVerifier()
            ) { _, _, _ in true }
            XCTFail("duplicate blob inventory unexpectedly accepted")
        } catch let error as PublicRepositoryReferenceImportError {
            XCTAssertEqual(error, .duplicateBlockConflict)
        }

        let strictBytes = try PublicRepositoryReferenceImportVerifier(
            maximumBlocks: 3,
            maximumBytes: 64,
            maximumReferencedBlobs: 2,
            maximumReferenceBytes: 1
        )
        let single = try PublicRepositoryImportEnvelope.make(
            did: "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa", rootCID: root,
            blocks: [.init(cid: root, bytes: bytes)], referencedBlobs: [blob],
            signature: Data([1]), requestID: "oversized-blob-inventory"
        )
        do {
            _ = try await strictBytes.verifyAndCommit(
                single, committer: committer, fullVerifier: FullVerifier()
            ) { _, _, _ in true }
            XCTFail("oversized blob inventory unexpectedly accepted")
        } catch let error as PublicRepositoryReferenceImportError {
            XCTAssertEqual(error, .byteLimitExceeded)
        }
    }

    func testImportPreflightEnforcesBlockAndByteLimitsBeforeDigestComputation() async throws {
        let blocks = try makeBlocks(count: 3)
        let root = blocks[0].cid
        let committer = RecordingImportCommitter()

        // Envelope carries a bogus requestDigest; preflight limits MUST reject before digest check!
        let oversizedBlockCountEnvelope = try PublicRepositoryImportEnvelope(
            did: "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa",
            rootCID: root,
            blocks: blocks,
            signature: Data([1]),
            requestID: "preflight-blocks",
            requestDigest: Data(repeating: 0, count: 32)
        )
        let strictBlockVerifier = try PublicRepositoryReferenceImportVerifier(
            maximumBlocks: 2,
            maximumBytes: 1024
        )
        do {
            _ = try await strictBlockVerifier.verifyAndCommit(
                oversizedBlockCountEnvelope,
                committer: committer,
                fullVerifier: FullVerifier()
            ) { _, _, _ in true }
            XCTFail("oversized block count unexpectedly accepted")
        } catch let error as PublicRepositoryReferenceImportError {
            XCTAssertEqual(error, .blockLimitExceeded)
        }

        let strictByteVerifier = try PublicRepositoryReferenceImportVerifier(
            maximumBlocks: 10,
            maximumBytes: 4
        )
        do {
            _ = try await strictByteVerifier.verifyAndCommit(
                oversizedBlockCountEnvelope,
                committer: committer,
                fullVerifier: FullVerifier()
            ) { _, _, _ in true }
            XCTFail("oversized byte total unexpectedly accepted")
        } catch let error as PublicRepositoryReferenceImportError {
            XCTAssertEqual(error, .byteLimitExceeded)
        }
    }

    private func makeBlocks(count: Int) throws -> [PublicRepositoryBlock] {
        (0 ..< count).map { index in
            let data = Data([0xA1, 0x61, 0x69, UInt8(index)])
            let cid = CID.fromDAGCBOR(data)
            return PublicRepositoryBlock(cid: cid, bytes: data)
        }
    }
}

private actor TestMissingBlobStore: PublicRepositoryMissingBlobStore {
    func listMissingBlobs(accountDID: String, limit: Int, cursor: String?) async throws -> PublicRepositorySyncBlobPage {
        .init(blobs: [.init(cid: CID.fromDAGCBOR(Data([0xA0])), recordURI: "at://\(accountDID)/app.bsky.feed.post/a")], cursor: nil)
    }
}

private struct FullVerifier: PublicRepositoryReferenceImportVerifier.FullRepositoryImportVerifier {
    let isAssembled = true
    func verifyAndStage(_ envelope: PublicRepositoryImportEnvelope) async throws -> PublicRepositoryImportedState {
        .init(did: envelope.did, rootCID: envelope.rootCID, blocks: envelope.blocks + envelope.blobPayloads)
    }
}

private actor RecordingImportCommitter: PublicRepositoryImportCommitter {
    let isDurableTransactional: Bool
    init(durable: Bool = true) {
        isDurableTransactional = durable
    }

    var states: [PublicRepositoryImportedState] = []
    private var requests: [String: Data] = [:]
    func commit(_ state: PublicRepositoryImportedState, requestID: String, requestDigest: Data, expectedRootCID: CID?) async throws -> PublicRepositoryImportedState {
        if let existing = requests[requestID] {
            guard existing == requestDigest else { throw PublicRepositoryReferenceImportError.conflictingRequestReuse }
            return states[0]
        }
        requests[requestID] = requestDigest
        states.append(state)
        return state
    }
}
