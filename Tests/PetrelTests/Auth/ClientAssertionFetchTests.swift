#if canImport(CryptoKit)
    import CryptoKit
#else
    @preconcurrency import Crypto
#endif
import Foundation
@testable import Petrel
import Synchronization
import Testing
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - Mock transport

/// URLProtocol that routes requests to a scriptable handler. One handler per
/// process at a time — suites using it must be `.serialized`.
final class MockURLProtocol: URLProtocol {
    private static let handlerStorage = Mutex<(@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?>(nil)

    static func setHandler(_ new: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
        handlerStorage.withLock { $0 = new }
    }

    override static func canInit(with _: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handlerStorage.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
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

extension URLRequest {
    /// URLSession moves `httpBody` into `httpBodyStream` before URLProtocol
    /// sees the request — read whichever is populated.
    var bodyBytes: Data? {
        if let body = httpBody { return body }
        guard let stream = httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

// MARK: - Helpers

private func decodeProofPayload(_ compactJWS: String) throws -> [String: Any] {
    let parts = compactJWS.split(separator: ".")
    try #require(parts.count == 3)
    var payloadB64 = String(parts[1])
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    while payloadB64.count % 4 != 0 { payloadB64 += "=" }
    let payloadData = try #require(Data(base64Encoded: payloadB64))
    return try #require(try JSONSerialization.jsonObject(with: payloadData) as? [String: Any])
}

// MARK: - Tests

@Suite("CAB client assertion fetch", .serialized)
struct ClientAssertionFetchTests {
    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeStrategy(namespace: String, session: URLSession) -> CABOAuthStrategy {
        CABOAuthStrategy(
            backendURL: URL(string: "https://cab.example.com")!,
            storage: KeychainStorage(namespace: namespace),
            accountManager: MockAccountManager(
                account: Account(
                    did: "did:plc:test",
                    handle: "test.example",
                    pdsURL: URL(string: "https://pds.test")!
                )
            ),
            networkService: NetworkService(baseURL: URL(string: "https://pds.test")!),
            oauthConfig: OAuthConfig(
                clientId: "https://cab.example.com/oauth-client-metadata.json",
                redirectUri: "https://client.example/callback",
                scope: "atproto"
            ),
            didResolver: MockDIDResolver(),
            urlSession: session
        )
    }

    @Test("Posts aud form field and DPoP proof, decodes the response")
    func fetchSendsAudAndProof() async throws {
        let strategy = makeStrategy(namespace: "test.cab.fetch", session: makeMockSession())
        let captured = Mutex<[URLRequest]>([])
        MockURLProtocol.setHandler { request in
            captured.withLock { $0.append(request) }
            let body = #"{"client_id":"https://cab.example.com/oauth-client-metadata.json","client_assertion":"header.payload.sig"}"#
            return (
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!,
                Data(body.utf8)
            )
        }
        defer { MockURLProtocol.setHandler(nil) }

        let response = try await strategy.fetchClientAssertion(
            aud: "https://auth.pds.test",
            ephemeralKey: P256.Signing.PrivateKey()
        )

        #expect(response.clientAssertion == "header.payload.sig")
        #expect(response.clientId == "https://cab.example.com/oauth-client-metadata.json")

        let requests = captured.withLock { $0 }
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.url?.absoluteString == "https://cab.example.com/oauth/client-assertion")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "DPoP") != nil)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        let bodyString = String(data: request.bodyBytes ?? Data(), encoding: .utf8) ?? ""
        #expect(bodyString.hasPrefix("aud="))
        #expect(bodyString.contains("auth.pds.test"))
    }

    @Test("Retries exactly once on use_dpop_nonce, echoing the server nonce")
    func fetchRetriesOnNonceChallenge() async throws {
        let strategy = makeStrategy(namespace: "test.cab.nonce", session: makeMockSession())
        let captured = Mutex<[URLRequest]>([])
        MockURLProtocol.setHandler { request in
            let isFirst = captured.withLock { requests -> Bool in
                requests.append(request)
                return requests.count == 1
            }
            if isFirst {
                let error = #"{"error":"use_dpop_nonce","error_description":"nonce required"}"#
                return (
                    HTTPURLResponse(
                        url: request.url!, statusCode: 400, httpVersion: nil,
                        headerFields: ["DPoP-Nonce": "server-nonce-1", "Content-Type": "application/json"]
                    )!,
                    Data(error.utf8)
                )
            }
            let body = #"{"client_id":"cid","client_assertion":"a.b.c"}"#
            return (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(body.utf8)
            )
        }
        defer { MockURLProtocol.setHandler(nil) }

        let response = try await strategy.fetchClientAssertion(
            aud: "https://auth.pds.test",
            ephemeralKey: P256.Signing.PrivateKey()
        )
        #expect(response.clientAssertion == "a.b.c")

        let requests = captured.withLock { $0 }
        try #require(requests.count == 2)
        let retryProof = try #require(requests[1].value(forHTTPHeaderField: "DPoP"))
        let payload = try decodeProofPayload(retryProof)
        #expect(payload["nonce"] as? String == "server-nonce-1")
        #expect(payload["htu"] as? String == "https://cab.example.com/oauth/client-assertion")
        #expect(payload["htm"] as? String == "POST")
    }

    @Test("A second nonce challenge is a hard, typed failure")
    func secondNonceChallengeFails() async throws {
        let strategy = makeStrategy(namespace: "test.cab.nonce2", session: makeMockSession())
        MockURLProtocol.setHandler { request in
            let error = #"{"error":"use_dpop_nonce"}"#
            return (
                HTTPURLResponse(
                    url: request.url!, statusCode: 400, httpVersion: nil,
                    headerFields: ["DPoP-Nonce": "server-nonce-x"]
                )!,
                Data(error.utf8)
            )
        }
        defer { MockURLProtocol.setHandler(nil) }

        await #expect(throws: ClientAssertionBackendError(statusCode: 400, code: "use_dpop_nonce")) {
            _ = try await strategy.fetchClientAssertion(
                aud: "https://auth.pds.test",
                ephemeralKey: P256.Signing.PrivateKey()
            )
        }
    }

    @Test("Backend refusal surfaces as ClientAssertionBackendError")
    func backendRefusalIsTyped() async throws {
        let strategy = makeStrategy(namespace: "test.cab.refusal", session: makeMockSession())
        MockURLProtocol.setHandler { request in
            let error = #"{"error":"access_denied","error_description":"device refused"}"#
            return (
                HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!,
                Data(error.utf8)
            )
        }
        defer { MockURLProtocol.setHandler(nil) }

        await #expect(throws: ClientAssertionBackendError(statusCode: 403, code: "access_denied")) {
            _ = try await strategy.fetchClientAssertion(
                aud: "https://auth.pds.test",
                ephemeralKey: P256.Signing.PrivateKey()
            )
        }
    }

    @Test("Client assertion backend errors retain typed status and code")
    func clientAssertionBackendErrorValue() {
        let error = ClientAssertionBackendError(statusCode: 403, code: "access_denied")

        #expect(error.statusCode == 403)
        #expect(error.code == "access_denied")
        #expect(error == ClientAssertionBackendError(statusCode: 403, code: "access_denied"))
        #expect(error.errorDescription?.contains("HTTP 403") == true)
    }
}

extension ClientAssertionFetchTests {
    private func decodedProofNonce(from request: URLRequest) throws -> String? {
        let proof = try #require(request.value(forHTTPHeaderField: "DPoP"))
        return try decodeProofPayload(proof)["nonce"] as? String
    }

    private func mockSuccessResponse(
        for request: URLRequest,
        assertion: String = "a.b.c",
        nonce: String? = nil
    ) -> (HTTPURLResponse, Data) {
        let headers = nonce.map { ["DPoP-Nonce": $0] }
        let body = #"{"client_id":"cid","client_assertion":"\#(assertion)"}"#
        return (
            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!,
            Data(body.utf8)
        )
    }

    private func mockNonceChallengeResponse(
        for request: URLRequest,
        nonce: String
    ) -> (HTTPURLResponse, Data) {
        let error = #"{"error":"use_dpop_nonce","error_description":"nonce required"}"#
        return (
            HTTPURLResponse(
                url: request.url!, statusCode: 400, httpVersion: nil,
                headerFields: ["DPoP-Nonce": nonce, "Content-Type": "application/json"]
            )!,
            Data(error.utf8)
        )
    }

    @Test("Reuses cached nonce from prior 400 challenge in a single round-trip")
    func reusesCachedNonceFromPriorChallenge() async throws {
        let strategy = makeStrategy(namespace: "test.cab.nonce.reuse", session: makeMockSession())
        let captured = Mutex<[URLRequest]>([])
        MockURLProtocol.setHandler { request in
            let index = captured.withLock { requests -> Int in
                requests.append(request)
                return requests.count
            }
            if index == 1 {
                return mockNonceChallengeResponse(for: request, nonce: "server-nonce-1")
            }
            return mockSuccessResponse(for: request)
        }
        defer { MockURLProtocol.setHandler(nil) }

        let key = P256.Signing.PrivateKey()
        let first = try await strategy.fetchClientAssertion(aud: "https://auth.pds.test", ephemeralKey: key)
        let second = try await strategy.fetchClientAssertion(aud: "https://auth.pds.test", ephemeralKey: key)
        #expect(first.clientAssertion == "a.b.c")
        #expect(second.clientAssertion == "a.b.c")

        let requests = captured.withLock { $0 }
        try #require(requests.count == 3)
        #expect(try decodedProofNonce(from: requests[0]) == nil)
        #expect(try decodedProofNonce(from: requests[1]) == "server-nonce-1")
        #expect(try decodedProofNonce(from: requests[2]) == "server-nonce-1")
    }

    @Test("Rotates cached nonce from 200 OK DPoP-Nonce headers")
    func rotatesCachedNonceFromSuccessResponse() async throws {
        let strategy = makeStrategy(namespace: "test.cab.nonce.rotate", session: makeMockSession())
        let captured = Mutex<[URLRequest]>([])
        MockURLProtocol.setHandler { request in
            let index = captured.withLock { requests -> Int in
                requests.append(request)
                return requests.count
            }
            return mockSuccessResponse(for: request, nonce: "fresh-nonce-\(index)")
        }
        defer { MockURLProtocol.setHandler(nil) }

        let key = P256.Signing.PrivateKey()
        _ = try await strategy.fetchClientAssertion(aud: "https://auth.pds.test", ephemeralKey: key)
        _ = try await strategy.fetchClientAssertion(aud: "https://auth.pds.test", ephemeralKey: key)
        _ = try await strategy.fetchClientAssertion(aud: "https://auth.pds.test", ephemeralKey: key)

        let requests = captured.withLock { $0 }
        try #require(requests.count == 3)
        #expect(try decodedProofNonce(from: requests[0]) == nil)
        #expect(try decodedProofNonce(from: requests[1]) == "fresh-nonce-1")
        #expect(try decodedProofNonce(from: requests[2]) == "fresh-nonce-2")
    }

    @Test("Recovers transparently from an expired cached nonce via a single retry")
    func recoversFromExpiredCachedNonce() async throws {
        let strategy = makeStrategy(namespace: "test.cab.nonce.expired", session: makeMockSession())
        let captured = Mutex<[URLRequest]>([])
        MockURLProtocol.setHandler { request in
            let index = captured.withLock { requests -> Int in
                requests.append(request)
                return requests.count
            }
            switch index {
            case 1:
                return mockSuccessResponse(for: request, assertion: "a.b.1", nonce: "stale-nonce")
            case 2:
                return mockNonceChallengeResponse(for: request, nonce: "rotated-nonce")
            default:
                return mockSuccessResponse(for: request, assertion: "a.b.\(index)")
            }
        }
        defer { MockURLProtocol.setHandler(nil) }

        let key = P256.Signing.PrivateKey()
        _ = try await strategy.fetchClientAssertion(aud: "https://auth.pds.test", ephemeralKey: key)
        let recovered = try await strategy.fetchClientAssertion(aud: "https://auth.pds.test", ephemeralKey: key)
        let warm = try await strategy.fetchClientAssertion(aud: "https://auth.pds.test", ephemeralKey: key)
        #expect(recovered.clientAssertion == "a.b.3")
        #expect(warm.clientAssertion == "a.b.4")

        let requests = captured.withLock { $0 }
        try #require(requests.count == 4)
        #expect(try decodedProofNonce(from: requests[0]) == nil)
        #expect(try decodedProofNonce(from: requests[1]) == "stale-nonce")
        #expect(try decodedProofNonce(from: requests[2]) == "rotated-nonce")
        #expect(try decodedProofNonce(from: requests[3]) == "rotated-nonce")
    }
}
