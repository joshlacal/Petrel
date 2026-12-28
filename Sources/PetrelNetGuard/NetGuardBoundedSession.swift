import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Ephemeral bounded `URLSession` core supporting configurable redirect policies, `.fail`/`.truncate`
/// oversize handling, optional MIME checks, first-party host exemptions, custom TLS trust delegate
/// forwarding, connected-peer verification, and both async and synchronous (`performSync`) execution.
public final class NetGuardBoundedSession: @unchecked Sendable {
    private let sessionDelegate: NetGuardSessionDelegate
    private let delegateQueue: OperationQueue
    private let invalidationLock = NSLock()
    private var isInvalidated = false
    public let underlyingSession: URLSession
    public let guards: NetGuardSessionGuards?

    public init(
        configuration: URLSessionConfiguration = .ephemeral,
        protocolClasses: [AnyClass]? = nil,
        trustDelegate: (any URLSessionDelegate)? = nil,
        guards: NetGuardSessionGuards? = .system
    ) {
        self.guards = guards
        let delegate = NetGuardSessionDelegate(trustDelegate: trustDelegate, guards: guards)
        let underlyingQueue = DispatchQueue(
            label: "petrel.netguard.bounded-url-session",
            qos: .userInitiated,
            attributes: .concurrent
        )
        let queue = OperationQueue()
        queue.name = "petrel.netguard.bounded-url-session"
        queue.qualityOfService = .userInitiated
        queue.underlyingQueue = underlyingQueue

        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if let protocolClasses {
            configuration.protocolClasses = protocolClasses
        }

        sessionDelegate = delegate
        delegateQueue = queue
        underlyingSession = URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
    }

    /// Cancels outstanding requests and shuts the session down. Later `perform` and `performSync`
    /// calls throw `NetGuardHTTPFetchError.underlying(URLError(.cancelled))`.
    public func invalidateAndCancel() {
        invalidationLock.lock()
        defer { invalidationLock.unlock() }
        isInvalidated = true
        underlyingSession.invalidateAndCancel()
    }

    /// Executes a bounded async HTTP request.
    public func perform(
        _ request: URLRequest,
        policy: NetGuardHTTPRequestPolicy,
        validateInitialHop: (@Sendable (URL) async throws -> URL)? = nil
    ) async throws -> NetGuardHTTPResponse {
        precondition(policy.maximumBytes > 0, "maximumBytes must be positive")
        let started = DispatchTime.now().uptimeNanoseconds
        let activeGuards = activeGuards(for: request, exemptHosts: policy.exemptHosts)
        let validatedRequest = try await prepareAsyncRequest(
            request,
            policy: policy,
            activeGuards: activeGuards,
            validateInitialHop: validateInitialHop
        )
        let transferTimeout = try computeRemainingTimeout(totalTimeout: policy.totalTimeout, started: started)
        var effectivePolicy = policy
        effectivePolicy.totalTimeout = transferTimeout

        try Task.checkCancellation()
        let task = try makeDataTask(with: validatedRequest)
        do {
            let response = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    sessionDelegate.register(
                        task: task,
                        policy: effectivePolicy,
                        checksPeer: activeGuards != nil,
                        target: .async(continuation)
                    )
                    task.resume()
                }
            } onCancel: {
                sessionDelegate.cancel(taskIdentifier: task.taskIdentifier)
                task.cancel()
            }
            try Task.checkCancellation()
            return response
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    /// Synchronously executes a bounded HTTP request on `URLSession`'s dedicated `OperationQueue`,
    /// without blocking the main thread or spawning Swift cooperative `Task`s.
    public func performSync(
        _ request: URLRequest,
        policy: NetGuardHTTPRequestPolicy,
        timeoutSeconds: TimeInterval
    ) throws -> NetGuardHTTPResponse {
        precondition(!Thread.isMainThread, "NetGuardBoundedSession.performSync must never block the main thread")
        precondition(policy.maximumBytes > 0, "maximumBytes must be positive")
        precondition(timeoutSeconds > 0, "timeoutSeconds must be positive")

        let started = DispatchTime.now().uptimeNanoseconds
        let activeGuards = activeGuards(for: request, exemptHosts: policy.exemptHosts)
        if let activeGuards {
            try activeGuards.validateHostSync(
                of: request,
                within: timeoutSeconds,
                timeoutError: NetGuardHTTPFetchError.timedOut(seconds: timeoutSeconds)
            )
        }
        let remaining = NetGuardDNSResolver.remainingBudget(
            total: timeoutSeconds,
            elapsedNanoseconds: DispatchTime.now().uptimeNanoseconds - started
        )
        guard remaining > 0 else {
            throw NetGuardHTTPFetchError.timedOut(seconds: timeoutSeconds)
        }

        let waiter = NetGuardSyncWaiter()
        let task = try makeDataTask(with: request)
        sessionDelegate.register(
            task: task,
            policy: policy,
            checksPeer: activeGuards != nil,
            target: .sync(waiter)
        )
        task.resume()

        guard let outcome = waiter.wait(timeoutSeconds: remaining) else {
            sessionDelegate.remove(taskIdentifier: task.taskIdentifier)
            task.cancel()
            throw NetGuardHTTPFetchError.timedOut(seconds: timeoutSeconds)
        }
        return try outcome.get()
    }

    private func makeDataTask(with request: URLRequest) throws -> URLSessionDataTask {
        invalidationLock.lock()
        defer { invalidationLock.unlock() }
        guard !isInvalidated else {
            throw NetGuardHTTPFetchError.underlying(URLError(.cancelled))
        }
        return underlyingSession.dataTask(with: request)
    }

    private func activeGuards(for request: URLRequest, exemptHosts: Set<String>) -> NetGuardSessionGuards? {
        guard let guards, !NetGuardFirstPartyExemption.covers(request.url, hosts: exemptHosts) else {
            return nil
        }
        return guards
    }

    private func prepareAsyncRequest(
        _ request: URLRequest,
        policy: NetGuardHTTPRequestPolicy,
        activeGuards: NetGuardSessionGuards?,
        validateInitialHop: (@Sendable (URL) async throws -> URL)?
    ) async throws -> URLRequest {
        if let validateInitialHop {
            guard let url = request.url else {
                throw NetGuardHTTPFetchError.invalidURL
            }
            let timeout = policy.totalTimeout ?? request.timeoutInterval
            let validatedURL = try await NetGuardDeadlineRace.runAsync(
                timeout: timeout,
                timeoutError: NetGuardHTTPFetchError.timedOut(seconds: timeout)
            ) {
                try await validateInitialHop(url)
            }
            try Task.checkCancellation()
            var updated = request
            updated.url = validatedURL
            return updated
        }

        if let activeGuards {
            let timeout = policy.totalTimeout ?? request.timeoutInterval
            try await activeGuards.validateHost(
                of: request,
                within: timeout,
                timeoutError: NetGuardHTTPFetchError.timedOut(seconds: timeout)
            )
            try Task.checkCancellation()
        }
        return request
    }

    private func computeRemainingTimeout(totalTimeout: TimeInterval?, started: UInt64) throws -> TimeInterval? {
        guard let totalTimeout else {
            return nil
        }
        let remaining = NetGuardDNSResolver.remainingBudget(
            total: totalTimeout,
            elapsedNanoseconds: DispatchTime.now().uptimeNanoseconds - started
        )
        guard remaining > 0 else {
            throw NetGuardHTTPFetchError.timedOut(seconds: totalTimeout)
        }
        return remaining
    }
}
