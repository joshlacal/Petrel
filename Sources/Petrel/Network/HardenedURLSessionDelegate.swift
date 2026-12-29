//
//  HardenedURLSessionDelegate.swift
//  Petrel
//
//  Created by Josh LaCalamito on 9/16/24.
//

import Foundation
import Synchronization
#if canImport(Security)
    import Security
#endif
#if canImport(Network)
    import Network
#endif
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// @unchecked Sendable: stored properties are immutable or lock-guarded; per-task state lives in the lock-guarded `TaskContextManager`. NSObject subclasses cannot be checked Sendable.
package final class HardenedURLSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate, @unchecked Sendable {
    #if DEBUG && canImport(Network) && canImport(Security)
        let fixtureTransport = DebugFixtureTransport.current
    #endif
    private let maxRedirects = 5
    package let limits: NetworkResponseLimits
    package let allowsRedirects: Bool
    package let requirePinnedPeerVerification: Bool
    package let allowsLoopback: Bool
    private let resolver: @Sendable (String) async throws -> [String]
    private let exemptHosts: Mutex<Set<String>>

    /// - Parameters:
    ///   - addressPolicyExemptHosts: Hosts the app names as its own backend, exempt
    ///     from the private/reserved address policy. See ``AddressPolicyExemption``.
    ///   - allowsLoopback: Whether loopback hosts (`localhost`, `127.0.0.1`, `::1`) are permitted.
    ///     Defaults to `NetworkService.defaultAllowsLoopback`.
    package init(
        allowsRedirects: Bool = true,
        limits: NetworkResponseLimits = .default,
        requirePinnedPeerVerification: Bool = false,
        addressPolicyExemptHosts: Set<String> = [],
        allowsLoopback: Bool = NetworkService.defaultAllowsLoopback,
        resolver: @escaping @Sendable (String) async throws -> [String] = { try await NetworkService.resolveHostIPsOffActor(host: $0) }
    ) {
        #if DEBUG && canImport(Network) && canImport(Security)
            self.allowsRedirects = fixtureTransport == nil && allowsRedirects
        #else
            self.allowsRedirects = allowsRedirects
        #endif
        self.limits = limits
        self.requirePinnedPeerVerification = requirePinnedPeerVerification
        self.allowsLoopback = allowsLoopback
        self.resolver = resolver
        exemptHosts = Mutex(addressPolicyExemptHosts)
        super.init()
    }

    /// Hosts exempt from the private/reserved address policy on this delegate's sessions.
    package var addressPolicyExemptHosts: Set<String> {
        exemptHosts.withLock { $0 }
    }

    /// Replaces the exempt hosts. Pass only hosts taken from the app's own configuration.
    package func setAddressPolicyExemptHosts(_ hosts: Set<String>) {
        exemptHosts.withLock { $0 = hosts }
    }

    /// The exempt hosts if `url` is covered by them, and no hosts otherwise: the value to pass
    /// to `NetworkService.resolveApprovedAddresses` for a request to `url`.
    package func addressPolicyExemptHosts(covering url: URL?) -> Set<String> {
        let hosts = addressPolicyExemptHosts
        return AddressPolicyExemption.covers(url, hosts: hosts) ? hosts : []
    }

    #if DEBUG
        private static let deinitObserverTable = Mutex<[UUID: @Sendable (ObjectIdentifier) -> Void]>([:])

        /// Test seam: calls `observer` with the identity of every delegate as it is released.
        /// Tests use it to wait for a release without a wall-clock deadline. Returns a token
        /// for ``removeDeinitObserver(_:)``.
        package static func addDeinitObserver(_ observer: @escaping @Sendable (ObjectIdentifier) -> Void) -> UUID {
            let token = UUID()
            deinitObserverTable.withLock { $0[token] = observer }
            return token
        }

        /// Removes an observer added with ``addDeinitObserver(_:)``.
        package static func removeDeinitObserver(_ token: UUID) {
            _ = deinitObserverTable.withLock { $0.removeValue(forKey: token) }
        }
    #endif

    deinit {
        #if DEBUG
            let identity = ObjectIdentifier(self)
            for observer in Self.deinitObserverTable.withLock({ Array($0.values) }) {
                observer(identity)
            }
        #endif
    }

    package final class FileSink: Sendable {
        package let url: URL
        private let state = Mutex(FileSinkState())
        #if DEBUG
            private let writeOverride: (@Sendable (URL, Data) throws -> Void)?

            package init(url: URL, writeOverride: (@Sendable (URL, Data) throws -> Void)? = nil) {
                self.url = url
                self.writeOverride = writeOverride
            }
        #else
            package init(url: URL) {
                self.url = url
            }
        #endif

        /// Synchronously creates (if needed) and writes `data` under this sink's per-task mutex.
        /// Returns any write error encountered (or previously recorded).
        package func write(_ data: Data) -> Error? {
            state.withLock { s in
                if let existingError = s.writeError {
                    return existingError
                }
                if s.isClosed {
                    return nil
                }
                do {
                    #if DEBUG
                        if let writeOverride {
                            try writeOverride(url, data)
                            return nil
                        }
                    #endif
                    if s.handle == nil {
                        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
                        s.handle = try FileHandle(forWritingTo: url)
                    }
                    try s.handle?.write(contentsOf: data)
                    return nil
                } catch {
                    s.writeError = error
                    return error
                }
            }
        }

        /// Closes the underlying file handle under this sink's per-task mutex, serializing with
        /// any in-flight `write(_:)`, and returns any recorded write error.
        package func close() -> Error? {
            state.withLock { s in
                s.isClosed = true
                try? s.handle?.close()
                s.handle = nil
                return s.writeError
            }
        }
    }

    package enum ChunkDisposition: Sendable {
        case buffered
        case writeToFileSink(FileSink)
        case limitExceeded(Int)
    }

    package final class TaskContextManager: Sendable {
        private struct State: @unchecked Sendable {
            var taskContexts = [Int: TaskContext]()
            // ponytail: bounded FIFO/LRU list for task violation status, 128 max capacity; pruned at task finish or FIFO eviction
            var securityViolatedTaskIDs = [Int]()
            var limitExceededTaskIDs = [Int]()
        }

        private let state = Mutex(State())
        private let maxRetainedViolations = 128
        #if DEBUG
            private let fileSinkWriteOverride = Mutex<(@Sendable (URL, Data) throws -> Void)?>(nil)

            /// Test seam: overrides `FileSink.write(_:)` for subsequently registered streaming
            /// tasks on this manager without touching global state.
            package func setFileSinkWriteOverride(_ override: (@Sendable (URL, Data) throws -> Void)?) {
                fileSinkWriteOverride.withLock { $0 = override }
            }
        #endif

        package func getContext(for task: URLSessionTask) -> TaskContext {
            state.withLock { $0.taskContexts[task.taskIdentifier] ?? TaskContext() }
        }

        /// `limits` replaces the delegate's response limits for this task only.
        /// - Parameter unsuccessfulBodyIsBestEffort: When true, a response whose status is not 2xx
        ///   and whose body broke the response limits completes with that response and an empty
        ///   body, so the caller still learns the status.
        package func register(
            _ task: URLSessionTask,
            limits: NetworkResponseLimits? = nil,
            unsuccessfulBodyIsBestEffort: Bool = false,
            fileSinkURL: URL? = nil,
            maxErrorBytes: Int = 8 * 1024,
            completion: @escaping @Sendable (Result<(Data, URLResponse), Error>) -> Void
        ) {
            #if DEBUG
                let writeOverride = fileSinkWriteOverride.withLock { $0 }
                let fileSink = fileSinkURL.map { FileSink(url: $0, writeOverride: writeOverride) }
            #else
                let fileSink = fileSinkURL.map { FileSink(url: $0) }
            #endif
            state.withLock { s in
                s.taskContexts[task.taskIdentifier] = TaskContext(
                    limits: limits,
                    unsuccessfulBodyIsBestEffort: unsuccessfulBodyIsBestEffort,
                    fileSink: fileSink,
                    maxErrorBytes: maxErrorBytes,
                    completion: completion
                )
            }
        }

        package func responseLimits(for task: URLSessionTask) -> NetworkResponseLimits? {
            state.withLock { $0.taskContexts[task.taskIdentifier]?.limits }
        }

        package func updateContext(for task: URLSessionTask, update: (inout TaskContext) -> Void) {
            state.withLock { s in
                update(&s.taskContexts[task.taskIdentifier, default: TaskContext()])
            }
        }

        package func addWireBytes(_ count: Int, for task: URLSessionTask, limit: Int) -> Bool {
            let maxRetained = maxRetainedViolations
            let taskID = task.taskIdentifier
            return state.withLock { s in
                s.taskContexts[taskID, default: TaskContext()].wireBytesReceived += count
                if s.taskContexts[taskID]!.wireBytesReceived > limit {
                    s.taskContexts[taskID]!.limitExceeded = true
                    if !s.limitExceededTaskIDs.contains(taskID) {
                        s.limitExceededTaskIDs.append(taskID)
                        if s.limitExceededTaskIDs.count > maxRetained {
                            s.limitExceededTaskIDs.removeFirst()
                        }
                    }
                    return true
                }
                return false
            }
        }

        package func recordSecurityViolation(for task: URLSessionTask) {
            let maxRetained = maxRetainedViolations
            let taskID = task.taskIdentifier
            state.withLock { s in
                if !s.securityViolatedTaskIDs.contains(taskID) {
                    s.securityViolatedTaskIDs.append(taskID)
                    if s.securityViolatedTaskIDs.count > maxRetained {
                        s.securityViolatedTaskIDs.removeFirst()
                    }
                }
                s.taskContexts[taskID, default: TaskContext()].securityViolation = true
            }
        }

        package func recordLimitExceeded(for task: URLSessionTask) {
            let maxRetained = maxRetainedViolations
            let taskID = task.taskIdentifier
            state.withLock { s in
                if !s.limitExceededTaskIDs.contains(taskID) {
                    s.limitExceededTaskIDs.append(taskID)
                    if s.limitExceededTaskIDs.count > maxRetained {
                        s.limitExceededTaskIDs.removeFirst()
                    }
                }
                s.taskContexts[taskID, default: TaskContext()].limitExceeded = true
            }
        }

        package func hasAnySecurityViolation() -> Bool {
            state.withLock { $0.taskContexts.values.contains { $0.securityViolation } }
        }

        package func hasAnyLimitExceeded() -> Bool {
            state.withLock { $0.taskContexts.values.contains { $0.limitExceeded } }
        }

        package func isSecurityViolation(for task: URLSessionTask) -> Bool {
            let taskID = task.taskIdentifier
            return state.withLock { s in
                s.securityViolatedTaskIDs.contains(taskID) || (s.taskContexts[taskID]?.securityViolation ?? false)
            }
        }

        package func isLimitExceeded(for task: URLSessionTask) -> Bool {
            let taskID = task.taskIdentifier
            return state.withLock { s in
                s.limitExceededTaskIDs.contains(taskID) || (s.taskContexts[taskID]?.limitExceeded ?? false)
            }
        }

        package func pruneCompletedTask(_ task: URLSessionTask) {
            let taskID = task.taskIdentifier
            state.withLock { s in
                s.securityViolatedTaskIDs.removeAll { $0 == taskID }
                s.limitExceededTaskIDs.removeAll { $0 == taskID }
            }
        }

        package func setApprovedAddresses(_ addresses: Set<String>, for task: URLSessionTask) {
            updateContext(for: task) { $0.approvedAddresses = addresses }
        }

        package func approveRedirect(_ addresses: Set<String>, for task: URLSessionTask) {
            updateContext(for: task) {
                $0.approvedAddresses = addresses
                $0.data.removeAll(keepingCapacity: false)
                $0.response = nil
                $0.wireBytesReceived = 0
            }
        }

        package func setResponse(_ response: URLResponse, for task: URLSessionTask) {
            updateContext(for: task) { $0.response = response }
        }

        /// Atomically accounts for incoming wire bytes against the task's effective wire limit and
        /// either buffers the chunk in memory (for non-streaming or non-2xx diagnostic responses)
        /// or returns the task's per-task `FileSink` so the caller performs disk I/O outside `state`.
        package func receiveChunk(
            _ data: Data,
            for task: URLSessionTask,
            defaultMaximumWireBytes: Int
        ) -> ChunkDisposition {
            let maxRetained = maxRetainedViolations
            let taskID = task.taskIdentifier
            return state.withLock { s in
                let limit = s.taskContexts[taskID]?.limits?.maximumWireBytes ?? defaultMaximumWireBytes
                s.taskContexts[taskID, default: TaskContext()].wireBytesReceived += data.count
                if s.taskContexts[taskID]!.wireBytesReceived > limit {
                    s.taskContexts[taskID]!.limitExceeded = true
                    if !s.limitExceededTaskIDs.contains(taskID) {
                        s.limitExceededTaskIDs.append(taskID)
                        if s.limitExceededTaskIDs.count > maxRetained {
                            s.limitExceededTaskIDs.removeFirst()
                        }
                    }
                    return .limitExceeded(limit)
                }
                if let sink = Self.routeChunkInLock(data, context: &s.taskContexts[taskID]!) {
                    return .writeToFileSink(sink)
                }
                return .buffered
            }
        }

        /// Appends chunk bytes directly in-place inside `taskContexts` (`_modify`) so `Data`
        /// keeps a unique reference count and avoids O(N^2) copy-on-write reallocations.
        /// For 2xx streaming file responses, writes to the per-task `FileSink` outside `state`.
        package func append(_ data: Data, for task: URLSessionTask) -> Error? {
            let taskID = task.taskIdentifier
            let sink: FileSink? = state.withLock { s in
                Self.routeChunkInLock(data, context: &s.taskContexts[taskID, default: TaskContext()])
            }
            return sink?.write(data)
        }

        private static func routeChunkInLock(_ data: Data, context: inout TaskContext) -> FileSink? {
            if let sink = context.fileSink {
                if let http = context.response as? HTTPURLResponse,
                   (200 ..< 300).contains(http.statusCode)
                {
                    return sink
                }
                let remaining = max(0, context.maxErrorBytes - context.data.count)
                if remaining > 0 {
                    context.data.append(data.prefix(remaining))
                }
                return nil
            }
            context.data.append(data)
            return nil
        }

        package func finish(_ task: URLSessionTask, error: Error?) {
            let taskID = task.taskIdentifier
            let extracted: (context: TaskContext, wasViolated: Bool, wasLimitExceeded: Bool)? = state.withLock { s in
                let wasViolated = s.securityViolatedTaskIDs.contains(taskID)
                let wasLimitExceeded = s.limitExceededTaskIDs.contains(taskID)
                guard let context = s.taskContexts.removeValue(forKey: taskID) else {
                    return nil
                }
                return (context, wasViolated, wasLimitExceeded)
            }
            guard let (context, wasViolated, wasLimitExceeded) = extracted else {
                return
            }
            let sinkError = context.fileSink?.close()
            let sinkURL = context.fileSink?.url
            let completion = context.completion
            let result: Result<(Data, URLResponse), Error>
            if context.securityViolation || wasViolated {
                if let sinkURL {
                    try? FileManager.default.removeItem(at: sinkURL)
                }
                result = .failure(NetworkError.securityViolation)
            } else if let sinkError {
                if let sinkURL {
                    try? FileManager.default.removeItem(at: sinkURL)
                }
                result = .failure(sinkError)
            } else if context.limitExceeded || wasLimitExceeded {
                if let sinkURL {
                    try? FileManager.default.removeItem(at: sinkURL)
                }
                if context.unsuccessfulBodyIsBestEffort,
                   let response = context.response as? HTTPURLResponse,
                   !(200 ..< 300).contains(response.statusCode)
                {
                    // An error page that is too large is still an answer: the caller gets the
                    // status without the body, not a failed request.
                    result = .success((context.data, response))
                } else {
                    result = .failure(NetworkError.responseLimitExceeded("Response limit exceeded"))
                }
            } else if let error {
                if let sinkURL {
                    try? FileManager.default.removeItem(at: sinkURL)
                }
                result = .failure(error)
            } else if let response = context.response {
                if let sinkURL,
                   let http = response as? HTTPURLResponse
                {
                    if (200 ..< 300).contains(http.statusCode) {
                        if !FileManager.default.fileExists(atPath: sinkURL.path) {
                            _ = FileManager.default.createFile(atPath: sinkURL.path, contents: nil)
                        }
                    } else {
                        try? FileManager.default.removeItem(at: sinkURL)
                    }
                }
                result = .success((context.data, response))
            } else {
                if let sinkURL {
                    try? FileManager.default.removeItem(at: sinkURL)
                }
                result = .failure(NetworkError.invalidResponse(description: "Received no response"))
            }
            completion?(result)
        }
    }

    package static func transportAddressesAreApproved(_ answers: [String], approved _: Set<String>) -> Bool {
        let normalized = Set(answers.map { IPAddress.normalizeIPv4MappedIPv6($0) })
        return !normalized.isEmpty
            && !normalized.contains(where: IPAddress.isPrivateOrReservedAddress)
    }

    /// Extracts the bare IP literal from a `URLSessionTaskTransactionMetrics.remoteAddress` value.
    /// Preserves unbracketed IPv6 addresses in both compressed (`::1`) and uncompressed 8-group
    /// (`2606:4700:130:436c:6f75:6466:6c61:7265`) forms while stripping brackets and `:port`
    /// suffixes from bracketed IPv6 (`[::1]:443`) and IPv4 (`127.0.0.1:443`).
    package static func extractRemoteIPAddress(from remoteAddress: String) -> String {
        let trimmed = remoteAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), let closeBracket = trimmed.firstIndex(of: "]") {
            return String(trimmed[trimmed.index(after: trimmed.startIndex) ..< closeBracket])
        }
        // Only strip `:port` when there is a single colon (IPv4:port). Multiple colons indicate
        // an unbracketed IPv6 address (compressed or full 8-hextet), which must stay intact.
        if let firstColon = trimmed.firstIndex(of: ":"),
           firstColon == trimmed.lastIndex(of: ":")
        {
            return String(trimmed[..<firstColon])
        }
        return trimmed
    }

    package static func isDisallowedRemoteAddress(_ remoteAddress: String, isLocalTarget: Bool) -> Bool {
        let cleaned = extractRemoteIPAddress(from: remoteAddress)
        let normalized = IPAddress.normalizeIPv4MappedIPv6(cleaned)
        return IPAddress.isPrivateOrReservedAddress(normalized) && !isLocalTarget
    }

    /// What the transport's own record of a finished task says about the peers it connected to.
    package enum PeerAddressEvaluation: Equatable, Sendable {
        /// At least one connection reached an acceptable peer, and none reached a refused one.
        case verified
        /// Nothing was refused, but no connection could be matched to an approved address.
        case unverified
        /// A connection reached a private or reserved address. Carries the address as reported.
        case privateOrReservedPeer(String)
        /// Pinned verification is on and a connection reached an address that was not approved.
        case unapprovedPeer(String)
    }

    /// Judges the peer addresses of a task's transactions, one per connection or redirect hop.
    ///
    /// A hop whose URL is covered by `exemptHosts` is accepted whatever address it reached; see
    /// ``AddressPolicyExemption``. Every other hop, including a redirect away from an exempt
    /// host, is held to the address policy.
    package static func evaluatePeerAddresses(
        _ peers: [(url: URL?, remoteAddress: String?)],
        isLocalTarget: Bool,
        approvedAddresses: Set<String>,
        exemptHosts: Set<String>,
        requirePinnedPeerVerification: Bool
    ) -> PeerAddressEvaluation {
        var verifiedAny = isLocalTarget
        for peer in peers {
            guard let remoteAddress = peer.remoteAddress else { continue }
            if AddressPolicyExemption.covers(peer.url, hosts: exemptHosts) {
                verifiedAny = true
                continue
            }
            if isDisallowedRemoteAddress(remoteAddress, isLocalTarget: isLocalTarget) {
                return .privateOrReservedPeer(remoteAddress)
            }
            let cleaned = IPAddress.normalizeIPv4MappedIPv6(extractRemoteIPAddress(from: remoteAddress))
            if isLocalTarget || approvedAddresses.isEmpty || approvedAddresses.contains(cleaned) {
                verifiedAny = true
            } else if requirePinnedPeerVerification {
                return .unapprovedPeer(remoteAddress)
            }
        }
        return verifiedAny ? .verified : .unverified
    }

    package struct TaskContext {
        var redirectCount = 0
        var wireBytesReceived = 0
        var limitExceeded = false
        var securityViolation = false
        var peerAddressVerified = false
        var approvedAddresses: Set<String> = []
        var data = Data()
        var response: URLResponse?
        var limits: NetworkResponseLimits? = nil
        var unsuccessfulBodyIsBestEffort = false
        var fileSink: FileSink?
        var maxErrorBytes: Int = 8 * 1024
        var completion: (@Sendable (Result<(Data, URLResponse), Error>) -> Void)? = nil
    }

    package let contextManager = TaskContextManager()

    // MARK: - URLSessionTaskDelegate

    package nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard allowsRedirects else {
            LogManager.logInfo("Rejected redirect for exact-auth request scope")
            completionHandler(nil)
            return
        }
        guard let targetURL = request.url else {
            completionHandler(nil)
            return
        }

        // Only allow redirecting to loopback hosts or cleartext schemes when the original request
        // was itself an allowed loopback request.
        let isLocalOrigin: Bool = {
            guard allowsLoopback,
                  let origHost = task.originalRequest?.url?.host?.lowercased()
            else {
                return false
            }
            return NetworkService.isLoopbackHost(origHost)
        }()
        let scheme = targetURL.scheme?.lowercased() ?? ""
        let isLocalTarget: Bool = {
            guard let host = targetURL.host?.lowercased() else { return false }
            return NetworkService.isLoopbackHost(host)
        }()
        if Self.rejectsRedirectHost(targetURL.host, isLocalOrigin: isLocalOrigin) {
            LogManager.logError("Rejected redirect to loopback host from non-loopback or disallowed origin")
            completionHandler(nil)
            return
        }
        let allowsLocalRedirect = isLocalTarget && isLocalOrigin
        if (scheme == "http" || scheme == "ws") && !allowsLocalRedirect {
            LogManager.logError("Rejected redirect to non-local cleartext scheme: \(scheme)")
            completionHandler(nil)
            return
        }
        guard scheme == "https" || scheme == "wss" || ((scheme == "http" || scheme == "ws") && allowsLocalRedirect) else {
            LogManager.logError("Rejected redirect to unsafe scheme: \(scheme)")
            completionHandler(nil)
            return
        }

        guard let host = targetURL.host, !host.isEmpty else {
            completionHandler(nil)
            return
        }

        let originalURL = task.originalRequest?.url ?? response.url
        let isSameOrigin: Bool = {
            guard let orig = originalURL,
                  let origOrigin = ExactAuthRequestOrigin(orig),
                  let targetOrigin = ExactAuthRequestOrigin(targetURL)
            else {
                return false
            }
            return origOrigin == targetOrigin
        }()

        var redirectedRequest = request
        if !isSameOrigin {
            // Strip authentication and sensitive headers before cross-origin redirect
            let sensitiveHeaders = [
                "authorization", "dpop", "x-dpop", "dpop-nonce", "cookie", "atproto-proxy",
                "x-api-key", "x-auth-token", "proxy-authorization",
            ]
            for header in sensitiveHeaders {
                redirectedRequest.setValue(nil, forHTTPHeaderField: header)
            }
        }

        Task {
            let normalizedHost = host.lowercased()
            let approvedAddresses: Set<String>
            do {
                approvedAddresses = try await NetworkService.resolveApprovedAddresses(
                    host: normalizedHost,
                    isLocal: allowsLocalRedirect,
                    exemptHosts: self.addressPolicyExemptHosts(covering: targetURL),
                    allowLoopback: self.allowsLoopback && isLocalOrigin
                )
            } catch {
                LogManager.logError("Rejected redirect to invalid/unresolvable host/IP: \(host)")
                completionHandler(nil)
                return
            }
            let context = self.contextManager.getContext(for: task)
            guard context.redirectCount < self.maxRedirects else {
                LogManager.logError("Exceeded maximum number of redirects (\(self.maxRedirects)) for request")
                completionHandler(nil)
                return
            }
            self.contextManager.approveRedirect(
                approvedAddresses,
                for: task
            )
            self.contextManager.updateContext(for: task) { context in
                context.redirectCount += 1
            }
            let count = self.contextManager.getContext(for: task).redirectCount
            LogManager.logInfo("Redirecting to: \(targetURL.path). Redirect count: \(count)")
            completionHandler(redirectedRequest)
        }
    }

    // MARK: - URLSessionDataDelegate

    package nonisolated func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        // Recorded before the size check, so the status of an unsuccessful response is known
        // even when its body is refused.
        contextManager.setResponse(response, for: dataTask)
        #if !canImport(Darwin)
            if requirePinnedPeerVerification {
                let isLocalTarget: Bool = {
                    guard allowsLoopback, let host = dataTask.originalRequest?.url?.host?.lowercased() else { return false }
                    return NetworkService.isLoopbackHost(host)
                }()
                if !isLocalTarget {
                    LogManager.logError("Security violation: pinned peer-address verification is required but unavailable on FoundationNetworking")
                    contextManager.recordSecurityViolation(for: dataTask)
                    completionHandler(.cancel)
                    return
                }
            }
        #endif
        // Check Content-Length to enforce wire size limits before downloading
        let maximumWireBytes = contextManager.responseLimits(for: dataTask)?.maximumWireBytes ?? limits.maximumWireBytes
        if let httpResponse = response as? HTTPURLResponse,
           let contentLength = httpResponse.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init),
           contentLength > maximumWireBytes
        {
            LogManager.logError("Response Content-Length exceeds maximum limit of \(maximumWireBytes) bytes")
            contextManager.recordLimitExceeded(for: dataTask)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    package nonisolated func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        switch contextManager.receiveChunk(data, for: dataTask, defaultMaximumWireBytes: limits.maximumWireBytes) {
        case .buffered:
            break
        case let .writeToFileSink(sink):
            if sink.write(data) != nil {
                dataTask.cancel()
            }
        case let .limitExceeded(maximumWireBytes):
            LogManager.logError("Wire bytes exceeded maximum limit of \(maximumWireBytes) bytes")
            dataTask.cancel()
        }
    }

    func serverTrustIsApproved(for task: URLSessionTask, host: String) async -> Bool {
        // An exempt host is identified by the certificate this handshake goes on to validate,
        // not by the addresses its name resolves to.
        if AddressPolicyExemption.covers(host: host, hosts: addressPolicyExemptHosts) {
            return true
        }
        let normalizedHost = host.lowercased()
        let isAllowedLoopbackOrigin: Bool = {
            guard allowsLoopback,
                  let origHost = task.originalRequest?.url?.host?.lowercased()
            else {
                return false
            }
            return NetworkService.isLoopbackHost(origHost) && NetworkService.isLoopbackHost(normalizedHost)
        }()
        do {
            let answers = try await resolver(host)
            let normalized = Set(answers.map { IPAddress.normalizeIPv4MappedIPv6($0) })
            if isAllowedLoopbackOrigin {
                guard !normalized.isEmpty,
                      normalized.allSatisfy({ $0 == "127.0.0.1" || $0 == "::1" })
                else {
                    return false
                }
                contextManager.approveRedirect(normalized, for: task)
                return true
            }
            let approved = contextManager.getContext(for: task).approvedAddresses
            guard Self.transportAddressesAreApproved(answers, approved: approved) else {
                return false
            }
            contextManager.approveRedirect(normalized, for: task)
            return true
        } catch {
            return false
        }
    }

    // swift-corelibs-foundation does not support server-trust authentication
    // methods, and (checked on Swift 6.1.2) never calls `didFinishCollecting`
    // with task metrics. On Linux the only defence against DNS rebinding is the
    // pre-flight check in `NetworkService.resolveApprovedAddresses`; libcurl then
    // resolves the host again. LINUX_SUPPORT.md states this limit.
    #if canImport(Darwin)
        package nonisolated func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  challenge.protectionSpace.serverTrust != nil,
                  let host = task.currentRequest?.url?.host?.lowercased()
            else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            #if DEBUG && canImport(Network) && canImport(Security)
                if let fixture = fixtureTransport {
                    guard let url = task.originalRequest?.url, fixture.permits(url),
                          url.host == challenge.protectionSpace.host,
                          let trust = challenge.protectionSpace.serverTrust,
                          fixture.evaluate(trust, hostname: challenge.protectionSpace.host)
                    else {
                        contextManager.recordSecurityViolation(for: task)
                        completionHandler(.cancelAuthenticationChallenge, nil)
                        return
                    }
                    completionHandler(.useCredential, URLCredential(trust: trust))
                    return
                }
            #endif
            Task {
                guard await self.serverTrustIsApproved(for: task, host: host) else {
                    self.contextManager.recordSecurityViolation(for: task)
                    task.cancel()
                    completionHandler(.cancelAuthenticationChallenge, nil)
                    return
                }
                self.contextManager.updateContext(for: task) { $0.peerAddressVerified = true }
                completionHandler(.performDefaultHandling, nil)
            }
        }
    #endif

    // MARK: - URLSessionTaskDelegate

    package nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        #if DEBUG && canImport(Network) && canImport(Security)
            if let fixture = fixtureTransport {
                guard let url = task.originalRequest?.url, fixture.permits(url),
                      metrics.transactionMetrics.allSatisfy({ metric in
                          metric.remoteAddress.map { IPAddress.normalizeIPv4MappedIPv6($0) == "127.0.0.1" } ?? true
                      })
                else {
                    contextManager.recordSecurityViolation(for: task)
                    task.cancel()
                    return
                }
                return
            }
        #endif
        // Inspect the actual remote address connected to by the transport (DNS rebinding
        // defense). Apple platforms deliver metrics; swift-corelibs-foundation does not.
        let isLocalTarget: Bool = {
            guard allowsLoopback, let host = task.originalRequest?.url?.host?.lowercased() else { return false }
            return NetworkService.isLoopbackHost(host)
        }()

        let evaluation = Self.evaluatePeerAddresses(
            metrics.transactionMetrics.map { (url: $0.request.url, remoteAddress: $0.remoteAddress) },
            isLocalTarget: isLocalTarget,
            approvedAddresses: contextManager.getContext(for: task).approvedAddresses,
            exemptHosts: addressPolicyExemptHosts,
            requirePinnedPeerVerification: requirePinnedPeerVerification
        )
        switch evaluation {
        case .verified:
            contextManager.updateContext(for: task) { $0.peerAddressVerified = true }
        case .unverified:
            break
        case let .privateOrReservedPeer(remoteAddress):
            LogManager.logError("Security violation: transport connected to private/reserved address: \(remoteAddress)")
            contextManager.recordSecurityViolation(for: task)
            task.cancel()
        case let .unapprovedPeer(remoteAddress):
            LogManager.logError("Security violation: transport connected to unapproved peer address: \(remoteAddress)")
            contextManager.recordSecurityViolation(for: task)
            task.cancel()
        }
    }

    package nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if requirePinnedPeerVerification {
            let isLocalTarget: Bool = {
                guard allowsLoopback, let host = task.originalRequest?.url?.host?.lowercased() else { return false }
                return NetworkService.isLoopbackHost(host)
            }()
            #if DEBUG
                let usesMockProtocol = NetworkService.getNetworkTestProtocolClasses()?.isEmpty == false
            #else
                let usesMockProtocol = false
            #endif
            #if DEBUG && canImport(Network) && canImport(Security)
                let usesFixture = fixtureTransport != nil
            #else
                let usesFixture = false
            #endif
            if !isLocalTarget, !usesMockProtocol, !usesFixture, !contextManager.getContext(for: task).peerAddressVerified {
                contextManager.recordSecurityViolation(for: task)
            }
        }
        if let error {
            LogManager.logError("Task completed with error: \(error.localizedDescription)")
        }
        contextManager.finish(task, error: error)
    }
}

private struct FileSinkState: @unchecked Sendable {
    var handle: FileHandle?
    var writeError: Error?
    var isClosed = false
}

private extension HardenedURLSessionDelegate {
    static func rejectsRedirectHost(_ host: String?, isLocalOrigin: Bool) -> Bool {
        guard let host else { return false }
        return IPAddress.isDisallowedLoopbackHost(host.lowercased(), allowLoopback: isLocalOrigin)
    }
}
