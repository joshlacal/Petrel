import Foundation

public enum ReplayCheckResult: Sendable, Equatable {
  case fresh
  case replayed
  case saturated
}

/// Tracks seen DPoP proof `(jkt, jti)` tuples for the proof-acceptance window
/// with partitioned budgets so ephemeral-key bursts cannot exhaust replay
/// capacity reserved for established devices.
public actor ReplayStore {
  private struct ReplayKey: Hashable, Sendable {
    let jkt: String
    let jti: String
  }

  private struct EntryMeta {
    let expiry: Date
    let countedAsEphemeral: Bool
  }

  private struct ExpiryEntry {
    let key: ReplayKey
    let expiry: Date
  }

  private var seen: [ReplayKey: EntryMeta] = [:]
  private var perJktCount: [String: Int] = [:]
  private var ephemeralCount = 0
  private var expiryQueue: [ExpiryEntry] = []
  private var queueHead = 0
  public nonisolated let ttl: TimeInterval
  private let capacity: Int
  private let perJktCapacity: Int
  private let ephemeralCapacity: Int

  public init(
    ttl: TimeInterval,
    capacity: Int = 50_000,
    perJktCapacity: Int? = nil,
    ephemeralCapacity: Int? = nil
  ) {
    self.ttl = ttl
    self.capacity = capacity
    self.perJktCapacity = min(capacity, max(1, perJktCapacity ?? capacity))
    self.ephemeralCapacity = min(capacity, max(1, ephemeralCapacity ?? capacity))
  }

  private func removeSeenEntry(for key: ReplayKey, meta: EntryMeta) {
    seen.removeValue(forKey: key)
    if let count = perJktCount[key.jkt] {
      if count <= 1 {
        perJktCount.removeValue(forKey: key.jkt)
      } else {
        perJktCount[key.jkt] = count - 1
      }
    }
    if meta.countedAsEphemeral {
      ephemeralCount = max(0, ephemeralCount - 1)
    }
  }

  private func pruneExpired(now: Date) {
    while queueHead < expiryQueue.count {
      let entry = expiryQueue[queueHead]
      if entry.expiry <= now {
        if let meta = seen[entry.key], meta.expiry == entry.expiry {
          removeSeenEntry(for: entry.key, meta: meta)
        }
        queueHead += 1
      } else {
        break
      }
    }
    if queueHead > 1024 && queueHead > expiryQueue.count / 2 {
      expiryQueue.removeFirst(queueHead)
      queueHead = 0
    }
  }

  /// Checks whether `(jkt, jti)` is fresh, replayed, or rejected by replay
  /// capacity budgets. Unestablished (ephemeral) keys are bounded by
  /// `ephemeralCapacity`, leaving `capacity - ephemeralCapacity` exclusively
  /// available to established devices.
  public func checkAndInsert(
    jkt: String,
    jti: String,
    isEstablished: Bool = false,
    now: Date = Date()
  ) -> ReplayCheckResult {
    pruneExpired(now: now)

    let key = ReplayKey(jkt: jkt, jti: jti)
    if let meta = seen[key] {
      if meta.expiry > now {
        return .replayed
      } else {
        removeSeenEntry(for: key, meta: meta)
      }
    }

    if (perJktCount[jkt] ?? 0) >= perJktCapacity {
      return .saturated
    }

    let countedAsEphemeral = !isEstablished
    if countedAsEphemeral && ephemeralCount >= ephemeralCapacity {
      return .saturated
    }

    if seen.count >= capacity {
      // Replay saturation fails closed rather than evicting unexpired protection.
      return .saturated
    }

    let expiry = now.addingTimeInterval(ttl)
    seen[key] = EntryMeta(expiry: expiry, countedAsEphemeral: countedAsEphemeral)
    perJktCount[jkt, default: 0] += 1
    if countedAsEphemeral {
      ephemeralCount += 1
    }
    expiryQueue.append(ExpiryEntry(key: key, expiry: expiry))
    return .fresh
  }

  /// Legacy single-key convenience overload (scopes under an empty `jkt`).
  public func checkAndInsert(_ jti: String, now: Date = Date()) -> ReplayCheckResult {
    checkAndInsert(jkt: "", jti: jti, isEstablished: true, now: now)
  }

  /// Exposed for tests only — the number of `(jkt, jti)` entries currently tracked.
  var seenCountForTesting: Int {
    seen.count
  }

  /// Exposed for tests only — live entries charged against the ephemeral budget.
  var ephemeralCountForTesting: Int {
    ephemeralCount
  }

  /// Exposed for tests only — live entries currently tracked for a single `jkt`.
  func countForJKTForTesting(_ jkt: String) -> Int {
    perJktCount[jkt] ?? 0
  }
}
