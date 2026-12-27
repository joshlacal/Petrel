//
//  OAuthSessionAdoptionTypes.swift
//  Petrel
//

import Crypto
import Foundation
import PetrelCrypto

/// An ephemeral ES256 (P-256) DPoP keypair generated for an out-of-band OAuth
/// token issuance flow (such as `org.atgrp.internal.provisionGroup`) before the
/// resulting session is adopted into storage.
///
/// The raw private scalar stays package-private so external callers cannot extract it.
public struct OAuthEphemeralDPoPKey: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    package let rawRepresentation: Data

    /// Generates a fresh random P-256 DPoP keypair.
    public init() {
        rawRepresentation = P256.Signing.PrivateKey().rawRepresentation
    }

    package init(rawRepresentation: Data) throws {
        _ = try P256.Signing.PrivateKey(rawRepresentation: rawRepresentation)
        self.rawRepresentation = rawRepresentation
    }

    /// The RFC 7638 JWK thumbprint of the public half of this key.
    public var thumbprint: String {
        guard let key = try? P256.Signing.PrivateKey(rawRepresentation: rawRepresentation) else {
            return ""
        }
        let point = key.publicKey.x963Representation
        let x = JWTBase64URL.encode(Data(point.dropFirst().prefix(32)))
        let y = JWTBase64URL.encode(Data(point.suffix(32)))
        let canonicalJSON = "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"\(x)\",\"y\":\"\(y)\"}"
        let hash = SHA256.hash(data: Data(canonicalJSON.utf8))
        return JWTBase64URL.encode(Data(hash))
    }

    public var description: String {
        "OAuthEphemeralDPoPKey(thumbprint: \(thumbprint))"
    }

    public var debugDescription: String {
        description
    }
}

/// Client authentication fields minted for one attempt against an OAuth-aware
/// endpoint (such as `org.atgrp.internal.provisionGroup`).
///
/// Public clients carry only ``clientID`` (``clientAssertionType`` and
/// ``clientAssertion`` are `nil`). Confidential and CAB clients carry a freshly
/// minted single-use `private_key_jwt` assertion.
public struct OAuthClientCredentials: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let clientID: String
    public let clientAssertionType: String?
    public let clientAssertion: String?

    public init(
        clientID: String,
        clientAssertionType: String? = nil,
        clientAssertion: String? = nil
    ) {
        self.clientID = clientID
        self.clientAssertionType = clientAssertionType
        self.clientAssertion = clientAssertion
    }

    public var description: String {
        let assertionState = clientAssertion == nil ? "nil" : "<redacted>"
        return "OAuthClientCredentials(clientID: \(clientID), "
            + "clientAssertionType: \(clientAssertionType ?? "nil"), "
            + "clientAssertion: \(assertionState))"
    }

    public var debugDescription: String {
        description
    }
}

/// Verified tokens and account metadata to adopt as a persisted DPoP-bound OAuth
/// session (for example after `org.atgrp.internal.provisionGroup`).
public struct OAuthAdoptedSession: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let did: String
    public let handle: String?
    public let pdsURL: URL
    public let accessToken: String
    public let refreshToken: String?
    public let tokenType: String
    public let expiresIn: TimeInterval?
    public let scope: String
    public let member: String?
    public let dpopNonce: String?
    public let authorizationServerMetadata: AuthorizationServerMetadata?
    public let bskyAppViewDID: String?
    public let bskyChatDID: String?

    public init(
        did: String,
        handle: String? = nil,
        pdsURL: URL,
        accessToken: String,
        refreshToken: String? = nil,
        tokenType: String = "DPoP",
        expiresIn: TimeInterval? = nil,
        scope: String,
        member: String? = nil,
        dpopNonce: String? = nil,
        authorizationServerMetadata: AuthorizationServerMetadata? = nil,
        bskyAppViewDID: String? = nil,
        bskyChatDID: String? = nil
    ) {
        self.did = did
        self.handle = handle
        self.pdsURL = pdsURL
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.tokenType = tokenType
        self.expiresIn = expiresIn
        self.scope = scope
        self.member = member
        self.dpopNonce = dpopNonce
        self.authorizationServerMetadata = authorizationServerMetadata
        self.bskyAppViewDID = bskyAppViewDID
        self.bskyChatDID = bskyChatDID
    }

    public var description: String {
        let refreshState = refreshToken == nil ? "nil" : "<redacted>"
        return "OAuthAdoptedSession(did: \(did), handle: \(handle ?? "nil"), "
            + "pdsURL: \(pdsURL.absoluteString), tokenType: \(tokenType), "
            + "scope: \(scope), member: \(member ?? "nil"), "
            + "accessToken: <redacted>, refreshToken: \(refreshState))"
    }

    public var debugDescription: String {
        description
    }
}

/// Account identity summary returned after adopting an externally-issued OAuth session.
public struct OAuthAdoptedAccount: Sendable, Equatable {
    public let did: String
    public let handle: String?
    public let pdsURL: URL

    public init(did: String, handle: String?, pdsURL: URL) {
        self.did = did
        self.handle = handle
        self.pdsURL = pdsURL
    }
}
