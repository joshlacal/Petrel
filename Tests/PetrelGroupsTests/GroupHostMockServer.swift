#if DEBUG
    import Crypto
    import Foundation
    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif
    import PetrelCrypto

    struct ForcedHostError {
        let status: Int
        let error: String
        let message: String
    }

    final class MockFounderPDSAndGroupHost: MockHostBackend, @unchecked Sendable {
        struct CapturedRequest: @unchecked Sendable {
            let host: String
            let path: String
            let query: String?
            let method: String
            let headers: [String: String]
            let body: Data

            func headerValue(_ name: String) -> String? {
                headers.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value
            }
        }

        let founderPDSHost = "pds.founder.test"
        let groupHostName = "groups.example.test"
        let founderDID = "did:plc:founder234567abcdefghijk"
        let newGroupDID: String
        let founderSigner: P256.Signing.PrivateKey
        let founderKey: P256Keypair

        private let lock = NSLock()
        private var captured: [CapturedRequest] = []
        private var lastPARState: String?
        var requireDPoPNonceOnFirstProvision = true
        var forcedProvisionError: ForcedHostError?
        var returnedGroupDIDOverride: String?
        var returnedMemberOverride: String?
        var revokedTokens: [String] = []
        var groupHostGrantedScope: String?

        init(newGroupDID: String = "did:plc:newgroup234567abcdefghij") {
            self.newGroupDID = newGroupDID
            founderSigner = P256.Signing.PrivateKey()
            founderKey = P256Keypair(founderSigner)
        }

        var requests: [CapturedRequest] {
            lock.withLock { captured }
        }

        var revoked: [String] {
            lock.withLock { revokedTokens }
        }

        var capturedPARState: String? {
            lock.withLock { lastPARState }
        }

        func serves(host: String) -> Bool {
            host == founderPDSHost || host == groupHostName
        }

        func handle(_ request: URLRequest, body: Data) -> (HTTPURLResponse, Data) {
            guard let url = request.url, let host = url.host?.lowercased() else {
                return makeFallbackErrorResponse()
            }
            let path = url.path
            let headers = request.allHTTPHeaderFields ?? [:]
            lock.withLock {
                captured.append(CapturedRequest(
                    host: host,
                    path: path,
                    query: url.query,
                    method: request.httpMethod ?? "GET",
                    headers: headers,
                    body: body
                ))
            }
            if host == founderPDSHost {
                return handleFounderPDS(url: url, path: path, headers: headers)
            }
            return handleGroupHost(url: url, path: path, headers: headers, body: body)
        }

        private func handleFounderPDS(
            url: URL,
            path: String,
            headers: [String: String]
        ) -> (HTTPURLResponse, Data) {
            if path == "/.well-known/oauth-protected-resource" {
                return jsonResponse(url: url, status: 200, object: [
                    "resource": "https://\(founderPDSHost)",
                    "authorization_servers": ["https://\(founderPDSHost)"],
                ])
            }
            if path == "/.well-known/oauth-authorization-server" {
                return jsonResponse(url: url, status: 200, object: oauthServerMetadata(origin: "https://\(founderPDSHost)"))
            }
            if path == "/xrpc/com.atproto.server.getServiceAuth" {
                return handleServiceAuth(url: url)
            }
            let proxyHeader = headers.first(where: { $0.key.caseInsensitiveCompare("atproto-proxy") == .orderedSame })?.value
            if proxyHeader == "did:web:\(groupHostName)#atgrp" {
                return handleProxiedGroupMethod(url: url, path: path)
            }
            return jsonResponse(url: url, status: 404, object: ["error": "MethodNotImplemented"])
        }

        private func handleServiceAuth(url: URL) -> (HTTPURLResponse, Data) {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let aud = items.first(where: { $0.name == "aud" })?.value ?? ""
            let lxm = items.first(where: { $0.name == "lxm" })?.value ?? ""
            let jwt = (try? ServiceJWT.mint(
                issuer: founderDID,
                audience: aud,
                method: lxm,
                eventID: UUID().uuidString,
                key: .p256(founderSigner)
            )) ?? ""
            return jsonResponse(url: url, status: 200, object: ["token": jwt])
        }

        private func handleProxiedGroupMethod(url: URL, path: String) -> (HTTPURLResponse, Data) {
            switch path {
            case "/xrpc/org.atgrp.internal.getGroup":
                return jsonResponse(url: url, status: 200, object: [
                    "group": [
                        "did": newGroupDID,
                        "handle": "alpha.groups.example.test",
                        "displayName": "Alpha Team",
                        "joinPolicy": "approval",
                        "memberCount": 2,
                    ],
                    "roles": [],
                    "bindings": [],
                    "spaces": [],
                ])
            case "/xrpc/org.atgrp.internal.getActorGroups":
                return jsonResponse(url: url, status: 200, object: [
                    "groups": [[
                        "did": newGroupDID,
                        "handle": "alpha.groups.example.test",
                        "displayName": "Alpha Team",
                    ]],
                ])
            case "/xrpc/org.atgrp.internal.listMembers":
                return jsonResponse(url: url, status: 200, object: [
                    "members": [[
                        "actor": ["did": founderDID, "handle": "founder.test"],
                        "roles": [["role": "admin"]],
                    ]],
                ])
            case "/xrpc/org.atgrp.internal.listSpaceRecords":
                return jsonResponse(url: url, status: 200, object: ["records": []])
            case "/xrpc/org.atgrp.internal.redeemAdmission":
                return jsonResponse(url: url, status: 200, object: ["issuer": "did:web:app.example.test"])
            default:
                return jsonResponse(url: url, status: 404, object: ["error": "MethodNotImplemented"])
            }
        }
    }

    private extension MockFounderPDSAndGroupHost {
        func handleGroupHost(
            url: URL,
            path: String,
            headers: [String: String],
            body: Data
        ) -> (HTTPURLResponse, Data) {
            switch path {
            case "/.well-known/oauth-protected-resource":
                return jsonResponse(url: url, status: 200, object: [
                    "resource": "https://\(groupHostName)",
                    "authorization_servers": ["https://\(groupHostName)"],
                ])
            case "/.well-known/oauth-authorization-server":
                return jsonResponse(url: url, status: 200, object: oauthServerMetadata(origin: "https://\(groupHostName)"))
            case "/oauth/par":
                return handlePAR(url: url, body: body)
            case "/oauth/token":
                return handleToken(url: url)
            case "/oauth/revoke":
                return handleRevoke(url: url, body: body)
            case "/xrpc/org.atgrp.internal.provisionGroup":
                return handleProvisionGroup(url: url, headers: headers)
            case "/xrpc/org.atgrp.internal.getGroupAuth":
                return handleGetGroupAuth(url: url, headers: headers)
            case "/xrpc/org.atgrp.internal.getGroup":
                if let forced = forcedProvisionError {
                    return jsonResponse(url: url, status: forced.status, object: ["error": forced.error, "message": forced.message])
                }
                return jsonResponse(url: url, status: 404, object: ["error": "MethodNotImplemented"])
            default:
                return jsonResponse(url: url, status: 404, object: ["error": "MethodNotImplemented"])
            }
        }

        func handlePAR(url: URL, body: Data) -> (HTTPURLResponse, Data) {
            let form = parseForm(body)
            if let state = form["state"] {
                lock.withLock { lastPARState = state }
            }
            return jsonResponse(
                url: url,
                status: 201,
                headers: ["DPoP-Nonce": "par-nonce-1"],
                object: ["request_uri": "urn:ietf:params:oauth:request_uri:grp-par-1", "expires_in": 60]
            )
        }

        func handleToken(url: URL) -> (HTTPURLResponse, Data) {
            let targetDID = returnedGroupDIDOverride ?? newGroupDID
            let member = returnedMemberOverride ?? founderDID
            return jsonResponse(
                url: url,
                status: 200,
                headers: ["DPoP-Nonce": "tok-nonce-1"],
                object: [
                    "access_token": "grp-signin-access-1",
                    "token_type": "DPoP",
                    "expires_in": 3600,
                    "refresh_token": "grp-signin-refresh-1",
                    "scope": defaultGrantedScope(for: targetDID),
                    "sub": targetDID,
                    "member": member,
                ]
            )
        }

        func handleRevoke(url: URL, body: Data) -> (HTTPURLResponse, Data) {
            let text = String(data: body, encoding: .utf8) ?? ""
            let token = text.split(separator: "&").compactMap { pair -> String? in
                let kv = pair.split(separator: "=", maxSplits: 1)
                return kv.count == 2 && kv[0] == "token" ? String(kv[1]) : nil
            }.first ?? ""
            lock.withLock { revokedTokens.append(token) }
            return jsonResponse(url: url, status: 200, headers: ["DPoP-Nonce": "revoke-nonce-1"], object: [:])
        }

        func handleProvisionGroup(url: URL, headers: [String: String]) -> (HTTPURLResponse, Data) {
            let dpopHeader = headers.first(where: { $0.key.caseInsensitiveCompare("DPoP") == .orderedSame })?.value
            let payload = dpopHeader.flatMap(decodeJWTPayload)
            if requireDPoPNonceOnFirstProvision, payload?["nonce"] == nil {
                return jsonResponse(
                    url: url,
                    status: 401,
                    headers: [
                        "DPoP-Nonce": "host-nonce-1",
                        "WWW-Authenticate": "DPoP error=\"use_dpop_nonce\", error_description=\"nonce required\"",
                    ],
                    object: ["error": "use_dpop_nonce", "message": "DPoP nonce required"]
                )
            }
            if let forced = forcedProvisionError {
                return jsonResponse(
                    url: url,
                    status: forced.status,
                    headers: ["DPoP-Nonce": "host-nonce-2"],
                    object: ["error": forced.error, "message": forced.message]
                )
            }
            let targetDID = returnedGroupDIDOverride ?? newGroupDID
            let member = returnedMemberOverride ?? founderDID
            return jsonResponse(
                url: url,
                status: 200,
                headers: ["DPoP-Nonce": "host-nonce-2"],
                object: [
                    "did": targetDID,
                    "meta": "at:space/\(targetDID)/org.atgrp.meta/self",
                    "members": "at:space/\(targetDID)/org.atgrp.members/self",
                    "session": [
                        "access_token": "grp-access-1",
                        "token_type": "DPoP",
                        "expires_in": 3600,
                        "refresh_token": "grp-refresh-1",
                        "scope": defaultGrantedScope(for: targetDID),
                        "sub": targetDID,
                        "member": member,
                    ],
                ]
            )
        }

        func handleGetGroupAuth(url: URL, headers: [String: String]) -> (HTTPURLResponse, Data) {
            let dpopHeader = headers.first(where: { $0.key.caseInsensitiveCompare("DPoP") == .orderedSame })?.value
            let payload = dpopHeader.flatMap(decodeJWTPayload)
            if payload?["nonce"] == nil {
                return jsonResponse(
                    url: url,
                    status: 401,
                    headers: ["DPoP-Nonce": "auth-nonce-1"],
                    object: ["error": "use_dpop_nonce", "message": "nonce required"]
                )
            }
            if let forced = forcedProvisionError {
                return jsonResponse(
                    url: url,
                    status: forced.status,
                    headers: ["DPoP-Nonce": "auth-nonce-2"],
                    object: ["error": forced.error, "message": forced.message]
                )
            }
            return jsonResponse(
                url: url,
                status: 200,
                headers: ["DPoP-Nonce": "auth-nonce-2"],
                object: [
                    "did": newGroupDID,
                    "accessJwt": "short-lived-group-jwt",
                    "pds": "https://\(groupHostName)",
                    "collections": [["collection": "online.tidder.post"]],
                    "expiresAt": "2026-12-25T12:00:00Z",
                    "scope": "atproto space:online.tidder.communitySpace?authority=\(newGroupDID)&collection=online.tidder.post",
                ]
            )
        }

        func defaultGrantedScope(for targetDID: String) -> String {
            groupHostGrantedScope
                ?? "atproto space:online.tidder.communitySpace?authority=\(targetDID)&collection=online.tidder.post&action=read&action=create&action=update&action=delete "
                + "space:online.tidder.communitySpace?authority=\(targetDID)&action=read&manage=create&manage=update"
        }

        func oauthServerMetadata(origin: String) -> [String: Any] {
            [
                "issuer": origin,
                "authorization_endpoint": "\(origin)/oauth/authorize",
                "token_endpoint": "\(origin)/oauth/token",
                "pushed_authorization_request_endpoint": "\(origin)/oauth/par",
                "revocation_endpoint": "\(origin)/oauth/revoke",
                "response_types_supported": ["code"],
                "grant_types_supported": ["authorization_code", "refresh_token"],
                "code_challenge_methods_supported": ["S256"],
                "token_endpoint_auth_methods_supported": ["none", "private_key_jwt"],
                "token_endpoint_auth_signing_alg_values_supported": ["ES256"],
                "scopes_supported": ["atproto"],
                "dpop_signing_alg_values_supported": ["ES256"],
                "authorization_response_iss_parameter_supported": true,
                "require_pushed_authorization_requests": true,
                "client_id_metadata_document_supported": true,
            ]
        }

        func makeHTTPResponse(url: URL, status: Int, headers: [String: String]? = nil) -> HTTPURLResponse {
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
                preconditionFailure("Failed to construct HTTPURLResponse for \(url)")
            }
            return response
        }

        func jsonResponse(url: URL, status: Int, headers: [String: String] = [:], object: [String: Any]) -> (HTTPURLResponse, Data) {
            var allHeaders = headers
            allHeaders["Content-Type"] = "application/json"
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return (makeHTTPResponse(url: url, status: status, headers: allHeaders), data)
        }

        func makeFallbackErrorResponse() -> (HTTPURLResponse, Data) {
            guard let url = URL(string: "https://invalid.local") else { preconditionFailure("Invalid fallback URL") }
            return (makeHTTPResponse(url: url, status: 400), Data("{\"error\":\"InvalidRequest\"}".utf8))
        }

        func parseForm(_ data: Data) -> [String: String] {
            let text = String(data: data, encoding: .utf8) ?? ""
            var result: [String: String] = [:]
            for pair in text.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { continue }
                let key = String(kv[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[0])
                let val = String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[1])
                result[key] = val
            }
            return result
        }

        func decodeJWTPayload(_ compact: String) -> [String: Any]? {
            let parts = compact.split(separator: ".")
            guard parts.count == 3 else { return nil }
            var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while b64.count % 4 != 0 {
                b64.append("=")
            }
            guard let data = Data(base64Encoded: b64) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }
#endif
