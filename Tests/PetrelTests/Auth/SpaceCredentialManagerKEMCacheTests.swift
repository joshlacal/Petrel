//
//  SpaceCredentialManagerKEMCacheTests.swift
//  PetrelTests
//

#if DEBUG
    import Crypto
    import Foundation
    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif
    @testable import Petrel
    import PetrelCrypto
    import Synchronization
    import Testing

    private class KEMCacheMockURLProtocol: URLProtocol {
        private static let lock = NSLock()
        private nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

        static func setHandler(_ newHandler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
            lock.withLock { handler = newHandler }
        }

        override class func canInit(with _: URLRequest) -> Bool {
            true
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let currentHandler = Self.lock.withLock({ Self.handler }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            do {
                let normalized = Self.materializeBody(request)
                let (response, data) = try currentHandler(normalized)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}

        private static func materializeBody(_ request: URLRequest) -> URLRequest {
            var copy = request
            guard copy.httpBody == nil, let stream = copy.httpBodyStream else { return copy }
            stream.open()
            defer { stream.close() }
            var bytes = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                bytes.append(contentsOf: buffer.prefix(count))
            }
            copy.httpBody = bytes
            return copy
        }
    }

    private struct KEMTestFixture {
        let authorityKey = P256.Signing.PrivateKey()
        let initialKey = Crypto.P256.KeyAgreement.PrivateKey()
        let rotatedKey = Crypto.P256.KeyAgreement.PrivateKey()
        let authorHost = "author-kem-cache.test"
        let space: SpaceRef
        let repo: String
        let recordURI: String
        let recordCID: String
        let digest = Data(repeating: 2, count: 32)
        let revision = "3kbcq3p7ad422"

        init() throws {
            space = try SpaceRef(uriString: "at:space/did:plc:auth123/com.example.drive/self")
            repo = "did:web:\(authorHost)"
            recordURI = "\(space.uriString())/\(repo)/com.example.note/self"
            let recordValue: [String: Any] = ["$type": "com.example.note", "text": "ok"]
            recordCID = try CID.fromDAGCBOR(DAGCBOR.encodeValue(recordValue)).string
        }

        func multibase(_ key: Crypto.P256.KeyAgreement.PrivateKey) throws -> String {
            let publicKey = try Crypto.P256.Signing.PublicKey(
                compressedRepresentation: key.publicKey.compressedRepresentation
            )
            return String(P256DIDKey(publicKey: publicKey).value.dropFirst("did:key:".count))
        }

        func didDocumentResponse(url: URL, rotated: Bool) throws -> (HTTPURLResponse, Data) {
            let keyMultibase = try multibase(rotated ? rotatedKey : initialKey)
            let json = """
            {
                "id": "\(repo)",
                "verificationMethod": [
                    {
                        "id": "#atproto_kem",
                        "type": "Multikey",
                        "controller": "\(repo)",
                        "publicKeyMultibase": "\(keyMultibase)"
                    }
                ],
                "service": []
            }
            """
            let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(json.utf8))
        }

        func credentialResponse(for request: URLRequest, url: URL) throws -> (HTTPURLResponse, Data) {
            let rawBody = try #require(request.httpBody)
            let bodyObj = try #require(JSONSerialization.jsonObject(with: rawBody) as? [String: Any])
            let credentialKey = try #require(bodyObj["credentialKey"] as? String)
            let now = Int(Date().timeIntervalSince1970)
            let header = ["alg": "ES256", "typ": "atproto-space-credential+jwt", "kid": "#atproto"]
            let payload: [String: Any] = [
                "iss": space.spaceDID,
                "sub": space.uriString(),
                "iat": now,
                "exp": now + 600,
                "jti": UUID().uuidString,
                "cnf": ["kid": credentialKey],
            ]
            let headerB64 = try b64URL(JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]))
            let payloadB64 = try b64URL(JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
            let signingInput = "\(headerB64).\(payloadB64)"
            let sig = try P256WireSignature.sign(Data(signingInput.utf8), using: authorityKey)
            let token = "\(signingInput).\(b64URL(sig))"
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return try (response, JSONEncoder().encode(["credential": token]))
        }

        func macResponse(for request: URLRequest, url: URL, rotated: Bool) throws -> (HTTPURLResponse, Data) {
            let activeKey = rotated ? rotatedKey : initialKey
            let isRecord = url.lastPathComponent == "com.atproto.space.getRecord"
            let profile: SpaceMACHeader.Profile = isRecord ? .record : .commit
            let (keyShare, params) = try parseMACHeader(request, profile: profile)
            let sharedSecret = try SpaceMAC.decapsulate(privateKey: activeKey, keyShare: keyShare)
            let covered = isRecord
                ? "ver=1, uri=\"\(recordURI)\", cid=\"\(recordCID)\""
                : "ver=1, repo=\"\(repo)\", space=\"\(space.uriString())\", rev=\"\(revision)\", data=:\(digest.base64EncodedString()):"
            let headers = macHeaders(profile: profile, covered: covered, params: params, secret: sharedSecret)
            let body = try responseBody(for: url, isRecord: isRecord)
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, body)
        }

        private func responseBody(for url: URL, isRecord: Bool) throws -> Data {
            if isRecord {
                let body: [String: Any] = [
                    "uri": recordURI, "cid": recordCID, "value": ["$type": "com.example.note", "text": "ok"],
                ]
                return try JSONSerialization.data(withJSONObject: body)
            }
            var body: [String: Any] = [
                "commit": [
                    "ver": 1, "space": space.uriString(), "repo": repo, "rev": revision,
                    "data": ["$bytes": digest.base64EncodedString().replacingOccurrences(of: "=", with: "")],
                ],
            ]
            if url.lastPathComponent == "com.atproto.space.listRepoOps" {
                body["ops"] = [Any]()
                body["cursor"] = "next"
            }
            return try JSONSerialization.data(withJSONObject: body)
        }

        private func parseMACHeader(_ request: URLRequest, profile: SpaceMACHeader.Profile) throws -> (String, String) {
            let value = try #require(request.value(forHTTPHeaderField: "Accept-Signature"))
            let marker = #";keyid=""#
            guard value.hasPrefix("mac="),
                  let start = value.range(of: marker)?.upperBound,
                  let end = value[start...].firstIndex(of: "\"")
            else {
                throw SpaceVerificationError.malformedHeader
            }
            let keyShare = String(value[start ..< end])
            #expect(value == SpaceMACHeader.request(profile: profile, keyShare: keyShare))
            return (keyShare, String(value.dropFirst(4)))
        }

        private func macHeaders(
            profile: SpaceMACHeader.Profile,
            covered: String,
            params: String,
            secret: Data
        ) -> [String: String] {
            let base = Data("\"\(profile.rawValue)\";sf: \(covered)\n\"@signature-params\": \(params)".utf8)
            let mac = Data(Crypto.HMAC<Crypto.SHA256>.authenticationCode(for: base, using: Crypto.SymmetricKey(data: secret)))
            return [
                profile.responseHeader: covered,
                "Signature-Input": "mac=\(params)",
                "Signature": "mac=:\(mac.base64EncodedString()):",
            ]
        }

        private func b64URL(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
    }

    @Suite("SpaceCredentialManager KEM key cache", .serialized)
    struct SpaceCredentialManagerKEMCacheTests {
        private func makeHardenedMockSession() -> URLSession {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [KEMCacheMockURLProtocol.self]
            let delegate = HardenedURLSessionDelegate(allowsRedirects: false, limits: .default)
            return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        }

        @Test("Default author KEM key caches per repo DID, reuses manager session, and refreshes on MAC mismatch")
        func defaultAuthorKEMKeyCachesAndRefreshesOnMismatch() async throws {
            try await withSerializedStorageOverrideTest {
                let fixture = try KEMTestFixture()
                let session = makeHardenedMockSession()
                defer { session.invalidateAndCancel() }

                let didFetchCount = Mutex(0)
                let didFetchSessions = Mutex<[ObjectIdentifier]>([])
                let serverRotated = Mutex(false)

                NetworkService.dnsResolverOverride = { _ in ["93.184.216.34"] }
                NetworkService.dataTaskCreatedHook = { task, taskSession in
                    if task.originalRequest?.url?.host == fixture.authorHost {
                        didFetchSessions.withLock { $0.append(ObjectIdentifier(taskSession)) }
                    }
                }
                KEMCacheMockURLProtocol.setHandler { request in
                    let url = request.url!
                    if url.host == fixture.authorHost, url.path == "/.well-known/did.json" {
                        didFetchCount.withLock { $0 += 1 }
                        return try fixture.didDocumentResponse(url: url, rotated: serverRotated.withLock { $0 })
                    }
                    if url.lastPathComponent == "com.atproto.space.authorizeSpaceSync" {
                        return try fixture.credentialResponse(for: request, url: url)
                    }
                    return try fixture.macResponse(for: request, url: url, rotated: serverRotated.withLock { $0 })
                }
                defer {
                    KEMCacheMockURLProtocol.setHandler(nil)
                    NetworkService.dataTaskCreatedHook = nil
                    NetworkService.dnsResolverOverride = nil
                }

                let client = try await ATProtoClient(baseURL: #require(URL(string: "https://pds.test")))
                let manager = SpaceCredentialManager(
                    client: client,
                    authorityHostProvider: { _ in URL(string: "https://space.test")! },
                    urlSession: session,
                    delegationTokenProvider: { _ in "delegation" },
                    authoritySigningKeyProvider: { _, _ in .p256(fixture.authorityKey.publicKey) }
                )

                let repo = fixture.repo
                _ = try await manager.get(url: #require(URL(string: "https://repo.test/xrpc/com.atproto.space.getLatestCommit?repo=\(repo)")), space: fixture.space)
                _ = try await manager.get(url: #require(URL(string: "https://repo.test/xrpc/com.atproto.space.listRepoOps?repo=\(repo)&cursor=one")), space: fixture.space)
                _ = try await manager.get(url: #require(URL(string: "https://repo.test/xrpc/com.atproto.space.getRecord?repo=\(repo)&collection=com.example.note&rkey=self")), space: fixture.space)
                #expect(didFetchCount.withLock { $0 } == 1)

                serverRotated.withLock { $0 = true }
                _ = try await manager.get(url: #require(URL(string: "https://repo.test/xrpc/com.atproto.space.getLatestCommit?repo=\(repo)")), space: fixture.space)
                #expect(didFetchCount.withLock { $0 } == 2)

                _ = try await manager.get(url: #require(URL(string: "https://repo.test/xrpc/com.atproto.space.listRepoOps?repo=\(repo)&cursor=two")), space: fixture.space)
                #expect(didFetchCount.withLock { $0 } == 2)
                #expect(didFetchSessions.withLock { $0 } == [ObjectIdentifier(session), ObjectIdentifier(session)])
            }
        }
    }
#endif
