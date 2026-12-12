import Foundation
import PetrelRepo

/// Hard event invariants for complete firehose frames. These match the AT
/// Protocol sync subscription limits with stricter per-operation checks layered
/// on top.
public enum FirehoseFrameLimits {
  /// Draft limits are binary: frames <= 5 MiB, `#commit` `blocks` <= 2 MiB, any
  /// single record block <= 1 MiB.
  public static let maximumFrameBytes = 5_242_880
  public static let maximumCommitBlocksBytes = 2_097_152
  public static let maximumCommitRecordBlockBytes = 1_048_576
  public static let maximumSyncBlocksBytes = 10_000
  public static let maximumOps = 200
  public static let maximumDepth = 64
  public static let maximumAggregateNodes = 10_000
  /// Repository limits for verifying one `#commit` diff CAR: the standard
  /// preset with the per-block ceiling set to the firehose record-block limit.
  static let commitVerificationLimits: PublicRepositoryLimits = {
    let standard = PublicRepositoryLimits.standard
    return try! PublicRepositoryLimits(
      maximumRecordBlockBytes: maximumCommitRecordBlockBytes,
      maximumCARBytes: standard.maximumCARBytes,
      maximumCARBlocks: standard.maximumCARBlocks,
      maximumMSTNodes: standard.maximumMSTNodes,
      maximumMSTEntriesPerNode: standard.maximumMSTEntriesPerNode,
      maximumCBORNestingDepth: standard.maximumCBORNestingDepth,
      maximumRepositoryRecords: standard.maximumRepositoryRecords,
      maximumWrites: standard.maximumWrites,
      maximumRelevantBlockBytes: standard.maximumRelevantBlockBytes
    )
  }()

  public static let maximumSequence: Int64 = 9_007_199_254_740_991

  /// `1 <= seq <= maximumSequence`. The exhausted sentinel
  /// (`maximumSequence + 1`) is only valid in `firehose_meta.next_seq`, never
  /// on an event.
  public static func validateSequence(_ seq: Int64) throws {
    guard seq >= 1, seq <= maximumSequence else {
      throw FirehoseFrameEncoderError.sequenceOutOfRange
    }
  }
}

public enum FirehoseFrameEncoderError: Error, Equatable, Sendable {
  case sequenceOutOfRange
  case tooManyOperations(Int)
  case blocksTooLarge(actual: Int, maximum: Int)
  case frameTooLarge(Int)
  case invalidCID(String)
  case invalidOperation(index: Int, reason: String)
  case invalidAccountStatus
}
