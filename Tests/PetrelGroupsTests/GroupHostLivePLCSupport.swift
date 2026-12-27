#if DEBUG && canImport(Darwin)
    import Crypto
    import Foundation
    @testable import Petrel
    import PetrelCrypto
    import Testing

    enum LiveGroupHostProcess {
        static func launch(
            binaryPath: String,
            groupOrigin: URL,
            dataDir: URL,
            mockState: LivePLCAndFounderPDS
        ) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binaryPath)
            process.environment = [
                "PORT": "\(mockState.groupHostPort)",
                "PUBLIC_URL": groupOrigin.absoluteString,
                "HANDLE_DOMAIN": ".groups.test",
                "DATA_DIR": dataDir.path,
                "PLC_URL": "http://127.0.0.1:\(mockState.mockPort)",
                "DNS_SERVERS": "127.0.0.1:1",
                "INVITE_REQUIRED": "true",
                "FOUNDER_ISSUERS": mockState.issuerDID,
                "PROVISIONING_CLIENTS": "*",
                "RATE_LIMITS": "off",
                "RUST_LOG": "warn",
            ]
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            try process.run()
            return process
        }

        static func waitForHealth(port: UInt16) async throws {
            let healthURL = try #require(URL(string: "http://127.0.0.1:\(port)/xrpc/_health"))
            var healthy = false
            for _ in 0 ..< 100 {
                let response = (try? await URLSession.shared.data(from: healthURL))?.1 as? HTTPURLResponse
                if response?.statusCode == 200 {
                    healthy = true
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(healthy, "group-host failed to become healthy on port \(port)")
        }
    }

    final class LivePLCAndFounderPDS: @unchecked Sendable {
        let founderDID = "did:plc:e2efounder234567abcdefgh"
        let issuerDID = "did:plc:e2eissuer234567abcdefghi"
        let founderSigner = P256.Signing.PrivateKey()
        let founderKey: P256Keypair
        let issuerKey = P256Keypair.generate()

        private let lock = NSLock()
        private var didDocs: [String: Data] = [:]
        var groupHostPort: UInt16 = 0
        var mockPort: UInt16 = 0

        init() {
            founderKey = P256Keypair(founderSigner)
        }

        func seedInitialDIDDocuments() {
            registerDID(
                did: founderDID,
                handle: "founder.test",
                publicKeyMultibase: String(founderKey.publicKey.didKey.dropFirst("did:key:".count)),
                pdsEndpoint: "http://127.0.0.1:\(mockPort)"
            )
            registerDID(
                did: issuerDID,
                handle: "issuer.test",
                publicKeyMultibase: String(issuerKey.publicKey.didKey.dropFirst("did:key:".count)),
                pdsEndpoint: "http://127.0.0.1:\(mockPort)"
            )
        }

        func registerDID(did: String, handle: String, publicKeyMultibase: String, pdsEndpoint: String) {
            let doc: [String: Any] = [
                "@context": ["https://www.w3.org/ns/did/v1", "https://w3id.org/security/multikey/v1"],
                "id": did,
                "alsoKnownAs": ["at://\(handle)"],
                "verificationMethod": [[
                    "id": "\(did)#atproto",
                    "type": "Multikey",
                    "controller": did,
                    "publicKeyMultibase": publicKeyMultibase,
                ]],
                "service": [[
                    "id": "#atproto_pds",
                    "type": "AtprotoPersonalDataServer",
                    "serviceEndpoint": pdsEndpoint,
                ]],
            ]
            if let data = try? JSONSerialization.data(withJSONObject: doc) {
                lock.withLock { didDocs[did] = data }
            }
        }

        func handle(_ request: LiveHTTPRequest) -> LiveHTTPResponse {
            if let oauthResponse = handleFounderOAuthAndServiceAuth(request) {
                return oauthResponse
            }
            let expectedProxy = "did:web:localhost%3A\(groupHostPort)#atgrp"
            if request.headers["atproto-proxy"] == expectedProxy, request.path.hasPrefix("/xrpc/") {
                return forwardProxiedXRPC(request, proxy: expectedProxy)
            }
            if request.path.hasPrefix("/did:plc:") {
                return handleMockPLC(request)
            }
            return json(404, ["error": "NotFound"])
        }

        private func handleFounderOAuthAndServiceAuth(_ request: LiveHTTPRequest) -> LiveHTTPResponse? {
            let founderOrigin = "http://127.0.0.1:\(mockPort)"
            if request.method == "GET", request.path == "/.well-known/oauth-protected-resource" {
                return json(200, ["resource": founderOrigin, "authorization_servers": [founderOrigin]])
            }
            if request.method == "GET", request.path == "/.well-known/oauth-authorization-server" {
                return json(200, oauthMetadata(origin: founderOrigin))
            }
            if request.method == "POST", request.path == "/oauth/revoke" {
                return json(200, [:])
            }
            if request.method == "GET", request.path == "/xrpc/com.atproto.server.getServiceAuth" {
                var components = URLComponents()
                components.percentEncodedQuery = request.query
                let items = components.queryItems ?? []
                let aud = items.first(where: { $0.name == "aud" })?.value ?? ""
                let lxm = items.first(where: { $0.name == "lxm" })?.value ?? ""
                let token = (try? ServiceJWT.mint(
                    issuer: founderDID,
                    audience: aud,
                    method: lxm,
                    eventID: UUID().uuidString,
                    key: .p256(founderSigner)
                )) ?? ""
                return json(200, ["token": token])
            }
            return nil
        }

        private func forwardProxiedXRPC(_ request: LiveHTTPRequest, proxy: String) -> LiveHTTPResponse {
            let nsid = String(request.path.dropFirst("/xrpc/".count))
            let jwt = (try? ServiceJWT.mint(
                issuer: founderDID,
                audience: proxy,
                method: nsid,
                eventID: UUID().uuidString,
                key: .p256(founderSigner)
            )) ?? ""
            var targetURLStr = "http://127.0.0.1:\(groupHostPort)\(request.path)"
            if let query = request.query, !query.isEmpty { targetURLStr += "?\(query)" }
            guard let targetURL = URL(string: targetURLStr) else {
                return json(502, ["error": "InvalidProxyURL"])
            }
            var req = URLRequest(url: targetURL)
            req.httpMethod = request.method
            req.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if !request.body.isEmpty {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = request.body
            }
            let (outStatus, outData) = performSyncRequest(req)
            return LiveHTTPResponse(status: outStatus, headers: [:], body: outData)
        }

        private func handleMockPLC(_ request: LiveHTTPRequest) -> LiveHTTPResponse {
            let did = String(request.path.dropFirst())
            if request.method == "POST" {
                return storePLCOperation(did: did, body: request.body)
            }
            if request.method == "GET", let doc = lock.withLock({ didDocs[did] }) {
                return LiveHTTPResponse(status: 200, headers: [:], body: doc)
            }
            return json(404, ["error": "NotFound"])
        }

        private func storePLCOperation(did: String, body: Data) -> LiveHTTPResponse {
            guard let op = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
                return json(400, ["error": "InvalidOp"])
            }
            let alsoKnownAs = op["alsoKnownAs"] as? [String] ?? []
            var methods: [[String: Any]] = []
            if let vms = op["verificationMethods"] as? [String: String] {
                for (name, key) in vms {
                    let multibase = key.hasPrefix("did:key:") ? String(key.dropFirst("did:key:".count)) : key
                    methods.append([
                        "id": "\(did)#\(name)",
                        "type": "Multikey",
                        "controller": did,
                        "publicKeyMultibase": multibase,
                    ])
                }
            }
            var services: [[String: Any]] = []
            if let svcs = op["services"] as? [String: [String: Any]] {
                for (name, svc) in svcs {
                    services.append([
                        "id": "#\(name)",
                        "type": svc["type"] as? String ?? "AtprotoPersonalDataServer",
                        "serviceEndpoint": svc["endpoint"] as? String ?? "",
                    ])
                }
            }
            let doc: [String: Any] = [
                "@context": ["https://www.w3.org/ns/did/v1", "https://w3id.org/security/multikey/v1"],
                "id": did,
                "alsoKnownAs": alsoKnownAs,
                "verificationMethod": methods,
                "service": services,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: doc) {
                lock.withLock { didDocs[did] = data }
            }
            return json(200, [:])
        }

        private func oauthMetadata(origin: String) -> [String: Any] {
            [
                "issuer": origin,
                "authorization_endpoint": "\(origin)/oauth/authorize",
                "token_endpoint": "\(origin)/oauth/token",
                "pushed_authorization_request_endpoint": "\(origin)/oauth/par",
                "revocation_endpoint": "\(origin)/oauth/revoke",
                "response_types_supported": ["code"],
                "grant_types_supported": ["authorization_code", "refresh_token"],
                "code_challenge_methods_supported": ["S256"],
                "token_endpoint_auth_methods_supported": ["none"],
                "scopes_supported": ["atproto"],
                "dpop_signing_alg_values_supported": ["ES256"],
                "authorization_response_iss_parameter_supported": true,
                "require_pushed_authorization_requests": true,
                "client_id_metadata_document_supported": true,
            ]
        }

        private func performSyncRequest(_ req: URLRequest) -> (Int, Data) {
            final class ProxyResultBox: @unchecked Sendable {
                private let lock = NSLock()
                private var status = 502
                private var data = Data("{\"error\":\"ProxyFailed\"}".utf8)
                func set(status: Int?, data: Data?) {
                    lock.withLock {
                        if let status { self.status = status }
                        if let data { self.data = data }
                    }
                }

                func read() -> (Int, Data) {
                    lock.withLock { (status, data) }
                }
            }
            let sem = DispatchSemaphore(value: 0)
            let box = ProxyResultBox()
            URLSession.shared.dataTask(with: req) { data, response, _ in
                box.set(status: (response as? HTTPURLResponse)?.statusCode, data: data)
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 10)
            return box.read()
        }

        private func json(_ status: Int, _ object: [String: Any]) -> LiveHTTPResponse {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return LiveHTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: data)
        }
    }

    final class LocalPLCDIDResolver: DIDResolving, @unchecked Sendable {
        let plcOrigin: URL

        init(plcOrigin: URL) {
            self.plcOrigin = plcOrigin
        }

        func resolveHandleToDID(handle _: String) async throws -> String {
            throw NetworkError.requestFailed
        }

        func resolveDIDToPDSURL(did: String) async throws -> URL {
            try await resolveDIDToHandleAndPDSURL(did: did).1
        }

        func resolveDIDToHandleAndPDSURL(did: String) async throws -> (String, URL) {
            let url = plcOrigin.appendingPathComponent(did)
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let doc = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let services = doc["service"] as? [[String: Any]],
                  let pds = services.first(where: { ($0["id"] as? String) == "#atproto_pds" }),
                  let endpointStr = pds["serviceEndpoint"] as? String,
                  let endpointURL = URL(string: endpointStr)
            else {
                throw NetworkError.requestFailed
            }
            let handle = if let aka = (doc["alsoKnownAs"] as? [String])?.first, aka.hasPrefix("at://") {
                String(aka.dropFirst(5))
            } else {
                "handle.invalid"
            }
            return (handle, endpointURL)
        }
    }
#endif
