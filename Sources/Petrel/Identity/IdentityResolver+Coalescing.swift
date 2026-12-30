//
//  IdentityResolver+Coalescing.swift
//  Petrel
//

import Foundation

// MARK: - IdentityResolver Coalescing Helpers

extension IdentityResolver {
    func registerDIDFlight(
        for did: String,
        source: DocumentSource,
        forceRefresh: Bool
    ) -> IdentityInFlightTable<DIDDocument>.Registration {
        if let lane = didFlights.activeLane(for: did, forceRefresh: forceRefresh), let existing = didFlights.joinExisting(lane: lane) {
            return existing
        }
        return didFlights.startFlight(for: did, forceRefresh: forceRefresh) { lane, flightID in
            Task { [weak self] in
                guard let self else { return }
                let result: Result<DIDDocument, any Error>
                do {
                    let document = try await self.fetchDIDDocument(did, from: source)
                    result = .success(document)
                } catch {
                    result = .failure(error)
                }
                await self.finishDIDFlight(in: lane, flightID: flightID, result: result)
            }
        }
    }

    func awaitDIDFlight(
        _ registration: IdentityInFlightTable<DIDDocument>.Registration,
        cached: IdentityCacheEntry<DIDDocument>?,
        forceRefresh: Bool
    ) async throws -> DIDDocument {
        do {
            return try await IdentityInFlightTable.awaitWaiter(registration) {
                Task {
                    await self.cancelDIDWaiter(
                        registration.waiterID,
                        flightID: registration.flightID,
                        in: registration.lane
                    )
                }
            }
        } catch let error as IdentityError {
            if !Self.isDefinitive(error), !forceRefresh, let cached, age(of: cached.storedAt) < options.cachePolicy.maximumAge {
                return cached.value
            }
            throw error
        }
    }

    func cancelDIDWaiter(_ waiterID: UInt64, flightID: UInt64, in lane: IdentityInFlightTable<DIDDocument>.LaneKey) {
        didFlights.cancelWaiter(waiterID, flightID: flightID, in: lane)?.cancel()
    }

    func finishDIDFlight(
        in lane: IdentityInFlightTable<DIDDocument>.LaneKey,
        flightID: UInt64,
        result: Result<DIDDocument, any Error>
    ) async {
        let succeeded = if case .success = result { true } else { false }
        guard let completed = didFlights.completeFlight(in: lane, flightID: flightID, succeeded: succeeded) else {
            return
        }
        if completed.shouldUpdateCache {
            switch result {
            case let .success(document):
                await cache.setDIDDocument(document, for: lane.key, storedAt: now())
                didFlights.recordCacheWrite(for: lane.key)
            case let .failure(error as IdentityError) where Self.isDefinitive(error):
                await cache.removeDIDDocument(for: lane.key)
            case .failure:
                break
            }
        }
        for waiter in completed.waiters {
            waiter.resume(with: result)
        }
    }

    func registerHandleFlight(for handle: Handle, forceRefresh: Bool) -> IdentityInFlightTable<String>.Registration {
        let key = handle.value
        if let lane = handleFlights.activeLane(for: key, forceRefresh: forceRefresh), let existing = handleFlights.joinExisting(lane: lane) {
            return existing
        }
        return handleFlights.startFlight(for: key, forceRefresh: forceRefresh) { lane, flightID in
            Task { [weak self] in
                guard let self else { return }
                let result: Result<String, any Error>
                do {
                    result = try await .success(self.lookUpHandleUncached(handle))
                } catch {
                    result = .failure(error)
                }
                await self.finishHandleFlight(in: lane, flightID: flightID, result: result)
            }
        }
    }

    func awaitHandleFlight(
        _ registration: IdentityInFlightTable<String>.Registration,
        cached: IdentityCacheEntry<String>?,
        forceRefresh: Bool
    ) async throws -> String {
        do {
            return try await IdentityInFlightTable.awaitWaiter(registration) {
                Task {
                    await self.cancelHandleWaiter(
                        registration.waiterID,
                        flightID: registration.flightID,
                        in: registration.lane
                    )
                }
            }
        } catch let error as IdentityError {
            if !Self.isDefinitive(error), !forceRefresh, let cached, age(of: cached.storedAt) < options.cachePolicy.maximumAge {
                return cached.value
            }
            throw error
        }
    }

    func cancelHandleWaiter(_ waiterID: UInt64, flightID: UInt64, in lane: IdentityInFlightTable<String>.LaneKey) {
        handleFlights.cancelWaiter(waiterID, flightID: flightID, in: lane)?.cancel()
    }

    func finishHandleFlight(
        in lane: IdentityInFlightTable<String>.LaneKey,
        flightID: UInt64,
        result: Result<String, any Error>
    ) async {
        let succeeded = if case .success = result { true } else { false }
        guard let completed = handleFlights.completeFlight(in: lane, flightID: flightID, succeeded: succeeded) else {
            return
        }
        if completed.shouldUpdateCache {
            switch result {
            case let .success(did):
                await cache.setDID(did, forHandle: lane.key, storedAt: now())
                handleFlights.recordCacheWrite(for: lane.key)
            case let .failure(error as IdentityError) where Self.isDefinitive(error):
                await cache.removeHandle(lane.key)
            case .failure:
                break
            }
        }
        for waiter in completed.waiters {
            waiter.resume(with: result)
        }
    }
}
