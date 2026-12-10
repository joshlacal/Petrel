import Foundation
import Petrel
@testable import PetrelFirehose
import PetrelRepo
import PetrelStreamingTestSupport
import Testing

/// Exhaustive differential test suite verifying that `RelayFrameDecoder._decodeFrameFast`
/// matches `RelayFrameDecoder._decodeFrameLegacy` identically in both `.lenient` and `.strict`
/// modes across every frame kind, boundary condition, vector fixture, and mutation fuzz case.
@Suite("RelayFrameDecoder: fast-path differential parity")
struct RelayFrameFastPathDifferentialTests {
  static let did = "did:plc:ewvi7nxzyoun6zhxrhs64oiz"
  static let time = "2026-08-08T12:00:00.000Z"
  static let rev0 = "3jzfcijpj2z2a"
  static let rev1 = "3jzfcijpj2z2b"
  static let dagCBORCID = CID.fromDAGCBOR(Data([0xA0]))
  static let rawCID = CID(codec: .raw, multihash: Multihash.sha256(Data([0x01, 0x02])))

  // MARK: - Differential Assertion Helper

  enum Outcome: Equatable {
    case frame(RelayFrame)
    case verifierError(RelayVerifierError)
    case otherError(String)
  }

  static func outcome(_ body: () throws -> RelayFrame) -> Outcome {
    do {
      return .frame(try body())
    } catch let error as RelayVerifierError {
      return .verifierError(error)
    } catch {
      return .otherError(String(describing: error))
    }
  }

  static func assertFastMatchesLegacy(
    _ data: Data,
    context: String = "",
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    for mode in [RelayFrameDecodingMode.lenient, .strict] {
      let legacy = outcome { try RelayFrameDecoder._decodeFrameLegacy(data.bytes, mode: mode) }
      let fast = outcome { try RelayFrameDecoder._decodeFrameFast(data.bytes, mode: mode) }
      let publicDecode = outcome { try RelayFrameDecoder.decodeFrame(data.bytes, mode: mode) }
      #expect(
        fast == legacy,
        "fast != legacy in \(mode) (\(context)): fast=\(fast), legacy=\(legacy)",
        sourceLocation: sourceLocation
      )
      #expect(
        publicDecode == legacy,
        "decodeFrame != legacy in \(mode) (\(context)): public=\(publicDecode), legacy=\(legacy)",
        sourceLocation: sourceLocation
      )
    }
  }

  // MARK: - Frame Builders

  static func identityFrame(
    seq: Int64 = 7,
    handle: TestDAGCBOR? = .text("alice.test"),
    extraHeader: [(String, TestDAGCBOR)] = [],
    extraBody: [(String, TestDAGCBOR)] = []
  ) -> Data {
    var header: [(String, TestDAGCBOR)] = [("op", .unsigned(1)), ("t", .text("#identity"))]
    header.append(contentsOf: extraHeader)
    var body: [(String, TestDAGCBOR)] = [
      ("seq", .int(seq)),
      ("did", .text(did)),
      ("time", .text(time)),
    ]
    if let handle {
      body.append(("handle", handle))
    }
    body.append(contentsOf: extraBody)
    return TestDAGCBOR.frame(header: .map(header), payload: .map(body))
  }

  static func accountFrame(
    seq: Int64 = 8,
    active: Bool,
    status: TestDAGCBOR? = nil,
    extraBody: [(String, TestDAGCBOR)] = []
  ) -> Data {
    var body: [(String, TestDAGCBOR)] = [
      ("seq", .int(seq)),
      ("did", .text(did)),
      ("time", .text(time)),
      ("active", .bool(active)),
    ]
    if let status {
      body.append(("status", status))
    }
    body.append(contentsOf: extraBody)
    return TestDAGCBOR.messageFrame(type: "#account", payload: body)
  }

  static func syncFrame(
    seq: Int64 = 12,
    blocks: Data = Data([0x01, 0x02, 0x03]),
    rev: String = rev0,
    extraBody: [(String, TestDAGCBOR)] = []
  ) -> Data {
    var body: [(String, TestDAGCBOR)] = [
      ("seq", .int(seq)),
      ("did", .text(did)),
      ("blocks", .bytes(blocks)),
      ("rev", .text(rev)),
      ("time", .text(time)),
    ]
    body.append(contentsOf: extraBody)
    return TestDAGCBOR.messageFrame(type: "#sync", payload: body)
  }

  static func commitOp(
    action: String,
    path: String = "app.bsky.feed.post/3jzfcijpj2z2a",
    cid: TestDAGCBOR? = nil,
    prev: TestDAGCBOR? = nil,
    extra: [(String, TestDAGCBOR)] = []
  ) -> TestDAGCBOR {
    var fields: [(String, TestDAGCBOR)] = [
      ("action", .text(action)),
      ("path", .text(path)),
      ("cid", cid ?? (action == "delete" ? .null : .link(dagCBORCID.bytes))),
    ]
    if let prev {
      fields.append(("prev", prev))
    }
    fields.append(contentsOf: extra)
    return .map(fields)
  }

  static func commitFrame(
    seq: Int64 = 9,
    ops: [TestDAGCBOR] = [],
    blocks: Data = Data(),
    flags: [(String, TestDAGCBOR)] = [("rebase", .bool(false)), ("tooBig", .bool(false)), ("blobs", .array([]))],
    since: TestDAGCBOR? = .null,
    prevData: TestDAGCBOR? = nil,
    commitValue: TestDAGCBOR = .link(dagCBORCID.bytes),
    extra: [(String, TestDAGCBOR)] = []
  ) -> Data {
    var body: [(String, TestDAGCBOR)] = [
      ("seq", .int(seq)),
      ("repo", .text(did)),
      ("commit", commitValue),
      ("rev", .text(rev1)),
      ("blocks", .bytes(blocks)),
      ("ops", .array(ops)),
      ("time", .text(time)),
    ]
    if let since {
      body.append(("since", since))
    }
    if let prevData {
      body.append(("prevData", prevData))
    }
    body.append(contentsOf: flags)
    body.append(contentsOf: extra)
    return TestDAGCBOR.messageFrame(type: "#commit", payload: body)
  }

  // MARK: - Tests

  @Test("spec-legal and edge-case payloads across all frame kinds")
  func allFrameKindsParity() throws {
    var frames: [(String, Data)] = [
      ("identity basic", Self.identityFrame()),
      ("identity no handle", Self.identityFrame(handle: nil)),
      ("identity null handle", Self.identityFrame(handle: .null)),
      ("identity empty handle", Self.identityFrame(handle: .text(""))),
      ("identity max seq", Self.identityFrame(seq: FirehoseFrameLimits.maximumSequence)),
      ("identity zero seq", Self.identityFrame(seq: 0)),
      ("identity neg seq", Self.identityFrame(seq: -1)),
      ("identity min int64 seq", Self.identityFrame(seq: Int64.min)),
      ("identity seq over max", Self.identityFrame(seq: FirehoseFrameLimits.maximumSequence + 1)),
      ("identity uint64 > Int64.max seq", TestDAGCBOR.messageFrame(type: "#identity", payload: [
        ("seq", .unsigned(UInt64(Int64.max) + 1)), ("did", .text(Self.did)), ("time", .text(Self.time)),
      ])),
      ("identity extra header + nested float64 body", Self.identityFrame(
        extraHeader: [("v", .unsigned(2))],
        extraBody: [("future", .map([("nested", .array([.unsigned(1), .null, .float64(1.5), .float64(-0.0)]))]))]
      )),
      ("identity bad did", TestDAGCBOR.messageFrame(type: "#identity", payload: [
        ("seq", .unsigned(1)), ("did", .text("not-a-did")), ("time", .text(Self.time)),
      ])),
      ("identity empty time", TestDAGCBOR.messageFrame(type: "#identity", payload: [
        ("seq", .unsigned(1)), ("did", .text(Self.did)), ("time", .text("")),
      ])),
      ("identity missing did", TestDAGCBOR.messageFrame(type: "#identity", payload: [
        ("seq", .unsigned(1)), ("time", .text(Self.time)),
      ])),
      ("sync basic", Self.syncFrame()),
      ("sync exact max blocks", Self.syncFrame(blocks: Data(repeating: 0xAA, count: FirehoseFrameLimits.maximumSyncBlocksBytes))),
      ("sync over max blocks", Self.syncFrame(blocks: Data(repeating: 0xAA, count: FirehoseFrameLimits.maximumSyncBlocksBytes + 1))),
      ("sync bad rev", Self.syncFrame(rev: "bad-rev")),
      ("sync extra field", Self.syncFrame(extraBody: [("extra", .bool(true))])),
      ("info basic", TestDAGCBOR.messageFrame(type: "#info", payload: [("name", .text("OutdatedCursor"))])),
      ("info with message", TestDAGCBOR.messageFrame(type: "#info", payload: [("name", .text("OutdatedCursor")), ("message", .text("old"))])),
      ("info null message", TestDAGCBOR.messageFrame(type: "#info", payload: [("name", .text("OutdatedCursor")), ("message", .null)])),
      ("info empty name", TestDAGCBOR.messageFrame(type: "#info", payload: [("name", .text(""))])),
      ("error basic", TestDAGCBOR.errorFrame(error: "FutureCursor", message: "Cursor in the future.")),
      ("error no message", TestDAGCBOR.errorFrame(error: "ConsumerTooSlow")),
      ("error null message", TestDAGCBOR.frame(
        header: .map([("op", .negative(-1))]),
        payload: .map([("error", .text("Err")), ("message", .null)])
      )),
      ("error decorated header + extra body", TestDAGCBOR.frame(
        header: .map([("op", .negative(-1)), ("t", .text("#error"))]),
        payload: .map([("error", .text("ConsumerTooSlow")), ("retryAfter", .unsigned(5))])
      )),
      ("unknown type #handle", TestDAGCBOR.messageFrame(type: "#handle", payload: [("seq", .unsigned(41))])),
      ("unknown type #migrate bad seq", TestDAGCBOR.messageFrame(type: "#migrate", payload: [("seq", .unsigned(0))])),
      ("unknown type non-map body", TestDAGCBOR.frame(header: .map([("op", .unsigned(1)), ("t", .text("#x"))]), payload: .null)),
      ("unknown op 2", TestDAGCBOR.frame(header: .map([("op", .unsigned(2)), ("t", .text("#identity"))]), payload: .map([("seq", .unsigned(5))]))),
      ("unknown op 2 no t", TestDAGCBOR.frame(header: .map([("op", .unsigned(2))]), payload: .map([("seq", .unsigned(5))]))),
      ("unknown op 2 non-text t", TestDAGCBOR.frame(header: .map([("op", .unsigned(2)), ("t", .unsigned(9))]), payload: .map([("seq", .unsigned(5))]))),
      ("unknown op > Int64.max", TestDAGCBOR.frame(header: .map([("op", .unsigned(UInt64(Int64.max) + 1))]), payload: .map([("seq", .unsigned(5))]))),
      ("header op:1 without t", TestDAGCBOR.frame(header: .map([("op", .unsigned(1))]), payload: .map([]))),
      ("header op:1 non-text t", TestDAGCBOR.frame(header: .map([("op", .unsigned(1)), ("t", .null)]), payload: .map([]))),
      ("header non-map", TestDAGCBOR.frame(header: .array([.unsigned(1)]), payload: .map([]))),
      ("body non-map for identity", TestDAGCBOR.frame(header: .map([("op", .unsigned(1)), ("t", .text("#identity"))]), payload: .array([]))),
      ("body non-map for error", TestDAGCBOR.frame(header: .map([("op", .negative(-1))]), payload: .text("oops"))),
    ]

    for (active, status) in [
      (true, nil as TestDAGCBOR?),
      (false, .text("takendown")),
      (true, .text("throttled")),
      (true, .text("desynchronized")),
      (false, .text("some-future-status")),
      (false, nil),
      (false, .text("deactivated")),
      (false, .text("suspended")),
      (false, .text("deleted")),
      (true, .null),
      (false, .text("")),
      (false, .unsigned(1)),
    ] {
      frames.append(("account active=\(active) status=\(String(describing: status))", Self.accountFrame(active: active, status: status)))
    }

    frames.append(contentsOf: [
      ("commit strict valid", Self.commitFrame(
        ops: [
          Self.commitOp(action: "create"),
          Self.commitOp(action: "update", prev: .link(Self.dagCBORCID.bytes)),
          Self.commitOp(action: "delete", prev: .link(Self.dagCBORCID.bytes)),
        ],
        since: .text(Self.rev0),
        prevData: .link(Self.dagCBORCID.bytes)
      )),
      ("commit deprecated flags true + raw blob cid", Self.commitFrame(
        ops: [],
        flags: [("rebase", .bool(true)), ("tooBig", .bool(true)), ("blobs", .array([.link(Self.rawCID.bytes)]))],
        since: .null
      )),
      ("commit blobs non-cid element", Self.commitFrame(
        ops: [],
        flags: [("rebase", .bool(false)), ("tooBig", .bool(false)), ("blobs", .array([.null]))]
      )),
      ("commit missing deprecated flags", Self.commitFrame(ops: [Self.commitOp(action: "create")], flags: [], since: nil)),
      ("commit prevData null", Self.commitFrame(ops: [], prevData: .null)),
      ("commit raw CID in commit field", Self.commitFrame(ops: [], commitValue: .link(Self.rawCID.bytes))),
      ("commit raw CID in op.cid", Self.commitFrame(ops: [Self.commitOp(action: "create", cid: .link(Self.rawCID.bytes))])),
      ("commit null in op.prev", Self.commitFrame(ops: [Self.commitOp(action: "update", prev: .null)])),
      ("commit raw CID in op.prev", Self.commitFrame(ops: [Self.commitOp(action: "update", prev: .link(Self.rawCID.bytes))])),
      ("commit update without prev", Self.commitFrame(ops: [Self.commitOp(action: "update")])),
      ("commit delete without prev", Self.commitFrame(ops: [Self.commitOp(action: "delete")])),
      ("commit create with prev", Self.commitFrame(ops: [Self.commitOp(action: "create", prev: .link(Self.dagCBORCID.bytes))])),
      ("commit op invalid path", Self.commitFrame(ops: [Self.commitOp(action: "create", path: "badpath")])),
      ("commit op non-ASCII combining slash path", Self.commitFrame(ops: [Self.commitOp(action: "create", path: "a/\u{301}b")])),
      ("commit op extra field", Self.commitFrame(ops: [Self.commitOp(action: "create", extra: [("x", .null)])])),
      ("commit 200 ops", Self.commitFrame(ops: Array(repeating: Self.commitOp(action: "create"), count: FirehoseFrameLimits.maximumOps))),
      ("commit 201 ops", Self.commitFrame(ops: Array(repeating: Self.commitOp(action: "create"), count: FirehoseFrameLimits.maximumOps + 1))),
      ("commit exact max blocks", Self.commitFrame(blocks: Data(repeating: 0, count: FirehoseFrameLimits.maximumCommitBlocksBytes))),
      ("commit over max blocks", Self.commitFrame(blocks: Data(repeating: 0, count: FirehoseFrameLimits.maximumCommitBlocksBytes + 1))),
      ("multi-error: prevData null + seq 0", Self.commitFrame(seq: 0, prevData: .null)),
      ("multi-error: blocks too large + seq 0", Self.commitFrame(seq: 0, blocks: Data(repeating: 0, count: FirehoseFrameLimits.maximumCommitBlocksBytes + 1))),
      ("multi-error: missing seq + blocks too large", TestDAGCBOR.messageFrame(type: "#commit", payload: [
        ("repo", .text(Self.did)), ("commit", .link(Self.dagCBORCID.bytes)), ("rev", .text(Self.rev1)),
        ("blocks", .bytes(Data(repeating: 0, count: FirehoseFrameLimits.maximumCommitBlocksBytes + 1))),
        ("ops", .array([])), ("time", .text(Self.time)),
      ])),
      ("multi-error: account bad status + seq 0", Self.accountFrame(seq: 0, active: true, status: .text("suspended"))),
    ])

    for (name, frame) in frames {
      Self.assertFastMatchesLegacy(frame, context: name)
    }
  }

  @Test("official commit-proof-fixtures.json vectors match legacy in both modes")
  func commitProofVectorsParity() async throws {
    let url = try #require(Bundle.module.url(
      forResource: "commit-proof-fixtures", withExtension: "json", subdirectory: "Vectors/firehose"
    ))
    let data = try Data(contentsOf: url)
    let fixtures = try JSONDecoder().decode([FirehoseCommitProofVectorTests.Fixture].self, from: data)
    #expect(fixtures.count == 6)

    for fixture in fixtures {
      let leaf = try CID.parse(fixture.leafValue)
      let keysAfter = fixture.keys.filter { !fixture.dels.contains($0) } + fixture.adds
      let before = TestMST(keys: fixture.keys, value: leaf)
      let after = TestMST(keys: keysAfter, value: leaf)
      let rootBefore = try #require(before.root)
      let rootAfter = try #require(after.root)
      let proofCIDs = try fixture.blocksInProof.map(CID.parse)
      let proofBlocks = try proofCIDs.map { cid in
        PublicRepositoryBlock(cid: cid, bytes: try #require(after.blocks[cid]))
      }
      let commitBytes = TestDAGCBOR.map([
        ("did", .text(Self.did)), ("version", .unsigned(3)), ("data", .link(rootAfter.bytes)),
        ("rev", .text("3lon5dzeaihj2")), ("prev", .null), ("sig", .bytes(Data(repeating: 0, count: 64))),
      ]).encoded
      let commitCID = CID.fromDAGCBOR(commitBytes)
      let car = try await PublicFirehoseDiffCAR.build(
        commitCID: commitCID,
        commitBytes: commitBytes,
        newBlocks: try PublicRepositoryBlockMap(blocks: proofBlocks)
      )
      let operations: [TestDAGCBOR] = fixture.adds.map { key in
        .map([("action", .text("create")), ("path", .text(key)), ("cid", .link(leaf.bytes))])
      } + fixture.dels.map { key in
        .map([("action", .text("delete")), ("path", .text(key)), ("cid", .null), ("prev", .link(leaf.bytes))])
      }
      let frame = TestDAGCBOR.messageFrame(type: "#commit", payload: [
        ("seq", .unsigned(1)), ("rebase", .bool(false)), ("tooBig", .bool(false)),
        ("repo", .text(Self.did)), ("commit", .link(commitCID.bytes)), ("rev", .text("3lon5dzeaihj2")),
        ("since", .null), ("blocks", .bytes(car)), ("ops", .array(operations)),
        ("blobs", .array([])), ("prevData", .link(rootBefore.bytes)), ("time", .text(Self.time)),
      ])
      Self.assertFastMatchesLegacy(frame, context: "vector \(fixture.comment)")
    }
  }

  @Test("CBOR edge boundaries: depth 64/65, 10000/10001 nodes, floats, UTF-8, NFC/NFD, tag-42, canonical ints")
  func cborBoundaryParity() {
    let validHeader = TestDAGCBOR.map([("op", .unsigned(1)), ("t", .text("#identity"))]).encoded

    // Depth 64 vs 65 in body and inside header extra field
    var depth64 = [UInt8](repeating: 0x81, count: 64)
    depth64.append(0x00)
    var depth65 = [UInt8](repeating: 0x81, count: 65)
    depth65.append(0x00)
    Self.assertFastMatchesLegacy(validHeader + Data(depth64), context: "depth 64")
    Self.assertFastMatchesLegacy(validHeader + Data(depth65), context: "depth 65")

    // Aggregate nodes: header has 5 nodes (map + "t" + "#identity" + "op" + 1)
    // So body with 9,995 nodes -> 10,000 total; body with 9,996 nodes -> 10,001 total
    var nodes9995 = [UInt8]([0x99, 0x27, 0x0A]) // array(9994) -> 1 + 9994 = 9995 nodes
    nodes9995.append(contentsOf: repeatElement(UInt8(0x00), count: 9994))
    var nodes9996 = [UInt8]([0x99, 0x27, 0x0B]) // array(9995) -> 1 + 9995 = 9996 nodes
    nodes9996.append(contentsOf: repeatElement(UInt8(0x00), count: 9995))
    Self.assertFastMatchesLegacy(validHeader + Data(nodes9995), context: "aggregate 10000 nodes")
    Self.assertFastMatchesLegacy(validHeader + Data(nodes9996), context: "aggregate 10001 nodes")

    // Map with 128 vs 129 entries
    let map128Entries = (0 ..< 128).map { (String(format: "k%03d", $0), TestDAGCBOR.unsigned(0)) }
    let map129Entries = (0 ..< 129).map { (String(format: "k%03d", $0), TestDAGCBOR.unsigned(0)) }
    Self.assertFastMatchesLegacy(validHeader + TestDAGCBOR.map(map128Entries).encoded, context: "map 128")
    Self.assertFastMatchesLegacy(validHeader + TestDAGCBOR.map(map129Entries).encoded, context: "map 129")

    // NFC / NFD key collisions at top level, header, and nested map
    let nfc = "\u{E9}"
    let nfd = "e\u{301}"
    Self.assertFastMatchesLegacy(
      TestDAGCBOR.frame(
        header: .map([("op", .unsigned(1)), ("t", .text("#identity"))]),
        payload: .rawOrder([(nfc, .unsigned(1)), (nfd, .unsigned(2))])
      ),
      context: "NFC/NFD body"
    )
    Self.assertFastMatchesLegacy(
      TestDAGCBOR.frame(
        header: .rawOrder([("t", .text("#identity")), ("op", .unsigned(1)), (nfc, .unsigned(1)), (nfd, .unsigned(2))]),
        payload: .map([])
      ),
      context: "NFC/NFD header"
    )
    Self.assertFastMatchesLegacy(
      Self.identityFrame(extraBody: [("nested", .rawOrder([(nfc, .unsigned(1)), (nfd, .unsigned(2))]))]),
      context: "NFC/NFD nested"
    )
    // Non-ASCII distinct keys without collision
    Self.assertFastMatchesLegacy(
      Self.identityFrame(extraBody: [("é", .unsigned(1)), ("ü", .unsigned(2))]),
      context: "non-ASCII non-colliding"
    )

    // Reordered keys in header and body
    Self.assertFastMatchesLegacy(
      TestDAGCBOR.frame(
        header: .rawOrder([("op", .unsigned(1)), ("t", .text("#identity"))]),
        payload: .map([])
      ),
      context: "unordered header keys"
    )
    Self.assertFastMatchesLegacy(
      TestDAGCBOR.frame(
        header: .map([("op", .unsigned(1)), ("t", .text("#identity"))]),
        payload: .rawOrder([("seq", .unsigned(1)), ("did", .text(Self.did))])
      ),
      context: "unordered body keys (same len not sorted)"
    )

    // Floats: finite, NaN, +Inf, -Inf, float16, float32
    Self.assertFastMatchesLegacy(Self.identityFrame(extraBody: [("f", .float64(.nan))]), context: "NaN")
    Self.assertFastMatchesLegacy(Self.identityFrame(extraBody: [("f", .float64(.infinity))]), context: "+Inf")
    Self.assertFastMatchesLegacy(Self.identityFrame(extraBody: [("f", .float64(-.infinity))]), context: "-Inf")
    Self.assertFastMatchesLegacy(Self.identityFrame(extraBody: [("f", .raw(Data([0xF9, 0x3C, 0x00])))]), context: "float16")
    Self.assertFastMatchesLegacy(Self.identityFrame(extraBody: [("f", .raw(Data([0xFA, 0x3F, 0x80, 0x00, 0x00])))]), context: "float32")
    Self.assertFastMatchesLegacy(Self.identityFrame(extraBody: [("f", .raw(Data([0xFF])))]), context: "break stop code")

    // Invalid UTF-8 sequences in text values & keys
    let invalidUTF8Payloads: [[UInt8]] = [
      [0x61, 0x80], // stray continuation
      [0x62, 0xC0, 0xAF], // overlong 2-byte
      [0x63, 0xE0, 0x80, 0xAF], // overlong 3-byte
      [0x63, 0xED, 0xA0, 0x80], // surrogate U+D800
      [0x64, 0xF0, 0x80, 0x80, 0xAF], // overlong 4-byte
      [0x64, 0xF4, 0x90, 0x80, 0x80], // > U+10FFFF
      [0x62, 0xE2, 0x82], // truncated 3-byte
    ]
    for (idx, badText) in invalidUTF8Payloads.enumerated() {
      Self.assertFastMatchesLegacy(Self.identityFrame(extraBody: [("bad", .raw(Data(badText)))]), context: "bad utf8 value \(idx)")
      let badMapBody = Data([0xA1]) + Data(badText) + Data([0x00])
      Self.assertFastMatchesLegacy(validHeader + badMapBody, context: "bad utf8 key \(idx)")
    }

    // Non-canonical integer encodings (24/25/26/27 for small numbers)
    for rawInt in [
      [UInt8(0x18), 0x01],
      [UInt8(0x19), 0x00, 0xFF],
      [UInt8(0x1A), 0x00, 0x00, 0xFF, 0xFF],
      [UInt8(0x1B), 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF],
      [UInt8(0x3B), 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01], // < Int64.min
    ] {
      Self.assertFastMatchesLegacy(Self.identityFrame(extraBody: [("x", .raw(Data(rawInt)))]), context: "non-canonical int \(rawInt)")
    }

    // Tag 42 edge cases
    let badTag42Cases: [(String, TestDAGCBOR)] = [
      ("tag 0", .tag(0, .text("2026-08-08T12:00:00Z"))),
      ("tag 42 text", .tag(42, .text("abc"))),
      ("tag 42 short bstr", .tag(42, .bytes(Data([0x00, 0x01, 0x02])))),
      ("tag 42 bad prefix 0x01", .tag(42, .bytes(Data([0x01]) + Self.dagCBORCID.bytes))),
      ("tag 42 bad cid version", .tag(42, .bytes(Data([0x00, 0x02]) + Self.dagCBORCID.bytes.dropFirst()))),
      ("tag 42 bad cid codec", .tag(42, .bytes(Data([0x00, 0x01, 0x99]) + Self.dagCBORCID.bytes.dropFirst(2)))),
    ]
    for (label, val) in badTag42Cases {
      Self.assertFastMatchesLegacy(Self.identityFrame(extraBody: [("link", val)]), context: label)
    }
  }

  @Test("mutation fuzz: prefix truncation and single-byte bit flips across all frame kinds")
  func mutationFuzzParity() {
    let seeds: [(String, Data)] = [
      ("identity", Self.identityFrame(extraBody: [("z", .float64(3.25))])),
      ("account", Self.accountFrame(active: false, status: .text("takendown"))),
      ("sync", Self.syncFrame(blocks: Data([0xAA, 0xBB, 0xCC, 0xDD]))),
      ("commit", Self.commitFrame(
        ops: [Self.commitOp(action: "create"), Self.commitOp(action: "update", prev: .link(Self.dagCBORCID.bytes))],
        blocks: Data([0x10, 0x20, 0x30]),
        since: .text(Self.rev0),
        prevData: .link(Self.dagCBORCID.bytes)
      )),
      ("info", TestDAGCBOR.messageFrame(type: "#info", payload: [("name", .text("OutdatedCursor")), ("message", .text("m"))])),
      ("error", TestDAGCBOR.errorFrame(error: "FutureCursor", message: "Cursor in the future.")),
    ]

    for (name, frame) in seeds {
      // Truncate at every prefix 0 ..< frame.count
      for len in 0 ..< frame.count {
        Self.assertFastMatchesLegacy(Data(frame.prefix(len)), context: "\(name) truncate(\(len))")
      }
      // Trailing bytes
      Self.assertFastMatchesLegacy(frame + Data([0x00]), context: "\(name) trailing 0x00")
      Self.assertFastMatchesLegacy(frame + Data([0xF6]), context: "\(name) trailing 0xF6")

      // Single-byte mutations across the whole frame
      let bytes = Array(frame)
      for idx in bytes.indices {
        for mask in [UInt8(0x01), 0x20, 0x80, 0xFF] {
          var mutated = bytes
          mutated[idx] ^= mask
          Self.assertFastMatchesLegacy(Data(mutated), context: "\(name) flip(\(idx), 0x\(String(mask, radix: 16)))")
        }
      }
    }
  }

  @Test("timing sanity check over 300 mixed frames")
  func timingSanityCheck() throws {
    let sampleFrames: [Data] = [
      Self.identityFrame(),
      Self.accountFrame(active: true, status: nil),
      Self.syncFrame(blocks: Data(repeating: 0x42, count: 512)),
      Self.commitFrame(
        ops: [
          Self.commitOp(action: "create"),
          Self.commitOp(action: "update", prev: .link(Self.dagCBORCID.bytes)),
        ],
        blocks: Data(repeating: 0x11, count: 1024),
        since: .text(Self.rev0),
        prevData: .link(Self.dagCBORCID.bytes)
      ),
      TestDAGCBOR.messageFrame(type: "#info", payload: [("name", .text("OutdatedCursor"))]),
      TestDAGCBOR.errorFrame(error: "FutureCursor", message: "Cursor in the future."),
    ]

    var batch: [Data] = []
    batch.reserveCapacity(300)
    for i in 0 ..< 300 {
      batch.append(sampleFrames[i % sampleFrames.count])
    }

    let clock = ContinuousClock()
    let legacyDuration = try clock.measure {
      for frame in batch {
        _ = try RelayFrameDecoder._decodeFrameLegacy(frame.bytes, mode: .lenient)
      }
    }
    let fastDuration = try clock.measure {
      for frame in batch {
        _ = try RelayFrameDecoder._decodeFrameFast(frame.bytes, mode: .lenient)
      }
    }

    let legacySecs = Double(legacyDuration.components.seconds) + Double(legacyDuration.components.attoseconds) / 1e18
    let fastSecs = Double(fastDuration.components.seconds) + Double(fastDuration.components.attoseconds) / 1e18
    let legacyFPS = 300.0 / max(legacySecs, 1e-9)
    let fastFPS = 300.0 / max(fastSecs, 1e-9)
    print("RelayFrameDecoder timing (300 mixed frames): legacy=\(Int(legacyFPS)) frames/s, fast=\(Int(fastFPS)) frames/s")
    #expect(fastFPS > 0 && legacyFPS > 0)
  }
}
