import Foundation

public struct DeviceRecord: Sendable, Equatable {
  public var firstSeen: Date
  public var lastSeen: Date
  public var requestCount: Int
}

/// Per-device (`jkt`) usage tracking and refusal policy — the backend's
/// veto power from the proposal. Implementations may persist; the protocol
/// is the seam for a future SQLite-backed store.
public protocol DeviceStore: Sendable {
  func record(jkt: String, now: Date) async
  func isDenied(jkt: String) async -> Bool
  func isEstablished(jkt: String) async -> Bool
  func snapshot() async -> [String: DeviceRecord]
}

extension DeviceStore {
  public func isEstablished(jkt _: String) async -> Bool {
    false
  }
}

public actor InMemoryDeviceStore: DeviceStore {
  private final class Node {
    let jkt: String
    var record: DeviceRecord
    var prev: Node?
    var next: Node?

    init(jkt: String, record: DeviceRecord) {
      self.jkt = jkt
      self.record = record
    }
  }

  private struct LRUList {
    var nodes: [String: Node] = [:]
    var head: Node?
    var tail: Node?

    var count: Int { nodes.count }

    mutating func remove(_ node: Node) {
      if let prev = node.prev {
        prev.next = node.next
      } else {
        head = node.next
      }
      if let next = node.next {
        next.prev = node.prev
      } else {
        tail = node.prev
      }
      node.prev = nil
      node.next = nil
      nodes.removeValue(forKey: node.jkt)
    }

    mutating func append(_ node: Node) {
      node.prev = tail
      node.next = nil
      if let tail {
        tail.next = node
      } else {
        head = node
      }
      tail = node
      nodes[node.jkt] = node
    }

    mutating func moveToTail(_ node: Node) {
      guard tail !== node else { return }
      if let prev = node.prev {
        prev.next = node.next
      } else {
        head = node.next
      }
      if let next = node.next {
        next.prev = node.prev
      }
      node.prev = tail
      node.next = nil
      tail?.next = node
      tail = node
    }

    @discardableResult
    mutating func evictOldest() -> Node? {
      guard let oldest = head else { return nil }
      remove(oldest)
      return oldest
    }
  }

  /// Returning/active devices (seen at least twice). Never evicted by one-shot
  /// ephemeral keys entering the probation pool, but promotions from probation
  /// evict the least-recently-used established entry once `establishedCapacity`
  /// is reached.
  private var established = LRUList()
  /// Newly seen one-shot keys (`requestCount == 1`). Promoted to `established`
  /// on their second recorded request.
  private var probation = LRUList()
  private let capacity: Int
  private let establishedCapacity: Int
  private let probationCapacity: Int
  private let deniedJKTs: Set<String>

  public init(
    deniedJKTs: [String],
    capacity: Int = 10_000,
    probationCapacity: Int? = nil
  ) {
    self.deniedJKTs = Set(deniedJKTs)
    let clampedCapacity = max(0, capacity)
    self.capacity = clampedCapacity
    self.probationCapacity = clampedCapacity == 0
      ? 0
      : min(clampedCapacity, max(1, probationCapacity ?? clampedCapacity))
    // Always reserve a small probation share whenever capacity >= 2 so new
    // devices can still be admitted and promoted even when `established` is
    // full.
    let reservedProbation = clampedCapacity >= 2
      ? min(clampedCapacity - 1, min(self.probationCapacity, max(1, clampedCapacity / 10)))
      : 0
    self.establishedCapacity = clampedCapacity - reservedProbation
  }

  public func record(jkt: String, now: Date) {
    // 1. Already an established device: update in place and refresh LRU.
    if let node = established.nodes[jkt] {
      node.record.lastSeen = now
      node.record.requestCount += 1
      established.moveToTail(node)
      return
    }

    // 2. Returning device from probation: promote to established, evicting the
    //    established entry that has been idle longest if at establishedCapacity.
    if let node = probation.nodes[jkt] {
      probation.remove(node)
      node.record.lastSeen = now
      node.record.requestCount += 1
      while established.count >= establishedCapacity {
        guard established.evictOldest() != nil else { break }
      }
      if establishedCapacity > 0 {
        established.append(node)
      }
      return
    }

    // 3. Brand-new one-shot key: admit only to the bounded probation pool.
    // Never evict an established device to make room for a one-shot key.
    let availableForProbation = min(probationCapacity, max(0, capacity - established.count))
    guard availableForProbation > 0 else {
      return
    }
    while probation.count >= availableForProbation {
      probation.evictOldest()
    }
    let record = DeviceRecord(firstSeen: now, lastSeen: now, requestCount: 1)
    probation.append(Node(jkt: jkt, record: record))
  }

  public func isDenied(jkt: String) -> Bool {
    deniedJKTs.contains(jkt)
  }

  public func isEstablished(jkt: String) async -> Bool {
    established.nodes[jkt] != nil
  }

  public func snapshot() -> [String: DeviceRecord] {
    var result: [String: DeviceRecord] = [:]
    result.reserveCapacity(established.count + probation.count)
    for (jkt, node) in probation.nodes {
      result[jkt] = node.record
    }
    for (jkt, node) in established.nodes {
      result[jkt] = node.record
    }
    return result
  }

  /// Exposed for tests only — maximum number of promoted established devices.
  var establishedCapacityForTesting: Int { establishedCapacity }

  /// Exposed for tests only — number of promoted established devices.
  var establishedCountForTesting: Int { established.count }

  /// Exposed for tests only — number of keys currently in probation.
  var probationCountForTesting: Int { probation.count }
}
