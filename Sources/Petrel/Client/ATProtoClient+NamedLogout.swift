//
//  ATProtoClient+NamedLogout.swift
//  Petrel
//

import Foundation

public extension ATProtoClient {
    /// Logs out a specific account by DID rather than reading the currently selected account.
    ///
    /// In gateway mode, revokes and deletes the named account's gateway session (and any pending
    /// upgrade candidate) without touching another selected account. The current-account selector
    /// is cleared only if it still points to `did`.
    ///
    /// In other auth modes, succeeds when `did` is the current account and throws
    /// ``OAuthConfigurationError/unsupportedByAuthMode`` otherwise.
    ///
    /// - Parameter did: The DID of the account to sign out.
    func logout(did: String) async throws {
        guard let manager = await networkService.authenticationProvider as? AuthManager else {
            throw APIError.unauthenticatedClient("Cannot logout on an unauthenticated client")
        }
        try await manager.logout(did: did)
    }
}
