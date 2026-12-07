import Foundation
import Petrel

/// Encodes complete firehose frames: canonical DAG-CBOR header object
/// concatenated with canonical DAG-CBOR body object. Petrel's DAG-CBOR
/// encoder performs canonical map-key ordering itself, so the source entry
/// order is not a wire contract.
public enum FirehoseFrameEncoder {
  public static func commitFrame(
    seq: Int64,
    material: PublicFirehoseCommitMaterial,
    diffCAR: Data
  ) throws -> Data {
    try FirehoseFrameLimits.validateSequence(seq)
    guard diffCAR.count <= FirehoseFrameLimits.maximumCommitBlocksBytes else {
      throw FirehoseFrameEncoderError.blocksTooLarge(
        actual: diffCAR.count,
        maximum: FirehoseFrameLimits.maximumCommitBlocksBytes
      )
    }
    let ops = try encodeOps(material.ops)

    var sinceValue: Any = NSNull()
    if let since = material.since {
      sinceValue = since
    }

    var entries: [(key: String, value: Any)] = [
      ("seq", seq),
      ("rebase", false),
      ("tooBig", false),
      ("repo", material.did),
      ("commit", try link(material.commitCID)),
      ("rev", material.rev),
      ("since", sinceValue),
      ("blocks", diffCAR),
      ("ops", ops),
      ("blobs", [Any]()),
      ("time", material.time),
    ]
    if let prevDataCID = material.prevDataCID {
      entries.append(("prevData", try link(prevDataCID)))
    }
    return try frame(
      headerBytes: Self.commitHeaderBytes,
      body: OrderedCBORMap(entries: entries)
    )
  }

  public static func syncFrame(
    seq: Int64,
    material: PublicFirehoseSyncMaterial,
    commitCAR: Data
  ) throws -> Data {
    try FirehoseFrameLimits.validateSequence(seq)
    guard commitCAR.count <= FirehoseFrameLimits.maximumSyncBlocksBytes else {
      throw FirehoseFrameEncoderError.blocksTooLarge(
        actual: commitCAR.count,
        maximum: FirehoseFrameLimits.maximumSyncBlocksBytes
      )
    }
    return try frame(
      headerBytes: Self.syncHeaderBytes,
      body: OrderedCBORMap(entries: [
        ("seq", seq),
        ("did", material.did),
        ("blocks", commitCAR),
        ("rev", material.rev),
        ("time", material.time),
      ])
    )
  }

  public static func identityFrame(
    seq: Int64,
    material: PublicFirehoseIdentityMaterial
  ) throws -> Data {
    try FirehoseFrameLimits.validateSequence(seq)
    var entries: [(key: String, value: Any)] = [
      ("seq", seq),
      ("did", material.did),
      ("time", material.time),
    ]
    if let handle = material.handle {
      entries.append(("handle", handle))
    }
    return try frame(
      headerBytes: Self.identityHeaderBytes,
      body: OrderedCBORMap(entries: entries)
    )
  }

  public static func accountFrame(
    seq: Int64,
    material: PublicFirehoseAccountMaterial
  ) throws -> Data {
    try FirehoseFrameLimits.validateSequence(seq)
    guard material.active == (material.status == nil) else {
      throw FirehoseFrameEncoderError.invalidAccountStatus
    }
    var entries: [(key: String, value: Any)] = [
      ("seq", seq),
      ("did", material.did),
      ("time", material.time),
      ("active", material.active),
    ]
    if let status = material.status {
      entries.append(("status", status.rawValue))
    }
    return try frame(
      headerBytes: Self.accountHeaderBytes,
      body: OrderedCBORMap(entries: entries)
    )
  }

  public static func infoFrame(name: String, message: String?) throws -> Data {
    var entries: [(key: String, value: Any)] = [("name", name)]
    if let message {
      entries.append(("message", message))
    }
    return try frame(
      headerBytes: Self.infoHeaderBytes,
      body: OrderedCBORMap(entries: entries)
    )
  }

  public static func errorFrame(error: String, message: String?) throws -> Data {
    var entries: [(key: String, value: Any)] = [("error", error)]
    if let message {
      entries.append(("message", message))
    }
    return try frame(
      headerBytes: Self.errorHeaderBytes,
      body: OrderedCBORMap(entries: entries)
    )
  }

  private static func encodeOps(_ ops: [PublicFirehoseRepoOp]) throws -> [Any] {
    guard ops.count <= FirehoseFrameLimits.maximumOps else {
      throw FirehoseFrameEncoderError.tooManyOperations(ops.count)
    }
    var result: [Any] = []
    for (index, op) in ops.enumerated() {
      switch op.action {
      case .create:
        guard op.cid != nil, op.prev == nil else {
          throw FirehoseFrameEncoderError.invalidOperation(
            index: index,
            reason: "create requires cid and no prev"
          )
        }
      case .update:
        guard op.cid != nil, op.prev != nil else {
          throw FirehoseFrameEncoderError.invalidOperation(
            index: index,
            reason: "update requires cid and prev"
          )
        }
      case .delete:
        guard op.cid == nil, op.prev != nil else {
          throw FirehoseFrameEncoderError.invalidOperation(
            index: index,
            reason: "delete requires no cid and a prev"
          )
        }
      }

      let cidValue: Any
      if let cid = op.cid {
        cidValue = try link(cid)
      } else {
        cidValue = NSNull()
      }

      var entries: [(key: String, value: Any)] = [
        ("cid", cidValue),
        ("path", op.path),
        ("action", op.action.rawValue),
      ]
      if let prev = op.prev {
        entries.append(("prev", try link(prev)))
      }
      result.append(OrderedCBORMap(entries: entries))
    }
    return result
  }

  private static func link(_ string: String) throws -> ATProtoLink {
    do {
      return ATProtoLink(cid: try CID.parse(string))
    } catch {
      throw FirehoseFrameEncoderError.invalidCID(string)
    }
  }

  // Pre-encoded canonical DAG-CBOR headers (length-sorted keys: "t" before "op").
  // {"t": "#commit", "op": 1}
  private static let commitHeaderBytes: [UInt8] = [
    0xa2, 0x61, 0x74, 0x67, 0x23, 0x63, 0x6f, 0x6d, 0x6d, 0x69, 0x74, 0x62, 0x6f, 0x70, 0x01,
  ]
  // {"t": "#sync", "op": 1}
  private static let syncHeaderBytes: [UInt8] = [
    0xa2, 0x61, 0x74, 0x65, 0x23, 0x73, 0x79, 0x6e, 0x63, 0x62, 0x6f, 0x70, 0x01,
  ]
  // {"t": "#identity", "op": 1}
  private static let identityHeaderBytes: [UInt8] = [
    0xa2, 0x61, 0x74, 0x69, 0x23, 0x69, 0x64, 0x65, 0x6e, 0x74, 0x69, 0x74, 0x79, 0x62, 0x6f, 0x70, 0x01,
  ]
  // {"t": "#account", "op": 1}
  private static let accountHeaderBytes: [UInt8] = [
    0xa2, 0x61, 0x74, 0x68, 0x23, 0x61, 0x63, 0x63, 0x6f, 0x75, 0x6e, 0x74, 0x62, 0x6f, 0x70, 0x01,
  ]
  // {"t": "#info", "op": 1}
  private static let infoHeaderBytes: [UInt8] = [
    0xa2, 0x61, 0x74, 0x65, 0x23, 0x69, 0x6e, 0x66, 0x6f, 0x62, 0x6f, 0x70, 0x01,
  ]
  // {"op": -1}
  private static let errorHeaderBytes: [UInt8] = [
    0xa1, 0x62, 0x6f, 0x70, 0x20,
  ]

  private static func frame(headerBytes: borrowing [UInt8], body: OrderedCBORMap) throws -> Data {
    let bodyBytes = try DAGCBOR.encodeValue(body)
    let totalCount = headerBytes.count + bodyBytes.count
    guard totalCount <= FirehoseFrameLimits.maximumFrameBytes else {
      throw FirehoseFrameEncoderError.frameTooLarge(totalCount)
    }
    var out = Data(capacity: totalCount)
    out.append(contentsOf: headerBytes)
    out.append(bodyBytes)
    return out
  }
}
