//
//  ATProtoModels.swift
//  Petrel
//
//  Created by Josh LaCalamito on 4/22/2025.
//

import Crypto
import Foundation

/// An authorization server's RFC 8414 metadata document
/// (`/.well-known/oauth-authorization-server`).
///
/// Decoding is deliberately lenient about which members are present. Whether a
/// document satisfies the atproto OAuth profile is decided by a separate
/// validation step, which reports the exact requirement that failed as an
/// ``OAuthMetadataError`` instead of a generic decoding error.
@PetrelWireCodable(keyStrategy: .snakeCase)
public struct AuthorizationServerMetadata: Codable, Sendable, Hashable {
    /// The authorization server's issuer identifier (its origin URL).
    public let issuer: String
    /// Scope values the server supports. The atproto profile requires `atproto`.
    public let scopesSupported: [String]?
    let subjectTypesSupported: [String]?
    let responseTypesSupported: [String]?
    let responseModesSupported: [String]?
    let grantTypesSupported: [String]?
    let codeChallengeMethodsSupported: [String]?
    let uiLocalesSupported: [String]?
    let displayValuesSupported: [String]?
    let authorizationResponseIssParameterSupported: Bool?
    let requestObjectSigningAlgValuesSupported: [String]?
    let requestObjectEncryptionAlgValuesSupported: [String]?
    let requestObjectEncryptionEncValuesSupported: [String]?
    let requestParameterSupported: Bool?
    let requestUriParameterSupported: Bool?
    let requireRequestUriRegistration: Bool?
    let jwksUri: String?
    /// The endpoint the user's browser is sent to for authorization.
    public let authorizationEndpoint: String
    /// The token endpoint (code exchange and refresh).
    public let tokenEndpoint: String
    let tokenEndpointAuthMethodsSupported: [String]?
    let tokenEndpointAuthSigningAlgValuesSupported: [String]?
    /// The RFC 7009 revocation endpoint, when the server offers one.
    public let revocationEndpoint: String?
    let introspectionEndpoint: String?
    /// The RFC 9126 pushed authorization request endpoint.
    public let pushedAuthorizationRequestEndpoint: String
    let requirePushedAuthorizationRequests: Bool?
    let dpopSigningAlgValuesSupported: [String]?
    let clientIdMetadataDocumentSupported: Bool?
    /// Resource servers this authorization server declares it protects (RFC 9728 §4).
    let protectedResources: [String]?
    enum CodingKeys: String, CodingKey {
        case issuer
        case scopesSupported = "scopes_supported"
        case subjectTypesSupported = "subject_types_supported"
        case responseTypesSupported = "response_types_supported"
        case responseModesSupported = "response_modes_supported"
        case grantTypesSupported = "grant_types_supported"
        case codeChallengeMethodsSupported = "code_challenge_methods_supported"
        case uiLocalesSupported = "ui_locales_supported"
        case displayValuesSupported = "display_values_supported"
        case authorizationResponseIssParameterSupported =
            "authorization_response_iss_parameter_supported"
        case requestObjectSigningAlgValuesSupported = "request_object_signing_alg_values_supported"
        case requestObjectEncryptionAlgValuesSupported =
            "request_object_encryption_alg_values_supported"
        case requestObjectEncryptionEncValuesSupported =
            "request_object_encryption_enc_values_supported"
        case requestParameterSupported = "request_parameter_supported"
        case requestUriParameterSupported = "request_uri_parameter_supported"
        case requireRequestUriRegistration = "require_request_uri_registration"
        case jwksUri = "jwks_uri"
        case authorizationEndpoint = "authorization_endpoint"
        case tokenEndpoint = "token_endpoint"
        case tokenEndpointAuthMethodsSupported = "token_endpoint_auth_methods_supported"
        case tokenEndpointAuthSigningAlgValuesSupported =
            "token_endpoint_auth_signing_alg_values_supported"
        case revocationEndpoint = "revocation_endpoint"
        case introspectionEndpoint = "introspection_endpoint"
        case pushedAuthorizationRequestEndpoint = "pushed_authorization_request_endpoint"
        case requirePushedAuthorizationRequests = "require_pushed_authorization_requests"
        case dpopSigningAlgValuesSupported = "dpop_signing_alg_values_supported"
        case clientIdMetadataDocumentSupported = "client_id_metadata_document_supported"
        case protectedResources = "protected_resources"
    }
}

// MARK: - ProtectedResourceMetadata Structure

/// A resource server's RFC 9728 metadata document
/// (`/.well-known/oauth-protected-resource`).
///
/// Only `resource` and `authorization_servers` are required: the atproto OAuth
/// profile mandates nothing else, so a PDS publishing the minimal document must
/// decode. The profile's value rules are enforced by a separate validation step,
/// which reports failures as ``OAuthMetadataError``.
@PetrelWireCodable(keyStrategy: .snakeCase)
public struct ProtectedResourceMetadata: Codable, Sendable, Hashable {
    /// The resource server's identifier (the PDS origin).
    public let resource: URL
    /// The authorization servers the resource trusts. The atproto profile requires exactly one.
    public let authorizationServers: [URL]
    let scopesSupported: [String]?
    let bearerMethodsSupported: [String]?
    let resourceDocumentation: URL?

    enum CodingKeys: String, CodingKey {
        case resource
        case authorizationServers = "authorization_servers"
        case scopesSupported = "scopes_supported"
        case bearerMethodsSupported = "bearer_methods_supported"
        case resourceDocumentation = "resource_documentation"
    }
}

// MARK: - Account Model

/// Represents a user account in the AT Protocol
public struct Account: Codable, Equatable, Sendable {
    /// The decentralized identifier for the account
    public let did: String

    /// The user's handle (username)
    public var handle: String?

    /// The URL of the user's Personal Data Server
    public var pdsURL: URL

    /// Metadata about the protected resource (PDS)
    var protectedResourceMetadata: ProtectedResourceMetadata?

    /// Metadata about the authorization server
    var authorizationServerMetadata: AuthorizationServerMetadata?

    /// The issuer of the authorization server that granted this account's OAuth
    /// session, or `nil` for accounts without one (app-password or gateway sessions).
    public var authorizationServerIssuer: String? {
        authorizationServerMetadata?.issuer
    }

    /// Custom AppView service DID for app.bsky namespace (defaults to official Bluesky AppView)
    public var bskyAppViewDID: String

    /// Custom Chat service DID for chat.bsky namespace (defaults to official Bluesky Chat)
    public var bskyChatDID: String

    public init(
        did: String,
        handle: String? = nil,
        pdsURL: URL,
        protectedResourceMetadata: ProtectedResourceMetadata? = nil,
        authorizationServerMetadata: AuthorizationServerMetadata? = nil,
        bskyAppViewDID: String = "did:web:api.bsky.app#bsky_appview",
        bskyChatDID: String = "did:web:api.bsky.chat#bsky_chat"
    ) {
        self.did = did
        self.handle = handle
        self.pdsURL = pdsURL
        self.protectedResourceMetadata = protectedResourceMetadata
        self.authorizationServerMetadata = authorizationServerMetadata
        self.bskyAppViewDID = bskyAppViewDID
        self.bskyChatDID = bskyChatDID
    }
}

// MARK: - Session Model

/// Represents an authentication session
public struct Session: Codable, Equatable, Sendable {
    /// The access token used for authenticated requests
    public let accessToken: String

    /// The refresh token used to obtain new tokens
    public let refreshToken: String?

    /// When the session was created
    public let createdAt: Date

    /// The number of seconds until the token expires
    public let expiresIn: TimeInterval

    /// The type of token (bearer or DPoP)
    public let tokenType: TokenType

    /// The DID associated with this session
    public let did: String

    /// The exact OAuth scopes granted by the authorization server.
    /// Legacy password sessions and sessions persisted before granted-scope
    /// tracking have an empty set.
    public let grantedScopes: Set<String>

    /// The DID of the member who approved this session when acting as a group
    /// account (`group-host` OAuth `member` claim), or `nil` for personal sessions
    /// and sessions persisted before group-member tracking.
    public let member: String?

    /// Alias for ``member`` naming its role in delegated group sessions.
    public var approvingMemberDID: String? {
        member
    }

    /// Whether the token has expired
    public var isExpired: Bool {
        PetrelClock.now() > createdAt.addingTimeInterval(expiresIn)
    }

    /// How long before expiry a token is treated as due for refresh: 20 % of its
    /// lifetime, capped at 60 seconds.
    ///
    /// The atproto OAuth profile recommends access-token lifetimes of 5–15 minutes.
    /// A fixed multi-minute buffer would mark such a token "expiring" from the
    /// moment it is issued and trigger a refresh before every request.
    public var refreshLeadTime: TimeInterval {
        min(60, max(0, expiresIn) * 0.2)
    }

    /// Whether the token is close enough to expiry that it should be refreshed
    /// before the next request. See ``refreshLeadTime``.
    public var isExpiringSoon: Bool {
        PetrelClock.now() > createdAt.addingTimeInterval(expiresIn - refreshLeadTime)
    }

    public init(
        accessToken: String,
        refreshToken: String?,
        createdAt: Date,
        expiresIn: TimeInterval,
        tokenType: TokenType,
        did: String,
        grantedScopes: Set<String> = [],
        member: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.createdAt = createdAt
        self.expiresIn = expiresIn
        self.tokenType = tokenType
        self.did = did
        self.grantedScopes = grantedScopes
        self.member = member
    }

    private enum CodingKeys: String, CodingKey {
        case accessToken
        case refreshToken
        case createdAt
        case expiresIn
        case tokenType
        case did
        case grantedScopes
        case member
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try container.decode(String.self, forKey: .accessToken)
        refreshToken = try container.decodeIfPresent(String.self, forKey: .refreshToken)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        expiresIn = try container.decode(TimeInterval.self, forKey: .expiresIn)
        tokenType = try container.decode(TokenType.self, forKey: .tokenType)
        did = try container.decode(String.self, forKey: .did)
        // Sessions persisted before granted-scope tracking have no stored set.
        grantedScopes = try container.decodeIfPresent(Set<String>.self, forKey: .grantedScopes) ?? []
        // Sessions persisted before group-member tracking have no stored member claim.
        member = try container.decodeIfPresent(String.self, forKey: .member)
    }
}

/// Token types supported by the AT Protocol
public enum TokenType: String, Codable, Equatable, Sendable {
    case bearer
    case dpop
}

// MARK: - OAuth State Model

/// Represents the state during OAuth authorization
public struct OAuthState: Codable, Equatable, Sendable {
    /// The state token used to prevent CSRF attacks
    public let stateToken: String

    /// The code verifier for PKCE
    public let codeVerifier: String

    /// When the state was created
    public let createdAt: Date

    /// The initial identifier (handle) used to start the OAuth flow
    public let initialIdentifier: String?

    /// The target PDS URL for the OAuth flow
    public let targetPDSURL: URL?

    /// The ephemeral DPoP key used for this OAuth session
    /// This ensures the same key is used throughout the entire auth flow
    public var ephemeralDPoPKey: Data?

    /// The DPoP nonce received from the PAR response
    /// Used for the subsequent token exchange request
    public var parResponseNonce: String?

    /// Custom AppView service DID to use for this account
    public let bskyAppViewDID: String?

    /// Custom Chat service DID to use for this account
    public let bskyChatDID: String?

    /// Expected authorization server issuer URL/string
    public let expectedIssuer: String?

    /// Expected PDS origin URL/string
    public let expectedPDSOrigin: String?

    /// Expected subject DID if known at initiation
    public let expectedDID: String?

    /// Exact redirect URI used during flow initiation
    public let redirectURI: String?

    /// DPoP JWK thumbprint (JKT) bound to the ephemeral key
    public let dpopJKT: String?

    /// Persisted token endpoint for code exchange
    public let tokenEndpoint: String?

    /// Persisted authorization endpoint
    public let authorizationEndpoint: String?

    /// The authorization server metadata validated when the flow started. Carried
    /// through the redirect so the callback stores exactly the document the flow
    /// was bound to instead of re-fetching it after the tokens are issued.
    var authorizationServerMetadata: AuthorizationServerMetadata?

    /// The scope requested by this flow, when it overrides the client's configured scope.
    var requestedScope: String?

    public init(
        stateToken: String,
        codeVerifier: String,
        createdAt: Date,
        initialIdentifier: String? = nil,
        targetPDSURL: URL? = nil,
        ephemeralDPoPKey: Data? = nil,
        parResponseNonce: String? = nil,
        bskyAppViewDID: String? = nil,
        bskyChatDID: String? = nil,
        expectedIssuer: String? = nil,
        expectedPDSOrigin: String? = nil,
        expectedDID: String? = nil,
        redirectURI: String? = nil,
        dpopJKT: String? = nil,
        tokenEndpoint: String? = nil,
        authorizationEndpoint: String? = nil
    ) {
        self.stateToken = stateToken
        self.codeVerifier = codeVerifier
        self.createdAt = createdAt
        self.initialIdentifier = initialIdentifier
        self.targetPDSURL = targetPDSURL
        self.ephemeralDPoPKey = ephemeralDPoPKey
        self.parResponseNonce = parResponseNonce
        self.bskyAppViewDID = bskyAppViewDID
        self.bskyChatDID = bskyChatDID
        self.expectedIssuer = expectedIssuer
        self.expectedPDSOrigin = expectedPDSOrigin
        self.expectedDID = expectedDID
        self.redirectURI = redirectURI
        self.dpopJKT = dpopJKT
        self.tokenEndpoint = tokenEndpoint
        self.authorizationEndpoint = authorizationEndpoint
    }
}

// MARK: - DPoP Proof Type

/// Types of DPoP proofs that can be generated
public enum DPoPProofType: Sendable {
    /// For pushed authorization requests
    case authorization

    /// For token endpoint requests
    case tokenRequest

    /// For API resource access
    case resourceAccess

    /// For token refresh requests
    case tokenRefresh
}
