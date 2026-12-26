//
//  ATProtoClient+GroupAdoption.swift
//  Petrel
//

import Foundation

public extension ATProtoClient {
    /// The DID of the member who approved a delegated group OAuth session
    /// (`group-host` `member` claim), or `nil` for personal sessions and unknown accounts.
    ///
    /// - Parameter did: The account DID, or `nil` for the active account.
    func approvingMemberDID(for did: String? = nil) async -> String? {
        guard let manager = try? await authenticationManager() else { return nil }
        return await manager.approvingMemberDID(for: did)
    }

    /// The OAuth client ID configured on this client, or `nil` for unauthenticated clients.
    func oauthClientID() async -> String? {
        guard let manager = try? await authenticationManager() else { return nil }
        return await manager.oauthClientID
    }

    /// Mints a fresh ephemeral DPoP proof (fresh `jti`, NO `ath`) and client
    /// authentication credentials (including a fresh single-use `private_key_jwt`
    /// client assertion for confidential/CAB clients) for an OAuth-aware endpoint
    /// such as `org.atgrp.internal.provisionGroup`.
    ///
    /// Call once per HTTP attempt, including on a `use_dpop_nonce` retry, so
    /// neither the DPoP `jti` nor any client assertion `jti` is reused.
    func prepareEphemeralOAuthRequestAuth(
        method: String,
        endpoint: URL,
        issuer: String,
        ephemeralKey: OAuthEphemeralDPoPKey,
        nonce: String? = nil
    ) async throws -> (dpopProof: String, clientCredentials: OAuthClientCredentials) {
        try await authenticationManager().prepareEphemeralOAuthRequestAuth(
            method: method,
            endpoint: endpoint,
            issuer: issuer,
            ephemeralKey: ephemeralKey,
            nonce: nonce
        )
    }

    /// Adopts a DPoP-bound OAuth session minted outside the standard redirect
    /// callback (such as `org.atgrp.internal.provisionGroup`) after independently
    /// verifying that the account's DID document resolves to `adopted.pdsURL`.
    @discardableResult
    func adoptOAuthSession(
        _ adopted: OAuthAdoptedSession,
        ephemeralKey: OAuthEphemeralDPoPKey,
        switchToAccount: Bool = true
    ) async throws -> OAuthAdoptedAccount {
        try await authenticationManager().adoptOAuthSession(
            adopted,
            ephemeralKey: ephemeralKey,
            switchToAccount: switchToAccount
        )
    }

    /// Best-effort revocation of an unadopted OAuth token bound to `ephemeralKey`.
    @discardableResult
    func revokeEphemeralOAuthToken(
        _ token: String,
        pdsURL: URL,
        ephemeralKey: OAuthEphemeralDPoPKey
    ) async -> Bool {
        guard let manager = try? await authenticationManager() else { return false }
        return await manager.revokeEphemeralOAuthToken(token, pdsURL: pdsURL, ephemeralKey: ephemeralKey)
    }
}
