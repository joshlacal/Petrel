//
//  OAuthCore+Adoption.swift
//  Petrel
//

import Crypto
import Foundation
import PetrelOAuthScopes

extension OAuthCore {
    /// Mints a fresh ephemeral DPoP proof (with NO `ath` claim and a fresh `jti`) and
    /// optional confidential client assertion (fresh `jti`) for one attempt against
    /// `endpoint`. Callers retrying on `use_dpop_nonce` must invoke this once per
    /// attempt so neither the DPoP `jti` nor any client assertion `jti` is reused.
    func prepareEphemeralOAuthRequestAuth(
        method: String,
        endpoint: URL,
        issuer: String,
        ephemeralKey: OAuthEphemeralDPoPKey,
        nonce: String? = nil
    ) async throws -> (dpopProof: String, clientCredentials: OAuthClientCredentials) {
        guard OAuthOrigin.isEndpointURL(endpoint.absoluteString) else {
            throw OAuthMetadataError.invalidEndpoint(field: "endpoint", value: endpoint.absoluteString)
        }
        try OAuthOrigin.requireCanonical(issuer)

        let proof = try await createDPoPProof(
            for: method,
            url: endpoint.absoluteString,
            type: .tokenRequest,
            accessToken: nil,
            did: nil,
            ephemeralKeyRawRepresentation: ephemeralKey.rawRepresentation,
            nonce: nonce,
            usesStoredNonce: false
        )
        let params = try await clientAuthenticator.parameters(
            forIssuer: issuer,
            key: .flow(ephemeralKey.rawRepresentation),
            core: self
        )
        let credentials = OAuthClientCredentials(
            clientID: params["client_id"] ?? oauthConfig.clientId,
            clientAssertionType: params["client_assertion_type"],
            clientAssertion: params["client_assertion"]
        )
        return (proof, credentials)
    }

    /// Adopts an externally-issued, DPoP-bound OAuth session (such as one returned
    /// by `org.atgrp.internal.provisionGroup`) after the caller has independently
    /// verified that the account's DID document points to `adopted.pdsURL`.
    func adoptOAuthSession(
        _ adopted: OAuthAdoptedSession,
        ephemeralKey: OAuthEphemeralDPoPKey,
        switchToAccount: Bool = true
    ) async throws -> OAuthAdoptedAccount {
        let (pdsOrigin, grantedSet) = try validateAdoptedSession(adopted)
        let metadata = try await resolveAdoptionMetadata(adopted, pdsOrigin: pdsOrigin)
        try await persistAdoptionKeysAndNonces(adopted, ephemeralKey: ephemeralKey)

        let session = Session(
            accessToken: adopted.accessToken,
            refreshToken: adopted.refreshToken,
            createdAt: Date(),
            expiresIn: adopted.expiresIn ?? TokenResponse.assumedAccessTokenLifetime,
            tokenType: .dpop,
            did: adopted.did,
            grantedScopes: grantedSet.rawScopes,
            member: adopted.member
        )
        let account = Account(
            did: adopted.did,
            handle: adopted.handle,
            pdsURL: adopted.pdsURL,
            protectedResourceMetadata: nil,
            authorizationServerMetadata: metadata,
            bskyAppViewDID: adopted.bskyAppViewDID ?? "did:web:api.bsky.app#bsky_appview",
            bskyChatDID: adopted.bskyChatDID ?? "did:web:api.bsky.chat#bsky_chat"
        )

        try await storage.saveAccountAndSession(account, session: session, for: adopted.did)
        try await accountManager.updateAccountFromStorage(did: adopted.did)
        if switchToAccount {
            try await accountManager.setCurrentAccount(did: adopted.did)
            await networkService.setBaseURL(adopted.pdsURL)
            await networkService.setServiceDID(account.bskyAppViewDID, for: "app.bsky")
            await networkService.setServiceDID(account.bskyChatDID, for: "chat.bsky")
        }

        return OAuthAdoptedAccount(did: adopted.did, handle: account.handle, pdsURL: adopted.pdsURL)
    }

    /// Best-effort revocation of an unadopted token bound to `ephemeralKey` (used to
    /// discard tokens when post-provisioning DID-document verification fails).
    @discardableResult
    func revokeEphemeralOAuthToken(
        _ token: String,
        pdsURL: URL,
        ephemeralKey: OAuthEphemeralDPoPKey
    ) async -> Bool {
        guard let metadata = try? await resolveAuthorizationServer(forPDS: pdsURL) else {
            return false
        }
        return await revokeToken(token, metadata: metadata, key: .flow(ephemeralKey.rawRepresentation))
    }

    private func validateAdoptedSession(
        _ adopted: OAuthAdoptedSession
    ) throws -> (pdsOrigin: String, grantedSet: ATProtoScopeSet) {
        guard AtprotoSyntax.isValidDID(adopted.did),
              !adopted.accessToken.isEmpty,
              adopted.tokenType.lowercased() == "dpop",
              let pdsOrigin = OAuthOrigin.canonical(of: adopted.pdsURL)
        else {
            throw AuthError.invalidResponse
        }
        if let member = adopted.member, !AtprotoSyntax.isValidDID(member) {
            throw AuthError.invalidResponse
        }
        let grantedSet = ATProtoScopeSet(scope: adopted.scope)
        guard grantedSet.includesAtproto else {
            throw AuthError.invalidResponse
        }
        return (pdsOrigin, grantedSet)
    }

    private func resolveAdoptionMetadata(
        _ adopted: OAuthAdoptedSession,
        pdsOrigin: String
    ) async throws -> AuthorizationServerMetadata {
        if let provided = adopted.authorizationServerMetadata {
            try provided.validate(fetchedFrom: provided.issuer, clientAuthentication: clientAuthenticator.method)
            if let protected = provided.protectedResources, !protected.contains(pdsOrigin) {
                throw OAuthMetadataError.resourceNotProtected(resource: pdsOrigin, issuer: provided.issuer)
            }
            return provided
        }
        return try await resolveAuthorizationServer(forPDS: adopted.pdsURL)
    }

    private func persistAdoptionKeysAndNonces(
        _ adopted: OAuthAdoptedSession,
        ephemeralKey: OAuthEphemeralDPoPKey
    ) async throws {
        let privateKey = try P256.Signing.PrivateKey(rawRepresentation: ephemeralKey.rawRepresentation)
        try await storage.saveDPoPKeyRepresentation(privateKey.x963Representation, for: adopted.did)
        clearDPoPKeyCache(for: adopted.did)

        await transferOAuthFlowNonces(to: adopted.did)
        guard let dpopNonce = adopted.dpopNonce, !dpopNonce.isEmpty,
              let domain = adopted.pdsURL.host?.lowercased()
        else { return }
        await updateDPoPNonceInternal(domain: domain, nonce: dpopNonce, for: adopted.did)
    }
}
