import Foundation
@testable import PetrelCABServerCore
import Testing

@Suite("Replay store")
struct ReplayStoreTests {
  @Test("First use is fresh, second is a replay")
  func replayDetected() async {
    let store = ReplayStore(ttl: 300)
    #expect(await store.checkAndInsert("jti-a", now: Date()) == .fresh)
    #expect(await store.checkAndInsert("jti-a", now: Date()) == .replayed)
    #expect(await store.checkAndInsert("jti-b", now: Date()) == .fresh)
  }

  @Test("Entries expire after the TTL")
  func entriesExpire() async {
    let store = ReplayStore(ttl: 10)
    let start = Date()
    #expect(await store.checkAndInsert("jti-x", now: start) == .fresh)
    // Within TTL: still a replay.
    #expect(await store.checkAndInsert("jti-x", now: start.addingTimeInterval(5)) == .replayed)
    // Past TTL: treated as fresh again
    #expect(await store.checkAndInsert("jti-x", now: start.addingTimeInterval(11)) == .fresh)
  }

  @Test("Pruning never drops an unexpired jti")
  func unexpiredSurvivesPruning() async {
    let store = ReplayStore(ttl: 10_000)
    let start = Date(timeIntervalSince1970: 1_000_000)
    #expect(await store.checkAndInsert("jti-first", now: start) == .fresh)

    for i in 0 ..< 150 {
      _ = await store.checkAndInsert("jti-flood-\(i)", now: start.addingTimeInterval(Double(i) * 0.01))
    }

    #expect(await store.checkAndInsert("jti-first", now: start.addingTimeInterval(2)) == .replayed)
  }

  @Test("Expired entries are pruned in O(1) from the expiry queue")
  func expiredEntriesArePruned() async {
    let store = ReplayStore(ttl: 1)
    let start = Date(timeIntervalSince1970: 2_000_000)

    for i in 0 ..< 99 {
      #expect(await store.checkAndInsert("jti-\(i)", now: start) == .fresh)
    }
    #expect(await store.seenCountForTesting == 99)

    // Next call 2 seconds later prunes expired entries from the queue
    #expect(await store.checkAndInsert("new-item", now: start.addingTimeInterval(2)) == .fresh)
    #expect(await store.seenCountForTesting == 1)
  }

  @Test("Capacity saturation fails closed without evicting live replay records")
  func capacitySaturationFailsClosed() async {
    let store = ReplayStore(ttl: 100, capacity: 5)
    let start = Date(timeIntervalSince1970: 3_000_000)

    for i in 0 ..< 5 {
      #expect(await store.checkAndInsert("jti-\(i)", now: start) == .fresh)
    }
    #expect(await store.seenCountForTesting == 5)

    // 6th entry while all 5 are unexpired must return .saturated
    #expect(await store.checkAndInsert("jti-overflow", now: start.addingTimeInterval(1)) == .saturated)
    #expect(await store.seenCountForTesting == 5)

    // Original entries must still be recognized as replayed (never evicted!)
    #expect(await store.checkAndInsert("jti-0", now: start.addingTimeInterval(2)) == .replayed)
    #expect(await store.checkAndInsert("jti-4", now: start.addingTimeInterval(2)) == .replayed)

    // Once time passes TTL, expired entries prune and new insertions succeed
    #expect(await store.checkAndInsert("jti-after-expiry", now: start.addingTimeInterval(101)) == .fresh)
    #expect(await store.seenCountForTesting == 1)
  }

  @Test("Concurrent insertions maintain bounded cardinality and thread safety")
  func concurrentInsertions() async {
    let store = ReplayStore(ttl: 10, capacity: 50)
    let start = Date()

    await withTaskGroup(of: Void.self) { group in
      for i in 0 ..< 100 {
        group.addTask {
          _ = await store.checkAndInsert("jti-concurrent-\(i)", now: start)
        }
      }
    }

    let count = await store.seenCountForTesting
    #expect(count == 50)
  }

  @Test("Replay keys are scoped to (jkt, jti) so distinct keys do not collide")
  func scopedByJKTAndJTI() async {
    let store = ReplayStore(ttl: 120, capacity: 100, perJktCapacity: 10, ephemeralCapacity: 25)
    let start = Date(timeIntervalSince1970: 4_000_000)

    #expect(await store.checkAndInsert(jkt: "jkt-a", jti: "shared-jti", isEstablished: true, now: start) == .fresh)
    #expect(await store.checkAndInsert(jkt: "jkt-b", jti: "shared-jti", isEstablished: true, now: start) == .fresh)
    #expect(await store.checkAndInsert(jkt: "jkt-a", jti: "shared-jti", isEstablished: true, now: start) == .replayed)
  }

  @Test("Ephemeral-key admission cap isolates established devices from global saturation")
  func ephemeralCapIsolatesEstablishedDevices() async {
    let store = ReplayStore(ttl: 120, capacity: 100, perJktCapacity: 20, ephemeralCapacity: 10)
    let start = Date(timeIntervalSince1970: 5_000_000)

    // Saturate the ephemeral admission cap (10 entries).
    for i in 0 ..< 10 {
      #expect(
        await store.checkAndInsert(jkt: "ephem-\(i)", jti: "jti-\(i)", isEstablished: false, now: start) == .fresh
      )
    }
    #expect(await store.ephemeralCountForTesting == 10)
    // 11th ephemeral key is rejected at the ephemeral cap.
    #expect(
      await store.checkAndInsert(jkt: "ephem-overflow", jti: "jti-overflow", isEstablished: false, now: start)
        == .saturated
    )

    // An established device still succeeds using the reserved capacity!
    for i in 0 ..< 5 {
      #expect(
        await store.checkAndInsert(jkt: "legit-jkt", jti: "legit-\(i)", isEstablished: true, now: start) == .fresh
      )
    }
    #expect(await store.countForJKTForTesting("legit-jkt") == 5)

    // After TTL expires, ephemeral budget recovers cleanly.
    #expect(
      await store.checkAndInsert(
        jkt: "ephem-after", jti: "jti-after", isEstablished: false, now: start.addingTimeInterval(121)
      ) == .fresh
    )
    #expect(await store.ephemeralCountForTesting == 1)
  }

  @Test("Per-jkt cap prevents one device from exhausting another device's replay budget")
  func perJktCapEnforced() async {
    let store = ReplayStore(ttl: 120, capacity: 100, perJktCapacity: 3, ephemeralCapacity: 25)
    let start = Date(timeIntervalSince1970: 6_000_000)

    for i in 0 ..< 3 {
      #expect(await store.checkAndInsert(jkt: "noisy-jkt", jti: "jti-\(i)", isEstablished: true, now: start) == .fresh)
    }
    #expect(await store.checkAndInsert(jkt: "noisy-jkt", jti: "jti-3", isEstablished: true, now: start) == .saturated)
    // Another device is completely unaffected:
    #expect(await store.checkAndInsert(jkt: "other-jkt", jti: "jti-0", isEstablished: true, now: start) == .fresh)
  }

  @Test("Default require_nonce=true tightens CABServer replay retention window to 120s")
  func tightenedReplayWindowWithNonce() throws {
    let (nonceOnConfig, _) = try makeTestConfig { $0.requireNonce = true }
    let nonceOnServer = try CABServer(config: nonceOnConfig)
    #expect(nonceOnServer.replayStore.ttl == 120)

    let (nonceOffConfig, _) = try makeTestConfig { $0.requireNonce = false }
    let nonceOffServer = try CABServer(config: nonceOffConfig)
    #expect(nonceOffServer.replayStore.ttl == 600)
  }
}

@Suite("Nonce service")
struct NonceServiceTests {
  @Test("Issued nonces validate within the window")
  func roundTrip() {
    let service = NonceService(secretBase64: nil, validity: 300)
    let nonce = service.issue(now: Date())
    #expect(service.isValid(nonce, now: Date()) == true)
  }

  @Test("Tampered nonces fail")
  func tamperFails() {
    let service = NonceService(secretBase64: nil, validity: 300)
    let nonce = service.issue(now: Date())
    #expect(service.isValid(nonce + "x", now: Date()) == false)
    #expect(service.isValid("999999." + nonce.split(separator: ".")[1], now: Date()) == false)
    #expect(service.isValid("garbage", now: Date()) == false)
  }

  @Test("Nonces expire after the validity window")
  func expiry() {
    let service = NonceService(secretBase64: nil, validity: 300)
    let issued = Date()
    let nonce = service.issue(now: issued)
    #expect(service.isValid(nonce, now: issued.addingTimeInterval(301)) == false)
  }

  @Test("A fixed secret validates across instances; different secrets do not")
  func secretStability() {
    let secret = Data((0 ..< 32).map { UInt8($0) }).base64EncodedString()
    let a = NonceService(secretBase64: secret, validity: 300)
    let b = NonceService(secretBase64: secret, validity: 300)
    let c = NonceService(secretBase64: nil, validity: 300)
    let nonce = a.issue(now: Date())
    #expect(b.isValid(nonce, now: Date()) == true)
    #expect(c.isValid(nonce, now: Date()) == false)
  }
}
