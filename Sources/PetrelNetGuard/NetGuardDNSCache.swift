import Foundation

/// First-result-wins race between an operation, a deadline, and (for async callers) cancellation.
public enum NetGuardDeadlineRace {
    /// Runs a blocking `operation` on a background GCD queue and waits up to `timeout` seconds.
    /// Never spawns a Swift cooperative `Task`.
    public static func runSync<Value: Sendable>(
        timeout: TimeInterval,
        timeoutError: any Error,
        operation: @escaping @Sendable () throws -> Value
    ) throws -> Value {
        let gate = RaceGate<Value>()
        DispatchQueue.global(qos: .userInitiated).async {
            gate.finish(Result { try operation() })
        }
        guard let result = gate.wait(timeout: timeout) else {
            throw timeoutError
        }
        return try result.get()
    }

    /// Runs a blocking `operation` on a background GCD queue without blocking the cooperative pool,
    /// stopping when `timeout` elapses (`timeoutError`) or the calling task is cancelled (`CancellationError`).
    public static func runAsync<Value: Sendable>(
        timeout: TimeInterval,
        timeoutError: any Error,
        operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        let gate = RaceGate<Value>()
        let timer = DispatchWorkItem { gate.finish(.failure(timeoutError)) }
        DispatchQueue.global(qos: .userInitiated).async {
            gate.finish(Result { try operation() })
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + NetGuardDNSResolver.boundedSeconds(timeout),
            execute: timer
        )
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.onFinish { continuation.resume(with: $0) }
            }
        } onCancel: {
            gate.finish(.failure(CancellationError()))
        }
    }

    /// Runs an async `operation`, stopping when `timeout` elapses (`timeoutError`) or the calling
    /// task is cancelled (`CancellationError`). An abandoned lookup finishes on its own and its
    /// answer is dropped.
    public static func runAsync<Value: Sendable>(
        timeout: TimeInterval,
        timeoutError: any Error,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let gate = RaceGate<Value>()
        let work = Task {
            do {
                let value = try await operation()
                gate.finish(.success(value))
            } catch {
                gate.finish(.failure(error))
            }
        }
        let timer = DispatchWorkItem {
            gate.finish(.failure(timeoutError))
            work.cancel()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + NetGuardDNSResolver.boundedSeconds(timeout),
            execute: timer
        )
        defer {
            timer.cancel()
            work.cancel()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.onFinish { continuation.resume(with: $0) }
            }
        } onCancel: {
            gate.finish(.failure(CancellationError()))
            work.cancel()
        }
    }
}

private final class RaceGate<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var result: Result<Value, any Error>?
    private var handler: (@Sendable (Result<Value, any Error>) -> Void)?

    func finish(_ outcome: Result<Value, any Error>) {
        let callback = lock.withLock { () -> (@Sendable (Result<Value, any Error>) -> Void)? in
            guard result == nil else {
                return nil
            }
            result = outcome
            let current = handler
            handler = nil
            return current
        }
        semaphore.signal()
        callback?(outcome)
    }

    func onFinish(_ handler: @escaping @Sendable (Result<Value, any Error>) -> Void) {
        let existing = lock.withLock { () -> Result<Value, any Error>? in
            if let result {
                return result
            }
            self.handler = handler
            return nil
        }
        if let existing {
            handler(existing)
        }
    }

    func wait(timeout: TimeInterval) -> Result<Value, any Error>? {
        let nanos = Int64(NetGuardDNSResolver.boundedSeconds(timeout) * 1_000_000_000)
        _ = semaphore.wait(timeout: .now() + .nanoseconds(Int(clamping: nanos)))
        return lock.withLock {
            if let result {
                return result
            }
            result = .failure(CancellationError())
            return nil
        }
    }
}

/// Opt-in bounded, short-TTL positive-only DNS cache with in-flight request coalescing.
/// Only caches non-empty resolutions where every returned address is public;
/// blocked, private, loopback, empty, or failed lookups are never cached.
public actor NetGuardDNSResolutionCache {
    public static let defaultTTL: Duration = .seconds(20)
    public static let defaultMaxEntries = 256
    public static let shared = NetGuardDNSResolutionCache()

    private struct CacheEntry {
        let addresses: [NetGuardResolvedAddress]
        let expiresAt: ContinuousClock.Instant
    }

    private let ttl: Duration
    private let maxEntries: Int
    private let ipv6Policy: NetGuardIPv6Policy
    private let now: @Sendable () -> ContinuousClock.Instant
    private var entries: [String: CacheEntry] = [:]
    private var accessOrder: [String] = []
    private var inFlight: [String: Task<[NetGuardResolvedAddress], any Error>] = [:]

    public init(
        ttl: Duration = NetGuardDNSResolutionCache.defaultTTL,
        maxEntries: Int = NetGuardDNSResolutionCache.defaultMaxEntries,
        ipv6Policy: NetGuardIPv6Policy = .strictGlobalUnicast,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.ttl = ttl
        self.maxEntries = max(1, maxEntries)
        self.ipv6Policy = ipv6Policy
        self.now = now
    }

    public func resolve(
        _ host: String,
        using underlying: @escaping NetGuardAsyncResolver
    ) async throws -> [NetGuardResolvedAddress] {
        let key = Self.normalizeHost(host)
        let currentTime = now()

        if let cached = entries[key] {
            if currentTime < cached.expiresAt {
                touchKey(key)
                return cached.addresses
            }
            removeEntry(forKey: key)
        }

        if let existingTask = inFlight[key] {
            return try await existingTask.value
        }

        let lookupTask = Self.startLookup(host: host, using: underlying)
        inFlight[key] = lookupTask
        defer { inFlight.removeValue(forKey: key) }

        let addresses = try await lookupTask.value
        if !addresses.isEmpty, addresses.allSatisfy({ $0.isPublic(ipv6Policy: ipv6Policy) }) {
            storeEntry(addresses, forKey: key, now: now())
        }
        return addresses
    }

    public func clear() {
        entries.removeAll()
        accessOrder.removeAll()
    }

    private nonisolated static func startLookup(
        host: String,
        using underlying: @escaping NetGuardAsyncResolver
    ) -> Task<[NetGuardResolvedAddress], any Error> {
        Task {
            try await underlying(host)
        }
    }

    private static func normalizeHost(_ rawHost: String) -> String {
        var host = rawHost.lowercased()
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }

    private func storeEntry(
        _ addresses: [NetGuardResolvedAddress],
        forKey key: String,
        now: ContinuousClock.Instant
    ) {
        entries[key] = CacheEntry(addresses: addresses, expiresAt: now + ttl)
        touchKey(key)
        while accessOrder.count > maxEntries {
            let oldest = accessOrder.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    private func touchKey(_ key: String) {
        accessOrder.removeAll { $0 == key }
        accessOrder.append(key)
    }

    private func removeEntry(forKey key: String) {
        entries.removeValue(forKey: key)
        accessOrder.removeAll { $0 == key }
    }
}
