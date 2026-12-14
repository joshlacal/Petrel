//
//  OAuthDeviceDelegation.swift
//  Petrel
//
//  Optional ATProto OAuth Authorization Server Device-Delegation Extension
//  (`atproto_device_delegation_endpoint` +
//  `urn:atproto:params:oauth:grant-type:device-delegation`).
//
//  Strictly decoupled from any application-level E2EE layer: only OAuth
//  metadata and the new device's public DPoP key thumbprint (`jkt`) ever
//  traverse the Authorization Server.
//

import Crypto
import Foundation
import PetrelCrypto
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Constants and validation helpers for the optional ATProto OAuth
/// Device-Delegation Extension.
public enum OAuthDeviceDelegation {
    /// OAuth 2.0 extension grant type URI for redeeming a single-use delegated code.
    public static let grantType = "urn:atproto:params:oauth:grant-type:device-delegation"
    /// AS metadata key naming the device-delegation endpoint.
    public static let metadataEndpointField = "atproto_device_delegation_endpoint"
    /// Maximum UTF-8 byte length for the optional `device_label` audit hint.
    public static let maximumDeviceLabelBytes = 128

    /// Validates that `jkt` is an unpadded 43-character base64url string
    /// decoding to a 32-byte SHA-256 RFC 7638 JWK thumbprint.
    public static func isValidJKT(_ jkt: String) -> Bool {
        guard jkt.utf8.count == 43,
              jkt.utf8.allSatisfy({ byte in
                  (65 ... 90).contains(byte)
                      || (97 ... 122).contains(byte)
                      || (48 ... 57).contains(byte)
                      || byte == 45
                      || byte == 95
              }),
              let decoded = try? JWTBase64URL.decode(jkt, maxBytes: 64)
        else {
            return false
        }
        return decoded.count == 32
    }

    /// Validates an optional `device_label` display hint (<= 128 UTF-8 bytes,
    /// printable characters only, no ASCII control bytes).
    public static func isValidDeviceLabel(_ label: String) -> Bool {
        label.utf8.count <= maximumDeviceLabelBytes
            && label.utf8.allSatisfy { $0 >= 0x20 && $0 != 0x7F }
    }
}

/// A fresh pre-login ES256 (P-256) DPoP keypair and its RFC 7638 SHA-256 JWK
/// thumbprint (`jkt`) for use with ATProto OAuth device delegation.
///
/// The New Device calls ``generate()`` before signing in, embeds ``jkt`` in its
/// out-of-band offer (e.g. QR handshake), and later passes this value to
/// `redeemDeviceDelegation(...)` so the token exchange is cryptographically
/// bound to the exact keypair advertised to the delegating device.
public struct DeviceDelegationDPoPKey: Sendable, Equatable {
    /// Raw 32-byte P-256 private scalar representation.
    public let rawRepresentation: Data
    /// 43-character unpadded base64url SHA-256 JWK thumbprint (RFC 7638).
    public let jkt: String

    /// Generates a fresh P-256 DPoP keypair and computes its RFC 7638 thumbprint.
    public static func generate() throws -> DeviceDelegationDPoPKey {
        let key = P256.Signing.PrivateKey()
        return try DeviceDelegationDPoPKey(rawRepresentation: key.rawRepresentation)
    }

    /// Reconstructs a `DeviceDelegationDPoPKey` from a 32-byte P-256 private scalar.
    public init(rawRepresentation: Data) throws {
        let privateKey = try P256.Signing.PrivateKey(rawRepresentation: rawRepresentation)
        let x963 = privateKey.publicKey.x963Representation
        let x = JWTBase64URL.encode(Data(x963.dropFirst().prefix(32)))
        let y = JWTBase64URL.encode(Data(x963.suffix(32)))
        let canonicalJSON = "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"\(x)\",\"y\":\"\(y)\"}"
        let digest = SHA256.hash(data: Data(canonicalJSON.utf8))
        let thumbprint = JWTBase64URL.encode(Data(digest))
        guard OAuthDeviceDelegation.isValidJKT(thumbprint) else {
            throw AuthError.dpopKeyError
        }
        self.rawRepresentation = rawRepresentation
        jkt = thumbprint
    }
}

/// Response returned by `POST <atproto_device_delegation_endpoint>`.
public struct DeviceDelegationResponse: Codable, Sendable, Equatable {
    /// Opaque single-use authorization code (60-second TTL, bound to ``jkt``).
    public let code: String
    /// Remaining lifetime of ``code`` in seconds (typically 60).
    public let expiresIn: Int
    /// Normalized space-delimited OAuth scopes granted to the delegated code.
    public let scope: String
    /// Echoed RFC 7638 SHA-256 JWK thumbprint of the new device's DPoP key.
    public let jkt: String
    /// Canonical Authorization Server issuer origin.
    public let issuer: String
    /// Authorization Server `/oauth/token` endpoint URL.
    public let tokenEndpoint: String

    public init(
        code: String,
        expiresIn: Int,
        scope: String,
        jkt: String,
        issuer: String,
        tokenEndpoint: String
    ) {
        self.code = code
        self.expiresIn = expiresIn
        self.scope = scope
        self.jkt = jkt
        self.issuer = issuer
        self.tokenEndpoint = tokenEndpoint
    }

    private enum CodingKeys: String, CodingKey {
        case code
        case expiresIn = "expires_in"
        case scope
        case jkt
        case issuer
        case tokenEndpoint = "token_endpoint"
    }
}

/// Typed errors raised during ATProto OAuth device-delegation discovery,
/// code minting, or code redemption.
public enum DeviceDelegationError: Error, LocalizedError, Sendable, Equatable {
    /// The Authorization Server does not advertise `atproto_device_delegation_endpoint`
    /// and `urn:atproto:params:oauth:grant-type:device-delegation`. Callers should
    /// fall back cleanly to standard ATProto OAuth (`authorization_code` + PAR + PKCE).
    case unsupportedByAuthorizationServer(issuer: String)
    /// The supplied `jkt` is not a valid 43-character unpadded base64url 32-byte thumbprint.
    case invalidJKT
    /// The requested or returned scope is malformed, lacks `atproto`, or exceeds delegator grants.
    case invalidScope(String?)
    /// The optional `device_label` exceeded 128 UTF-8 bytes or contained control characters.
    case invalidDeviceLabel
    /// The supplied `client_id` is malformed or does not match this client's configured `client_id`.
    case invalidClientID
    /// The supplied delegation code is empty or contains control characters.
    case invalidCode
    /// The caller-supplied `token_endpoint` did not match the validated AS metadata's `token_endpoint`.
    case tokenEndpointMismatch(expected: String, actual: String)
    /// The Authorization Server refused delegation because the client is not authorized (`403 unauthorized_client`).
    case unauthorizedClient(String?)
    /// The Authorization Server denied delegation for the current account or session (`403 access_denied`).
    case accessDenied(String?)
    /// The Authorization Server rate-limited device delegation (`429 slow_down`).
    case slowDown(retryAfter: Int?)
    /// The delegated code was expired, already consumed, or presented with the wrong DPoP key (`400 invalid_grant`).
    case invalidGrant(String?)
    /// The delegator's access token or DPoP proof was rejected (`401 invalid_token`).
    case invalidToken(String?)
    /// The Authorization Server continued to demand a fresh `DPoP-Nonce` after the single retry.
    case nonceRetryExhausted
    /// The Authorization Server returned another non-2xx OAuth error.
    case serverError(statusCode: Int, error: String?, description: String?)
    /// The Authorization Server returned a malformed or inconsistent payload.
    case invalidResponse(String?)

    public var errorDescription: String? {
        switch self {
        case let .unsupportedByAuthorizationServer(issuer):
            return "Authorization server \(issuer) does not support ATProto OAuth device delegation."
        case .invalidJKT:
            return "The new device DPoP thumbprint (jkt) must be a 43-character base64url SHA-256 digest."
        case let .invalidScope(detail):
            return "Invalid device-delegation scope\(detail.map { ": \($0)" } ?? ".")."
        case .invalidDeviceLabel:
            return "The device label must be at most 128 UTF-8 bytes without control characters."
        case .invalidClientID:
            return "The client_id is invalid or does not match the configured OAuth client."
        case .invalidCode:
            return "The device-delegation code is empty or malformed."
        case let .tokenEndpointMismatch(expected, actual):
            return "Token endpoint '\(actual)' does not match authorization server metadata '\(expected)'."
        case let .unauthorizedClient(detail):
            return "Client is not authorized for device delegation\(detail.map { ": \($0)" } ?? ".")."
        case let .accessDenied(detail):
            return "Device delegation was denied\(detail.map { ": \($0)" } ?? ".")."
        case let .slowDown(retryAfter):
            return "Device delegation rate limit exceeded\(retryAfter.map { " (retry after \($0)s)" } ?? ".")."
        case let .invalidGrant(detail):
            return "Device-delegation code rejected\(detail.map { ": \($0)" } ?? ".")."
        case let .invalidToken(detail):
            return "Delegating session token rejected\(detail.map { ": \($0)" } ?? ".")."
        case .nonceRetryExhausted:
            return "Authorization server still required a fresh DPoP nonce after retry."
        case let .serverError(statusCode, error, description):
            let suffix = [error, description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": ")
            return "Device delegation failed with HTTP \(statusCode)\(suffix.isEmpty ? "" : " (\(suffix))")."
        case let .invalidResponse(detail):
            return "Invalid device-delegation response\(detail.map { ": \($0)" } ?? ".")."
        }
    }
}

private struct DeviceDelegationRequestBody: Encodable {
    let jkt: String
    let scope: String
    let clientId: String?
    let deviceLabel: String?

    private enum CodingKeys: String, CodingKey {
        case jkt
        case scope
        case clientId = "client_id"
        case deviceLabel = "device_label"
    }
}

extension OAuthCore {
    // MARK: - Device Delegation Capability Discovery

    /// Checks whether the Authorization Server governing `did` (or the current
    /// account) advertises `atproto_device_delegation_endpoint` and
    /// `urn:atproto:params:oauth:grant-type:device-delegation`.
    func supportsDeviceDelegation(for did: String? = nil) async -> Bool {
        guard let metadata = try? await resolveMetadataForDeviceDelegation(for: did) else {
            return false
        }
        return metadata.supportsDeviceDelegation
    }

    private func resolveAccount(for did: String?) async throws -> Account {
        if let did {
            if let cached = await accountManager.getAccount(did: did) {
                return cached
            }
            if let stored = try? await storage.getAccount(for: did) {
                return stored
            }
            throw AuthError.noActiveAccount
        }
        guard let current = await accountManager.getCurrentAccount() else {
            throw AuthError.noActiveAccount
        }
        return current
    }

    private func resolveMetadataForDeviceDelegation(for did: String?) async throws -> AuthorizationServerMetadata {
        let account = try await resolveAccount(for: did)
        if let stored = account.authorizationServerMetadata, stored.supportsDeviceDelegation {
            return stored
        }
        if let storedIssuer = account.authorizationServerMetadata?.issuer,
           (try? OAuthOrigin.requireCanonical(storedIssuer)) != nil
        {
            if let fresh = try? await fetchAuthorizationServerMetadata(issuer: storedIssuer) {
                return fresh
            }
            if let stored = account.authorizationServerMetadata {
                return stored
            }
        }
        return try await resolveAuthorizationServer(forPDS: account.pdsURL)
    }

    // MARK: - Delegator: Request Single-Use Device-Delegation Code

    /// Requests a single-use, 60-second delegated authorization code bound to
    /// `jkt` from the signed-in account's Authorization Server.
    ///
    /// Zero application-level or E2EE secrets are ever sent; the JSON request
    /// carries only `{ jkt, scope, client_id?, device_label? }`.
    func requestDeviceDelegation(
        jkt: String,
        scope: String? = nil,
        clientId: String? = nil,
        deviceLabel: String? = nil,
        for did: String? = nil
    ) async throws -> DeviceDelegationResponse {
        guard OAuthDeviceDelegation.isValidJKT(jkt) else {
            throw DeviceDelegationError.invalidJKT
        }
        if let deviceLabel, !OAuthDeviceDelegation.isValidDeviceLabel(deviceLabel) {
            throw DeviceDelegationError.invalidDeviceLabel
        }
        if let clientId {
            guard OAuthOrigin.isEndpointURL(clientId), clientId.utf8.count <= 4_096 else {
                throw DeviceDelegationError.invalidClientID
            }
        }

        let account = try await resolveAccount(for: did)
        let targetDID = account.did
        guard var session = await currentSession(for: targetDID) else {
            throw AuthError.noActiveAccount
        }
        guard session.tokenType == .dpop else {
            throw DeviceDelegationError.invalidToken("delegation requires a DPoP-bound OAuth session")
        }

        let requestedScope: String
        if let scope {
            requestedScope = scope
        } else if !session.grantedScopes.isEmpty {
            requestedScope = session.grantedScopes.sorted().joined(separator: " ")
        } else {
            requestedScope = oauthConfig.scope
        }
        let trimmedScope = requestedScope.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedScope.isEmpty, ATProtoScopeSet(scope: trimmedScope).includesAtproto else {
            throw DeviceDelegationError.invalidScope("scope must include atproto")
        }

        let metadata = try await resolveMetadataForDeviceDelegation(for: targetDID)
        guard let endpoint = metadata.validatedDeviceDelegationEndpoint,
              let endpointURL = URL(string: endpoint)
        else {
            throw DeviceDelegationError.unsupportedByAuthorizationServer(issuer: metadata.issuer)
        }

        let payload = DeviceDelegationRequestBody(
            jkt: jkt,
            scope: trimmedScope,
            clientId: clientId,
            deviceLabel: deviceLabel
        )
        let bodyEncoder = JSONEncoder()
        bodyEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bodyData = try bodyEncoder.encode(payload)

        var nonceOverride: String?
        var retriedNonce = false
        var retriedRefresh = false

        while true {
            let proof = try await createDPoPProof(
                for: "POST",
                url: endpoint,
                type: .resourceAccess,
                accessToken: session.accessToken,
                did: targetDID,
                nonce: nonceOverride
            )
            var request = URLRequest(url: endpointURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 30.0
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("DPoP \(session.accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue(proof, forHTTPHeaderField: "DPoP")
            request.httpBody = bodyData

            let (data, response) = try await sendToAuthorizationServer(request)

            if let serverNonce = response.value(forHTTPHeaderField: "DPoP-Nonce"), !serverNonce.isEmpty {
                await recordNonce(serverNonce, endpoint: endpoint, key: .account(targetDID))
                if !retriedNonce, Self.isUseDPoPNonceChallenge(data: data, response: response) {
                    nonceOverride = serverNonce
                    retriedNonce = true
                    continue
                }
            }

            if response.statusCode == 401,
               !retriedRefresh,
               Self.isRefreshableDelegationTokenRejection(data: data, response: response),
               await accountManager.getCurrentAccount()?.did == targetDID,
               session.refreshToken != nil
            {
                retriedRefresh = true
                if case .refreshedSuccessfully = try await refreshTokenIfNeeded(forceRefresh: true),
                   let refreshed = await currentSession(for: targetDID)
                {
                    session = refreshed
                    continue
                }
            }

            if response.statusCode == 201 || response.statusCode == 200 {
                let decoded: DeviceDelegationResponse
                do {
                    decoded = try JSONCoders.decode(DeviceDelegationResponse.self, from: data)
                } catch {
                    throw DeviceDelegationError.invalidResponse("malformed JSON payload")
                }
                guard !decoded.code.isEmpty,
                      decoded.code.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }),
                      decoded.expiresIn > 0,
                      decoded.jkt == jkt,
                      decoded.issuer == metadata.issuer,
                      OAuthOrigin.isEndpointURL(decoded.tokenEndpoint),
                      Self.endpointsMatch(decoded.tokenEndpoint, metadata.tokenEndpoint),
                      ATProtoScopeSet(scope: decoded.scope).includesAtproto
                else {
                    throw DeviceDelegationError.invalidResponse("delegation response failed binding checks")
                }
                return decoded
            }

            throw Self.mapDeviceDelegationError(data: data, response: response)
        }
    }

    // MARK: - New Device: Redeem Single-Use Delegated Code

    /// Exchanges a single-use device-delegation code directly at the
    /// Authorization Server's `/oauth/token` endpoint using the New Device's
    /// pre-generated `dpopKey`, validates the account's live DID -> PDS -> AS
    /// binding, and stores a fresh independent OAuth session.
    func redeemDeviceDelegation(
        code: String,
        issuer: String,
        tokenEndpoint: String? = nil,
        dpopKey: DeviceDelegationDPoPKey,
        clientId: String? = nil,
        expectedDID: String? = nil,
        bskyAppViewDID: String? = nil,
        bskyChatDID: String? = nil
    ) async throws -> (did: String, handle: String?, pdsURL: URL) {
        await emitProgress(.exchangingTokens)

        guard !code.isEmpty,
              code.utf8.count <= 4_096,
              code.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E })
        else {
            throw DeviceDelegationError.invalidCode
        }
        if let clientId, clientId != oauthConfig.clientId {
            throw DeviceDelegationError.invalidClientID
        }

        let canonicalIssuer = try OAuthOrigin.requireCanonical(issuer)
        let metadata = try await fetchAuthorizationServerMetadata(issuer: canonicalIssuer)
        guard metadata.supportsDeviceDelegation else {
            throw DeviceDelegationError.unsupportedByAuthorizationServer(issuer: metadata.issuer)
        }
        if let tokenEndpoint {
            guard OAuthOrigin.isEndpointURL(tokenEndpoint),
                  Self.endpointsMatch(tokenEndpoint, metadata.tokenEndpoint)
            else {
                throw DeviceDelegationError.tokenEndpointMismatch(
                    expected: metadata.tokenEndpoint,
                    actual: tokenEndpoint
                )
            }
        }

        let (data, response) = try await sendAuthorizationServerRequest(
            endpoint: metadata.tokenEndpoint,
            issuer: metadata.issuer,
            proofType: .tokenRequest,
            key: .flow(dpopKey.rawRepresentation),
            parameters: [
                "grant_type": OAuthDeviceDelegation.grantType,
                "code": code,
            ]
        )

        guard (200 ..< 300).contains(response.statusCode) else {
            throw Self.mapDeviceDelegationError(data: data, response: response)
        }

        let tokenResponse: TokenResponse
        do {
            tokenResponse = try JSONCoders.decode(TokenResponse.self, from: data)
        } catch {
            if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let token = (object["refresh_token"] as? String) ?? (object["access_token"] as? String)
            {
                await revokeToken(token, metadata: metadata, key: .flow(dpopKey.rawRepresentation))
            }
            throw DeviceDelegationError.invalidResponse("malformed token response")
        }

        // Verify token response and live DID -> PDS -> AS linkage. Any failure
        // revokes the newly issued session so nothing is left dangling server-side.
        let did: String
        let handle: String
        let actualPDS: URL
        do {
            guard let sub = tokenResponse.sub,
                  sub.hasPrefix("did:"),
                  tokenResponse.tokenType.lowercased() == "dpop",
                  !tokenResponse.accessToken.isEmpty,
                  ATProtoScopeSet(rawScopes: tokenResponse.grantedScopes).includesAtproto
            else {
                throw DeviceDelegationError.invalidResponse("token response failed OAuth profile checks")
            }
            if let expectedDID, sub != expectedDID {
                throw DeviceDelegationError.invalidResponse("token sub did not match expected DID")
            }
            if let returnedJKT = tokenResponse.dpopJkt, returnedJKT != dpopKey.jkt {
                throw DeviceDelegationError.invalidResponse("token dpop_jkt did not match new device key")
            }

            let (resolvedHandle, resolvedPDS) = try await resolveSubject(sub)
            let boundServer = try await resolveAuthorizationServer(forPDS: resolvedPDS)
            guard boundServer.issuer == metadata.issuer else {
                throw AuthError.invalidOAuthConfiguration
            }
            did = sub
            handle = resolvedHandle
            actualPDS = resolvedPDS
        } catch {
            await revokeToken(
                tokenResponse.refreshToken ?? tokenResponse.accessToken,
                metadata: metadata,
                key: .flow(dpopKey.rawRepresentation)
            )
            throw error
        }

        // Persist the new device's DPoP key bound to `did` and migrate flow nonces.
        let x963 = try P256.Signing.PrivateKey(rawRepresentation: dpopKey.rawRepresentation).x963Representation
        try await storage.saveDPoPKeyRepresentation(x963, for: did)
        clearDPoPKeyCache(for: did)
        await transferOAuthFlowNonces(to: did)

        let session = Session(
            accessToken: tokenResponse.accessToken,
            refreshToken: tokenResponse.refreshToken,
            createdAt: Date(),
            expiresIn: tokenResponse.effectiveExpiresIn,
            tokenType: .dpop,
            did: did,
            grantedScopes: tokenResponse.grantedScopes
        )
        let account = Account(
            did: did,
            handle: handle,
            pdsURL: actualPDS,
            protectedResourceMetadata: nil,
            authorizationServerMetadata: metadata,
            bskyAppViewDID: bskyAppViewDID ?? "",
            bskyChatDID: bskyChatDID ?? ""
        )

        try await storage.saveAccountAndSession(account, session: session, for: did)
        try await accountManager.updateAccountFromStorage(did: did)
        try await accountManager.setCurrentAccount(did: did)
        await networkService.setBaseURL(actualPDS)

        return (did: did, handle: account.handle, pdsURL: actualPDS)
    }

    // MARK: - Helpers

    private static func endpointsMatch(_ lhs: String, _ rhs: String) -> Bool {
        guard let leftURL = URL(string: lhs),
              let rightURL = URL(string: rhs),
              let leftOrigin = OAuthOrigin.canonical(of: leftURL),
              let rightOrigin = OAuthOrigin.canonical(of: rightURL),
              leftOrigin == rightOrigin,
              let leftComps = URLComponents(url: leftURL, resolvingAgainstBaseURL: false),
              let rightComps = URLComponents(url: rightURL, resolvingAgainstBaseURL: false)
        else {
            return false
        }
        let leftPath = leftComps.path.isEmpty ? "/" : leftComps.path
        let rightPath = rightComps.path.isEmpty ? "/" : rightComps.path
        return leftPath == rightPath && leftComps.query == rightComps.query
    }

    private static func isRefreshableDelegationTokenRejection(data: Data, response: HTTPURLResponse) -> Bool {
        guard response.statusCode == 401 else { return false }
        if isUseDPoPNonceChallenge(data: data, response: response) {
            return false
        }
        if let challenge = response.value(forHTTPHeaderField: "WWW-Authenticate")?.lowercased() {
            if challenge.contains("error=\"invalid_dpop_proof\"") || challenge.contains("error=\"use_dpop_nonce\"") {
                return false
            }
            if challenge.contains("error=\"invalid_token\"") {
                return true
            }
        }
        if let body = try? PetrelJSON.decode(OAuthErrorResponse.self, from: data) {
            return body.error == "invalid_token" || body.error == "ExpiredToken"
        }
        return false
    }

    private static func mapDeviceDelegationError(data: Data, response: HTTPURLResponse) -> DeviceDelegationError {
        if isUseDPoPNonceChallenge(data: data, response: response) {
            return .nonceRetryExhausted
        }
        let parsed = try? PetrelJSON.decode(OAuthErrorResponse.self, from: data)
        let code = parsed?.error
        let desc = parsed?.errorDescription
        switch code {
        case "invalid_grant":
            return .invalidGrant(desc)
        case "invalid_scope":
            return .invalidScope(desc)
        case "invalid_token":
            return .invalidToken(desc)
        case "unauthorized_client":
            return .unauthorizedClient(desc)
        case "access_denied":
            return .accessDenied(desc)
        case "slow_down":
            let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            return .slowDown(retryAfter: retryAfter)
        default:
            if response.statusCode == 429 {
                let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                return .slowDown(retryAfter: retryAfter)
            }
            if response.statusCode == 401 {
                return .invalidToken(desc)
            }
            return .serverError(statusCode: response.statusCode, error: code, description: desc)
        }
    }
}
