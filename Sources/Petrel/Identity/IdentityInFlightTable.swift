//
//  IdentityInFlightTable.swift
//  Petrel
//

import Foundation
import Synchronization

/// Per-waiter continuation box with single-resume guarantee for coalesced identity lookups.
final class IdentityInFlightWaiter<Value: Sendable>: Sendable {
    private struct State: @unchecked Sendable {
        var continuation: CheckedContinuation<Value, any Error>?
        var result: Result<Value, any Error>?
    }

    private let state = Mutex(State())

    func install(_ continuation: CheckedContinuation<Value, any Error>) {
        let existingResult = state.withLock { current -> Result<Value, any Error>? in
            if let result = current.result {
                return result
            }
            current.continuation = continuation
            return nil
        }
        if let existingResult {
            continuation.resume(with: existingResult)
        }
    }

    func resume(with result: Result<Value, any Error>) {
        let continuation = state.withLock { current -> CheckedContinuation<Value, any Error>? in
            guard current.result == nil else { return nil }
            current.result = result
            let installed = current.continuation
            current.continuation = nil
            return installed
        }
        continuation?.resume(with: result)
    }
}

/// Actor-local waiter-tracked in-flight coalescing state for a single identifier domain
/// (DID documents or handles) inside ``IdentityResolver``.
struct IdentityInFlightTable<Value: Sendable> {
    struct LaneKey: Hashable {
        let key: String
        let forceRefresh: Bool
    }

    struct Registration {
        let lane: LaneKey
        let flightID: UInt64
        let waiterID: UInt64
        let waiter: IdentityInFlightWaiter<Value>
    }

    struct CompletedFlight {
        let shouldUpdateCache: Bool
        let waiters: [IdentityInFlightWaiter<Value>]
    }

    private struct Flight {
        let id: UInt64
        let lane: LaneKey
        let startGeneration: UInt64
        let task: Task<Void, Never>
        var waiters: [UInt64: IdentityInFlightWaiter<Value>]
    }

    private var flights: [UInt64: Flight] = [:]
    private var activeLanes: [LaneKey: UInt64] = [:]
    private var liveFlightCounts: [String: Int] = [:]
    private var keyGenerations: [String: UInt64] = [:]
    private var generationCounter: UInt64 = 0
    private var clearGeneration: UInt64 = 0
    private var nextID: UInt64 = 0
    private var activeCacheReadCounts: [String: Int] = [:]
    private var keyCacheWriteVersions: [String: UInt64] = [:]

    func activeLane(for key: String, forceRefresh: Bool) -> LaneKey? {
        let generation = currentGeneration(for: key)
        let refreshLane = LaneKey(key: key, forceRefresh: true)
        if isJoinable(lane: refreshLane, generation: generation) {
            return refreshLane
        }
        if !forceRefresh {
            let standardLane = LaneKey(key: key, forceRefresh: false)
            if isJoinable(lane: standardLane, generation: generation) {
                return standardLane
            }
        }
        return nil
    }

    mutating func joinExisting(lane: LaneKey) -> Registration? {
        guard let flightID = activeLanes[lane],
              var flight = flights[flightID],
              flight.startGeneration == currentGeneration(for: lane.key)
        else { return nil }
        let waiterID = allocateID()
        let waiter = IdentityInFlightWaiter<Value>()
        flight.waiters[waiterID] = waiter
        flights[flightID] = flight
        return Registration(lane: lane, flightID: flight.id, waiterID: waiterID, waiter: waiter)
    }

    mutating func startFlight(
        for key: String,
        forceRefresh: Bool,
        makeTask: (_ lane: LaneKey, _ flightID: UInt64) -> Task<Void, Never>
    ) -> Registration {
        let lane = LaneKey(key: key, forceRefresh: forceRefresh)
        let flightID = allocateID()
        let waiterID = allocateID()
        let waiter = IdentityInFlightWaiter<Value>()
        let startGeneration = currentGeneration(for: key)
        let task = makeTask(lane, flightID)
        flights[flightID] = Flight(
            id: flightID,
            lane: lane,
            startGeneration: startGeneration,
            task: task,
            waiters: [waiterID: waiter]
        )
        activeLanes[lane] = flightID
        liveFlightCounts[key, default: 0] += 1
        return Registration(lane: lane, flightID: flightID, waiterID: waiterID, waiter: waiter)
    }

    mutating func cancelWaiter(
        _ waiterID: UInt64,
        flightID: UInt64,
        in lane: LaneKey
    ) -> Task<Void, Never>? {
        guard var flight = flights[flightID], flight.lane == lane else { return nil }
        flight.waiters.removeValue(forKey: waiterID)
        if flight.waiters.isEmpty {
            flights.removeValue(forKey: flightID)
            if activeLanes[lane] == flightID {
                activeLanes.removeValue(forKey: lane)
            }
            decrementLiveFlightCount(for: lane.key)
            return flight.task
        }
        flights[flightID] = flight
        return nil
    }

    mutating func completeFlight(
        in lane: LaneKey,
        flightID: UInt64,
        succeeded: Bool
    ) -> CompletedFlight? {
        guard let flight = flights[flightID], flight.lane == lane else { return nil }
        flights.removeValue(forKey: flightID)
        if activeLanes[lane] == flightID {
            activeLanes.removeValue(forKey: lane)
        }
        let shouldUpdateCache = flight.startGeneration == currentGeneration(for: lane.key)
        if shouldUpdateCache, succeeded, lane.forceRefresh {
            bumpGeneration(for: lane.key)
            detachActiveLanes(for: lane.key)
        }
        decrementLiveFlightCount(for: lane.key)
        return CompletedFlight(
            shouldUpdateCache: shouldUpdateCache,
            waiters: Array(flight.waiters.values)
        )
    }

    mutating func invalidate(key: String) {
        detachActiveLanes(for: key)
        if liveFlightCounts[key, default: 0] > 0 {
            bumpGeneration(for: key)
        }
    }

    mutating func invalidateAll() {
        generationCounter &+= 1
        clearGeneration = generationCounter
        keyGenerations.removeAll()
        activeLanes.removeAll()
    }

    mutating func beginCacheRead(for key: String) -> UInt64 {
        activeCacheReadCounts[key, default: 0] += 1
        return keyCacheWriteVersions[key] ?? 0
    }

    mutating func endCacheRead(for key: String, token: UInt64) -> Bool {
        let changed = (keyCacheWriteVersions[key] ?? 0) != token
        let remaining = (activeCacheReadCounts[key] ?? 1) - 1
        if remaining > 0 {
            activeCacheReadCounts[key] = remaining
        } else {
            activeCacheReadCounts.removeValue(forKey: key)
            keyCacheWriteVersions.removeValue(forKey: key)
        }
        return changed
    }

    mutating func recordCacheWrite(for key: String) {
        if activeCacheReadCounts[key, default: 0] > 0 {
            keyCacheWriteVersions[key, default: 0] &+= 1
        }
    }

    static func awaitWaiter(
        _ registration: Registration,
        onCancel: @escaping @Sendable () -> Void
    ) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                registration.waiter.install(continuation)
                if Task.isCancelled {
                    registration.waiter.resume(with: .failure(CancellationError()))
                }
            }
        } onCancel: {
            registration.waiter.resume(with: .failure(CancellationError()))
            onCancel()
        }
    }

    private mutating func allocateID() -> UInt64 {
        nextID &+= 1
        return nextID
    }

    private func isJoinable(lane: LaneKey, generation: UInt64) -> Bool {
        guard let flightID = activeLanes[lane], let flight = flights[flightID] else { return false }
        return flight.startGeneration == generation
    }

    private func currentGeneration(for key: String) -> UInt64 {
        max(clearGeneration, keyGenerations[key] ?? 0)
    }

    private mutating func bumpGeneration(for key: String) {
        generationCounter &+= 1
        keyGenerations[key] = generationCounter
    }

    private mutating func detachActiveLanes(for key: String) {
        activeLanes.removeValue(forKey: LaneKey(key: key, forceRefresh: false))
        activeLanes.removeValue(forKey: LaneKey(key: key, forceRefresh: true))
    }

    private mutating func decrementLiveFlightCount(for key: String) {
        let remaining = (liveFlightCounts[key] ?? 1) - 1
        if remaining > 0 {
            liveFlightCounts[key] = remaining
        } else {
            liveFlightCounts.removeValue(forKey: key)
            keyGenerations.removeValue(forKey: key)
        }
    }
}
