#if DEBUG
    import Foundation
    #if canImport(FoundationNetworking)
        import FoundationNetworking
    #endif
    @testable import Petrel
    import Testing

    @Suite("Group OAuth member claim, Repo status errors, and secret redaction")
    struct GroupSessionAndAdoptionTests {
        private static let groupDID = "did:plc:group234567abcdefghijklm"
        private static let memberDID = "did:plc:member234567abcdefghijkl"

        @Test("AccountStatusError maps RepoDeactivated, RepoTakendown, and RepoSuspended")
        func repoStatusErrors() {
            #expect(AccountStatusError(xrpcErrorName: "RepoDeactivated")?.status == AccountStatus(isActive: false, reason: .deactivated))
            #expect(AccountStatusError(xrpcErrorName: "RepoTakendown")?.status == AccountStatus(isActive: false, reason: .takendown))
            #expect(AccountStatusError(xrpcErrorName: "RepoSuspended")?.status == AccountStatus(isActive: false, reason: .suspended))

            let deactivatedBody = Data(#"{"error":"RepoDeactivated","message":"Group is switched off"}"#.utf8)
            let parsedDeactivated = AccountStatusError(xrpcErrorBody: deactivatedBody)
            #expect(parsedDeactivated?.status.reason == .deactivated)
            #expect(parsedDeactivated?.message == "Group is switched off")

            let takendownBody = Data(#"{"error":"RepoTakendown","message":"Taken down"}"#.utf8)
            let parsedTakendown = AccountStatusError(xrpcErrorBody: takendownBody)
            #expect(parsedTakendown?.status.reason == .takendown)
        }

        @Test("Session backward-compat decoding: legacy JSON without member decodes with member == nil; new JSON preserves member")
        func sessionMemberBackwardCompatAndPersistence() throws {
            let now = Date(timeIntervalSince1970: 1_766_600_000)
            let legacyDict: [String: Any] = [
                "accessToken": "acc-legacy",
                "refreshToken": "ref-legacy",
                "createdAt": now.timeIntervalSinceReferenceDate,
                "expiresIn": 3600.0,
                "tokenType": "dpop",
                "did": Self.groupDID,
            ]
            let legacyData = try JSONSerialization.data(withJSONObject: legacyDict)
            let decodedLegacy = try JSONDecoder().decode(Session.self, from: legacyData)
            #expect(decodedLegacy.did == Self.groupDID)
            #expect(decodedLegacy.member == nil)
            #expect(decodedLegacy.approvingMemberDID == nil)
            #expect(decodedLegacy.grantedScopes.isEmpty)

            let groupSession = Session(
                accessToken: "acc-group",
                refreshToken: "ref-group",
                createdAt: now,
                expiresIn: 3600,
                tokenType: .dpop,
                did: Self.groupDID,
                grantedScopes: ["atproto", "repo:online.tidder.community"],
                member: Self.memberDID
            )
            let encoded = try JSONEncoder().encode(groupSession)
            let decodedGroup = try JSONDecoder().decode(Session.self, from: encoded)
            #expect(decodedGroup == groupSession)
            #expect(decodedGroup.member == Self.memberDID)
            #expect(decodedGroup.approvingMemberDID == Self.memberDID)
        }

        @Test("TokenResponse decodes optional member claim when present and nil when absent")
        func tokenResponseMemberDecode() throws {
            let withMember = Data("""
            {
              "access_token": "tok-1",
              "token_type": "DPoP",
              "expires_in": 3600,
              "refresh_token": "ref-1",
              "scope": "atproto repo:com.example.post",
              "sub": "\(Self.groupDID)",
              "member": "\(Self.memberDID)"
            }
            """.utf8)
            let decoded = try JSONDecoder().decode(TokenResponse.self, from: withMember)
            #expect(decoded.member == Self.memberDID)
            #expect(decoded.sub == Self.groupDID)
            let decodedFast = try JSONCoders.decode(TokenResponse.self, from: withMember)
            #expect(decodedFast.member == Self.memberDID)
            #expect(decodedFast.sub == Self.groupDID)

            let invalidMember = Data("""
            {
              "access_token": "tok-bad",
              "token_type": "DPoP",
              "expires_in": 3600,
              "scope": "atproto",
              "sub": "\(Self.groupDID)",
              "member": "not-a-did"
            }
            """.utf8)
            #expect(throws: Error.self) { _ = try JSONDecoder().decode(TokenResponse.self, from: invalidMember) }
            #expect(throws: Error.self) { _ = try JSONCoders.decode(TokenResponse.self, from: invalidMember) }

            let withoutMember = Data("""
            {
              "access_token": "tok-2",
              "token_type": "DPoP",
              "expires_in": 3600,
              "scope": "atproto",
              "sub": "\(Self.memberDID)"
            }
            """.utf8)
            #expect(try JSONDecoder().decode(TokenResponse.self, from: withoutMember).member == nil)
        }

        @Test("OAuthEphemeralDPoPKey, OAuthClientCredentials, and OAuthAdoptedSession redact secrets in description and debugDescription")
        func secretRedactionInDescriptions() throws {
            let key = OAuthEphemeralDPoPKey()
            let rawHex = key.rawRepresentation.map { String(format: "%02x", $0) }.joined()
            let rawB64 = key.rawRepresentation.base64EncodedString()
            for rendered in [String(describing: key), String(reflecting: key)] {
                #expect(rendered.contains(key.thumbprint))
                #expect(!rendered.contains(rawHex))
                #expect(!rendered.contains(rawB64))
            }

            let secretAssertion = "eyJhbGciOiJFUzI1NiJ9.super-secret-assertion-body.sig"
            let creds = OAuthClientCredentials(
                clientID: "https://app.example.test/client.json",
                clientAssertionType: "urn:ietf:params:oauth:client-assertion-type:jwt-bearer",
                clientAssertion: secretAssertion
            )
            for rendered in [String(describing: creds), String(reflecting: creds)] {
                #expect(rendered.contains("<redacted>"))
                #expect(!rendered.contains(secretAssertion))
            }

            let secretAccess = "secret-access-token-value-999"
            let secretRefresh = "secret-refresh-token-value-888"
            let adopted = try OAuthAdoptedSession(
                did: Self.groupDID,
                handle: "team.groups.test",
                pdsURL: #require(URL(string: "https://groups.example.test")),
                accessToken: secretAccess,
                refreshToken: secretRefresh,
                tokenType: "DPoP",
                expiresIn: 3600,
                scope: "atproto",
                member: Self.memberDID
            )
            for rendered in [String(describing: adopted), String(reflecting: adopted)] {
                #expect(rendered.contains(Self.groupDID))
                #expect(rendered.contains("<redacted>"))
                #expect(!rendered.contains(secretAccess))
                #expect(!rendered.contains(secretRefresh))
            }
        }
    }
#endif
