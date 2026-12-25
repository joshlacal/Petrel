import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Petrel
import PetrelCrypto
import PetrelOAuthScopes

/// High-level Swift client for `bluesky-social/group-host` (Atmosphere Groups).
///
/// Handles dual-authenticated `provisionGroup` with mandatory DID-document
/// `#atproto_pds` verification and session adoption, group OAuth sign-in with
/// `member` claim preservation and split-scope coverage, founder admission
/// minting, and `#atgrp` proxy helpers.
public struct GroupHostClient: Sendable {
    /// Default retry backoff delays (500ms, 1000ms, 1500ms, 2500ms = 5.5s total)
    /// while waiting for a brand-new group's DID document to propagate.
    public static let defaultDIDVerificationRetryDelays: [Duration] = [
        .milliseconds(500),
        .milliseconds(1000),
        .milliseconds(1500),
        .milliseconds(2500),
    ]

    /// Target group host configuration.
    public let host: GroupHostConfiguration
    /// Underlying ATProto client (authenticated as the personal user or group).
    public let client: ATProtoClient
    /// Backoff delays between DID-document resolution retries after provisioning.
    public let didVerificationRetryDelays: [Duration]
    /// Default routing mode for `#atgrp` query/procedure helpers.
    public let proxyMode: GroupHostProxyMode

    public init(
        host: GroupHostConfiguration,
        client: ATProtoClient,
        proxyMode: GroupHostProxyMode = .pdsProxy,
        didVerificationRetryDelays: [Duration] = Self.defaultDIDVerificationRetryDelays
    ) {
        self.host = host
        self.client = client
        self.proxyMode = proxyMode
        self.didVerificationRetryDelays = didVerificationRetryDelays
    }

    // MARK: - Provisioning

    /// Provisions a new group on ``host`` on behalf of the signed-in founder,
    /// verifies that the new group's DID document independently resolves its
    /// `#atproto_pds` endpoint to ``host``, and adopts the returned DPoP-bound
    /// OAuth session into ``client``.
    public func provisionGroup(
        _ request: ProvisionGroupRequest,
        switchToGroupAccount: Bool = true
    ) async throws -> ProvisionedGroup {
        let requestedScopeSet = ATProtoScopeSet(scope: request.scope)
        guard requestedScopeSet.includesAtproto else {
            throw GroupHostError.invalidScope("scope must include 'atproto'")
        }
        let configuredClientID = await client.oauthClientID()
        guard let effectiveClientID = request.clientID ?? configuredClientID, !effectiveClientID.isEmpty else {
            throw GroupHostError.missingClientID
        }

        let founderDID = await client.getCurrentAccount()?.did
        let ephemeralKey = OAuthEphemeralDPoPKey()
        let (output, nonce) = try await sendProvisionRequest(request, ephemeralKey: ephemeralKey)
        try await verifyAndValidateProvisionOutput(
            output,
            founderDID: founderDID,
            ephemeralKey: ephemeralKey
        )

        let adopted = OAuthAdoptedSession(
            did: output.did,
            handle: request.handle,
            pdsURL: host.origin,
            accessToken: output.session.accessToken,
            refreshToken: output.session.refreshToken,
            tokenType: output.session.tokenType,
            expiresIn: output.session.expiresIn.map(TimeInterval.init),
            scope: output.session.scope,
            member: output.session.member,
            dpopNonce: nonce
        )

        let installed = try await adoptOrRevoke(
            adopted,
            tokenToRevoke: output.session.refreshToken ?? output.session.accessToken,
            ephemeralKey: ephemeralKey,
            switchToAccount: switchToGroupAccount
        )

        return ProvisionedGroup(
            did: installed.did,
            handle: installed.handle,
            metaSpace: output.meta,
            membersSpace: output.members,
            grantedScopes: ATProtoScopeSet(scope: output.session.scope),
            approvingMemberDID: output.session.member
        )
    }

    private func sendProvisionRequest(
        _ request: ProvisionGroupRequest,
        ephemeralKey: OAuthEphemeralDPoPKey
    ) async throws -> (ProvisionGroupWireOutput, String?) {
        let endpointURL = host.origin.appendingPathComponent("xrpc/\(GroupHostMethod.provisionGroup)")
        var nonce: String?
        var responseData = Data()
        var httpResponse: HTTPURLResponse?

        for attempt in 0 ... 1 {
            let (data, response) = try await performProvisionAttempt(
                request,
                endpointURL: endpointURL,
                ephemeralKey: ephemeralKey,
                nonce: nonce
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
            throw GroupHostError.invalidProvisionResponse("no response received")
        }
        guard (200 ..< 300).contains(httpResponse.statusCode) else {
            throw Self.mapHostError(statusCode: httpResponse.statusCode, data: responseData)
        }
        do {
            return try (PetrelJSON.decode(ProvisionGroupWireOutput.self, from: responseData), nonce)
        } catch {
            throw GroupHostError.invalidProvisionResponse("failed to decode response JSON: \(error)")
        }
    }

    private func performProvisionAttempt(
        _ request: ProvisionGroupRequest,
        endpointURL: URL,
        ephemeralKey: OAuthEphemeralDPoPKey,
        nonce: String?
    ) async throws -> (Data, HTTPURLResponse) {
        let serviceAuth = try await client.getServiceAuthToken(
            audience: host.serviceReference,
            lexiconMethod: GroupHostMethod.provisionGroup
        )
        let (dpopProof, clientCredentials) = try await client.prepareEphemeralOAuthRequestAuth(
            method: "POST",
            endpoint: endpointURL,
            issuer: host.originString,
            ephemeralKey: ephemeralKey,
            nonce: nonce
        )
        let body = ProvisionGroupWireInput(
            handle: request.handle,
            displayName: request.displayName,
            description: request.description,
            joinPolicy: request.joinPolicy?.rawValue,
            metaPublicRead: request.metaPublicRead,
            stewards: request.stewards?.map { ProvisionGroupWireSteward(did: $0.didString()) },
            scope: request.scope,
            clientId: request.clientID ?? clientCredentials.clientID,
            clientAssertionType: clientCredentials.clientAssertionType,
            clientAssertion: clientCredentials.clientAssertion
        )
        return try await sendSignedPost(
            to: endpointURL,
            authorization: serviceAuth.authorizationHeaderValue,
            dpopProof: dpopProof,
            body: PetrelJSON.encode(body)
        )
    }

    private func verifyAndValidateProvisionOutput(
        _ output: ProvisionGroupWireOutput,
        founderDID: String?,
        ephemeralKey: OAuthEphemeralDPoPKey
    ) async throws {
        let tokenToRevoke = output.session.refreshToken ?? output.session.accessToken
        let memberValid = output.session.member.map(AtprotoSyntax.isValidDID) ?? true
        guard AtprotoSyntax.isValidDID(output.did),
              output.session.sub == output.did,
              output.session.tokenType.lowercased() == "dpop",
              !output.session.accessToken.isEmpty,
              memberValid,
              ATProtoScopeSet(scope: output.session.scope).includesAtproto
        else {
            await revokeIfNonEmpty(tokenToRevoke, ephemeralKey: ephemeralKey)
            throw GroupHostError.invalidProvisionResponse("session subject, token_type, or scope is invalid")
        }
        if let founderDID, output.did == founderDID {
            await revokeIfNonEmpty(tokenToRevoke, ephemeralKey: ephemeralKey)
            throw GroupHostError.invalidProvisionResponse("group DID must not equal founder DID")
        }
        do {
            try await verifyGroupLivesOnHost(did: output.did)
        } catch {
            await revokeIfNonEmpty(tokenToRevoke, ephemeralKey: ephemeralKey)
            throw error
        }
    }

    private func adoptOrRevoke(
        _ adopted: OAuthAdoptedSession,
        tokenToRevoke: String,
        ephemeralKey: OAuthEphemeralDPoPKey,
        switchToAccount: Bool
    ) async throws -> OAuthAdoptedAccount {
        do {
            return try await client.adoptOAuthSession(
                adopted,
                ephemeralKey: ephemeralKey,
                switchToAccount: switchToAccount
            )
        } catch {
            await revokeIfNonEmpty(tokenToRevoke, ephemeralKey: ephemeralKey)
            throw error
        }
    }

    private func revokeIfNonEmpty(_ token: String, ephemeralKey: OAuthEphemeralDPoPKey) async {
        guard !token.isEmpty else { return }
        _ = await client.revokeEphemeralOAuthToken(token, pdsURL: host.origin, ephemeralKey: ephemeralKey)
    }

    /// Verifies that `did`'s DID document resolves its `#atproto_pds` service endpoint
    /// to ``host/origin``, retrying with ``didVerificationRetryDelays`` while a brand-new
    /// PLC document propagates.
    func verifyGroupLivesOnHost(did: String) async throws {
        var attempt = 0
        while true {
            let resolvedPDS: URL
            do {
                resolvedPDS = try await client.resolveDIDToPDSURL(did: did, forceRefresh: true)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard attempt < didVerificationRetryDelays.count else {
                    throw GroupHostError.didVerificationTimeout(did: did)
                }
                let delay = didVerificationRetryDelays[attempt]
                attempt += 1
                if delay > .zero {
                    try await Task.sleep(for: delay)
                }
                continue
            }

            let actualOrigin = GroupHostConfiguration.canonicalOrigin(of: resolvedPDS) ?? resolvedPDS.absoluteString
            guard actualOrigin == host.originString else {
                throw GroupHostError.didHostMismatch(
                    did: did,
                    expectedOrigin: host.originString,
                    actualOrigin: actualOrigin
                )
            }
            return
        }
    }
}

// MARK: - Group OAuth Sign-In & Founder Admissions

public extension GroupHostClient {
    /// Starts an OAuth authorization flow to sign in as a group on ``host``.
    func startGroupSignIn(
        groupIdentifier: String? = nil,
        scopes: ATProtoScopeSet
    ) async throws -> URL {
        guard scopes.includesAtproto else {
            throw GroupHostError.invalidScope("group sign-in scope must include 'atproto'")
        }
        if let groupIdentifier, !groupIdentifier.isEmpty {
            return try await client.startOAuthFlow(identifier: groupIdentifier, scopes: scopes)
        }
        return try await client.startOAuthFlow(server: host.origin, scopes: scopes)
    }

    /// Completes a group OAuth sign-in callback, preserving the `member` claim on
    /// the stored ``Session`` and verifying split-scope coverage when `requiredScopes` is provided.
    func completeGroupSignIn(
        callbackURL: URL,
        requiredScopes: ATProtoScopeSet? = nil,
        logoutOnInsufficientScopes: Bool = true
    ) async throws -> GroupSignInResult {
        try await client.handleOAuthCallback(url: callbackURL)
        guard let account = await client.getCurrentAccount() else {
            throw GroupHostError.invalidProvisionResponse("no active account after OAuth callback")
        }
        let granted = await client.grantedScopes(for: account.did)
        let member = await client.approvingMemberDID(for: account.did)

        if let requiredScopes, !granted.covers(requiredScopes, forAccount: account.did) {
            if logoutOnInsufficientScopes {
                try? await client.logout(did: account.did)
            }
            throw GroupHostError.insufficientGroupScopes(requested: requiredScopes, granted: granted)
        }

        return GroupSignInResult(
            did: account.did,
            handle: account.handle,
            pdsURL: account.pdsURL,
            grantedScopes: granted,
            approvingMemberDID: member
        )
    }

    /// Mints a short-lived founder admission JWT vouching for `subjectDID` on ``host``.
    func createFounderAdmission(
        issuerDID: String,
        subjectDID: String,
        signer: any ATProtoSigner,
        keyID: String? = nil,
        nonce: String? = nil,
        now: Date = Date(),
        lifetime: TimeInterval = FounderAdmission.defaultLifetime
    ) async throws -> String {
        try await FounderAdmission.create(
            issuerDID: issuerDID,
            subjectDID: subjectDID,
            host: host,
            signer: signer,
            keyID: keyID,
            nonce: nonce,
            now: now,
            lifetime: lifetime
        )
    }
}

public extension ATProtoClient {
    /// Creates a ``GroupHostClient`` bound to this `ATProtoClient` and `host`.
    nonisolated func groupHost(
        _ host: GroupHostConfiguration,
        proxyMode: GroupHostProxyMode = .pdsProxy
    ) -> GroupHostClient {
        GroupHostClient(host: host, client: self, proxyMode: proxyMode)
    }
}
