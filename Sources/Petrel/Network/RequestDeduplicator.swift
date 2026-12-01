//
//  RequestDeduplicator.swift
//  Petrel
//
//  Created by Assistant on 7/29/25.
//

import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Actor responsible for deduplicating concurrent identical network requests
/// to prevent multiple simultaneous calls to the same endpoint.
actor RequestDeduplicator {
    // MARK: - Types

    /// Key for identifying unique requests (only idempotent exact GET/HEAD, partitioned by
    /// auth identity and by request headers)
    struct RequestKey: Hashable, Sendable {
        let authIdentity: String?
        let method: String
        let url: String
        /// The request's headers as sorted `name:value` pairs, names lowercased. Requests that
        /// differ in a header the service answers by (`atproto-proxy`,
        /// `atproto-accept-labelers`, any caller header) are different requests.
        let headers: [String]

        /// Headers that differ between otherwise identical requests without changing the
        /// answer: per-request credentials (identity is `authIdentity`). The request-id header,
        /// if the app configured one, is passed per call as `ignoringHeaders`.
        static let ignoredHeaderNames: Set<String> = [
            "authorization", "dpop",
        ]

        /// XRPC GET/HEAD methods that mint single-use bearer/delegation tokens (`jti`) and must
        /// never be coalesced across concurrent callers.
        static let nonDeduplicatableXrpcMethods: Set<String> = [
            "com.atproto.server.getServiceAuth",
            "com.atproto.space.getDelegationToken",
        ]

        /// Extracts the XRPC method NSID (the path segment immediately following `"xrpc"`),
        /// handling direct PDS paths (`/xrpc/<nsid>`), gateway prefixes (`/pds/xrpc/<nsid>`),
        /// and trailing slashes while ignoring query parameters.
        static func extractXrpcMethod(from url: String) -> String? {
            guard let path = URLComponents(string: url)?.path else {
                return nil
            }
            let segments = path.split(separator: "/", omittingEmptySubsequences: true)
            guard let xrpcIndex = segments.firstIndex(of: "xrpc") else {
                return nil
            }
            let methodIndex = segments.index(after: xrpcIndex)
            guard methodIndex < segments.endIndex else {
                return nil
            }
            return String(segments[methodIndex])
        }

        init?(from request: URLRequest, authIdentity: String? = nil, ignoringHeaders: Set<String> = []) {
            guard let httpMethod = request.httpMethod else { return nil }
            self.init(
                method: httpMethod,
                url: request.url?.absoluteString ?? "",
                authIdentity: authIdentity ?? request.value(forHTTPHeaderField: "Authorization"),
                headers: request.allHTTPHeaderFields ?? [:],
                ignoringHeaders: ignoringHeaders
            )
        }

        init?(
            method: String,
            url: String,
            authIdentity: String? = nil,
            headers: [String: String] = [:],
            ignoringHeaders: Set<String> = []
        ) {
            guard method == "GET" || method == "HEAD" else {
                return nil
            }
            guard !url.isEmpty else {
                return nil
            }
            if let xrpcMethod = Self.extractXrpcMethod(from: url),
               Self.nonDeduplicatableXrpcMethods.contains(xrpcMethod)
            {
                return nil
            }
            self.authIdentity = authIdentity
            self.method = method
            self.url = url
            let ignored = Self.ignoredHeaderNames.union(ignoringHeaders.map { $0.lowercased() })
            self.headers = headers.compactMap { name, value in
                let name = name.lowercased()
                return ignored.contains(name) ? nil : "\(name):\(value)"
            }.sorted()
        }
    }

    /// Represents an in-flight request
    private struct InFlightRequest {
        let task: Task<(Data, URLResponse), Error>
        let startTime: Date
    }

    // MARK: - Properties

    /// Map of currently in-flight requests
    private var inFlightRequests: [RequestKey: InFlightRequest] = [:]

    /// Maximum time to keep a request in the deduplication cache (30 seconds)
    private let maxRequestAge: TimeInterval = 30.0

    /// Cleanup task for expired requests
    private var cleanupTask: Task<Void, Never>?

    // MARK: - Initialization

    init() {
        // Cleanup task will be started on first use
    }

    deinit {
        cleanupTask?.cancel()
    }

    // MARK: - Public Methods

    /// Deduplicates a network request, ensuring only one instance of identical requests
    /// executes at a time. Subsequent identical requests wait for the first to complete.
    /// - Parameters:
    ///   - request: The URLRequest to deduplicate
    ///   - authIdentity: Optional auth identity (e.g. account DID or authorization token)
    ///   - ignoringHeaders: Extra header names (any case) that do not distinguish requests, such as
    ///     the configured request-id header
    ///   - onJoinExisting: Called when this caller joins an identical in-flight request instead of launching one
    ///   - work: The async work to perform if this is the first request
    /// - Returns: The result of the network request
    func deduplicate(
        request: URLRequest,
        authIdentity: String? = nil,
        ignoringHeaders: Set<String> = [],
        onJoinExisting: (@Sendable () -> Void)? = nil,
        work: @escaping @Sendable () async throws -> (Data, URLResponse)
    ) async throws -> (Data, URLResponse) {
        guard let key = RequestKey(from: request, authIdentity: authIdentity, ignoringHeaders: ignoringHeaders) else {
            return try await work()
        }

        // Start cleanup task on first use if needed
        if cleanupTask == nil {
            cleanupTask = Task { [weak self] in
                while !Task.isCancelled {
                    // Wait 30 seconds between cleanup runs
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    guard let self else { break }
                    await self.cleanupExpiredRequests()
                }
            }
        }

        // Check if there's already an in-flight request
        if let existing = inFlightRequests[key] {
            // If the request is too old, remove it and proceed with a new one
            if Date().timeIntervalSince(existing.startTime) > maxRequestAge {
                LogManager.logDebug(
                    "RequestDeduplicator: Existing request for \(key.url) is too old, creating new request"
                )
                inFlightRequests.removeValue(forKey: key)
            } else {
                // Wait for the existing request to complete
                LogManager.logDebug(
                    "RequestDeduplicator: Found existing request for \(key.url), waiting for completion"
                )
                onJoinExisting?()
                return try await existing.task.value
            }
        }

        // Create a new task for this request
        let task = Task<(Data, URLResponse), Error> {
            do {
                let result = try await work()
                // Remove from in-flight map after completion
                self.removeInFlightRequest(for: key)
                return result
            } catch {
                // Remove from in-flight map after failure
                self.removeInFlightRequest(for: key)
                throw error
            }
        }

        // Store the task as in-flight
        let inFlightRequest = InFlightRequest(task: task, startTime: Date())
        inFlightRequests[key] = inFlightRequest

        LogManager.logDebug(
            "RequestDeduplicator: Starting new request for \(key.url) (total in-flight: \(inFlightRequests.count))"
        )

        // Await and return the result
        return try await task.value
    }

    /// Checks if a request matching the given URLRequest is currently in flight
    /// - Parameters:
    ///   - request: The request to check
    ///   - authIdentity: Optional auth identity
    /// - Returns: True if an identical request is in progress
    func isRequestInFlight(_ request: URLRequest, authIdentity: String? = nil, ignoringHeaders: Set<String> = []) -> Bool {
        guard let key = RequestKey(from: request, authIdentity: authIdentity, ignoringHeaders: ignoringHeaders) else {
            return false
        }
        if let existing = inFlightRequests[key] {
            // Check if it's not expired
            return Date().timeIntervalSince(existing.startTime) <= maxRequestAge
        }
        return false
    }

    /// Cancels all in-flight requests (useful for cleanup scenarios)
    func cancelAllRequests() {
        LogManager.logInfo("RequestDeduplicator: Canceling all \(inFlightRequests.count) in-flight requests")
        for (_, request) in inFlightRequests {
            request.task.cancel()
        }
        inFlightRequests.removeAll()
    }

    // MARK: - Private Methods

    /// Removes an in-flight request from tracking
    private func removeInFlightRequest(for key: RequestKey) {
        inFlightRequests.removeValue(forKey: key)
        LogManager.logDebug(
            "RequestDeduplicator: Removed completed request for \(key.url) (remaining: \(inFlightRequests.count))"
        )
    }

    /// Removes expired requests from the in-flight map
    private func cleanupExpiredRequests() {
        let now = Date()
        var expiredCount = 0

        for (key, request) in inFlightRequests {
            if now.timeIntervalSince(request.startTime) > maxRequestAge {
                inFlightRequests.removeValue(forKey: key)
                request.task.cancel()
                expiredCount += 1
            }
        }

        if expiredCount > 0 {
            LogManager.logInfo(
                "RequestDeduplicator: Cleaned up \(expiredCount) expired requests (remaining: \(inFlightRequests.count))"
            )
        }
    }
}
