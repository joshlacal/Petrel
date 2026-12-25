//
//  AuthManager+SessionAdoption.swift
//  Petrel
//

import Foundation

extension AuthManager {
    /// The configured OAuth client identifier.
    var oauthClientID: String {
        oauthConfig.clientId
    }

    func prepareEphemeralOAuthRequestAuth(
        method: String,
        endpoint: URL,
        issuer: String,
        ephemeralKey: OAuthEphemeralDPoPKey,
        nonce: String? = nil
    ) async throws -> (dpopProof: String, clientCredentials: OAuthClientCredentials) {
        guard let strategy = activeStrategy as? any OAuthCoreBackedStrategy else {
            throw OAuthConfigurationError.unsupportedByAuthMode
        }
        return try await strategy.prepareEphemeralOAuthRequestAuth(
            method: method,
            endpoint: endpoint,
            issuer: issuer,
            ephemeralKey: ephemeralKey,
            nonce: nonce
        )
    }

    func adoptOAuthSession(
        _ adopted: OAuthAdoptedSession,
        ephemeralKey: OAuthEphemeralDPoPKey,
        switchToAccount: Bool = true
    ) async throws -> OAuthAdoptedAccount {
        guard let strategy = activeStrategy as? any OAuthCoreBackedStrategy else {
            throw OAuthConfigurationError.unsupportedByAuthMode
        }
        return try await strategy.adoptOAuthSession(
            adopted,
            ephemeralKey: ephemeralKey,
            switchToAccount: switchToAccount
        )
    }

    @discardableResult
    func revokeEphemeralOAuthToken(
        _ token: String,
        pdsURL: URL,
        ephemeralKey: OAuthEphemeralDPoPKey
    ) async -> Bool {
        guard let strategy = activeStrategy as? any OAuthCoreBackedStrategy else {
            return false
        }
        return await strategy.revokeEphemeralOAuthToken(token, pdsURL: pdsURL, ephemeralKey: ephemeralKey)
    }

    /// Returns the approving member DID stored on a group account's persisted
    /// session (`group-host` OAuth `member` claim), or `nil` for personal sessions.
    func approvingMemberDID(for did: String?) async -> String? {
        let targetDID: String? = if let did {
            did
        } else {
            await accountManager.getCurrentAccount()?.did
        }
        guard let targetDID,
              let session = try? await storage.getSession(for: targetDID)
        else {
            return nil
        }
        return session.member
    }
}
