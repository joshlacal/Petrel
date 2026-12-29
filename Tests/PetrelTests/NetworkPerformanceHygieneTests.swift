import Dispatch
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
#if canImport(Compression)
    import Compression
#endif
@testable import Petrel
import SwiftCBOR
import Synchronization
import Testing

private actor Counter {
    var count = 0
    func increment() {
        count += 1
    }

    func get() -> Int {
        count
    }
}

private actor Flag {
    var value = false
    func setTrue() {
        value = true
    }

    func get() -> Bool {
        value
    }
}

@Suite("Network Performance Hygiene Tests", .serialized)
struct NetworkPerformanceHygieneTests {
    // MARK: - Task 8: RequestDeduplicator Tests

    @Test("RequestDeduplicator deduplicates concurrent GET requests under the same auth identity")
    func requestDeduplicatorCoalescesConcurrentGETsSameAuth() async throws {
        let deduplicator = RequestDeduplicator()
        let url = try #require(URL(string: "https://bsky.social/xrpc/app.bsky.actor.getProfile"))

        var request1 = URLRequest(url: url)
        request1.httpMethod = "GET"
        var request2 = URLRequest(url: url)
        request2.httpMethod = "GET"

        let counter = Counter()

        // Launch two concurrent requests for the exact same GET URL with the same auth identity
        async let first = deduplicator.deduplicate(request: request1, authIdentity: "did:plc:user1") {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 50_000_000) // 50ms
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("response".utf8), response)
        }

        async let second = deduplicator.deduplicate(request: request2, authIdentity: "did:plc:user1") {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 50_000_000)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("response".utf8), response)
        }

        let (res1, res2) = try await (first, second)
        #expect(res1.0 == Data("response".utf8))
        #expect(res2.0 == Data("response".utf8))
        // Only one work closure should have been executed
        let executed = await counter.get()
        #expect(executed == 1)
    }

    @Test("Finding 4 Regression: Concurrent GETs under different account identities must NOT coalesce")
    func requestDeduplicatorDoesNotCoalesceDifferentAccounts() async throws {
        let deduplicator = RequestDeduplicator()
        let url = try #require(URL(string: "https://bsky.social/xrpc/app.bsky.actor.getProfile"))

        var request1 = URLRequest(url: url)
        request1.httpMethod = "GET"
        var request2 = URLRequest(url: url)
        request2.httpMethod = "GET"

        let counter = Counter()

        // Launch two concurrent requests for the same URL but different accounts
        async let first = deduplicator.deduplicate(request: request1, authIdentity: "did:plc:accountA") {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 20_000_000)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("accountA_profile".utf8), response)
        }

        async let second = deduplicator.deduplicate(request: request2, authIdentity: "did:plc:accountB") {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 20_000_000)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("accountB_profile".utf8), response)
        }

        let (res1, res2) = try await (first, second)
        #expect(res1.0 == Data("accountA_profile".utf8))
        #expect(res2.0 == Data("accountB_profile".utf8))
        // Both work closures must execute independently - no cross-account response leak
        let executed = await counter.get()
        #expect(executed == 2)
    }

    @Test("Finding 4 Regression: Authenticated vs Unauthenticated concurrent GETs must NOT coalesce")
    func requestDeduplicatorDoesNotCoalesceAuthAndUnauth() async throws {
        let deduplicator = RequestDeduplicator()
        let url = try #require(URL(string: "https://bsky.social/xrpc/app.bsky.feed.getTimeline"))

        var request1 = URLRequest(url: url)
        request1.httpMethod = "GET"
        var request2 = URLRequest(url: url)
        request2.httpMethod = "GET"

        let counter = Counter()

        // One unauthenticated (nil authIdentity), one authenticated
        async let first = deduplicator.deduplicate(request: request1, authIdentity: nil) {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 20_000_000)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("public_feed".utf8), response)
        }

        async let second = deduplicator.deduplicate(request: request2, authIdentity: "did:plc:user1") {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 20_000_000)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("authed_feed".utf8), response)
        }

        let (res1, res2) = try await (first, second)
        #expect(res1.0 == Data("public_feed".utf8))
        #expect(res2.0 == Data("authed_feed".utf8))
        let executed = await counter.get()
        #expect(executed == 2)
    }

    @Test("Finding 1: RequestKey rejects lowercase 'get' and preserves exact case matching")
    func requestKeyRejectsLowercaseMethod() {
        let getKey = RequestDeduplicator.RequestKey(
            method: "GET",
            url: "https://bsky.social/xrpc/test",
            authIdentity: "did:plc:user1"
        )
        #expect(getKey != nil)
        #expect(getKey?.method == "GET")

        let lowerGetKey = RequestDeduplicator.RequestKey(
            method: "get",
            url: "https://bsky.social/xrpc/test",
            authIdentity: "did:plc:user1"
        )
        // Fixed code rejects non-exact lowercase method; old uppercasing code normalized and accepted it
        #expect(lowerGetKey == nil)
    }

    @Test("Finding 1: Distinct HTTP methods (HEAD vs GET) to same URL do not coalesce")
    func requestDeduplicatorDoesNotCoalesceDistinctMethods() async throws {
        let deduplicator = RequestDeduplicator()
        let url = try #require(URL(string: "https://bsky.social/xrpc/test"))

        var request1 = URLRequest(url: url)
        request1.httpMethod = "HEAD"

        var request2 = URLRequest(url: url)
        request2.httpMethod = "GET"

        let counter = Counter()

        async let first = deduplicator.deduplicate(request: request1, authIdentity: "did:plc:user1") {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 20_000_000)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("head".utf8), response)
        }

        async let second = deduplicator.deduplicate(request: request2, authIdentity: "did:plc:user1") {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 20_000_000)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("get".utf8), response)
        }

        let (res1, res2) = try await (first, second)
        #expect(res1.0 == Data("head".utf8))
        #expect(res2.0 == Data("get".utf8))
        let executed = await counter.get()
        #expect(executed == 2)
    }

    @Test("RequestDeduplicator does not deduplicate POST requests")
    func requestDeduplicatorDoesNotDeduplicatePOST() async throws {
        let deduplicator = RequestDeduplicator()
        let url = try #require(URL(string: "https://bsky.social/xrpc/com.atproto.repo.createRecord"))

        var request1 = URLRequest(url: url)
        request1.httpMethod = "POST"
        request1.httpBody = Data("{\"text\":\"hello\"}".utf8)

        var request2 = URLRequest(url: url)
        request2.httpMethod = "POST"
        request2.httpBody = Data("{\"text\":\"hello\"}".utf8)

        let counter = Counter()

        // Launch two concurrent POST requests with identical URLs and bodies
        async let first = deduplicator.deduplicate(request: request1) {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 20_000_000)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("post1".utf8), response)
        }

        async let second = deduplicator.deduplicate(request: request2) {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 20_000_000)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("post2".utf8), response)
        }

        let (res1, res2) = try await (first, second)
        #expect(res1.0 == Data("post1".utf8))
        #expect(res2.0 == Data("post2".utf8))
        // Both work closures must have executed
        let executed = await counter.get()
        #expect(executed == 2)
    }

    @Test("RequestDeduplicator isRequestInFlight behavior")
    func requestDeduplicatorInFlightStatus() async throws {
        let deduplicator = RequestDeduplicator()
        let getURL = try #require(URL(string: "https://bsky.social/xrpc/test"))
        var getReq = URLRequest(url: getURL)
        getReq.httpMethod = "GET"

        let postURL = try #require(URL(string: "https://bsky.social/xrpc/test"))
        var postReq = URLRequest(url: postURL)
        postReq.httpMethod = "POST"

        #expect(await deduplicator.isRequestInFlight(getReq) == false)
        #expect(await deduplicator.isRequestInFlight(postReq) == false)
    }

    // MARK: - Task 8: HardenedURLSessionDelegate Tests

    // The task-level auth-challenge delegate method (and this parameterless
    // URLAuthenticationChallenge initializer) only exist on Darwin Foundation.
    #if canImport(Darwin)
        @Test("HardenedURLSessionDelegate delivers auth challenges to task-level handler without session-level shadowing")
        func hardenedDelegateTLSChallengeDefaultHandling() async throws {
            let delegate = HardenedURLSessionDelegate()
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }

            #expect(!delegate.handlesSessionAuthenticationChallenges)

            let task = try session.dataTask(with: #require(URL(string: "https://pds.example.com/xrpc/test")))
            let challenge = URLAuthenticationChallenge()
            let flag = Flag()
            delegate.urlSession(session, task: task, didReceive: challenge) { disposition, credential in
                #expect(disposition == .performDefaultHandling)
                #expect(credential == nil)
                Task {
                    await flag.setTrue()
                }
            }
            try await Task.sleep(nanoseconds: 10_000_000)
            let wasHandled = await flag.get()
            #expect(wasHandled == true)
        }
    #endif

    // MARK: - Task 7: NetworkService URL Validation and SSRF Mitigation Tests

    @Test("NetworkService blocks private IP addresses and IPv4-mapped IPv6")
    func networkServiceBlocksPrivateIPs() async throws {
        try await withSerializedStorageOverrideTest {
            let service = try NetworkService(baseURL: #require(URL(string: "https://bsky.social")))

            let privateURLs = [
                "http://10.0.0.1/xrpc/test",
                "http://192.168.1.1/xrpc/test",
                "http://172.16.0.1/xrpc/test",
                "http://169.254.1.1/xrpc/test",
                "http://0.0.0.0/xrpc/test",
                "http://255.255.255.255/xrpc/test",
                "https://[::ffff:127.0.0.1]/xrpc/test",
                "https://[::ffff:7f00:1]/xrpc/test",
                "https://[::ffff:10.0.0.1]/xrpc/test",
            ]

            for urlString in privateURLs {
                do {
                    _ = try await service.createURLRequest(
                        endpoint: urlString,
                        method: "GET",
                        headers: [:],
                        body: nil,
                        queryItems: nil
                    )
                    Issue.record("Expected securityViolation for \(urlString), but request creation succeeded")
                } catch let error as NetworkError {
                    guard case .securityViolation = error else {
                        Issue.record("Expected .securityViolation for \(urlString), got \(error)")
                        continue
                    }
                } catch {
                    Issue.record("Unexpected error type for \(urlString): \(error)")
                }
            }
        }
    }

#if DEBUG
    @Test("NetworkService creates request for legitimate hostnames")
    func networkServiceValidatesLegitimateHost() async throws {
        try await withSerializedStorageOverrideTest {
            NetworkService.dnsResolverOverride = { host in
                if host == "bsky.social" {
                    return ["104.244.42.1"]
                }
                return nil
            }
            defer {
                NetworkService.dnsResolverOverride = nil
            }

            let service = try NetworkService(baseURL: #require(URL(string: "https://bsky.social")))

            let req1 = try await service.createURLRequest(
                endpoint: "https://bsky.social/xrpc/app.bsky.actor.getProfile",
                method: "GET",
                headers: [:],
                body: nil,
                queryItems: nil
            )
            #expect(req1.url?.host == "bsky.social")
        }
    }

    @Test("Finding 2: In-flight DNS resolution cancellation propagates CancellationError promptly")
    func networkServiceCancellationPropagates() async throws {
        try await withSerializedStorageOverrideTest {
            let cancellationHost = "cancellation-test.bsky.social"
            let enteredOperation = AsyncBarrier()
            // The lookup stays blocked until the test lets it go, after the caller has already
            // returned. "Promptly" is proven by order, not by a clock: the caller cannot have
            // waited for a lookup that had not finished. (A time bound here failed whenever a CI
            // runner froze the process.)
            let lookupReleased = Mutex(false)

            NetworkService.dnsResolutionHook = { host, _ in
                guard host == cancellationHost else { return }
                enteredOperation.signal()
                while !lookupReleased.withLock({ $0 }) {
                    Thread.sleep(forTimeInterval: 0.002)
                }
            }
            defer {
                lookupReleased.withLock { $0 = true }
                NetworkService.dnsResolutionHook = nil
            }

            let targetURL = try #require(URL(string: "https://\(cancellationHost)/xrpc/app.bsky.actor.getProfile"))
            let task = Task {
                try await NetworkService.validateAndResolveURL(targetURL)
            }

            // Wait until the BlockOperation has actually been dequeued and started.
            try await enteredOperation.waitUntilSignaled()

            // Cancel while the operation is running on dnsResolutionQueue, and blocked there.
            task.cancel()

            let completionBarrier = AsyncBarrier()
            let resultHolder = Mutex<(result: Result<Set<String>, any Error>?, lookupStillBlocked: Bool)>((nil, false))

            Task {
                let result: Result<Set<String>, any Error>
                do {
                    result = try .success(await task.value)
                } catch {
                    result = .failure(error)
                }
                let blocked = !lookupReleased.withLock { $0 }
                resultHolder.withLock { $0 = (result, blocked) }
                completionBarrier.signal()
            }

            let completed = try await completionBarrier.wait()
            #expect(completed, "Timed out waiting for cancelled DNS resolution to complete")
            guard completed else { return }
            let (result, lookupStillBlocked) = resultHolder.withLock { $0 }
            #expect(lookupStillBlocked, "The caller returned only after the DNS lookup ended")
            switch result {
            case .failure(is CancellationError):
                break
            case let .failure(error):
                Issue.record("Expected CancellationError, but got: \(error)")
            case .success:
                Issue.record("Expected CancellationError, but task.value completed successfully")
            case nil:
                Issue.record("Task result was missing")
            }
        }
    }
#endif

    // MARK: - Task N1: Byte Ceilings and Stream Bounds Tests

    @Test("ContentDecoding framing heuristic handles declared-gzip-but-already-decoded payloads and wire limits")
    func contentDecodingFramingHeuristic() throws {
        let limits = NetworkResponseLimits(
            maximumWireBytes: 1000,
            maximumDecodedBytes: 5000,
            maximumExpansionRatio: 10,
            maximumDiagnosticBytes: 100
        )

        // 1. Declared gzip but already decoded by URLSession (starts with ASCII '{') passes through unmodified
        let jsonText = #"{"status":"already-decoded"}"#
        let jsonData = Data(jsonText.utf8)
        let uncompressed = try ContentDecoding.decompressIfNeeded(jsonData, contentEncoding: "gzip", limits: limits)
        #expect(uncompressed == jsonData)

        // 2. Wire bytes exceeding limit throws responseLimitExceeded
        let oversizedWire = Data(repeating: 0x41, count: 1001)
        #expect(throws: NetworkError.self) {
            try ContentDecoding.decompressIfNeeded(oversizedWire, contentEncoding: nil, limits: limits)
        }

        // 3. Exact boundary equal for wire is admitted
        let exactWire = Data(repeating: 0x41, count: 1000)
        #expect(throws: Never.self) {
            let result = try ContentDecoding.decompressIfNeeded(exactWire, contentEncoding: nil, limits: limits)
            #expect(result.count == 1000)
        }
    }

    @Test("A Brotli or deflate body URLSession already decoded passes through; a broken stream does not")
    func contentDecodingPassesThroughAlreadyDecodedText() throws {
        let limits = NetworkResponseLimits(
            maximumWireBytes: 1000,
            maximumDecodedBytes: 200,
            maximumExpansionRatio: 10,
            maximumDiagnosticBytes: 100
        )
        let html = Data("<!doctype html><title>Not found</title>".utf8)
        let did = Data("did:plc:ewvi7nxzyoun6zhxrhs64oiz\n".utf8)

        // Neither format has a signature, so text that does not decode was decoded already.
        for encoding in ["br", "deflate"] {
            #expect(try ContentDecoding.decompressIfNeeded(html, contentEncoding: encoding, limits: limits) == html)
            #expect(try ContentDecoding.decompressIfNeeded(did, contentEncoding: encoding, limits: limits) == did)
        }

        // Bytes that are neither a valid stream nor text are still refused.
        let garbage = Data([0xFF, 0xFE, 0xFD, 0xFC, 0xFB, 0xFA, 0xF9, 0xF8])
        #expect(throws: NetworkError.self) {
            try ContentDecoding.decompressIfNeeded(garbage, contentEncoding: "br", limits: limits)
        }
        // A body labelled gzip that lacks the gzip signature is passed through by the framing
        // check already; one that has it and does not decode is refused.
        #expect(throws: NetworkError.self) {
            try ContentDecoding.decompressIfNeeded(Data([0x1F, 0x8B, 0x08, 0x00, 0x41, 0x41]), contentEncoding: "gzip", limits: limits)
        }
        // Passing through does not lift the decoded-size limit.
        let large = Data(String(repeating: "<p>", count: 100).utf8)
        #expect(throws: NetworkError.self) {
            try ContentDecoding.decompressIfNeeded(large, contentEncoding: "br", limits: limits)
        }
    }

#if DEBUG
    @Test("Step 7: WebSocket subscription stream drops overflow with typed error")
    func subscriptionStreamOverflowTermination() async throws {
        try await withSerializedStorageOverrideTest {
            struct TestSubMessage: Codable, Sendable {
                let seq: Int
            }

            // Construct a valid ATProto WebSocket frame
            let headerCBOR: CBOR = .map([
                .utf8String("op"): .unsignedInt(1),
                .utf8String("t"): .utf8String("#commit"),
            ])
            let payloadCBOR: CBOR = .map([
                .utf8String("seq"): .unsignedInt(42),
            ])
            let frameBytes = Data(headerCBOR.encode() + payloadCBOR.encode())

            final class MockOverflowWebSocketTask: WebSocketTaskProtocol, @unchecked Sendable {
                private let frameData: Data
                private let sentCount = Mutex<Int>(0)
                private let terminated: AsyncBarrier

                init(frameData: Data, terminated: AsyncBarrier) {
                    self.frameData = frameData
                    self.terminated = terminated
                }

                func resume() {}

                func receive() async throws -> URLSessionWebSocketTask.Message {
                    let current = sentCount.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if current <= 1005 {
                        return .data(frameData)
                    } else {
                        // Sleep to prevent infinite loop after buffer overflows
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                        return .data(frameData)
                    }
                }

                func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
                    terminated.signal()
                }
            }

            NetworkService.dnsResolverOverride = { host in
                if host == "pds.example.com" {
                    return ["93.184.216.34"]
                }
                return nil
            }
            let terminated = AsyncBarrier()
            NetworkService.webSocketTaskOverride = { _ in
                MockOverflowWebSocketTask(frameData: frameBytes, terminated: terminated)
            }
            defer {
                NetworkService.dnsResolverOverride = nil
                NetworkService.webSocketTaskOverride = nil
            }

            let service = try NetworkService(baseURL: #require(URL(string: "https://pds.example.com")))
            let stream: AsyncThrowingStream<TestSubMessage, Error> = try await service.subscribe(
                endpoint: "com.atproto.sync.subscribeRepos",
                parameters: nil
            )
            // Hold consumption until overflow is observed, independently of scheduler speed.
            try await terminated.waitUntilSignaled()
            var caughtOverflow = false
            do {
                for try await _ in stream {
                    // Drain the already-full buffer before its terminal error.
                }
            } catch let error as NetworkError {
                if case .streamOverflow = error {
                    caughtOverflow = true
                }
            } catch {
                Issue.record("Unexpected error: \(error)")
            }

            #expect(caughtOverflow, "Expected NetworkService.subscribe to terminate throwing NetworkError.streamOverflow on drop")
        }
    }

    private final class BlockingDecodeGate: Sendable {
        let entered = AsyncBarrier()
        private let releaseSemaphore = DispatchSemaphore(value: 0)
        private let finished = Mutex<Bool>(false)

        func waitForRelease() {
            entered.signal()
            _ = releaseSemaphore.wait(timeout: .now() + 5)
            finished.withLock { $0 = true }
        }

        func release() {
            releaseSemaphore.signal()
        }

        var isFinished: Bool {
            finished.withLock { $0 }
        }
    }

    private static let blockingDecodeGate = Mutex<BlockingDecodeGate?>(nil)

    private struct BlockingDecodeMessage: Codable, Sendable {
        let seq: Int
        let time: Date

        private enum CodingKeys: String, CodingKey {
            case seq
            case time
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            seq = try container.decode(Int.self, forKey: .seq)
            time = try container.decode(Date.self, forKey: .time)
            if let gate = NetworkPerformanceHygieneTests.blockingDecodeGate.withLock({ $0 }) {
                gate.waitForRelease()
            }
        }
    }

    @Test("Step 7b: WebSocket subscription receive and decode loop does not block NetworkService actor")
    func subscriptionReceiveAndDecodeDoesNotBlockNetworkServiceActor() async throws {
        try await withSerializedStorageOverrideTest {
            let headerCBOR: CBOR = .map([
                .utf8String("op"): .unsignedInt(1),
                .utf8String("t"): .utf8String("#commit"),
            ])
            let payloadCBOR: CBOR = .map([
                .utf8String("seq"): .unsignedInt(7),
                .utf8String("time"): .utf8String("2026-12-10T12:34:56Z"),
            ])
            let frameBytes = Data(headerCBOR.encode() + payloadCBOR.encode())

            final class MockBlockingReceiveWebSocketTask: WebSocketTaskProtocol, Sendable {
                private let frameData: Data
                private let callCount = Mutex<Int>(0)
                let secondReceiveEntered = AsyncBarrier()
                let receiveTaskCancelled = AsyncBarrier()
                let webSocketCancelled = AsyncBarrier()

                init(frameData: Data) {
                    self.frameData = frameData
                }

                func resume() {}

                func receive() async throws -> URLSessionWebSocketTask.Message {
                    let count = callCount.withLock { current -> Int in
                        current += 1
                        return current
                    }
                    if count == 1 {
                        return .data(frameData)
                    }
                    secondReceiveEntered.signal()
                    return try await withTaskCancellationHandler {
                        try await Task.sleep(nanoseconds: 5_000_000_000)
                        throw URLError(.cancelled)
                    } onCancel: {
                        receiveTaskCancelled.signal()
                    }
                }

                func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
                    webSocketCancelled.signal()
                }
            }

            let gate = BlockingDecodeGate()
            Self.blockingDecodeGate.withLock { $0 = gate }
            let mockTask = MockBlockingReceiveWebSocketTask(frameData: frameBytes)

            NetworkService.dnsResolverOverride = { host in
                if host == "pds.example.com" {
                    return ["93.184.216.34"]
                }
                return nil
            }
            NetworkService.webSocketTaskOverride = { _ in mockTask }
            defer {
                gate.release()
                Self.blockingDecodeGate.withLock { $0 = nil }
                NetworkService.dnsResolverOverride = nil
                NetworkService.webSocketTaskOverride = nil
            }

            let service = try NetworkService(baseURL: #require(URL(string: "https://pds.example.com")))
            let stream: AsyncThrowingStream<BlockingDecodeMessage, Error> = try await service.subscribe(
                endpoint: "com.atproto.sync.subscribeRepos",
                parameters: nil
            )

            // Wait until the background decode loop is actively blocked inside BlockingDecodeMessage.init(from:).
            try await gate.entered.waitUntilSignaled()

            // Actor-isolated work on the same NetworkService must complete immediately while decoding is blocked.
            await service.setUserAgent("ConcurrentCheck/1.0")
            #expect(
                !gate.isFinished,
                "Expected actor-isolated NetworkService call to complete while subscription frame decoding is still in progress"
            )

            // Release frame decoding and verify the decoded message (including ISO-8601 Date) arrives.
            gate.release()
            let firstMessage = AsyncBarrier()
            let receivedMessage = Mutex<BlockingDecodeMessage?>(nil)
            let consumer = Task {
                for try await message in stream {
                    receivedMessage.withLock { $0 = message }
                    firstMessage.signal()
                }
            }

            try await firstMessage.waitUntilSignaled()
            let decoded = try #require(receivedMessage.withLock { $0 })
            #expect(decoded.seq == 7)
            #expect(decoded.time == Date(timeIntervalSince1970: 1_796_906_096))

            // Cancelling the stream consumer must cancel both the detached receive task and the underlying WebSocket task.
            try await mockTask.secondReceiveEntered.waitUntilSignaled()
            consumer.cancel()
            try await mockTask.receiveTaskCancelled.waitUntilSignaled()
            try await mockTask.webSocketCancelled.waitUntilSignaled()
            _ = try? await consumer.value
        }
    }
#endif

    @Test("Server-trust revalidation uses the delegate async resolver seam")
    func serverTrustRevalidationSeam() async throws {
        let url = try #require(URL(string: "https://pds.example.com/xrpc/test"))
        let cases: [(String, @Sendable (String) async throws -> [String], Bool)] = [
            ("matching approved addresses", { _ in ["93.184.216.34"] }, true),
            ("different public addresses with intersection", { _ in ["93.184.216.34", "93.184.216.35"] }, true),
            ("fully disjoint public addresses", { _ in ["93.184.216.35"] }, true),
            ("private rebinding", { _ in ["10.0.0.1"] }, false),
            ("resolver failure", { _ in throw URLError(.cannotFindHost) }, false),
        ]
        for (_, resolver, expected) in cases {
            let delegate = HardenedURLSessionDelegate(resolver: resolver)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let task = session.dataTask(with: url)
            delegate.contextManager.register(task) { _ in }
            delegate.contextManager.setApprovedAddresses(["93.184.216.34"], for: task)
            #expect(await delegate.serverTrustIsApproved(for: task, host: "pds.example.com") == expected)
        }
    }

    private enum TestCBORHelper {
        static func header(major: UInt8, argument: UInt64) -> Data {
            let prefix = major << 5
            var result = Data()
            switch argument {
            case 0 ..< 24:
                result.append(prefix | UInt8(argument))
            case 24 ... UInt64(UInt8.max):
                result.append(prefix | 24)
                result.append(UInt8(argument))
            case (UInt64(UInt8.max) + 1) ... UInt64(UInt16.max):
                result.append(prefix | 25)
                var value = UInt16(argument).bigEndian
                result.append(Data(bytes: &value, count: MemoryLayout<UInt16>.size))
            case (UInt64(UInt16.max) + 1) ... UInt64(UInt32.max):
                result.append(prefix | 26)
                var value = UInt32(argument).bigEndian
                result.append(Data(bytes: &value, count: MemoryLayout<UInt32>.size))
            default:
                result.append(prefix | 27)
                var value = argument.bigEndian
                result.append(Data(bytes: &value, count: MemoryLayout<UInt64>.size))
            }
            return result
        }

        static func uint(_ value: UInt64) -> Data {
            header(major: 0, argument: value)
        }

        static func text(_ value: String) -> Data {
            let utf8 = Data(value.utf8)
            return header(major: 3, argument: UInt64(utf8.count)) + utf8
        }

        static func map(_ pairs: [(String, Data)]) -> Data {
            let sorted = pairs.sorted { a, b in
                let aBytes = a.0.utf8
                let bBytes = b.0.utf8
                if aBytes.count != bBytes.count {
                    return aBytes.count < bBytes.count
                }
                return aBytes.lexicographicallyPrecedes(bBytes)
            }
            return sorted.reduce(header(major: 5, argument: UInt64(sorted.count))) { $0 + text($1.0) + $1.1 }
        }
    }

#if DEBUG
    // MARK: - Task N3: Swift Network Facade Parser, Stream, and Security Failure Integration Tests

    private final class MockSubscriptionWebSocketTask: WebSocketTaskProtocol, @unchecked Sendable {
        private let message: URLSessionWebSocketTask.Message
        private let sent = Mutex<Bool>(false)
        private let onCancel: (@Sendable () -> Void)?

        init(message: URLSessionWebSocketTask.Message, onCancel: (@Sendable () -> Void)? = nil) {
            self.message = message
            self.onCancel = onCancel
        }

        func resume() {}

        func receive() async throws -> URLSessionWebSocketTask.Message {
            let alreadySent = sent.withLock { isSent -> Bool in
                let prev = isSent
                isSent = true
                return prev
            }
            if !alreadySent {
                return message
            } else {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                throw URLError(.cancelled)
            }
        }

        func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            onCancel?()
        }
    }

    private static func runSubscriptionWithTask<Message: Codable & Sendable>(
        task: any WebSocketTaskProtocol,
        endpoint: String = "com.atproto.sync.subscribeRepos"
    ) async throws -> Result<[Message], Error> {
        return try await withSerializedStorageOverrideTest {
            NetworkService.dnsResolverOverride = { host in
                if host == "pds.example.com" { return ["93.184.216.34"] }
                return nil
            }
            NetworkService.webSocketTaskOverride = { _ in
                task
            }
            defer {
                NetworkService.dnsResolverOverride = nil
                NetworkService.webSocketTaskOverride = nil
            }

            let service = NetworkService(baseURL: URL(string: "https://pds.example.com")!)
            let stream: AsyncThrowingStream<Message, Error> = try await service.subscribe(
                endpoint: endpoint,
                parameters: nil
            )

            var items: [Message] = []
            do {
                for try await item in stream {
                    items.append(item)
                }
                return .success(items)
            } catch {
                return .failure(error)
            }
        }
    }

    @Test("Facade: Subscription frame with unsigned integer exceeding Int.max throws typed NetworkError.invalidResponse")
    func subscriptionWideUnsignedIntegerThrowsTypedError() async throws {
        struct TestSubMessage: Codable, Sendable {
            let seq: Int
        }

        let headerCBOR: CBOR = .map([
            .utf8String("op"): .unsignedInt(1),
            .utf8String("t"): .utf8String("#commit"),
        ])
        let payloadCBOR: CBOR = .map([
            .utf8String("seq"): .unsignedInt(UInt64.max),
        ])
        let frameBytes = Data(headerCBOR.encode() + payloadCBOR.encode())
        let task = MockSubscriptionWebSocketTask(message: .data(frameBytes))

        let result: Result<[TestSubMessage], Error> = try await Self.runSubscriptionWithTask(task: task)
        guard case let .failure(error) = result else {
            Issue.record("Expected subscription to fail on wide unsigned integer, but succeeded")
            return
        }
        guard let networkError = error as? NetworkError,
              case let .invalidResponse(description) = networkError,
              description.contains("exceeds Int.max")
        else {
            Issue.record("Expected NetworkError.invalidResponse with 'exceeds Int.max', got: \(error)")
            return
        }
    }

    @Test("Facade: Subscription frame with negative integer underflow throws typed NetworkError.invalidResponse")
    func subscriptionNegativeIntegerUnderflowThrowsTypedError() async throws {
        struct TestSubMessage: Codable, Sendable {
            let seq: Int
        }

        let header = TestCBORHelper.map([
            ("op", TestCBORHelper.uint(1)),
            ("t", TestCBORHelper.text("#commit")),
        ])
        let payloadUnderflow = TestCBORHelper.map([
            ("seq", TestCBORHelper.header(major: 1, argument: UInt64.max)),
        ])
        let frameBytes = header + payloadUnderflow
        let task = MockSubscriptionWebSocketTask(message: .data(frameBytes))

        let result: Result<[TestSubMessage], Error> = try await Self.runSubscriptionWithTask(task: task)
        guard case let .failure(error) = result else {
            Issue.record("Expected subscription to fail on negative integer underflow, but succeeded")
            return
        }
        guard let networkError = error as? NetworkError,
              case let .invalidResponse(description) = networkError,
              description.contains("underflows Int.min") || description.contains("exceeds Int64 boundary")
        else {
            Issue.record("Expected NetworkError.invalidResponse with underflow description, got: \(error)")
            return
        }
    }

    @Test("Facade: Subscription frame exceeding CBOR depth limit (>64) throws typed NetworkError.invalidResponse")
    func subscriptionParserDepthLimitExceededThrowsTypedError() async throws {
        struct TestSubMessage: Codable, Sendable {
            let seq: Int
        }

        let headerCBOR: CBOR = .map([
            .utf8String("op"): .unsignedInt(1),
            .utf8String("t"): .utf8String("#commit"),
        ])
        var nested: CBOR = .utf8String("leaf")
        for _ in 0 ..< 70 {
            nested = .array([nested])
        }
        let payloadCBOR: CBOR = .map([
            .utf8String("data"): nested,
        ])
        let frameBytes = Data(headerCBOR.encode() + payloadCBOR.encode())
        let task = MockSubscriptionWebSocketTask(message: .data(frameBytes))

        let result: Result<[TestSubMessage], Error> = try await Self.runSubscriptionWithTask(task: task)
        guard case let .failure(error) = result else {
            Issue.record("Expected subscription to fail on CBOR depth limit, but succeeded")
            return
        }
        guard let networkError = error as? NetworkError,
              case let .invalidResponse(description) = networkError,
              description.contains("CBOR preflight failed")
        else {
            Issue.record("Expected NetworkError.invalidResponse with preflight failure description, got: \(error)")
            return
        }
    }

    @Test("Facade: Subscription server error frame (op == -1) surfaces typed EventStreamError")
    func subscriptionServerErrorFrameThrowsTypedError() async throws {
        struct TestSubMessage: Codable, Sendable {
            let seq: Int
        }

        // A real error frame: header {"op": -1} is a1 62 6f 70 20 on the wire, with no `t`.
        let headerCBOR: CBOR = .map([
            .utf8String("op"): .negativeInt(0),
        ])
        #expect(headerCBOR.encode() == [0xA1, 0x62, 0x6F, 0x70, 0x20])
        let payloadCBOR: CBOR = .map([
            .utf8String("error"): .utf8String("ConsumerTooSlow"),
            .utf8String("message"): .utf8String("Stream consumer too slow"),
        ])
        let frameBytes = Data(headerCBOR.encode() + payloadCBOR.encode())
        let task = MockSubscriptionWebSocketTask(message: .data(frameBytes))

        let result: Result<[TestSubMessage], Error> = try await Self.runSubscriptionWithTask(task: task)
        guard case let .failure(error) = result else {
            Issue.record("Expected subscription to fail on server error frame, but succeeded")
            return
        }
        #expect(error as? EventStreamError == .consumerTooSlow(message: "Stream consumer too slow"))
    }

    @Test("Facade: Subscription unexpected text frame fails closed with typed NetworkError.invalidResponse and cancels task")
    func subscriptionUnexpectedTextFrameThrowsTypedError() async throws {
        struct TestSubMessage: Codable, Sendable {
            let seq: Int
        }

        let cancelled = Mutex<Bool>(false)
        let task = MockSubscriptionWebSocketTask(
            message: .string("{\"unexpected\": \"text_frame\"}"),
            onCancel: { cancelled.withLock { $0 = true } }
        )

        let result: Result<[TestSubMessage], Error> = try await Self.runSubscriptionWithTask(task: task)
        guard case let .failure(error) = result else {
            Issue.record("Expected subscription to fail on unexpected text frame, but succeeded")
            return
        }
        guard let networkError = error as? NetworkError,
              case let .invalidResponse(description) = networkError,
              description.contains("Unexpected text frame")
        else {
            Issue.record("Expected NetworkError.invalidResponse for unexpected text frame, got: \(error)")
            return
        }
        #expect(cancelled.withLock { $0 }, "Expected underlying webSocketTask to be cancelled on text frame rejection")
    }

    @Test("Facade: Subscription payload schema mismatch propagates typed DecodingError and cancels task")
    func subscriptionPayloadSchemaMismatchThrowsTypedDecodingError() async throws {
        struct TestSubMessage: Codable, Sendable {
            let requiredField: String
        }

        let headerCBOR: CBOR = .map([
            .utf8String("op"): .unsignedInt(1),
            .utf8String("t"): .utf8String("#commit"),
        ])
        let payloadCBOR: CBOR = .map([
            .utf8String("wrongField"): .utf8String("value"),
        ])
        let frameBytes = Data(headerCBOR.encode() + payloadCBOR.encode())
        let cancelled = Mutex<Bool>(false)
        let task = MockSubscriptionWebSocketTask(
            message: .data(frameBytes),
            onCancel: { cancelled.withLock { $0 = true } }
        )

        let result: Result<[TestSubMessage], Error> = try await Self.runSubscriptionWithTask(task: task)
        guard case let .failure(error) = result else {
            Issue.record("Expected subscription to fail on schema mismatch, but succeeded")
            return
        }
        #expect(error is DecodingError, "Expected DecodingError to be thrown rather than swallowed, got \(error)")
        #expect(cancelled.withLock { $0 }, "Expected underlying webSocketTask to be cancelled on decode error")
    }

    @Test("Facade: Subscription cancelled due to delegate security violation surfaces typed NetworkError.securityViolation")
    func subscriptionSecurityViolationSurfacesTypedError() async throws {
        try await withSerializedStorageOverrideTest {
            struct TestSubMessage: Codable, Sendable {
                let seq: Int
            }

            let service = try NetworkService(baseURL: #require(URL(string: "https://pds.example.com")))
            let wsTask = try service.session.webSocketTask(with: #require(URL(string: "wss://pds.example.com/xrpc/com.atproto.sync.subscribeRepos")))
            service.sessionDelegate.contextManager.recordSecurityViolation(for: wsTask)
            wsTask.cancel()

            // Even if the delegate finishes and clears taskContext, the security violation is retained durably
            service.sessionDelegate.contextManager.finish(wsTask, error: URLError(.cancelled))

            NetworkService.dnsResolverOverride = { host in
                if host == "pds.example.com" { return ["93.184.216.34"] }
                return nil
            }
            NetworkService.webSocketTaskOverride = { _ in
                wsTask
            }
            defer {
                NetworkService.dnsResolverOverride = nil
                NetworkService.webSocketTaskOverride = nil
            }

            let stream: AsyncThrowingStream<TestSubMessage, Error> = try await service.subscribe(
                endpoint: "com.atproto.sync.subscribeRepos",
                parameters: nil
            )

            var caughtSecurityViolation = false
            do {
                for try await _ in stream {
                    Issue.record("Expected subscription to fail on security violation, but received message")
                }
            } catch let error as NetworkError {
                if case .securityViolation = error {
                    caughtSecurityViolation = true
                } else {
                    Issue.record("Expected NetworkError.securityViolation, got: \(error)")
                }
            } catch {
                Issue.record("Caught unexpected non-NetworkError: \(error)")
            }

            #expect(caughtSecurityViolation, "Expected NetworkError.securityViolation to be thrown to caller rather than completing stream with empty EOF")
        }
    }

    @Test("Facade: Subscription cancelled due to delegate response limit exceeded surfaces typed NetworkError.responseLimitExceeded")
    func subscriptionLimitExceededSurfacesTypedError() async throws {
        try await withSerializedStorageOverrideTest {
            struct TestSubMessage: Codable, Sendable {
                let seq: Int
            }

            let service = try NetworkService(baseURL: #require(URL(string: "https://pds.example.com")))
            let wsTask = try service.session.webSocketTask(with: #require(URL(string: "wss://pds.example.com/xrpc/com.atproto.sync.subscribeRepos")))
            service.sessionDelegate.contextManager.recordLimitExceeded(for: wsTask)
            wsTask.cancel()

            service.sessionDelegate.contextManager.finish(wsTask, error: URLError(.cancelled))

            NetworkService.dnsResolverOverride = { host in
                if host == "pds.example.com" { return ["93.184.216.34"] }
                return nil
            }
            NetworkService.webSocketTaskOverride = { _ in
                wsTask
            }
            defer {
                NetworkService.dnsResolverOverride = nil
                NetworkService.webSocketTaskOverride = nil
            }

            let stream: AsyncThrowingStream<TestSubMessage, Error> = try await service.subscribe(
                endpoint: "com.atproto.sync.subscribeRepos",
                parameters: nil
            )

            var caughtLimitExceeded = false
            do {
                for try await _ in stream {
                    Issue.record("Expected subscription to fail on response limit exceeded, but received message")
                }
            } catch let error as NetworkError {
                if case .responseLimitExceeded = error {
                    caughtLimitExceeded = true
                } else {
                    Issue.record("Expected NetworkError.responseLimitExceeded, got: \(error)")
                }
            } catch {
                Issue.record("Caught unexpected non-NetworkError: \(error)")
            }

            #expect(caughtLimitExceeded, "Expected NetworkError.responseLimitExceeded to be thrown to caller")
        }
    }
#endif

    @Test("Delegate task completion prunes context and durable violation sets without leaking")
    func delegateTaskCompletionPrunesContextAndSets() throws {
        let delegate = HardenedURLSessionDelegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let url = try #require(URL(string: "https://pds.example.com/xrpc/test"))
        let task = session.dataTask(with: url)

        delegate.contextManager.register(task) { _ in }
        delegate.contextManager.recordSecurityViolation(for: task)
        #expect(delegate.contextManager.isSecurityViolation(for: task))
        #expect(!delegate.contextManager.hasAnySecurityViolation() || delegate.contextManager.getContext(for: task).securityViolation)

        // Pruning at task consumption point clears the task from violation sets
        delegate.contextManager.finish(task, error: URLError(.cancelled))
        delegate.contextManager.pruneCompletedTask(task)

        #expect(!delegate.contextManager.isSecurityViolation(for: task))
        #expect(!delegate.contextManager.hasAnySecurityViolation())
        #expect(!delegate.contextManager.hasAnyLimitExceeded())
    }
}
