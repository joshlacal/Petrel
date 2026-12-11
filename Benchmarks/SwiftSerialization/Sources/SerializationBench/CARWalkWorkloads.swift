// W4 walk: a CAR + MST traversal that decodes every record, the way a client
// reads a repository export with `CARReader` and `MSTTraverser`.
//
// Each iteration starts from the archive bytes: index and hash every block,
// walk the MST from the commit root, and decode each record block. The
// variants differ only in how a record block reaches the decoder and which
// value it produces.
//
//   swift run -c release SerializationBench --car-walk [--car-walk-rounds N]
//   swift run -c release SerializationBench --profile-op w4-walk-<variant>
//
// The archive defaults to `Tests/PetrelRepoTests/Vectors/real-repo/repo.car`.
// Set `PETREL_BENCH_CAR=/path/to/repo.car` to walk a different archive; the
// file is read at run time and never copied into the repository.

import Foundation
import NewCodableEngine
import Petrel
import PetrelCore

enum CARWalkVariant: String, CaseIterable {
    /// Index + hash every block, no traversal.
    case reader = "w4-walk-reader"
    /// Index, hash and walk the MST; records are not read.
    case traverse = "w4-walk-traverse"
    /// Owned `Data` per leaf (`rawBlockData`) → `ATProtoData.decodedFromDAGCBOR`.
    case genericOwned = "w4-walk-generic-owned"
    /// Owned `Data` per leaf (`rawBlockData`) → `CARRepository.decodeRecordCBOR`.
    case typedOwned = "w4-walk-typed-owned"
    /// Borrowed block bytes → `ATProtoData` (`MSTTraverser.walkRecordBlocks`).
    case genericBorrowed = "w4-walk-generic-borrowed"
    /// Borrowed block bytes → `ATProtocolUnknown` (`MSTTraverser.walkRecordBlocks`).
    case typedBorrowed = "w4-walk-typed-borrowed"
}

enum CARWalkFixture {
    static func load() -> (name: String, data: Data)? {
        if let path = ProcessInfo.processInfo.environment["PETREL_BENCH_CAR"], !path.isEmpty {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                FileHandle.standardError.write(Data("PETREL_BENCH_CAR unreadable: \(path)\n".utf8))
                exit(2)
            }
            return ("PETREL_BENCH_CAR (\(data.count) B)", data)
        }
        guard let data = BenchFixtures.realRepoVector("repo.car") else { return nil }
        return ("real-repo/repo.car (\(data.count) B)", data)
    }
}

/// One full walk. Returns the number of records visited.
@inline(never)
func carWalk(_ variant: CARWalkVariant, _ car: Data) throws -> Int {
    let reader = try CARReader(data: car)
    if variant == .reader {
        engineBlackHole(reader.rawBlockIndex.count)
        return 0
    }
    guard let root = reader.roots.first else { throw CARReaderError.invalidHeader("no root") }
    var count = 0
    switch variant {
    case .reader:
        break
    case .traverse:
        try MSTTraverser(reader: reader).walkRepository(commitCID: root) { path, cid in
            engineBlackHole(path)
            engineBlackHole(cid)
            count += 1
        }
    case .genericOwned:
        try MSTTraverser(reader: reader).walkRepository(commitCID: root) { _, cid in
            let raw = try reader.rawBlockData(for: cid)
            try engineBlackHole(ATProtoData.decodedFromDAGCBOR(raw))
            count += 1
        }
    case .typedOwned:
        try MSTTraverser(reader: reader).walkRepository(commitCID: root) { _, cid in
            let raw = try reader.rawBlockData(for: cid)
            try engineBlackHole(CARRepository.decodeRecordCBOR(raw))
            count += 1
        }
    case .genericBorrowed:
        try MSTTraverser(reader: reader).walkRecordBlocks(commitCID: root) { _, _, bytes in
            try engineBlackHole(ATProtoData.decodedFromDAGCBOR(bytes))
            count += 1
        }
    case .typedBorrowed:
        try MSTTraverser(reader: reader).walkRecordBlocks(commitCID: root) { _, _, bytes in
            try engineBlackHole(CARRepository.decodeRecordCBOR(bytes))
            count += 1
        }
    }
    return count
}

/// `--profile-op w4-walk-*`: loop one variant for `durationMs` (for `/usr/bin/sample`).
func runCARWalkProfileOp(_ op: String, durationMs: Int) throws -> Bool {
    guard let variant = CARWalkVariant(rawValue: op) else { return false }
    guard let (name, car) = CARWalkFixture.load() else {
        FileHandle.standardError.write(Data("real-repo vectors missing\n".utf8))
        exit(2)
    }
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: .milliseconds(durationMs))
    var iters = 0
    while clock.now < end {
        try engineBlackHole(carWalk(variant, car))
        iters += 1
    }
    print("Profile loop \(op) on \(name): \(iters) iterations in \(durationMs) ms")
    return true
}

/// `--car-walk`: every variant, interleaved round-robin in one process, so the
/// variants share warm-up, thermal state and allocator state.
func runCARWalkComparison(rounds: Int) throws {
    guard let (name, car) = CARWalkFixture.load() else {
        FileHandle.standardError.write(Data("real-repo vectors missing\n".utf8))
        exit(2)
    }
    let variants = CARWalkVariant.allCases

    // Correctness gate outside timing: every record-visiting variant sees the
    // same record count, and the borrowed decoders agree with the owned ones.
    let expected = try carWalk(.traverse, car)
    for variant in variants where variant != .reader {
        let n = try carWalk(variant, car)
        check(n == expected, "car-walk \(variant.rawValue): \(n) records, expected \(expected)")
    }
    try checkBorrowedMatchesOwned(car)
    print("✓ [W4 walk] \(name): \(expected) records; borrowed == owned for every record")

    let clock = ContinuousClock()
    var times: [CARWalkVariant: [Double]] = [:]
    for _ in 0 ..< 3 {
        for v in variants {
            _ = try carWalk(v, car)
        }
    } // warm-up
    for _ in 0 ..< rounds {
        for v in variants {
            let start = clock.now
            try engineBlackHole(carWalk(v, car))
            let d = clock.now - start
            let ms = Double(d.components.seconds) * 1e3 + Double(d.components.attoseconds) / 1e15
            times[v, default: []].append(ms)
        }
    }
    print("")
    print("| Variant | median ms | p10 ms | p90 ms | min ms |")
    print("|---|---:|---:|---:|---:|")
    for v in variants {
        let s = times[v, default: []].sorted()
        func q(_ p: Double) -> Double {
            s[min(s.count - 1, Int(Double(s.count - 1) * p + 0.5))]
        }
        print(String(format: "| %@ | %.2f | %.2f | %.2f | %.2f |", v.rawValue, q(0.5), q(0.1), q(0.9), s[0]))
    }
    print("\n\(rounds) interleaved rounds, \(name), \(expected) records per walk.")
}

private func checkBorrowedMatchesOwned(_ car: Data) throws {
    let reader = try CARReader(data: car)
    guard let root = reader.roots.first else { throw CARReaderError.invalidHeader("no root") }
    var owned: [(String, CID, Data, ATProtoData)] = []
    try MSTTraverser(reader: reader).walkRepository(commitCID: root) { path, cid in
        let raw = try reader.rawBlockData(for: cid)
        try owned.append((path, cid, raw, CARRepository.decodeRecordCBOR(raw).toData()))
    }
    var index = 0
    try MSTTraverser(reader: reader).walkRecordBlocks(commitCID: root) { recordPath, recordCID, bytes in
        let (path, cid, raw, value) = owned[index]
        check(recordPath == path && recordCID == cid, "car-walk: path/CID differ at \(index)")
        check(bytes.withUnsafeBytes { Data($0) } == raw, "car-walk: bytes differ at \(path)")
        try check(CARRepository.decodeRecordCBOR(bytes).toData() == value, "car-walk: typed value differs at \(path)")
        try check(ATProtoData.decodedFromDAGCBOR(bytes) == ATProtoData.decodedFromDAGCBOR(raw), "car-walk: generic value differs at \(path)")
        index += 1
    }
    check(index == owned.count, "car-walk: borrowed walk visited \(index), owned \(owned.count)")
}
