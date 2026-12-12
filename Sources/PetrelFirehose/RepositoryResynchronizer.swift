import Foundation
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif
import Petrel
import PetrelRepo

/// Opt-in, per-DID firehose repository synchronizer implementing
/// `draft-holmgren-at-repository-04` §8.6.
public actor RepositoryResynchronizer {
  private struct InFlightResync {
    var bufferedCommits: [RelayCommitEvent] = []
    var minSyncRev: String?
  }

  public let upstream: URL?
  private let fetcher: any RepositoryResyncFetcher
  private let keyResolver: any RepositorySigningKeyResolver
  private let limits: PublicRepositoryLimits
  private let readPolicy: RepositoryReadPolicy
  private let maximumClockSkew: TimeInterval
  private let now: @Sendable () -> Date
  private let maxBufferedCommits: Int
  private let maxResyncRounds: Int

  private var tracked: [String: TrackedRepository] = [:]
  private var inFlight: [String: InFlightResync] = [:]

  public init(
    upstream: URL? = nil,
    fetcher: any RepositoryResyncFetcher = HTTPRepositoryResyncFetcher(),
    keyResolver: any RepositorySigningKeyResolver,
    limits: PublicRepositoryLimits = .standard,
    readPolicy: RepositoryReadPolicy = .dataModel,
    maximumClockSkew: TimeInterval = 300,
    now: @escaping @Sendable () -> Date = { Date() },
    maxBufferedCommits: Int = 1024,
    maxResyncRounds: Int = 2
  ) {
    self.upstream = upstream
    self.fetcher = fetcher
    self.keyResolver = keyResolver
    self.limits = limits
    self.readPolicy = readPolicy
    self.maximumClockSkew = maximumClockSkew
    self.now = now
    self.maxBufferedCommits = max(1, maxBufferedCommits)
    self.maxResyncRounds = max(1, maxResyncRounds)
  }

  /// Pre-seeds locally tracked repository state (for example restored from durable storage).
  public func seed(_ repository: TrackedRepository) {
    tracked[repository.did] = repository
  }

  /// Returns the currently tracked state for `did`, if any.
  public func repository(for did: String) -> TrackedRepository? {
    tracked[did]
  }

  /// Processes a ``RelayEvent``. Non-repository events (`#identity`, `#account`, `#info`, `#error`)
  /// return `nil`.
  public func handle(
    event: RelayEvent,
    fallbackUpstream: URL? = nil
  ) async throws -> RepositoryResyncOutcome? {
    let effectiveUpstream = upstream ?? fallbackUpstream
    switch event {
    case let .commit(commit):
      return try await handleCommit(commit, effectiveUpstream: effectiveUpstream)
    case let .sync(sync):
      return try await handleSync(sync, effectiveUpstream: effectiveUpstream)
    case .identity, .account, .info, .error:
      return nil
    }
  }

  /// Processes a `#commit` event per draft §8.5 and §8.6.
  public func handle(commit event: RelayCommitEvent) async throws -> RepositoryResyncOutcome {
    try await handleCommit(event, effectiveUpstream: upstream)
  }

  /// Processes a `#sync` event per draft §8.4.3 and §8.6.
  public func handle(sync event: RelaySyncEvent) async throws -> RepositoryResyncOutcome {
    try await handleSync(event, effectiveUpstream: upstream)
  }

  private func bufferIfInFlight(_ event: RelayCommitEvent) throws -> Bool {
    guard var existing = inFlight[event.repo] else { return false }
    guard existing.bufferedCommits.count < maxBufferedCommits else {
      throw RepositoryResyncError.bufferOverflow(did: event.repo, limit: maxBufferedCommits)
    }
    existing.bufferedCommits.append(event)
    inFlight[event.repo] = existing
    return true
  }

  private func verifyCommit(_ event: RelayCommitEvent) async throws -> VerifiedRepositoryCommitDiff {
    do {
      return try await event.verify(
        keyResolver: keyResolver,
        limits: limits,
        policy: readPolicy,
        now: now(),
        maximumClockSkew: maximumClockSkew
      )
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw RepositoryResyncError.verificationFailed(String(describing: error))
    }
  }

  private func handleCommit(
    _ event: RelayCommitEvent,
    effectiveUpstream: URL?
  ) async throws -> RepositoryResyncOutcome {
    if try bufferIfInFlight(event) {
      return .buffered
    }

    // Verify cryptographic signature and diff inversion BEFORE triggering any network fetch
    // (§8.5 steps 1-4 before step 6).
    let verified = try await verifyCommit(event)

    // Re-check after await in case another concurrent task started a resync.
    if try bufferIfInFlight(event) {
      return .buffered
    }

    let eventTID = try Self.parseTID(event.rev, label: "commit rev")
    if let direct = try tryApplyDirectly(event: event, verified: verified, eventTID: eventTID) {
      return direct
    }

    // Desynchronized -> begin §8.6 resync, queuing this commit so a slightly behind cached
    // upstream snapshot can still replay it cleanly.
    inFlight[event.repo] = InFlightResync(bufferedCommits: [event], minSyncRev: nil)
    return try await runResync(did: event.repo, effectiveUpstream: effectiveUpstream)
  }

  private func tryApplyDirectly(
    event: RelayCommitEvent,
    verified: VerifiedRepositoryCommitDiff,
    eventTID: PublicRepositoryTID
  ) throws -> RepositoryResyncOutcome? {
    if let current = tracked[event.repo] {
      let trackedTID = try Self.parseTID(current.rev, label: "tracked rev")
      if eventTID <= trackedTID {
        return .ignored
      }
      guard event.prevDataCID == current.dataCID else { return nil }
      var records = current.records
      Self.apply(verified.operations, to: &records)
      let updated = TrackedRepository(
        did: event.repo,
        rev: verified.commit.descriptor.revision.value,
        commitCID: verified.commit.commitCID,
        dataCID: verified.commit.descriptor.dataCID,
        records: records
      )
      tracked[event.repo] = updated
      return .applied(updated)
    }

    guard event.prevDataCID == (try Self.emptyMSTCID()) else { return nil }
    var records: [String: CID] = [:]
    Self.apply(verified.operations, to: &records)
    let created = TrackedRepository(
      did: event.repo,
      rev: verified.commit.descriptor.revision.value,
      commitCID: verified.commit.commitCID,
      dataCID: verified.commit.descriptor.dataCID,
      records: records
    )
    tracked[event.repo] = created
    return .applied(created)
  }

  private func handleSync(
    _ event: RelaySyncEvent,
    effectiveUpstream: URL?
  ) async throws -> RepositoryResyncOutcome {
    // §8.4.3: always verify the signed commit object first.
    let verified: VerifiedPublicRepositorySignedCommit
    do {
      verified = try await event.verify(
        keyResolver: keyResolver,
        limits: limits,
        now: now(),
        maximumClockSkew: maximumClockSkew
      )
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw RepositoryResyncError.verificationFailed(String(describing: error))
    }

    let eventTID = try Self.parseTID(event.rev, label: "sync rev")
    if let current = tracked[event.did] {
      let trackedTID = try Self.parseTID(current.rev, label: "tracked rev")
      // §8.4.3: `#sync` with rev <= tracked rev is a rollback and MUST be ignored.
      if eventTID <= trackedTID {
        return .ignored
      }
      if verified.commitCID == current.commitCID && verified.descriptor.dataCID == current.dataCID {
        return .ignored
      }
    }

    if var existing = inFlight[event.did] {
      let shouldUpdate = existing.minSyncRev.flatMap { try? PublicRepositoryTID($0) }.map { eventTID > $0 } ?? true
      if shouldUpdate {
        existing.minSyncRev = event.rev
        inFlight[event.did] = existing
      }
      return .buffered
    }

    inFlight[event.did] = InFlightResync(bufferedCommits: [], minSyncRev: event.rev)
    return try await runResync(did: event.did, effectiveUpstream: effectiveUpstream)
  }

  private func runResync(
    did: String,
    effectiveUpstream: URL?
  ) async throws -> RepositoryResyncOutcome {
    var completed = false
    defer {
      if !completed {
        inFlight.removeValue(forKey: did)
      }
    }

    var totalReplayed = 0
    for round in 0 ..< maxResyncRounds {
      let trackedTID = try tracked[did].map { try Self.parseTID($0.rev, label: "tracked rev") }
      let carData = try await fetcher.fetchRepository(did: did, upstream: effectiveUpstream)
      let candidate = try await verifyFullRepositoryCAR(did: did, car: carData, trackedTID: trackedTID)

      if let finished = try await drainBufferedCommits(did: did, initialCandidate: candidate, totalReplayed: &totalReplayed) {
        tracked[did] = finished
        inFlight.removeValue(forKey: did)
        completed = true
        return .resynchronized(repository: finished, replayedCommits: totalReplayed)
      }
      if round + 1 >= maxResyncRounds {
        break
      }
    }

    throw RepositoryResyncError.resynchronizationRequired(
      "Repository \(did) did not converge after \(maxResyncRounds) resynchronization round(s)"
    )
  }

  private func drainBufferedCommits(
    did: String,
    initialCandidate: TrackedRepository,
    totalReplayed: inout Int
  ) async throws -> TrackedRepository? {
    var candidate = initialCandidate
    while true {
      guard var currentInFlight = inFlight[did] else {
        throw RepositoryResyncError.resynchronizationRequired("Missing in-flight resync for \(did)")
      }
      if currentInFlight.bufferedCommits.isEmpty {
        let candidateTID = try Self.parseTID(candidate.rev, label: "candidate rev")
        if let minRev = currentInFlight.minSyncRev,
           let minTID = try? PublicRepositoryTID(minRev),
           candidateTID < minTID {
          return nil
        }
        return candidate
      }

      let batch = currentInFlight.bufferedCommits
      currentInFlight.bufferedCommits = []
      inFlight[did] = currentInFlight

      let converged = try await replayBatch(batch, did: did, candidate: &candidate, totalReplayed: &totalReplayed)
      if !converged {
        return nil
      }
    }
  }

  private func replayBatch(
    _ batch: [RelayCommitEvent],
    did: String,
    candidate: inout TrackedRepository,
    totalReplayed: inout Int
  ) async throws -> Bool {
    for (index, buffered) in batch.enumerated() {
      let bufferedTID = try Self.parseTID(buffered.rev, label: "buffered rev")
      let candidateTID = try Self.parseTID(candidate.rev, label: "candidate rev")
      if bufferedTID <= candidateTID {
        continue
      }

      let verified = try await verifyCommit(buffered)
      if buffered.prevDataCID != candidate.dataCID {
        if var state = inFlight[did] {
          state.bufferedCommits.insert(contentsOf: batch[index...], at: 0)
          inFlight[did] = state
        }
        return false
      }

      var records = candidate.records
      Self.apply(verified.operations, to: &records)
      candidate = TrackedRepository(
        did: candidate.did,
        rev: verified.commit.descriptor.revision.value,
        commitCID: verified.commit.commitCID,
        dataCID: verified.commit.descriptor.dataCID,
        records: records
      )
      totalReplayed += 1
    }
    return true
  }

  private func verifyFullRepositoryCAR(
    did expectedDID: String,
    car: Data,
    trackedTID: PublicRepositoryTID?
  ) async throws -> TrackedRepository {
    guard !car.isEmpty, car.count <= limits.maximumCARBytes else {
      throw RepositoryResyncError.verificationFailed("CAR size out of bounds")
    }
    let (rootCID, blocks) = try await parseCARBlocks(car)
    guard let commitBytes = blocks[rootCID] else {
      throw RepositoryResyncError.verificationFailed("CAR missing root commit block")
    }

    let commit = try await verifyRootCommit(bytes: commitBytes, rootCID: rootCID, expectedDID: expectedDID)
    if let trackedTID, commit.descriptor.revision < trackedTID {
      throw RepositoryResyncError.verificationFailed(
        "Fetched rev \(commit.descriptor.revision.value) is older than tracked rev \(trackedTID.value)"
      )
    }

    let records = try await extractVerifiedRecords(dataCID: commit.descriptor.dataCID, blocks: blocks)
    return TrackedRepository(
      did: commit.descriptor.did,
      rev: commit.descriptor.revision.value,
      commitCID: rootCID,
      dataCID: commit.descriptor.dataCID,
      records: records
    )
  }

  private func parseCARBlocks(_ car: Data) async throws -> (CID, [CID: Data]) {
    let sink = ResyncCARCollector()
    do {
      let parsed = try await PublicRepositoryCAR.parseIncrementally(
        from: ResyncCARDataSource(car),
        to: sink,
        limits: limits
      )
      return (parsed.rootCID, await sink.blocks)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw RepositoryResyncError.verificationFailed("Invalid CAR: \(error)")
    }
  }

  private func verifyRootCommit(
    bytes: Data,
    rootCID: CID,
    expectedDID: String
  ) async throws -> VerifiedPublicRepositorySignedCommit {
    do {
      return try await PublicRepositoryCommitCodec.verify(
        signedCommitBytes: bytes,
        expectedCommitCID: rootCID,
        keyResolver: keyResolver,
        expectedDID: expectedDID
      )
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw RepositoryResyncError.verificationFailed("Commit verification failed: \(error)")
    }
  }

  private func extractVerifiedRecords(dataCID: CID, blocks: [CID: Data]) async throws -> [String: CID] {
    let mst: ValidatedPublicRepositoryMST
    do {
      mst = try await RepositoryMSTValidation.validate(
        rootCID: dataCID,
        blocks: ResyncDictionaryBlockSource(storage: blocks),
        limits: limits
      )
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw RepositoryResyncError.verificationFailed("MST validation failed: \(error)")
    }

    var records: [String: CID] = [:]
    records.reserveCapacity(mst.leaves.count)
    for leaf in mst.leaves {
      guard records.updateValue(leaf.recordCID, forKey: leaf.path.mstKey) == nil else {
        throw RepositoryResyncError.verificationFailed("Duplicate MST path \(leaf.path.mstKey)")
      }
    }
    return records
  }

  private static func parseTID(_ value: String, label: String) throws -> PublicRepositoryTID {
    do {
      return try PublicRepositoryTID(value)
    } catch {
      throw RepositoryResyncError.verificationFailed("Invalid \(label): \(value)")
    }
  }

  private static func emptyMSTCID() throws -> CID {
    do {
      return try CID.parse(PublicRepositoryGenesisCodec.canonicalEmptyMSTCID)
    } catch {
      throw RepositoryResyncError.verificationFailed("Failed to parse canonical empty MST CID")
    }
  }

  private static func apply(_ operations: [RepositoryCommitOperation], to records: inout [String: CID]) {
    for operation in operations {
      switch operation {
      case let .create(path, cid), let .update(path, cid, _):
        records[path.mstKey] = cid
      case let .delete(path, _):
        records.removeValue(forKey: path.mstKey)
      }
    }
  }
}

/// Output of ``FirehoseSubscription/events(resynchronizer:)``: the decoded stream event paired
/// with its repository synchronization outcome (`nil` for non-repository events).
public struct ResynchronizedFirehoseEvent: Sendable, Equatable {
  public let event: FirehoseSubscriptionEvent
  public let resync: RepositoryResyncOutcome?

  public init(event: FirehoseSubscriptionEvent, resync: RepositoryResyncOutcome?) {
    self.event = event
    self.resync = resync
  }
}

private actor ResyncCARDataSource: PublicRepositoryCARByteSource {
  private let data: Data
  private var offset = 0

  init(_ data: Data) {
    self.data = data
  }

  func read(maximumBytes: Int) async throws -> Data? {
    guard offset < data.count else { return nil }
    let end = min(data.count, offset + maximumBytes)
    defer { offset = end }
    return Data(data[offset ..< end])
  }
}

private actor ResyncCARCollector: PublicRepositoryCARFrameSink {
  private(set) var blocks: [CID: Data] = [:]
  private var root: CID?

  func receiveHeader(rootCID: CID, receivedByteCount _: Int) async throws {
    guard root == nil || root == rootCID else {
      throw PublicRepositoryCARError.malformedHeader
    }
    root = rootCID
  }

  func receiveBlock(
    _ block: PublicRepositoryBlock,
    receivedByteCount _: Int,
    frameCount _: Int
  ) async throws {
    if let existing = blocks[block.cid], existing != block.bytes {
      throw PublicRepositoryCARError.duplicateBlockConflict
    }
    blocks[block.cid] = block.bytes
  }
}

private struct ResyncDictionaryBlockSource: PublicRepositoryBlockSource {
  let storage: [CID: Data]

  func block(for cid: CID) async throws -> Data? { storage[cid] }
}
