//
//  SpaceCredentialManager+KEMKey.swift
//  Petrel
//

import Foundation

extension SpaceCredentialManager {
    func resolveAuthorKEMKey(
        for repo: String,
        forceRefresh: Bool
    ) async throws -> String {
        if let customAuthorKEMKeyProvider {
            return try await customAuthorKEMKeyProvider(repo, forceRefresh)
        }
        if !forceRefresh, let cached = authorKEMKeys[repo] {
            return cached
        }
        let document = try await SpaceHostResolver.fetchDIDDocument(
            for: repo,
            urlSession: urlSession,
            sessionDelegate: sessionDelegate,
            allowsLoopback: allowsLoopback
        )
        let key = try SpaceHostResolver.authorKEMKey(from: document, expectedDID: repo)
        authorKEMKeys[repo] = key
        return key
    }
}
