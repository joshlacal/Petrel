//
//  SpaceHostSessionPoolingTests.swift
//  PetrelTests
//

#if DEBUG
    import Foundation
    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif
    @testable import Petrel
    import Synchronization
    import Testing

    private class PoolingMockURLProtocol: URLProtocol {
        private static let lock = NSLock()
        private nonisolated(unsafe) static var handlers: [String: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)] = [:]

        static func setHandler(
            forHost host: String,
            _ handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?
        ) {
            lock.withLock {
                if let handler {
                    handlers[host] = handler
                } else {
                    handlers.removeValue(forKey: host)
                }
            }
        }

        override class func canInit(with _: URLRequest) -> Bool {
            true
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let host = request.url?.host,
                  let handler = Self.lock.withLock({ Self.handlers[host] })
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            do {
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private final class PoolingDelegateReleaseSignal: Sendable {
        private let stream: AsyncStream<Void>
        private let continuation: AsyncStream<Void>.Continuation
        private let token = Mutex<UUID?>(nil)

        init() {
            (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        }

        func watch(_ delegate: HardenedURLSessionDelegate) {
            let identity = ObjectIdentifier(delegate)
            let continuation = continuation
            let added = HardenedURLSessionDelegate.addDeinitObserver { released in
                if released == identity { continuation.yield() }
            }
            token.withLock { $0 = added }
        }

        func wait() async {
            for await _ in stream {
                break
            }
            if let token = token.withLock({ $0 }) {
                HardenedURLSessionDelegate.removeDeinitObserver(token)
            }
        }
    }

    @Suite("SpaceHostResolver session pooling and per-task limits", .serialized)
    struct SpaceHostSessionPoolingTests {
        private func didDocumentData(for did: String, host: String, paddingLength: Int = 0) -> Data {
            let aka = paddingLength > 0 ? #""alsoKnownAs": ["at://\#(String(repeating: "a", count: paddingLength)).test"],"# : ""
            let json = """
            {
                "id": "\(did)",
                \(aka)
                "service": [
                    {
                        "id": "#atproto_pds",
                        "type": "AtprotoPersonalDataServer",
                        "serviceEndpoint": "https://\(host)"
                    }
                ]
            }
            """
            return Data(json.utf8)
        }

        @Test("Static fetchBoundedPublicJSON and fetchDIDDocument reuse the shared pooled URLSession")
        func pooledHardenedSessionReusedAcrossStaticFetches() async throws {
            try await withSerializedStorageOverrideTest {
                let host = "pooled-session.example.test"
                let sharedSessionID = ObjectIdentifier(SpaceHostResolver.sharedHardenedSession.session)
                let sharedDelegateID = ObjectIdentifier(SpaceHostResolver.sharedHardenedSession.delegate)
                let observedSessions = Mutex<[ObjectIdentifier]>([])
                let sharedDelegateReleased = Mutex(false)

                let deinitToken = HardenedURLSessionDelegate.addDeinitObserver { released in
                    if released == sharedDelegateID { sharedDelegateReleased.withLock { $0 = true } }
                }
                defer { HardenedURLSessionDelegate.removeDeinitObserver(deinitToken) }

                NetworkService.setNetworkTestProtocolClasses(nil)
                NetworkService.dnsResolverOverride = { $0 == host ? ["93.184.216.34"] : nil }
                NetworkService.dataTaskCreatedHook = { task, taskSession in
                    guard task.originalRequest?.url?.host == host else { return }
                    observedSessions.withLock { $0.append(ObjectIdentifier(taskSession)) }
                    task.cancel()
                }
                defer {
                    NetworkService.dataTaskCreatedHook = nil
                    NetworkService.dnsResolverOverride = nil
                }

                let publicURL = try #require(URL(string: "https://\(host)/xrpc/com.atproto.repo.getRecord"))
                await #expect(throws: (any Error).self) {
                    _ = try await SpaceHostResolver.fetchBoundedPublicJSON(
                        from: publicURL,
                        limits: NetworkResponseLimits(maximumWireBytes: 4096, maximumDecodedBytes: 4096)
                    )
                }
                await #expect(throws: (any Error).self) {
                    _ = try await SpaceHostResolver.fetchDIDDocument(for: "did:web:\(host)")
                }

                #expect(observedSessions.withLock { $0 } == [sharedSessionID, sharedSessionID])
                #expect(SpaceHostResolver.sharedHardenedSession.delegate.allowsRedirects == false)
                #expect(SpaceHostResolver.sharedHardenedSession.delegate.limits == .default)
                #expect(sharedDelegateReleased.withLock { $0 } == false)
            }
        }

        @Test("DEBUG test protocol classes isolate static fetches with per-call sessions")
        func debugTestProtocolClassesFallBackToPerCallSession() async throws {
            try await withSerializedStorageOverrideTest {
                let host = "stub-fallback.example.test"
                let did = "did:web:\(host)"
                let payload = didDocumentData(for: did, host: host)
                let sharedSession = SpaceHostResolver.sharedHardenedSession.session
                let observedSessions = Mutex<[URLSession]>([])
                let releases = [PoolingDelegateReleaseSignal(), PoolingDelegateReleaseSignal()]

                PoolingMockURLProtocol.setHandler(forHost: host) { request in
                    let body = request.url?.path == "/.well-known/did.json" ? payload : Data(#"{"ok":true}"#.utf8)
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
                    )!
                    return (response, body)
                }
                NetworkService.setNetworkTestProtocolClasses([PoolingMockURLProtocol.self])
                NetworkService.dnsResolverOverride = { $0 == host ? ["93.184.216.34"] : nil }
                NetworkService.dataTaskCreatedHook = { task, taskSession in
                    guard task.originalRequest?.url?.host == host else { return }
                    let idx = observedSessions.withLock { $0.append(taskSession); return $0.count - 1 }
                    if idx < releases.count, let delegate = taskSession.delegate as? HardenedURLSessionDelegate {
                        releases[idx].watch(delegate)
                    }
                }
                defer {
                    observedSessions.withLock { $0.removeAll() }
                    NetworkService.dataTaskCreatedHook = nil
                    NetworkService.dnsResolverOverride = nil
                    NetworkService.setNetworkTestProtocolClasses(nil)
                    PoolingMockURLProtocol.setHandler(forHost: host, nil)
                }

                let doc = try await SpaceHostResolver.fetchDIDDocument(for: did)
                let publicURL = try #require(URL(string: "https://\(host)/xrpc/com.example.ping"))
                let (data, http) = try await SpaceHostResolver.fetchBoundedPublicJSON(
                    from: publicURL,
                    limits: NetworkResponseLimits(maximumWireBytes: 4096, maximumDecodedBytes: 4096)
                )
                #expect(doc.id == did)
                #expect(http.statusCode == 200)
                #expect(data == Data(#"{"ok":true}"#.utf8))

                // Retain both per-call URLSessions until comparison so malloc cannot recycle
                // the first address (ObjectIdentifier ABA), then release before awaiting deinit.
                do {
                    let sessions = observedSessions.withLock { defer { $0.removeAll() }; return $0 }
                    #expect(sessions.count == 2)
                    #expect(sessions[0] !== sharedSession && sessions[1] !== sharedSession)
                    #expect(sessions[0] !== sessions[1])
                }
                await releases[0].wait()
                await releases[1].wait()
            }
        }

        @Test("Concurrent requests on a shared delegate enforce independent per-request NetworkResponseLimits")
        func concurrentPerRequestLimitsEnforcedOnSharedDelegate() async throws {
            try await withSerializedStorageOverrideTest {
                let host = "concurrent-limits.example.test"
                let did = "did:web:\(host)"
                let payload = didDocumentData(for: did, host: host, paddingLength: 1500)
                #expect(payload.count > 1024)

                PoolingMockURLProtocol.setHandler(forHost: host) { request in
                    let headers = ["Content-Type": "application/json", "Content-Length": "\(payload.count)"]
                    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!
                    return (response, payload)
                }
                NetworkService.dnsResolverOverride = { $0 == host ? ["93.184.216.34"] : nil }
                defer {
                    NetworkService.dnsResolverOverride = nil
                    PoolingMockURLProtocol.setHandler(forHost: host, nil)
                }

                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [PoolingMockURLProtocol.self]
                let sharedDelegate = HardenedURLSessionDelegate(allowsRedirects: false, limits: .default)
                let sharedSession = URLSession(configuration: config, delegate: sharedDelegate, delegateQueue: nil)
                defer { sharedSession.invalidateAndCancel() }

                let tightLimits = NetworkResponseLimits(maximumWireBytes: 256, maximumDecodedBytes: 256)
                let generousLimits = NetworkResponseLimits(maximumWireBytes: 16384, maximumDecodedBytes: 16384)

                async let tightDoc = fetchResult(did: did, session: sharedSession, delegate: sharedDelegate, limits: tightLimits)
                async let generousDoc = fetchResult(did: did, session: sharedSession, delegate: sharedDelegate, limits: generousLimits)
                let (tightResult, generousResult) = await (tightDoc, generousDoc)

                #expect((try? tightResult.get()) == nil)
                try #expect(generousResult.get().id == did)

                await #expect(throws: SpaceHostResolutionError.self) {
                    _ = try await SpaceHostResolver.fetchDIDDocument(for: did, urlSession: sharedSession, limits: tightLimits)
                }
            }
        }

        private func fetchResult(
            did: String,
            session: URLSession,
            delegate: HardenedURLSessionDelegate,
            limits: NetworkResponseLimits
        ) async -> Result<DIDDocument, Error> {
            do {
                let doc = try await SpaceHostResolver.fetchDIDDocument(
                    for: did, urlSession: session, sessionDelegate: delegate, limits: limits
                )
                return .success(doc)
            } catch {
                return .failure(error)
            }
        }
    }
#endif
