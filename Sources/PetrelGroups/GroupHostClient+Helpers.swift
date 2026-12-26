import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Petrel

public extension GroupHostClient {
    // MARK: - #atgrp Proxy Helpers

    /// Fetches detailed group state (`org.atgrp.internal.getGroup`) via `#atgrp`.
    func getGroup(
        group: DID,
        mode: GroupHostProxyMode? = nil
    ) async throws -> GroupDetailsResponse {
        try await callQuery(
            GroupHostMethod.getGroup,
            parameters: [URLQueryItem(name: "group", value: group.didString())],
            mode: mode ?? proxyMode
        )
    }

    /// Lists the groups on ``host`` that `actor` belongs to (`org.atgrp.internal.getActorGroups`).
    func getActorGroups(
        actor: ATIdentifier,
        limit: Int? = nil,
        cursor: String? = nil,
        mode: GroupHostProxyMode? = nil
    ) async throws -> ActorGroupsResponse {
        var params = [URLQueryItem(name: "actor", value: actor.description)]
        if let limit { params.append(URLQueryItem(name: "limit", value: String(limit))) }
        if let cursor { params.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try await callQuery(
            GroupHostMethod.getActorGroups,
            parameters: params,
            mode: mode ?? proxyMode
        )
    }

    /// Lists members and their roles in `group` (`org.atgrp.internal.listMembers`).
    func listMembers(
        group: DID,
        query: String? = nil,
        limit: Int? = nil,
        cursor: String? = nil,
        mode: GroupHostProxyMode? = nil
    ) async throws -> GroupMembersResponse {
        var params = [URLQueryItem(name: "group", value: group.didString())]
        if let query { params.append(URLQueryItem(name: "q", value: query)) }
        if let limit { params.append(URLQueryItem(name: "limit", value: String(limit))) }
        if let cursor { params.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try await callQuery(
            GroupHostMethod.listMembers,
            parameters: params,
            mode: mode ?? proxyMode
        )
    }

    /// Lists indexed records in one of `group`'s spaces (`org.atgrp.internal.listSpaceRecords`).
    func listSpaceRecords(
        group: DID,
        space: String,
        collection: NSID? = nil,
        limit: Int? = nil,
        cursor: String? = nil,
        field: String? = nil,
        equals: String? = nil,
        uri: ATProtocolURI? = nil,
        mode: GroupHostProxyMode? = nil
    ) async throws -> GroupSpaceRecordsResponse {
        var params = [
            URLQueryItem(name: "group", value: group.didString()),
            URLQueryItem(name: "space", value: space),
        ]
        if let collection { params.append(URLQueryItem(name: "collection", value: collection.description)) }
        if let limit { params.append(URLQueryItem(name: "limit", value: String(limit))) }
        if let cursor { params.append(URLQueryItem(name: "cursor", value: cursor)) }
        if let field { params.append(URLQueryItem(name: "field", value: field)) }
        if let equals { params.append(URLQueryItem(name: "equals", value: equals)) }
        if let uri { params.append(URLQueryItem(name: "uri", value: uri.uriString())) }
        return try await callQuery(
            GroupHostMethod.listSpaceRecords,
            parameters: params,
            mode: mode ?? proxyMode
        )
    }

    /// Redeems a founder admission JWT (`org.atgrp.internal.redeemAdmission`) on ``host``.
    func redeemAdmission(
        token: String,
        mode: GroupHostProxyMode? = nil
    ) async throws -> RedeemAdmissionResponse {
        try await callProcedure(
            GroupHostMethod.redeemAdmission,
            body: RedeemAdmissionWireInput(token: token),
            mode: mode ?? proxyMode
        )
    }

    /// Obtains a short-lived, DPoP-bound group access token (`org.atgrp.internal.getGroupAuth`)
    /// for acting as `group` within `space`.
    ///
    /// Always calls ``host/origin`` directly with founder service auth (`aud = <hostDid>#atgrp`,
    /// `lxm = org.atgrp.internal.getGroupAuth`) plus a fresh DPoP proof bound to `ephemeralKey`
    /// (with single `use_dpop_nonce` retry), because PDS proxying would strip the caller's `DPoP` header.
    func getGroupAuth(
        group: DID,
        space: String,
        ephemeralKey: OAuthEphemeralDPoPKey = OAuthEphemeralDPoPKey()
    ) async throws -> GroupAuthToken {
        let encodedBody = try PetrelJSON.encode(GetGroupAuthWireInput(group: group.didString(), space: space))
        let (output, nonce) = try await sendGetGroupAuthRequest(encodedBody: encodedBody, ephemeralKey: ephemeralKey)
        guard output.did == group else {
            throw GroupHostError.invalidProvisionResponse(
                "getGroupAuth returned DID \(output.did.didString()) for group \(group.didString())"
            )
        }
        return GroupAuthToken(
            did: output.did,
            accessJwt: output.accessJwt,
            pds: output.pds,
            collections: output.collections,
            expiresAt: output.expiresAt,
            scope: output.scope,
            repoCollections: output.repoCollections,
            dpopKey: ephemeralKey,
            dpopNonce: nonce
        )
    }
}

// MARK: - Internal Transport Helpers

extension GroupHostClient {
    func sendSignedPost(
        to endpointURL: URL,
        authorization: String,
        dpopProof: String,
        body: Data
    ) async throws -> (Data, HTTPURLResponse) {
        var urlRequest = URLRequest(url: endpointURL)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 20.0
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue(authorization, forHTTPHeaderField: "Authorization")
        urlRequest.setValue(dpopProof, forHTTPHeaderField: "DPoP")
        urlRequest.httpBody = body
        return try await client.networkService.executeAuthProtocolRequest(urlRequest)
    }

    private func sendGetGroupAuthRequest(
        encodedBody: Data,
        ephemeralKey: OAuthEphemeralDPoPKey
    ) async throws -> (GetGroupAuthWireOutput, String?) {
        let endpointURL = host.origin.appendingPathComponent("xrpc/\(GroupHostMethod.getGroupAuth)")
        var nonce: String?
        var responseData = Data()
        var httpResponse: HTTPURLResponse?

        for attempt in 0 ... 1 {
            let serviceAuth = try await client.getServiceAuthToken(
                audience: host.serviceReference,
                lexiconMethod: GroupHostMethod.getGroupAuth
            )
            let (dpopProof, _) = try await client.prepareEphemeralOAuthRequestAuth(
                method: "POST",
                endpoint: endpointURL,
                issuer: host.originString,
                ephemeralKey: ephemeralKey,
                nonce: nonce
            )
            let (data, response) = try await sendSignedPost(
                to: endpointURL,
                authorization: serviceAuth.authorizationHeaderValue,
                dpopProof: dpopProof,
                body: encodedBody
            )
            if let serverNonce = Self.headerValue("DPoP-Nonce", in: response), !serverNonce.isEmpty {
                nonce = serverNonce
                if attempt == 0, Self.isUseDPoPNonceChallenge(data: data, response: response) {
                    continue
                }
            }
            responseData = data
            httpResponse = response
            break
        }

        guard let httpResponse else {
            throw GroupHostError.invalidProvisionResponse("no response from getGroupAuth")
        }
        guard (200 ..< 300).contains(httpResponse.statusCode) else {
            throw Self.mapHostError(statusCode: httpResponse.statusCode, data: responseData)
        }
        return try (PetrelJSON.decode(GetGroupAuthWireOutput.self, from: responseData), nonce)
    }

    private func callQuery<Output: Decodable>(
        _ nsid: String,
        parameters: [URLQueryItem],
        mode: GroupHostProxyMode
    ) async throws -> Output {
        switch mode {
        case .pdsProxy:
            let response = try await client.query(
                nsid,
                parameters: parameters,
                options: XRPCCallOptions(proxy: host.proxyHeaderValue)
            )
            return try response.decode(Output.self)
        case .directServiceAuth:
            var components = URLComponents(
                url: host.origin.appendingPathComponent("xrpc/\(nsid)"),
                resolvingAgainstBaseURL: false
            )
            if !parameters.isEmpty {
                components?.queryItems = parameters
            }
            guard let url = components?.url else {
                throw GroupHostError.invalidHostOrigin("could not build URL for \(nsid)")
            }
            let serviceAuth = try await client.getServiceAuthToken(
                audience: host.serviceReference,
                lexiconMethod: nsid
            )
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 20.0
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(serviceAuth.authorizationHeaderValue, forHTTPHeaderField: "Authorization")
            let (data, response) = try await client.networkService.executeAuthProtocolRequest(request)
            guard (200 ..< 300).contains(response.statusCode) else {
                throw Self.mapHostError(statusCode: response.statusCode, data: data)
            }
            return try PetrelJSON.decode(Output.self, from: data)
        }
    }

    private func callProcedure<Input: Encodable, Output: Decodable>(
        _ nsid: String,
        body: Input,
        mode: GroupHostProxyMode
    ) async throws -> Output {
        switch mode {
        case .pdsProxy:
            let response = try await client.procedure(
                nsid,
                body: .json(encoding: body),
                options: XRPCCallOptions(proxy: host.proxyHeaderValue)
            )
            return try response.decode(Output.self)
        case .directServiceAuth:
            let url = host.origin.appendingPathComponent("xrpc/\(nsid)")
            let serviceAuth = try await client.getServiceAuthToken(
                audience: host.serviceReference,
                lexiconMethod: nsid
            )
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 20.0
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(serviceAuth.authorizationHeaderValue, forHTTPHeaderField: "Authorization")
            request.httpBody = try PetrelJSON.encode(body)
            let (data, response) = try await client.networkService.executeAuthProtocolRequest(request)
            guard (200 ..< 300).contains(response.statusCode) else {
                throw Self.mapHostError(statusCode: response.statusCode, data: data)
            }
            return try PetrelJSON.decode(Output.self, from: data)
        }
    }

    static func headerValue(_ name: String, in response: HTTPURLResponse) -> String? {
        for (key, value) in response.allHeaderFields {
            guard let keyString = key as? String,
                  keyString.caseInsensitiveCompare(name) == .orderedSame,
                  let valueString = value as? String
            else { continue }
            return valueString
        }
        return nil
    }

    static func isUseDPoPNonceChallenge(data: Data, response: HTTPURLResponse) -> Bool {
        guard response.statusCode == 400 || response.statusCode == 401 else { return false }
        let body = try? PetrelJSON.decode(HostErrorBody.self, from: data)
        if body?.error == "use_dpop_nonce" { return true }
        let challenge = headerValue("WWW-Authenticate", in: response)
        return challenge?.lowercased().contains("error=\"use_dpop_nonce\"") == true
    }

    static func mapHostError(statusCode: Int, data: Data) -> any Error {
        let parsed = try? PetrelJSON.decode(HostErrorBody.self, from: data)
        let statusError = parsed?.error.flatMap { AccountStatusError(xrpcErrorName: $0, message: parsed?.message) }
        if let statusError { return statusError }
        switch parsed?.error {
        case "UntrustedApp":
            return GroupHostError.untrustedApp(parsed?.message)
        case "InvalidScope":
            return GroupHostError.invalidScope(parsed?.message ?? "invalid scope")
        case "HandleTaken":
            return GroupHostError.handleTaken(parsed?.message)
        case "InvalidHandle":
            return GroupHostError.invalidHandle(parsed?.message)
        case "NotAllowed":
            return GroupHostError.notAllowed(parsed?.message)
        default:
            return GroupHostError.hostError(statusCode: statusCode, error: parsed?.error, message: parsed?.message)
        }
    }
}
