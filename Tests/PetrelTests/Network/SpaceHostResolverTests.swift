//
//  SpaceHostResolverTests.swift
//  PetrelTests
//

import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
@testable import Petrel
import Synchronization
import Testing

private final class DummyDIDResolver: DIDResolving, @unchecked Sendable {
    func resolveHandleToDID(handle: String) async throws -> String {
        "did:plc:123"
    }

    func resolveDIDToPDSURL(did: String) async throws -> URL {
        URL(string: "https://pds.test")!
    }

    func resolveDIDToHandleAndPDSURL(did: String) async throws -> (String, URL) {
        ("user.test", URL(string: "https://pds.test")!)
    }
}

private final class ResolverMockURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handlers: [String: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)] = [:]

    static func setHandler(forHost host: String, _ handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
        lock.lock()
        defer { lock.unlock() }
        if let handler {
            handlers[host] = handler
        } else {
            handlers.removeValue(forKey: host)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        ResolverMockURLProtocol.lock.lock()
        let handler = ResolverMockURLProtocol.handlers[host]
        ResolverMockURLProtocol.lock.unlock()

        guard let handler else {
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

@Suite("SpaceAuthorityEndpoints extraction", .serialized)
struct SpaceHostResolverTests {
    func doc(
        services: [(id: String, endpoint: String)],
        verificationMethods: [String]
    ) -> DIDDocument {
        DIDDocument(
            context: ["https://www.w3.org/ns/did/v1"],
            id: "did:example:123",
            alsoKnownAs: [],
            verificationMethod: verificationMethods.map { vm in
                VerificationMethod(
                    id: vm,
                    type: "Multikey",
                    controller: "did:example:123",
                    publicKeyMultibase: "zQ3shokFTS3brHcDQrn82RUDfCZESWL1ZdCEJwekUDPqiYBme"
                )
            },
            service: services.map { s in
                Service(
                    id: s.id,
                    type: s.id.contains("space_host") ? "AtprotoSpaceHost" : "AtprotoPersonalDataServer",
                    serviceEndpoint: s.endpoint
                )
            }
        )
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ResolverMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    @Test("ignores legacy #atproto_space_host in favor of #atproto_pds")
    func prefersSpaceHost() throws {
        let d = doc(
            services: [
                ("#atproto_pds", "https://pds.test"),
                ("#atproto_space_host", "https://space.test"),
            ],
            verificationMethods: ["#atproto"]
        )
        let e = try SpaceAuthorityEndpoints.extract(from: d)
        #expect(e.spaceHost == URL(string: "https://pds.test")!)
    }

    @Test("falls back to #atproto_pds when no space host")
    func fallsBackToPDS() throws {
        let d = doc(
            services: [("#atproto_pds", "https://pds.test")],
            verificationMethods: ["#atproto"]
        )
        #expect(try SpaceAuthorityEndpoints.extract(from: d).spaceHost == URL(string: "https://pds.test")!)
    }

    @Test("ignores legacy signing keys")
    func keyFallback() throws {
        let withKey = doc(
            services: [("#atproto_pds", "https://pds.test")],
            verificationMethods: ["#atproto", "#atproto_space"]
        )
        #expect(try SpaceAuthorityEndpoints.extract(from: withKey).signingKeyFragment == "#atproto")

        let without = doc(
            services: [("#atproto_pds", "https://pds.test")],
            verificationMethods: ["#atproto"]
        )
        #expect(try SpaceAuthorityEndpoints.extract(from: without).signingKeyFragment == "#atproto")
    }

    @Test("handles full-id service and verification method matching")
    func fullIdMatching() throws {
        let d = doc(
            services: [
                ("did:example:123#atproto_pds", "https://pds.test"),
                ("did:plc:123#atproto_space_host", "https://space.test"),
            ],
            verificationMethods: ["did:plc:123#atproto", "did:plc:123#atproto_space"]
        )
        let e = try SpaceAuthorityEndpoints.extract(from: d)
        #expect(e.spaceHost == URL(string: "https://pds.test")!)
        #expect(e.signingKeyFragment == "#atproto")
    }

    @Test("throws when document has no usable service endpoint")
    func throwsOnNoHost() {
        let d = doc(services: [], verificationMethods: ["#atproto"])
        #expect(throws: (any Error).self) { try SpaceAuthorityEndpoints.extract(from: d) }
    }

    @Test("falls back to #atproto_pds when #atproto_space_host endpoint is unparseable")
    func fallbackWhenSpaceHostEndpointIsInvalid() throws {
        let d = doc(
            services: [
                ("#atproto_space_host", ""),
                ("#atproto_pds", "https://pds.test"),
            ],
            verificationMethods: ["#atproto"]
        )
        let e = try SpaceAuthorityEndpoints.extract(from: d)
        #expect(e.spaceHost == URL(string: "https://pds.test")!)
    }

    @Test("falls back to #atproto_pds when #atproto_space_host is insecure non-loopback http")
    func fallbackWhenSpaceHostIsInsecureHTTP() throws {
        let d = doc(
            services: [
                ("#atproto_space_host", "http://insecure-space.example.com"),
                ("#atproto_pds", "https://pds.example.com"),
            ],
            verificationMethods: ["#atproto"]
        )
        let e = try SpaceAuthorityEndpoints.extract(from: d)
        #expect(e.spaceHost == URL(string: "https://pds.example.com")!)
    }

    @Test("ignores legacy loopback space service")
    func acceptsLoopbackHTTP() throws {
        let d = doc(
            services: [
                ("#atproto_space_host", "http://127.0.0.1:8080"),
                ("#atproto_pds", "https://pds.example.com"),
            ],
            verificationMethods: ["#atproto"]
        )
        let e = try SpaceAuthorityEndpoints.extract(from: d)
        #expect(e.spaceHost == URL(string: "https://pds.example.com")!)
    }

    @Test("throws when service matches type but not #atproto_space_host or #atproto_pds id")
    func throwsOnTypeMatchOnly() {
        let d = DIDDocument(
            context: ["https://www.w3.org/ns/did/v1"],
            id: "did:example:123",
            alsoKnownAs: [],
            verificationMethod: [
                VerificationMethod(
                    id: "#atproto",
                    type: "Multikey",
                    controller: "did:example:123",
                    publicKeyMultibase: "zQ3shokFTS3brHcDQrn82RUDfCZESWL1ZdCEJwekUDPqiYBme"
                ),
            ],
            service: [
                Service(
                    id: "#custom_service",
                    type: "AtprotoPersonalDataServer",
                    serviceEndpoint: "https://pds.test"
                ),
            ]
        )
        #expect(throws: (any Error).self) { try SpaceAuthorityEndpoints.extract(from: d) }
    }

    @Test("throws when service has bare id without fragment hash")
    func throwsOnBareIdWithoutHash() {
        let d = doc(
            services: [("atproto_pds", "https://pds.test")],
            verificationMethods: ["#atproto"]
        )
        #expect(throws: (any Error).self) { try SpaceAuthorityEndpoints.extract(from: d) }
    }

    @Test("SpaceHostResolver public init with didResolver only compiles and constructs")
    func publicInitSignature() {
        let resolver = SpaceHostResolver(didResolver: DummyDIDResolver())
        _ = resolver
    }

    @Test("SpaceHostResolver actor resolves did:plc DID document over network")
    func actorResolvesPLCDID() async throws {
        let didJSON = """
        {
            "@context": ["https://www.w3.org/ns/did/v1"],
            "id": "did:plc:test12345",
            "alsoKnownAs": ["at://user.test"],
            "verificationMethod": [
                {
                    "id": "did:plc:test12345#atproto_space",
                    "type": "Multikey",
                    "controller": "did:plc:test12345",
                    "publicKeyMultibase": "zQ3shokFTS3brHcDQrn82RUDfCZESWL1ZdCEJwekUDPqiYBme"
                }
            ],
            "service": [
                {
                    "id": "#atproto_pds",
                    "type": "AtprotoSpaceHost",
                    "serviceEndpoint": "https://space.plc.test"
                }
            ]
        }
        """
        ResolverMockURLProtocol.setHandler(forHost: "plc.directory") { request in
            #expect(request.url?.absoluteString == "https://plc.directory/did:plc:test12345")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(didJSON.utf8))
        }
        defer { ResolverMockURLProtocol.setHandler(forHost: "plc.directory", nil) }

        let resolver = SpaceHostResolver(
            didResolver: DummyDIDResolver(),
            urlSession: makeMockSession()
        )
        let endpoints = try await resolver.resolve(authorityDID: "did:plc:test12345")
        #expect(endpoints.spaceHost == URL(string: "https://space.plc.test")!)
        #expect(endpoints.signingKeyFragment == "#atproto")
    }

    @Test("SpaceHostResolver actor resolves did:web DID document over network")
    func actorResolvesWebDID() async throws {
        let didJSON = """
        {
            "@context": ["https://www.w3.org/ns/did/v1"],
            "id": "did:web:example.com",
            "alsoKnownAs": [],
            "verificationMethod": [
                {
                    "id": "did:web:example.com#atproto",
                    "type": "Multikey",
                    "controller": "did:web:example.com",
                    "publicKeyMultibase": "zQ3shokFTS3brHcDQrn82RUDfCZESWL1ZdCEJwekUDPqiYBme"
                }
            ],
            "service": [
                {
                    "id": "#atproto_pds",
                    "type": "AtprotoPersonalDataServer",
                    "serviceEndpoint": "https://pds.example.com"
                }
            ]
        }
        """
        ResolverMockURLProtocol.setHandler(forHost: "example.com") { request in
            #expect(request.url?.absoluteString == "https://example.com/.well-known/did.json")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(didJSON.utf8))
        }
        defer { ResolverMockURLProtocol.setHandler(forHost: "example.com", nil) }

        let resolver = SpaceHostResolver(
            didResolver: DummyDIDResolver(),
            urlSession: makeMockSession()
        )
        let endpoints = try await resolver.resolve(authorityDID: "did:web:example.com")
        #expect(endpoints.spaceHost == URL(string: "https://pds.example.com")!)
        #expect(endpoints.signingKeyFragment == "#atproto")
    }

    @Test("SpaceAuthorityEndpoints.isSecureOrLoopback rejects https with no host")
    func isSecureOrLoopbackNoHost() throws {
        #expect(try SpaceAuthorityEndpoints.isSecureOrLoopback(#require(URL(string: "https://example.com"))) == true)
        #expect(try SpaceAuthorityEndpoints.isSecureOrLoopback(#require(URL(string: "https:"))) == false)
        #expect(try SpaceAuthorityEndpoints.isSecureOrLoopback(#require(URL(string: "https://"))) == false)
        #expect(try SpaceAuthorityEndpoints.isSecureOrLoopback(#require(URL(string: "https:///path"))) == false)
    }

    @Test("SpaceHostResolver.didDocumentURL accepts hostname-level did:web only")
    func didDocumentURLWebHardening() throws {
        // Hostname-level did:web is the only form AT Protocol supports.
        let url1 = try SpaceHostResolver.didDocumentURL(for: "did:web:example.com")
        #expect(url1.absoluteString == "https://example.com/.well-known/did.json")

        // Path-based DIDs and ports on hosts other than localhost are not supported.
        #expect(throws: SpaceHostResolutionError.self) {
            try SpaceHostResolver.didDocumentURL(for: "did:web:example.com:users:alice")
        }
        #expect(throws: SpaceHostResolutionError.self) {
            try SpaceHostResolver.didDocumentURL(for: "did:web:example.com%3A8443")
        }
        #expect(throws: SpaceHostResolutionError.self) {
            try SpaceHostResolver.didDocumentURL(for: "did:web:example.com%3A8443:users:bob")
        }

        // Rejection of path traversal and illegal segments
        #expect(throws: SpaceHostResolutionError.self) {
            try SpaceHostResolver.didDocumentURL(for: "did:web:example.com:..")
        }
        #expect(throws: SpaceHostResolutionError.self) {
            try SpaceHostResolver.didDocumentURL(for: "did:web:example.com:users:..:alice")
        }
        #expect(throws: SpaceHostResolutionError.self) {
            try SpaceHostResolver.didDocumentURL(for: "did:web:example.com:users:%2e%2e:alice")
        }
        #expect(throws: SpaceHostResolutionError.self) {
            try SpaceHostResolver.didDocumentURL(for: "did:web:example.com:users:a/b:alice")
        }
        #expect(throws: SpaceHostResolutionError.self) {
            try SpaceHostResolver.didDocumentURL(for: "did:web:example.com%3A99999:alice")
        }
    }

#if DEBUG
    @Test("A per-call hardened session is invalidated after its call, releasing its delegate")
    func perCallSessionReleasesItsDelegate() async throws {
        let body = Data(#"{"ok":true}"#.utf8)
        ResolverMockURLProtocol.setHandler(forHost: "127.0.0.1") { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, body)
        }
        defer { ResolverMockURLProtocol.setHandler(forHost: "127.0.0.1", nil) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ResolverMockURLProtocol.self]
        let request = try URLRequest(url: #require(URL(string: "https://127.0.0.1/xrpc/com.example.ping")))

        weak var weakSession: URLSession?
        weak var weakDelegate: HardenedURLSessionDelegate?
        let firstRelease = DelegateReleaseSignal()
        let (data, response) = try await SpaceHostResolver.withPerCallHardenedSession(
            configuration: config,
            limits: .default
        ) { session, delegate in
            weakSession = session
            weakDelegate = delegate
            firstRelease.watch(delegate)
            return try await NetworkService.executeDataTask(request, using: session, delegate: delegate)
        }
        #expect(data == body)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        await firstRelease.wait()
        #expect(weakDelegate == nil)
        #expect(await isEventuallyReleased { weakSession == nil })

        // A call that fails before sending anything releases its session too.
        let secondRelease = DelegateReleaseSignal()
        do {
            try await SpaceHostResolver.withPerCallHardenedSession(
                configuration: .ephemeral,
                limits: .default
            ) { (session, delegate) async throws -> Void in
                weakSession = session
                weakDelegate = delegate
                secondRelease.watch(delegate)
                throw URLError(.cancelled)
            }
            Issue.record("Expected the call to throw")
        } catch {
            #expect(error is URLError)
        }
        await secondRelease.wait()
        #expect(weakDelegate == nil)
        #expect(await isEventuallyReleased { weakSession == nil })
    }

    @Test("A resolver invalidates the session it created when released, never an injected one")
    func resolverReleasesOnlyItsOwnSession() async throws {
        weak var owned: HardenedURLSessionDelegate?
        let ownedRelease = DelegateReleaseSignal()
        do {
            let resolver = SpaceHostResolver(didResolver: DummyDIDResolver())
            let delegate = await resolver.sessionDelegate
            #expect(delegate != nil)
            if let delegate { ownedRelease.watch(delegate) }
            owned = delegate
        }
        await ownedRelease.wait()
        #expect(owned == nil)

        let injected = URLSession(
            configuration: .ephemeral,
            delegate: HardenedURLSessionDelegate(allowsRedirects: false),
            delegateQueue: nil
        )
        defer { injected.invalidateAndCancel() }
        weak var injectedDelegate: HardenedURLSessionDelegate?
        do {
            let resolver = SpaceHostResolver(didResolver: DummyDIDResolver(), urlSession: injected)
            injectedDelegate = await resolver.sessionDelegate
        }
        // Long enough for a wrongful invalidation to release the delegate.
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(injectedDelegate != nil)
    }
#endif
}

#if DEBUG
    /// URLSession releases an invalidated session asynchronously. Polled with a 300 s ceiling,
/// so a stalled CI runner cannot fail it while a real leak still does.
private func isEventuallyReleased(_ released: () -> Bool) async -> Bool {
    for _ in 0 ..< 30000 {
        if released() {
            return true
        }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return released()
}

/// Signals when one particular `HardenedURLSessionDelegate` is deinitialised, through the
/// type's DEBUG deinit seam. Waiting has no wall-clock deadline: a delegate that is never
/// released hangs the test, which the test runner reports, instead of failing under load.
private final class DelegateReleaseSignal: Sendable {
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
#endif

@Suite("Space author KEM key representations")
struct SpaceAuthorKEMKeyTests {
    private let did = "did:example:author"
    /// SEC1 uncompressed P-256 point captured from the pinned TypeScript PLC lab.
    private let legacy = "zNpRHmahHk2CgHtnsGscfUtaihjkpeHYrumpa7jpdhzf5SJUXHQDjE4dyvtDcdjSs3dJ1mNiTw3xLcUXqauy5WNBP"

    @Test("PLC legacy and Multikey representations resolve to the same P-256 key")
    func supportedRepresentations() throws {
        let key = try PLCDIDKeyCodec.decodeLegacyMultibase(legacy, curve: .p256)
        for (type, bytes) in [("EcdsaSecp256r1VerificationKey2019", legacy), ("Multikey", String(key.didKey.dropFirst("did:key:".count)))] {
            let method = VerificationMethod(id: "#atproto_kem", type: type, controller: did, publicKeyMultibase: bytes)
            #expect(try SpaceHostResolver.authorKEMKey(from: DIDDocument(id: did, verificationMethod: [method]), expectedDID: did) == key.didKey)
        }
    }

    @Test("Duplicate methods, controllers, curve labels and malformed points fail closed")
    func rejectedRepresentations() throws {
        let good = VerificationMethod(id: "#atproto_kem", type: "EcdsaSecp256r1VerificationKey2019", controller: did, publicKeyMultibase: legacy)
        let full = VerificationMethod(id: did + "#atproto_kem", type: good.type, controller: did, publicKeyMultibase: legacy)
        for methods in [[], [good, full], [VerificationMethod(id: good.id, type: good.type, controller: "did:example:other", publicKeyMultibase: legacy)], [VerificationMethod(id: good.id, type: "EcdsaSecp256k1VerificationKey2019", controller: did, publicKeyMultibase: legacy)], [VerificationMethod(id: good.id, type: "Multikey", controller: did, publicKeyMultibase: legacy)], [VerificationMethod(id: good.id, type: good.type, controller: did, publicKeyMultibase: "z111")]] {
            #expect(throws: (any Error).self) { try SpaceHostResolver.authorKEMKey(from: DIDDocument(id: did, verificationMethod: methods), expectedDID: did) }
        }
        #expect(throws: (any Error).self) { try SpaceHostResolver.authorKEMKey(from: DIDDocument(id: "did:example:other", verificationMethod: [good]), expectedDID: did) }
    }

    @Test("Read the independent pinned PLC's actual KEM document", .enabled(if: ProcessInfo.processInfo.environment["PETREL_SPACE_PLC_TEST_URL"] != nil))
    func independentPLC() async throws {
        let url = try #require(URL(string: ProcessInfo.processInfo.environment["PETREL_SPACE_PLC_TEST_URL"] ?? ""))
        let (bytes, response) = try await URLSession.shared.data(from: url)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let document = try JSONDecoder().decode(DIDDocument.self, from: bytes)
        let resolved = try SpaceHostResolver.authorKEMKey(from: document, expectedDID: document.id)
        let encapsulated = try SpaceMAC.encapsulate(authorKey: resolved)
        #expect(encapsulated.sharedSecret.count == 32)
        #expect(encapsulated.keyShare.hasPrefix("did:key:z"))
    }
}
