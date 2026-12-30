import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

final class NetGuardSyncWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var completed = false
    private var result: Result<NetGuardHTTPResponse, any Error>?

    func finish(_ outcome: Result<NetGuardHTTPResponse, any Error>) {
        let shouldSignal = lock.withLock { () -> Bool in
            guard !completed else {
                return false
            }
            completed = true
            result = outcome
            return true
        }
        if shouldSignal {
            semaphore.signal()
        }
    }

    func wait(timeoutSeconds: TimeInterval) -> Result<NetGuardHTTPResponse, any Error>? {
        let nanos = Int64(max(1.0, NetGuardDNSResolver.boundedSeconds(timeoutSeconds) * 1_000_000_000.0))
        if semaphore.wait(timeout: .now() + .nanoseconds(Int(clamping: nanos))) == .timedOut {
            return lock.withLock {
                if completed, let result {
                    return result
                }
                completed = true
                return nil
            }
        }
        return lock.withLock { result }
    }
}

enum NetGuardCompletionTarget {
    case async(CheckedContinuation<NetGuardHTTPResponse, any Error>)
    case sync(NetGuardSyncWaiter)

    func finish(_ outcome: Result<NetGuardHTTPResponse, any Error>) {
        switch self {
        case let .async(continuation):
            continuation.resume(with: outcome)
        case let .sync(waiter):
            waiter.finish(outcome)
        }
    }
}

struct NetGuardTaskState {
    let policy: NetGuardHTTPRequestPolicy
    let checksPeer: Bool
    let ipv6Policy: NetGuardIPv6Policy
    let target: NetGuardCompletionTarget
    var redirects = 0
    var failure: NetGuardHTTPFetchError?
    var response: URLResponse?
    var mimeType: String
    var buffer = Data()
    var truncated = false
    var stoppedAtCap = false
    var cancelledByCaller = false
    var completed = false
    var completionError: (any Error)?
    var peers: [NetGuardPeerObservation]?

    init(
        policy: NetGuardHTTPRequestPolicy,
        checksPeer: Bool,
        ipv6Policy: NetGuardIPv6Policy,
        target: NetGuardCompletionTarget
    ) {
        self.policy = policy
        self.checksPeer = checksPeer
        self.ipv6Policy = ipv6Policy
        self.target = target
        mimeType = policy.assumedMIMEType
    }

    mutating func recordResponse(_ incoming: URLResponse) -> Bool {
        response = incoming
        if let verdict = validateResponse(incoming) {
            if failure == nil {
                failure = verdict
            }
            return true
        }
        if incoming.expectedContentLength > 0 {
            buffer.reserveCapacity(min(Int(incoming.expectedContentLength), min(policy.maximumBytes, 4 * 1_048_576)))
        }
        return false
    }

    mutating func appendChunk(_ chunk: Data) -> Bool {
        guard failure == nil, !stoppedAtCap else {
            return true
        }
        let room = policy.maximumBytes - buffer.count
        if chunk.count <= room {
            buffer.append(chunk)
            return false
        }
        switch policy.oversizeBehavior {
        case .fail:
            failure = .tooLarge(limit: policy.maximumBytes)
        case .truncate:
            buffer.append(chunk.prefix(max(room, 0)))
            truncated = true
            stoppedAtCap = true
        }
        return true
    }

    mutating func markCompleted(error: (any Error)?) -> Bool {
        completed = true
        if let error, !stoppedAtCap {
            completionError = error
            let shouldTruncate = !cancelledByCaller
                && policy.oversizeBehavior == .truncate
                && !buffer.isEmpty
                && failure == nil
            if shouldTruncate {
                truncated = true
            }
        }
        return checksPeer && peers == nil
    }

    func buildOutcome(task: URLSessionTask) -> Result<NetGuardHTTPResponse, any Error> {
        if cancelledByCaller {
            return .failure(CancellationError())
        }
        if let failure {
            return .failure(failure)
        }
        if let error = completionError, !truncated {
            return .failure(NetGuardHTTPFetchError.underlying(error))
        }
        if checksPeer, !NetGuardPeerObservation.allPublic(peers ?? [], ipv6Policy: ipv6Policy) {
            return .failure(NetGuardHTTPFetchError.blockedHost(task.originalRequest?.url?.host ?? ""))
        }
        guard let http = (response ?? task.response) as? HTTPURLResponse else {
            return .failure(NetGuardHTTPFetchError.nonHTTPResponse)
        }
        guard let finalURL = http.url ?? task.originalRequest?.url else {
            return .failure(NetGuardHTTPFetchError.invalidURL)
        }
        return .success(NetGuardHTTPResponse(
            data: buffer,
            response: http,
            finalURL: finalURL,
            mimeType: mimeType,
            wasTruncated: truncated
        ))
    }

    private mutating func validateResponse(_ incoming: URLResponse) -> NetGuardHTTPFetchError? {
        guard let http = incoming as? HTTPURLResponse else {
            return .nonHTTPResponse
        }
        if policy.requireSuccessStatus, !(200 ... 299).contains(http.statusCode) {
            return .httpStatus(http.statusCode)
        }
        let detectedType = (http.mimeType ?? policy.assumedMIMEType).lowercased()
        mimeType = detectedType
        guard policy.accepts(mimeType: detectedType) else {
            return .unsupportedContent(detectedType)
        }
        if policy.oversizeBehavior == .fail, http.expectedContentLength > Int64(policy.maximumBytes) {
            return .tooLarge(limit: policy.maximumBytes)
        }
        return nil
    }
}
