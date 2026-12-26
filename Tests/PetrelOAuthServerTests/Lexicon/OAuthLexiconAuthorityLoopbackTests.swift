import Foundation
import Petrel
import PetrelCrypto
import PetrelOAuthServerLexicon
import Testing

@Suite("OAuthLexiconAuthority Loopback Resolution")
struct OAuthLexiconAuthorityLoopbackTests {
    private struct StubHTTPTransport: IdentityHTTPTransport {
        let body: Data

        func send(_ request: IdentityHTTPRequest) async throws -> IdentityHTTPResponse {
            IdentityHTTPResponse(statusCode: 200, body: body)
        }
    }

    private struct EmptyDNSResolver: IdentityDNSResolver {
        func queryTXT(name _: String) async throws -> [String] {
            []
        }
    }

    private func makeDocumentData(did: String, pds: String) -> Data {
        let multibase = "zDnaerx9CtbPJ1q36T5Ln5wYt3MQYeGRG5ehnPAmxcf5mDZpv"
        let json = """
        {
            "id": "\(did)",
            "verificationMethod": [
                {
                    "id": "\(did)#atproto",
                    "type": "Multikey",
                    "controller": "\(did)",
                    "publicKeyMultibase": "\(multibase)"
                }
            ],
            "service": [
                {
                    "id": "#atproto_pds",
                    "type": "AtprotoPersonalDataServer",
                    "serviceEndpoint": "\(pds)"
                }
            ]
        }
        """
        return Data(json.utf8)
    }

    @Test("IdentityOAuthLexiconAuthorityResolver respects IdentityResolver.options.allowsDevelopmentIdentifiers")
    func respectsResolverLoopbackSetting() async throws {
        let did = "did:plc:ewvi7nxzyoun6zhxrhs64oiz"
        let pds = "http://localhost:2583"
        let body = makeDocumentData(did: did, pds: pds)

        let allowedIdentity = IdentityResolver(
            options: .init(allowsDevelopmentIdentifiers: true),
            httpTransport: StubHTTPTransport(body: body),
            dnsResolver: EmptyDNSResolver()
        )
        let allowedResolver = IdentityOAuthLexiconAuthorityResolver(identity: allowedIdentity)
        let authority = try await allowedResolver.resolveAuthority(did: did)
        #expect(authority.pdsEndpoint.absoluteString == pds)

        let disallowedIdentity = IdentityResolver(
            options: .init(allowsDevelopmentIdentifiers: false),
            httpTransport: StubHTTPTransport(body: body),
            dnsResolver: EmptyDNSResolver()
        )
        let disallowedResolver = IdentityOAuthLexiconAuthorityResolver(identity: disallowedIdentity)
        await #expect(throws: OAuthLexiconAuthorityError.documentIncomplete) {
            _ = try await disallowedResolver.resolveAuthority(did: did)
        }
    }
}
