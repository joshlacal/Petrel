import Foundation
@testable import Petrel
import Testing

/// The borrowed record walk (`MSTTraverser.walkRecordBlocks`) and the `RawSpan` record
/// decoders must report exactly what the owned path reports: the same paths, CIDs, bytes,
/// values and errors, in the same order.
@Suite("Borrowed CAR record walk")
struct CARBorrowedRecordWalkTests {
    // MARK: - Fixtures

    /// A three-level repository: multi-byte keys, a record that matches no Lexicon,
    /// a record holding a link and bytes, and prefix-compressed keys.
    private static func syntheticArchive() -> Data {
        var builder = TestCARBuilder()
        let post = builder.add(TestCBOR.map([
            ("$type", TestCBOR.text("app.bsky.feed.post")),
            ("text", TestCBOR.text("post 1")),
            ("createdAt", TestCBOR.text("2026-01-01T00:00:00.000Z")),
        ]))
        let unknown = builder.add(TestCBOR.map([
            ("$type", TestCBOR.text("com.example.notALexicon")),
            ("n", TestCBOR.uint(7)),
            ("neg", TestCBOR.negative(-3)),
        ]))
        let like = builder.add(TestCBOR.map([
            ("$type", TestCBOR.text("app.bsky.feed.like")),
            ("subject", TestCBOR.map([
                ("cid", TestCBOR.text(post.string)),
                ("uri", TestCBOR.text("at://did:plc:testtesttesttesttesttest/app.bsky.feed.post/3kabc")),
            ])),
            ("createdAt", TestCBOR.text("2026-01-01T00:00:00.000Z")),
        ]))
        let blobby = builder.add(TestCBOR.map([
            ("$type", TestCBOR.text("com.example.raw")),
            ("bytes", TestCBOR.bytes(Data([0, 1, 2, 255]))),
            ("link", TestCBOR.link(post)),
        ]))

        let child = builder.add(TestCBOR.map([
            ("e", TestCBOR.array([
                TestCBOR.map([
                    ("p", TestCBOR.uint(0)),
                    ("k", TestCBOR.bytes(Data("app.bsky.feed.post/🎉middle".utf8))),
                    ("v", TestCBOR.link(unknown)),
                ]),
            ])),
        ]))
        let prefix = UInt64(Data("app.bsky.feed.post/🎉".utf8).count)
        let root = builder.add(TestCBOR.map([
            ("e", TestCBOR.array([
                TestCBOR.map([
                    ("p", TestCBOR.uint(0)),
                    ("k", TestCBOR.bytes(Data("app.bsky.feed.like/3kaaa".utf8))),
                    ("v", TestCBOR.link(like)),
                ]),
                TestCBOR.map([
                    ("p", TestCBOR.uint(0)),
                    ("k", TestCBOR.bytes(Data("app.bsky.feed.post/🎉apple".utf8))),
                    ("v", TestCBOR.link(post)),
                    ("t", TestCBOR.link(child)),
                ]),
                TestCBOR.map([
                    ("p", TestCBOR.uint(prefix)),
                    ("k", TestCBOR.bytes(Data("zebra".utf8))),
                    ("v", TestCBOR.link(blobby)),
                ]),
            ])),
        ]))
        let commit = builder.add(TestCBOR.map([
            ("did", TestCBOR.text("did:plc:testtesttesttesttesttest")),
            ("version", TestCBOR.uint(3)),
            ("data", TestCBOR.link(root)),
        ]))
        return builder.archive(root: commit)
    }

    private static var realRepoURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("PetrelRepoTests/Vectors/real-repo/repo.car")
    }

    // MARK: - Differential walk

    private struct OwnedRecord {
        let path: String
        let cid: CID
        let bytes: Data
        let typed: ATProtocolUnknown
        let generic: ATProtoData
    }

    /// Walks `archive` with the owned path and the borrowed path and requires identical output.
    @discardableResult
    private func assertBorrowedMatchesOwned(_ archive: Data) throws -> Int {
        let reader = try CARReader(data: archive)
        let root = try #require(reader.roots.first)

        var owned: [OwnedRecord] = []
        try MSTTraverser(reader: reader).walkRepository(commitCID: root) { path, cid in
            let raw = try reader.rawBlockData(for: cid)
            try owned.append(OwnedRecord(
                path: path,
                cid: cid,
                bytes: raw,
                typed: CARRepository.decodeRecordCBOR(raw),
                generic: ATProtoData.decodedFromDAGCBOR(raw)
            ))
        }

        var index = 0
        try MSTTraverser(reader: reader).walkRecordBlocks(commitCID: root) { path, cid, bytes in
            #expect(index < owned.count)
            guard index < owned.count else { return }
            let expected = owned[index]
            index += 1

            #expect(path == expected.path)
            #expect(cid == expected.cid)
            let copied = bytes.withUnsafeBytes { Data($0) }
            #expect(copied == expected.bytes)
            #expect(CID.fromDAGCBOR(copied) == cid)

            let typed = try CARRepository.decodeRecordCBOR(bytes)
            #expect(typed.isTyped == expected.typed.isTyped)
            #expect(try typed.toData() == expected.typed.toData())

            let limited = try CARRepository.decodeRecordCBOR(bytes, limits: .repositoryBlock)
            #expect(try limited.toData() == expected.typed.toData())

            let generic = try ATProtoData.decodedFromDAGCBOR(bytes)
            #expect(generic == expected.generic)
        }
        #expect(index == owned.count)
        return owned.count
    }

    @Test("Synthetic repository: borrowed walk and decoders match the owned path")
    func syntheticDifferential() throws {
        let count = try assertBorrowedMatchesOwned(Self.syntheticArchive())
        #expect(count == 4)
    }

    @Test("Synthetic repository: walk order and paths")
    func syntheticPaths() throws {
        let reader = try CARReader(data: Self.syntheticArchive())
        var paths: [String] = []
        try MSTTraverser(reader: reader).walkRecordBlocks(commitCID: #require(reader.roots.first)) { path, _, _ in
            paths.append(path)
        }
        #expect(paths == [
            "app.bsky.feed.like/3kaaa",
            "app.bsky.feed.post/🎉apple",
            "app.bsky.feed.post/🎉middle",
            "app.bsky.feed.post/🎉zebra",
        ])
    }

    @Test("Real repository vector: borrowed walk and decoders match the owned path")
    func realRepoDifferential() throws {
        let data = try Data(contentsOf: Self.realRepoURL)
        let count = try assertBorrowedMatchesOwned(data)
        #expect(count == 1868)
    }

    /// Runs the differential on an archive outside the repository when
    /// `PETREL_TEST_EXTERNAL_CAR` names one. `PETREL_TEST_EXTERNAL_CAR_RECORDS`, when set,
    /// is the expected record count.
    @Test("External repository (env path): borrowed walk matches the owned path")
    func externalRepoDifferential() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["PETREL_TEST_EXTERNAL_CAR"], !path.isEmpty else { return }
        let count = try assertBorrowedMatchesOwned(Data(contentsOf: URL(fileURLWithPath: path)))
        if let expected = env["PETREL_TEST_EXTERNAL_CAR_RECORDS"].flatMap(Int.init) {
            #expect(count == expected)
        }
    }

    // MARK: - Error parity

    @Test("A record CID with no block throws blockNotFound, as rawBlockData does")
    func missingRecordBlockThrows() throws {
        var builder = TestCARBuilder()
        let absent = CID.fromDAGCBOR(TestCBOR.map([("x", TestCBOR.uint(1))]))
        let root = builder.add(TestCBOR.map([
            ("e", TestCBOR.array([
                TestCBOR.map([
                    ("p", TestCBOR.uint(0)),
                    ("k", TestCBOR.bytes(Data("app.bsky.feed.post/3kabc".utf8))),
                    ("v", TestCBOR.link(absent)),
                ]),
            ])),
        ]))
        let commit = builder.add(TestCBOR.map([
            ("data", TestCBOR.link(root)),
            ("version", TestCBOR.uint(3)),
        ]))
        let reader = try CARReader(data: builder.archive(root: commit))

        var ownedError: CARReaderError?
        do {
            try MSTTraverser(reader: reader).walkRepository(commitCID: commit) { _, cid in
                _ = try reader.rawBlockData(for: cid)
            }
        } catch let error as CARReaderError {
            ownedError = error
        }

        var borrowedError: CARReaderError?
        var visited = 0
        do {
            try MSTTraverser(reader: reader).walkRecordBlocks(commitCID: commit) { _, _, _ in
                visited += 1
            }
        } catch let error as CARReaderError {
            borrowedError = error
        }

        #expect(visited == 0)
        guard case .blockNotFound? = ownedError else {
            Issue.record("owned walk: expected blockNotFound, got \(String(describing: ownedError))")
            return
        }
        #expect(borrowedError == ownedError)
    }

    @Test("RawSpan record decoding throws the same errors as Data record decoding")
    func decodeErrorParity() {
        let cases: [Data] = [
            Data(),
            TestCBOR.uint(5), // root is not a map or array
            Data([0xA1, 0x61]), // truncated
            TestCBOR.map([("a", TestCBOR.uint(2))]) + Data([0x00]), // trailing byte
            Data([0xA2, 0x61, 0x62, 0x01, 0x61, 0x61, 0x02]), // map keys out of canonical order
        ]
        for input in cases {
            let dataError = captureError { _ = try CARRepository.decodeRecordCBOR(input) }
            let spanError = captureError { _ = try CARRepository.decodeRecordCBOR(input.bytes) }
            #expect(dataError != nil)
            #expect(dataError == spanError, "record decode error differs for \(Array(input))")

            let dataGeneric = captureError { _ = try ATProtoData.decodedFromDAGCBOR(input) }
            let spanGeneric = captureError { _ = try ATProtoData.decodedFromDAGCBOR(input.bytes) }
            #expect(dataGeneric == spanGeneric, "generic decode error differs for \(Array(input))")
        }
    }

    private func captureError(_ body: () throws -> Void) -> String? {
        do {
            try body()
            return nil
        } catch {
            return "\(type(of: error)): \(error)"
        }
    }

    // MARK: - Path structure

    @Test("Keys with an empty collection or record key are rejected", arguments: [
        "/3kabc",
        "app.bsky.feed.post/",
        "/",
        "app.bsky.feed.post//x",
        "noslash",
        "a/b/c",
    ])
    func emptyPathComponentThrows(key: String) throws {
        var builder = TestCARBuilder()
        let record = builder.add(TestCBOR.map([("$type", TestCBOR.text("com.example.x"))]))
        let root = builder.add(TestCBOR.map([
            ("e", TestCBOR.array([
                TestCBOR.map([
                    ("p", TestCBOR.uint(0)),
                    ("k", TestCBOR.bytes(Data(key.utf8))),
                    ("v", TestCBOR.link(record)),
                ]),
            ])),
        ]))
        let commit = builder.add(TestCBOR.map([("data", TestCBOR.link(root))]))
        let reader = try CARReader(data: builder.archive(root: commit))
        do {
            try MSTTraverser(reader: reader).walkRepository(commitCID: commit) { _, _ in }
            Issue.record("expected an invalid path error for '\(key)'")
        } catch let CARReaderError.decodingFailed(message) {
            #expect(message.contains("has invalid path structure"))
        }
    }
}
