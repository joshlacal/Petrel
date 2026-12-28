import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

final class NetGuardSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let trustDelegate: (any URLSessionDelegate)?
    private let guards: NetGuardSessionGuards?
    private let lock = NSLock()
    private var tasks: [Int: NetGuardTaskState] = [:]
    private let metricsFallbackQueue = DispatchQueue(label: "petrel.netguard.bounded-url-session.metrics")

    init(trustDelegate: (any URLSessionDelegate)?, guards: NetGuardSessionGuards?) {
        self.trustDelegate = trustDelegate
        self.guards = guards
    }

    func register(
        task: URLSessionDataTask,
        policy: NetGuardHTTPRequestPolicy,
        checksPeer: Bool,
        target: NetGuardCompletionTarget
    ) {
        let taskID = task.taskIdentifier
        let ipv6Policy = guards?.ipv6Policy ?? .strictGlobalUnicast
        lock.withLock {
            tasks[taskID] = NetGuardTaskState(
                policy: policy,
                checksPeer: checksPeer,
                ipv6Policy: ipv6Policy,
                target: target
            )
        }
        if let deadline = policy.totalTimeout {
            scheduleTimeout(deadline, taskID: taskID, task: task)
        }
    }

    func remove(taskIdentifier: Int) {
        lock.withLock { _ = tasks.removeValue(forKey: taskIdentifier) }
    }

    func cancel(taskIdentifier: Int) {
        lock.withLock { tasks[taskIdentifier]?.cancelledByCaller = true }
    }

    #if canImport(Darwin)
        func urlSession(
            _ session: URLSession,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            if let delegate = trustDelegate, let handle = delegate.urlSession(_:didReceive:completionHandler:) {
                handle(session, challenge, completionHandler)
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        }
    #endif

    func urlSession(
        _: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let taskID = task.taskIdentifier
        let decision = lock.withLock { () -> (NetGuardRedirectPolicy, Int)? in
            guard var state = tasks[taskID] else {
                return nil
            }
            state.response = response
            state.redirects += 1
            let result = (state.policy.redirectPolicy, state.redirects)
            tasks[taskID] = state
            return result
        }
        guard let (redirectPolicy, count) = decision else {
            completionHandler(nil)
            return
        }
        handleRedirect(
            policy: redirectPolicy,
            count: count,
            request: request,
            task: task,
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let shouldCancel = lock.withLock {
            tasks[dataTask.taskIdentifier]?.recordResponse(response) ?? false
        }
        if shouldCancel {
            completionHandler(.cancel)
            dataTask.cancel()
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let shouldCancel = lock.withLock { tasks[dataTask.taskIdentifier]?.appendChunk(data) ?? false }
        if shouldCancel {
            dataTask.cancel()
        }
    }

    func urlSession(_: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let guards else {
            return
        }
        let observed = guards.peerObserver(metrics)
        lock.withLock { tasks[task.taskIdentifier]?.peers = observed }
        finishIfReady(task)
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let awaitingMetrics = lock.withLock { tasks[task.taskIdentifier]?.markCompleted(error: error) ?? false }

        if awaitingMetrics, let timeout = guards?.metricsTimeout {
            scheduleMetricsFallback(timeout, task: task)
        }
        finishIfReady(task)
    }

    private func scheduleTimeout(_ deadline: TimeInterval, taskID: Int, task: URLSessionDataTask) {
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + NetGuardDNSResolver.boundedSeconds(deadline)
        ) { [weak self, weak task] in
            guard let self else {
                return
            }
            let timedOut = self.lock.withLock { () -> Bool in
                guard self.tasks[taskID]?.completed == false else {
                    return false
                }
                if self.tasks[taskID]?.failure == nil {
                    self.tasks[taskID]?.failure = .timedOut(seconds: deadline)
                }
                return true
            }
            if timedOut {
                task?.cancel()
            }
        }
    }

    private func scheduleMetricsFallback(_ timeout: TimeInterval, task: URLSessionTask) {
        metricsFallbackQueue.asyncAfter(
            deadline: .now() + NetGuardDNSResolver.boundedSeconds(timeout)
        ) { [weak self, weak task] in
            guard let self, let task else {
                return
            }
            self.lock.withLock {
                if self.tasks[task.taskIdentifier] != nil, self.tasks[task.taskIdentifier]?.peers == nil {
                    self.tasks[task.taskIdentifier]?.peers = []
                }
            }
            self.finishIfReady(task)
        }
    }

    private func handleRedirect(
        policy: NetGuardRedirectPolicy,
        count: Int,
        request: URLRequest,
        task: URLSessionTask,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        switch policy {
        case .stopAndReturnResponse:
            completionHandler(nil)
        case let .follow(maxRedirects, validateHop):
            guard count <= maxRedirects else {
                completionHandler(nil)
                failTask(task, with: .tooManyRedirects)
                return
            }
            guard let url = request.url else {
                completionHandler(nil)
                failTask(task, with: .invalidURL)
                return
            }
            Task {
                do {
                    let validatedURL = try await validateHop(url)
                    var next = request
                    next.url = validatedURL
                    next.httpShouldHandleCookies = false
                    next.setValue(nil, forHTTPHeaderField: "Authorization")
                    next.setValue(nil, forHTTPHeaderField: "Cookie")
                    completionHandler(next)
                } catch let error as NetGuardHTTPFetchError {
                    completionHandler(nil)
                    self.failTask(task, with: error)
                } catch {
                    completionHandler(nil)
                    self.failTask(task, with: .underlying(error))
                }
            }
        }
    }

    private func failTask(_ task: URLSessionTask, with error: NetGuardHTTPFetchError) {
        lock.withLock {
            if tasks[task.taskIdentifier]?.failure == nil {
                tasks[task.taskIdentifier]?.failure = error
            }
        }
        task.cancel()
    }

    private func finishIfReady(_ task: URLSessionTask) {
        let state = lock.withLock { () -> NetGuardTaskState? in
            guard let current = tasks[task.taskIdentifier],
                  current.completed,
                  !current.checksPeer || current.peers != nil
            else {
                return nil
            }
            return tasks.removeValue(forKey: task.taskIdentifier)
        }
        guard let state else {
            return
        }
        state.target.finish(state.buildOutcome(task: task))
    }
}
