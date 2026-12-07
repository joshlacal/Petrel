//
//  RefreshCircuitBreaker.swift
//  Petrel
//
//  Created by Assistant on 7/29/25.
//

import Foundation

/// Actor responsible for implementing circuit breaker pattern for token refresh operations
/// to prevent cascade failures when refresh operations repeatedly fail.
actor RefreshCircuitBreaker {
    /// Classify refresh failures for better breaker decisions
    enum RefreshFailureKind {
        case nonceRecoverable // use_dpop_nonce: retried and typically succeeds
        case network // timeouts, connectivity
        case server // 5xx, unexpected server responses
        case invalidGrant // refresh token revoked/expired
        case invalidDPoPProof // wrong key, bad ath, htm/htu mismatch
        case metadataUnavailable // OAuth metadata endpoint unreachable
        case other
    }

    // MARK: - Types

    /// Circuit breaker states
    enum State {
        case closed // Normal operation
        case open // Failures exceeded threshold, blocking requests
        case halfOpen // Testing if service recovered
    }

    /// Tracks failure information for a specific DID
    private struct FailureInfo {
        var consecutiveFailures: Int = 0
        var lastFailureTime: Date?
        var state: State = .closed
        var halfOpenTestInProgress: Bool = false
        var backoffExponent: Int = 0 // For exponential backoff
        var lastFailureKind: RefreshFailureKind? = nil
    }

    // MARK: - Properties

    /// Failure tracking per DID
    private var failureTracking: [String: FailureInfo] = [:]

    /// Maximum consecutive failures before opening circuit
    private let maxConsecutiveFailures = 3

    /// Time to wait before attempting recovery (5 minutes)
    private let resetInterval: TimeInterval = 300

    /// Time to wait in half-open state before closing circuit (30 seconds)
    private let halfOpenTimeout: TimeInterval = 30

    /// Cleanup task for expired failure records
    private var cleanupTask: Task<Void, Never>?

    // MARK: - Initialization

    init() {
        // Cleanup task will be started on first use
    }

    deinit {
        cleanupTask?.cancel()
    }

    // MARK: - Public Methods

    /// One-shot noncopyable permit representing an admitted token-refresh attempt.
    ///
    /// When the breaker admitted a half-open probe, abandoning this permit (e.g., because the
    /// caller returned early or was cancelled before recording a success/failure) releases
    /// `halfOpenTestInProgress` so the circuit breaker is never wedged in half-open.
    struct RefreshAttemptPermit: ~Copyable, Sendable {
        let did: String
        let isHalfOpenProbe: Bool

        consuming func markSettled() {
            // Permit consumed by a completed refresh attempt whose result was recorded.
        }

        consuming func abandon(on breaker: RefreshCircuitBreaker) async {
            guard isHalfOpenProbe else { return }
            let targetDID = did
            if #available(macOS 27, iOS 27, tvOS 27, watchOS 27, visionOS 27, *) {
                await withTaskCancellationShield {
                    await breaker.releaseUnsettledHalfOpen(for: targetDID)
                }
            } else {
                await breaker.releaseUnsettledHalfOpen(for: targetDID)
            }
        }
    }

    /// Attempts to acquire a one-shot permit for a refresh attempt on `did`.
    func beginRefreshAttempt(for did: String) -> RefreshAttemptPermit? {
        if cleanupTask == nil {
            cleanupTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 600_000_000_000)
                    cleanupStaleRecords()
                }
            }
        }

        let info = failureTracking[did] ?? FailureInfo()

        LogManager.logDebug(
            "RefreshCircuitBreaker: Checking refresh for DID \(LogManager.logDID(did)) - " +
                "state=\(info.state), failures=\(info.consecutiveFailures), " +
                "lastKind=\(String(describing: info.lastFailureKind))"
        )

        switch info.state {
        case .closed:
            return RefreshAttemptPermit(did: did, isHalfOpenProbe: false)

        case .open:
            if let lastFailure = info.lastFailureTime {
                let backoffInterval = calculateBackoffInterval(for: info)
                if Date().timeIntervalSince(lastFailure) >= backoffInterval {
                    failureTracking[did, default: FailureInfo()].state = .halfOpen
                    failureTracking[did, default: FailureInfo()].halfOpenTestInProgress = true
                    LogManager.logInfo(
                        "RefreshCircuitBreaker: Circuit transitioning to half-open for DID \(LogManager.logDID(did)) after \(Int(backoffInterval))s backoff"
                    )
                    return RefreshAttemptPermit(did: did, isHalfOpenProbe: true)
                }
            }
            return nil

        case .halfOpen:
            if info.halfOpenTestInProgress {
                return nil
            }
            failureTracking[did, default: FailureInfo()].halfOpenTestInProgress = true
            return RefreshAttemptPermit(did: did, isHalfOpenProbe: true)
        }
    }

    /// Clears `halfOpenTestInProgress` when a half-open probe is cancelled or exits early
    /// before recording either success or failure.
    func releaseUnsettledHalfOpen(for did: String) {
        if failureTracking[did]?.state == .halfOpen {
            failureTracking[did]?.halfOpenTestInProgress = false
        }
    }

    /// Checks if refresh attempts should be allowed for the given DID
    /// - Parameter did: The DID to check
    /// - Returns: True if refresh can be attempted, false if circuit is open
    func canAttemptRefresh(for did: String) -> Bool {
        // Start cleanup task on first use if needed
        if cleanupTask == nil {
            cleanupTask = Task {
                while !Task.isCancelled {
                    // Run cleanup every 10 minutes
                    try? await Task.sleep(nanoseconds: 600_000_000_000)

                    cleanupStaleRecords()
                }
            }
        }

        let info = failureTracking[did] ?? FailureInfo()

        LogManager.logDebug(
            "RefreshCircuitBreaker: Checking refresh for DID \(LogManager.logDID(did)) - " +
                "state=\(info.state), failures=\(info.consecutiveFailures), " +
                "lastKind=\(String(describing: info.lastFailureKind))"
        )

        switch info.state {
        case .closed:
            return true

        case .open:
            // Check if enough time has passed to try again with exponential backoff
            if let lastFailure = info.lastFailureTime {
                let backoffInterval = calculateBackoffInterval(for: info)
                if Date().timeIntervalSince(lastFailure) >= backoffInterval {
                    // Transition to half-open state in place
                    failureTracking[did, default: FailureInfo()].state = .halfOpen
                    failureTracking[did, default: FailureInfo()].halfOpenTestInProgress = false

                    LogManager.logInfo(
                        "RefreshCircuitBreaker: Circuit transitioning to half-open for DID \(LogManager.logDID(did)) after \(Int(backoffInterval))s backoff"
                    )
                    return true
                }
            }
            return false

        case .halfOpen:
            // Only allow one test request in half-open state
            if info.halfOpenTestInProgress {
                return false
            }

            // Mark test as in progress in place
            failureTracking[did, default: FailureInfo()].halfOpenTestInProgress = true
            return true
        }
    }

    /// Records a successful refresh operation
    /// - Parameter did: The DID that succeeded
    func recordSuccess(for did: String) {
        guard failureTracking[did] != nil else { return }

        let previousState = failureTracking[did]!.state
        failureTracking[did]?.consecutiveFailures = 0
        failureTracking[did]?.lastFailureTime = nil
        failureTracking[did]?.state = .closed
        failureTracking[did]?.halfOpenTestInProgress = false
        failureTracking[did]?.backoffExponent = 0 // Reset backoff on success
        failureTracking[did]?.lastFailureKind = nil

        if previousState != .closed {
            LogManager.logInfo(
                "RefreshCircuitBreaker: Circuit closed for DID \(LogManager.logDID(did)) after successful refresh"
            )
        }
    }

    /// Records a failed refresh operation with classification.
    /// - Parameters:
    ///   - did: The DID that failed
    ///   - kind: Failure classification
    func recordFailure(for did: String, kind: RefreshFailureKind = .other) {
        var info = failureTracking[did] ?? FailureInfo()

        switch kind {
        case .nonceRecoverable:
            // Do not count recoverable nonce rotations toward opening the circuit
            break
        case .invalidGrant, .invalidDPoPProof:
            info.consecutiveFailures += 1 // Changed from += 2 to prevent premature circuit opening
            info.backoffExponent = min(info.backoffExponent + 1, 6) // Changed from += 2
        case .metadataUnavailable:
            info.consecutiveFailures += 1 // Standard weight but longer backoff for server issues
            info.backoffExponent = min(info.backoffExponent + 1, 8) // Longer max backoff for server issues
        case .network, .server, .other:
            info.consecutiveFailures += 1
            info.backoffExponent = min(info.backoffExponent + 1, 5) // Standard escalation
        }
        info.lastFailureTime = Date()
        info.lastFailureKind = kind

        switch info.state {
        case .closed:
            if info.consecutiveFailures >= maxConsecutiveFailures {
                LogManager.logAuthIncident(
                    "CircuitBreakerOpened",
                    details: [
                        "did": LogManager.logDID(did),
                        "failures": info.consecutiveFailures,
                        "lastKind": String(describing: kind),
                        "backoffExponent": info.backoffExponent,
                    ]
                )
                info.state = .open
                LogManager.logError(
                    "RefreshCircuitBreaker: Circuit opened for DID \(LogManager.logDID(did)) after \(info.consecutiveFailures) consecutive failures",
                    category: .authentication
                )
                LogManager.logInfo("METRIC circuit_open_total reason=refresh_failures did=\(LogManager.logDID(did))")
            } else {
                LogManager.logInfo(
                    "RefreshCircuitBreaker: Recorded failure \(info.consecutiveFailures)/\(maxConsecutiveFailures) for DID \(LogManager.logDID(did))"
                )
            }

        case .halfOpen:
            // Test failed, go back to open
            info.state = .open
            info.halfOpenTestInProgress = false
            LogManager.logError(
                "RefreshCircuitBreaker: Circuit re-opened for DID \(LogManager.logDID(did)) after half-open test failed",
                category: .authentication
            )

        case .open:
            // Already open, just update failure count
            LogManager.logDebug(
                "RefreshCircuitBreaker: Additional failure recorded for already-open circuit (DID: \(LogManager.logDID(did)))"
            )
        }

        failureTracking[did] = info
    }

    /// Gets the current state of the circuit breaker for a DID
    /// - Parameter did: The DID to check
    /// - Returns: The current circuit state
    func getState(for did: String) -> State {
        let info = failureTracking[did] ?? FailureInfo()
        return info.state
    }

    /// Resets the circuit breaker for a specific DID
    /// - Parameter did: The DID to reset
    func reset(for did: String) {
        failureTracking.removeValue(forKey: did)
        LogManager.logInfo(
            "RefreshCircuitBreaker: Reset circuit for DID \(LogManager.logDID(did))"
        )
    }

    /// Forces the circuit to half-open state to allow an immediate recovery test.
    /// Use this when the user explicitly requests to retry authentication.
    /// - Parameter did: The DID to transition
    /// - Returns: True if transitioned to half-open, false if already closed or couldn't transition
    func forceHalfOpen(for did: String) -> Bool {
        guard failureTracking[did]?.state == .open else {
            return false
        }

        failureTracking[did]?.state = .halfOpen
        failureTracking[did]?.halfOpenTestInProgress = false

        LogManager.logInfo(
            "RefreshCircuitBreaker: Forced circuit to half-open for DID \(LogManager.logDID(did)) for manual recovery attempt"
        )
        return true
    }

    /// Resets all circuit breakers
    func resetAll() {
        let count = failureTracking.count
        failureTracking.removeAll()
        LogManager.logInfo(
            "RefreshCircuitBreaker: Reset all \(count) circuits"
        )
    }

    // MARK: - Private Methods

    /// Calculates the backoff interval for a specific failure info
    /// Uses exponential backoff with jitter and different base intervals based on failure type
    private func calculateBackoffInterval(for info: FailureInfo) -> TimeInterval {
        let baseInterval: TimeInterval

        switch info.lastFailureKind {
        case .metadataUnavailable:
            baseInterval = 60.0 // 1 minute base for server issues
        case .invalidGrant, .invalidDPoPProof:
            baseInterval = 300.0 // 5 minutes base for serious auth issues
        case .network, .server:
            baseInterval = 30.0 // 30 seconds base for network issues
        default:
            baseInterval = resetInterval // Use default reset interval
        }

        let exponentialBackoff = baseInterval * pow(2.0, Double(min(info.backoffExponent, 6)))

        // Add jitter (±25%) to prevent thundering herd
        let jitter = Double.random(in: 0.75 ... 1.25)
        let finalInterval = exponentialBackoff * jitter

        // Cap at reasonable maximums based on failure type
        let maxInterval: TimeInterval
        switch info.lastFailureKind {
        case .metadataUnavailable:
            maxInterval = 3600.0 // 1 hour max for server issues
        case .invalidGrant, .invalidDPoPProof:
            maxInterval = 7200.0 // 2 hours max for auth issues
        default:
            maxInterval = 1800.0 // 30 minutes max for others
        }

        return min(finalInterval, maxInterval)
    }

    /// Removes failure records that haven't been updated in a long time
    private func cleanupStaleRecords() {
        let now = Date()
        let staleThreshold: TimeInterval = 3600 // 1 hour
        var removedCount = 0

        for (did, info) in failureTracking {
            if let lastFailure = info.lastFailureTime,
               now.timeIntervalSince(lastFailure) > staleThreshold,
               info.state == .closed
            {
                failureTracking.removeValue(forKey: did)
                removedCount += 1
            }
        }

        if removedCount > 0 {
            LogManager.logDebug(
                "RefreshCircuitBreaker: Cleaned up \(removedCount) stale records"
            )
        }
    }
}
