import Foundation
@testable import PetrelCABServerCore
import Testing

@Suite("Device store")
struct DeviceStoreTests {
  @Test("Records first-seen, last-seen, and request counts per jkt")
  func recordsUsage() async {
    let store = InMemoryDeviceStore(deniedJKTs: [])
    let first = Date(timeIntervalSince1970: 1_000_000)
    let second = Date(timeIntervalSince1970: 1_000_100)
    await store.record(jkt: "device-1", now: first)
    await store.record(jkt: "device-1", now: second)
    await store.record(jkt: "device-2", now: second)

    let snapshot = await store.snapshot()
    #expect(snapshot.count == 2)
    #expect(snapshot["device-1"]?.firstSeen == first)
    #expect(snapshot["device-1"]?.lastSeen == second)
    #expect(snapshot["device-1"]?.requestCount == 2)
    #expect(snapshot["device-2"]?.requestCount == 1)
  }

  @Test("Denies exactly the configured jkts")
  func denyList() async {
    let store = InMemoryDeviceStore(deniedJKTs: ["bad-jkt"])
    #expect(await store.isDenied(jkt: "bad-jkt") == true)
    #expect(await store.isDenied(jkt: "good-jkt") == false)
  }

  @Test("At capacity, a new jkt evicts the oldest-by-lastSeen entry; existing-key updates are unaffected")
  func evictsOldestAtCapacityButNotOnUpdate() async {
    let store = InMemoryDeviceStore(deniedJKTs: [])
    let base = Date(timeIntervalSince1970: 1_000_000)

    // Fill to capacity (10_000), each jkt's lastSeen strictly increasing so
    // "device-0" is unambiguously the oldest.
    for i in 0 ..< 10000 {
      await store.record(jkt: "device-\(i)", now: base.addingTimeInterval(Double(i)))
    }
    var snapshot = await store.snapshot()
    #expect(snapshot.count == 10000)
    #expect(snapshot["device-0"] != nil)

    // Re-touching an existing key at capacity must update it in place —
    // no eviction, no change to the dict's size or membership.
    let updatedSeen = base.addingTimeInterval(20000)
    await store.record(jkt: "device-5000", now: updatedSeen)
    snapshot = await store.snapshot()
    #expect(snapshot.count == 10000)
    #expect(snapshot["device-0"] != nil)
    #expect(snapshot["device-5000"]?.lastSeen == updatedSeen)
    #expect(snapshot["device-5000"]?.requestCount == 2)

    // A genuinely new key at capacity evicts the oldest-by-lastSeen entry
    // ("device-0") to make room; every other existing entry is untouched.
    await store.record(jkt: "device-new", now: base.addingTimeInterval(30000))
    snapshot = await store.snapshot()
    #expect(snapshot.count == 10000)
    #expect(snapshot["device-0"] == nil)
    #expect(snapshot["device-new"] != nil)
    #expect(snapshot["device-1"] != nil)
    #expect(snapshot["device-5000"]?.requestCount == 2)
  }

  @Test("Configurable capacity strictly bounds device store size")
  func configurableCapacity() async {
    let store = InMemoryDeviceStore(deniedJKTs: [], capacity: 10)
    let base = Date(timeIntervalSince1970: 2_000_000)

    for i in 0 ..< 25 {
      await store.record(jkt: "dev-\(i)", now: base.addingTimeInterval(Double(i)))
    }

    let snapshot = await store.snapshot()
    #expect(snapshot.count == 10)
    #expect(snapshot["dev-0"] == nil)
    #expect(snapshot["dev-24"] != nil)
  }

  @Test("Concurrent device records maintain thread safety and bounded capacity")
  func concurrentDeviceRecords() async {
    let store = InMemoryDeviceStore(deniedJKTs: [], capacity: 20)
    let base = Date()

    await withTaskGroup(of: Void.self) { group in
      for i in 0 ..< 100 {
        group.addTask {
          await store.record(jkt: "concurrent-dev-\(i)", now: base)
        }
      }
    }

    let snapshot = await store.snapshot()
    #expect(snapshot.count == 20)
  }

  @Test("One-shot ephemeral-key floods never evict established devices")
  func ephemeralFloodCannotEvictEstablishedDevices() async {
    let store = InMemoryDeviceStore(deniedJKTs: [], capacity: 50)
    let base = Date(timeIntervalSince1970: 3_000_000)

    // Establish 5 legitimate devices (2 requests each -> promoted out of probation).
    for i in 0 ..< 5 {
      await store.record(jkt: "legit-\(i)", now: base)
      await store.record(jkt: "legit-\(i)", now: base.addingTimeInterval(1))
      #expect(await store.isEstablished(jkt: "legit-\(i)") == true)
    }
    #expect(await store.establishedCountForTesting == 5)

    // Flood 1,000 one-shot ephemeral keys.
    for i in 0 ..< 1_000 {
      await store.record(jkt: "ephemeral-\(i)", now: base.addingTimeInterval(Double(i + 10)))
    }

    let snapshot = await store.snapshot()
    #expect(snapshot.count == 50)
    #expect(await store.establishedCountForTesting == 5)
    #expect(await store.probationCountForTesting == 45)
    for i in 0 ..< 5 {
      #expect(snapshot["legit-\(i)"] != nil)
      #expect(snapshot["legit-\(i)"]?.requestCount == 2)
      #expect(await store.isEstablished(jkt: "legit-\(i)") == true)
    }
  }

  @Test("When established devices fill their share, one-shot keys stay in the reserved probation share without evicting established devices")
  func fullEstablishedTableKeepsProbationShareWithoutEvictingEstablished() async {
    let store = InMemoryDeviceStore(deniedJKTs: [], capacity: 4)
    let base = Date(timeIntervalSince1970: 4_000_000)
    let establishedCap = await store.establishedCapacityForTesting
    #expect(establishedCap == 3)

    for i in 0 ..< establishedCap {
      await store.record(jkt: "est-\(i)", now: base.addingTimeInterval(Double(i)))
      await store.record(jkt: "est-\(i)", now: base.addingTimeInterval(Double(i) + 0.5))
    }
    #expect(await store.establishedCountForTesting == establishedCap)
    #expect(await store.probationCountForTesting == 0)

    // One-shot keys are admitted into the reserved probation share and only
    // evict each other, never an established device.
    await store.record(jkt: "one-shot-1", now: base.addingTimeInterval(10))
    await store.record(jkt: "one-shot-2", now: base.addingTimeInterval(11))

    let snapshot = await store.snapshot()
    #expect(snapshot.count == 4)
    #expect(await store.establishedCountForTesting == 3)
    #expect(await store.probationCountForTesting == 1)
    #expect(snapshot["one-shot-1"] == nil)
    #expect(snapshot["one-shot-2"] != nil)
    for i in 0 ..< establishedCap {
      #expect(await store.isEstablished(jkt: "est-\(i)") == true)
    }
  }

  @Test("Filling established still allows promoting a new device, evicting the longest-idle established entry")
  func promotionEvictsLongestIdleEstablishedDevice() async {
    let store = InMemoryDeviceStore(deniedJKTs: [], capacity: 4)
    let base = Date(timeIntervalSince1970: 5_000_000)
    let establishedCap = await store.establishedCapacityForTesting
    #expect(establishedCap == 3)

    // Fill `established` with est-0, est-1, est-2 in order.
    for i in 0 ..< establishedCap {
      await store.record(jkt: "est-\(i)", now: base.addingTimeInterval(Double(i)))
      await store.record(jkt: "est-\(i)", now: base.addingTimeInterval(Double(i) + 0.5))
    }
    #expect(await store.establishedCountForTesting == establishedCap)

    // Refresh est-0 so est-1 is now the established entry that has been idle longest.
    await store.record(jkt: "est-0", now: base.addingTimeInterval(10))

    // A brand-new device arrives: first request enters the reserved probation share,
    // second request promotes it and evicts est-1 (longest idle).
    await store.record(jkt: "new-device", now: base.addingTimeInterval(20))
    #expect(await store.isEstablished(jkt: "new-device") == false)
    #expect(await store.probationCountForTesting == 1)

    await store.record(jkt: "new-device", now: base.addingTimeInterval(21))
    #expect(await store.isEstablished(jkt: "new-device") == true)
    #expect(await store.establishedCountForTesting == establishedCap)
    #expect(await store.probationCountForTesting == 0)

    let snapshot = await store.snapshot()
    #expect(snapshot.count == establishedCap)
    #expect(snapshot["est-1"] == nil)
    #expect(snapshot["est-0"] != nil)
    #expect(snapshot["est-2"] != nil)
    #expect(snapshot["new-device"]?.requestCount == 2)
  }
}
