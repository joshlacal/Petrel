import Foundation
@testable import Petrel
import PetrelCore
import Testing

/// Verifies OS-version parity (iOS 26+ `NewCodable` vs iOS 18–25 Foundation `JSONDecoder`)
/// for duplicate JSON object keys across all 15 hand-written `decodeEachField` decoders in
/// `PetrelCore+NewCodable.swift` and `CID+NewCodable.swift`.
///
/// Foundation `JSONDecoder` resolves duplicate JSON object keys first-occurrence-wins while
/// syntactically validating the entire document up front. These tests confirm both backends
/// produce structurally equal values (including explicit `null`-first on optional fields)
/// and reject malformed JSON inside duplicate values.
@Suite("OAuth, DID & Core Hand-Written Decoder First-Wins Parity Tests")
struct OAuthDIDDuplicateKeyParityTests {
    private static let cid1 = "bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"
    private static let cid2 = "bafkreiclp443lavogvhj3d2ob2cxbfuscni2k5jk7bebjzg7khl3esabwq"

    // MARK: - Parity Helpers

    private func assertEqualParity<T: Decodable & Equatable>(
        _ type: T.Type,
        json: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> T {
        let data = Data(json.utf8)
        let nc = try Differential.decodeNewCodable(type, data)
        let foundation = try Differential.decodeFoundation(type, data)
        #expect(nc == foundation, sourceLocation: sourceLocation)
        return nc
    }

    private func assertCustomParity<T: Decodable>(
        _ type: T.Type,
        json: String,
        equal: (T, T) -> Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> T {
        let data = Data(json.utf8)
        let nc = try Differential.decodeNewCodable(type, data)
        let foundation = try Differential.decodeFoundation(type, data)
        #expect(equal(nc, foundation), sourceLocation: sourceLocation)
        return nc
    }

    private func assertBothThrow<T: Decodable>(
        _ type: T.Type,
        json: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let data = Data(json.utf8)
        #expect(throws: (any Error).self, "NewCodable should reject malformed input", sourceLocation: sourceLocation) {
            _ = try Differential.decodeNewCodable(type, data)
        }
        #expect(throws: (any Error).self, "Foundation should reject malformed input", sourceLocation: sourceLocation) {
            _ = try Differential.decodeFoundation(type, data)
        }
    }

    private func tokenResponsesEqual(_ lhs: TokenResponse, _ rhs: TokenResponse) -> Bool {
        lhs.accessToken == rhs.accessToken
            && lhs.tokenType == rhs.tokenType
            && lhs.expiresIn == rhs.expiresIn
            && lhs.refreshToken == rhs.refreshToken
            && lhs.scope == rhs.scope
            && lhs.sub == rhs.sub
            && lhs.dpopJkt == rhs.dpopJkt
    }

    private func parResponsesEqual(_ lhs: PARResponse, _ rhs: PARResponse) -> Bool {
        lhs.requestURI == rhs.requestURI && lhs.expiresIn == rhs.expiresIn
    }

    private func oauthErrorsEqual(_ lhs: OAuthErrorResponse, _ rhs: OAuthErrorResponse) -> Bool {
        lhs.error == rhs.error && lhs.errorDescription == rhs.errorDescription
    }

    private func xrpcErrorsEqual(_ lhs: XRPCErrorBody, _ rhs: XRPCErrorBody) -> Bool {
        lhs.error == rhs.error && lhs.message == rhs.message
    }

    private func atprotoErrorsEqual(_ lhs: ATProtoErrorResponse, _ rhs: ATProtoErrorResponse) -> Bool {
        lhs.error == rhs.error && lhs.message == rhs.message
    }

    // MARK: - Backend Precondition

    @Test("Both NewCodable and Foundation fallback backends are exercised on OS 26+")
    func bothBackendsActive() {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            #expect(PetrelJSON.isUsingNewCodable == true)
            let insideFallback = _PetrelSerializationBackendControl.withFoundationFallback {
                PetrelJSON.isUsingNewCodable
            }
            #expect(insideFallback == false)
        }
    }

    // MARK: - TokenResponse

    @Test("TokenResponse: duplicate keys keep first occurrence and match Foundation")
    func tokenResponseDuplicateKeys() throws {
        let json = #"""
        {
          "access_token": "tok-first",
          "access_token": "tok-second",
          "token_type": "DPoP",
          "token_type": "Bearer",
          "expires_in": 3600,
          "expires_in": 9999,
          "refresh_token": "ref-first",
          "refresh_token": "ref-second",
          "scope": "atproto transition:generic",
          "scope": "other:only",
          "sub": "did:plc:first",
          "sub": "did:plc:second",
          "dpop_jkt": "jkt-first",
          "dpop_jkt": "jkt-second"
        }
        """#
        let decoded = try assertCustomParity(TokenResponse.self, json: json, equal: tokenResponsesEqual)
        #expect(decoded.accessToken == "tok-first")
        #expect(decoded.tokenType == "DPoP")
        #expect(decoded.expiresIn == 3600)
        #expect(decoded.refreshToken == "ref-first")
        #expect(decoded.scope == "atproto transition:generic")
        #expect(decoded.sub == "did:plc:first")
        #expect(decoded.dpopJkt == "jkt-first")
    }

    @Test("TokenResponse: null-first optionals, escaped keys, and invalid-first scope match Foundation")
    func tokenResponseEdgeCases() throws {
        // Explicit null first on all 4 optional fields must stay nil even when a later key provides a value.
        let nullFirst = #"""
        {
          "access_token": "tok-1",
          "\u0061ccess_token": "tok-2",
          "token_type": "DPoP",
          "expires_in": null,
          "expires_in": 1200,
          "refresh_token": null,
          "refresh_token": "ref-2",
          "scope": "atproto",
          "sub": null,
          "sub": "did:plc:second",
          "dpop_jkt": null,
          "dpop_jkt": "jkt-2"
        }
        """#
        let decodedNull = try assertCustomParity(TokenResponse.self, json: nullFirst, equal: tokenResponsesEqual)
        #expect(decodedNull.accessToken == "tok-1")
        #expect(decodedNull.expiresIn == nil)
        #expect(decodedNull.refreshToken == nil)
        #expect(decodedNull.sub == nil)
        #expect(decodedNull.dpopJkt == nil)

        // Wrong-type duplicate after valid first value is skipped without throwing.
        let wrongTypeSecond = #"""
        {
          "access_token": "tok-1",
          "access_token": 42,
          "token_type": "DPoP",
          "expires_in": 300,
          "expires_in": "not-an-int",
          "scope": "atproto",
          "sub": "did:plc:first",
          "sub": null
        }
        """#
        let decodedWrongSecond = try assertCustomParity(
            TokenResponse.self,
            json: wrongTypeSecond,
            equal: tokenResponsesEqual
        )
        #expect(decodedWrongSecond.accessToken == "tok-1")
        #expect(decodedWrongSecond.expiresIn == 300)
        #expect(decodedWrongSecond.sub == "did:plc:first")

        // First scope missing `atproto` must fail even if a duplicate `scope` includes `atproto`.
        assertBothThrow(
            TokenResponse.self,
            json: #"{"access_token":"tok","token_type":"DPoP","scope":"other","scope":"atproto"}"#
        )

        // Malformed JSON in a duplicate value must still fail on both backends.
        assertBothThrow(
            TokenResponse.self,
            json: #"{"access_token":"tok","access_token":tru,"token_type":"DPoP","scope":"atproto"}"#
        )
        assertBothThrow(
            TokenResponse.self,
            json: #"{"access_token":"tok","token_type":"DPoP","expires_in":300,"expires_in":[1,2,"scope":"atproto"}"#
        )
    }

    // MARK: - AuthorizationServerMetadata

    @Test("AuthorizationServerMetadata: all 28 fields keep first occurrence and match Foundation")
    func authorizationServerMetadataAllFields() throws {
        let json = #"""
        {
          "issuer": "https://auth1.example",
          "issuer": "https://auth2.example",
          "scopes_supported": ["atproto"],
          "scopes_supported": ["other"],
          "subject_types_supported": ["public"],
          "subject_types_supported": ["pairwise"],
          "response_types_supported": ["code"],
          "response_types_supported": ["token"],
          "response_modes_supported": ["query"],
          "response_modes_supported": ["fragment"],
          "grant_types_supported": ["authorization_code"],
          "grant_types_supported": ["implicit"],
          "code_challenge_methods_supported": ["S256"],
          "code_challenge_methods_supported": ["plain"],
          "ui_locales_supported": ["en"],
          "ui_locales_supported": ["fr"],
          "display_values_supported": ["page"],
          "display_values_supported": ["popup"],
          "authorization_response_iss_parameter_supported": true,
          "authorization_response_iss_parameter_supported": false,
          "request_object_signing_alg_values_supported": ["ES256"],
          "request_object_signing_alg_values_supported": ["RS256"],
          "request_object_encryption_alg_values_supported": ["ECDH-ES"],
          "request_object_encryption_alg_values_supported": ["RSA-OAEP"],
          "request_object_encryption_enc_values_supported": ["A256GCM"],
          "request_object_encryption_enc_values_supported": ["A128GCM"],
          "request_parameter_supported": true,
          "request_parameter_supported": false,
          "request_uri_parameter_supported": false,
          "request_uri_parameter_supported": true,
          "require_request_uri_registration": true,
          "require_request_uri_registration": false,
          "jwks_uri": "https://auth1.example/jwks",
          "jwks_uri": "https://auth2.example/jwks",
          "authorization_endpoint": "https://auth1.example/authorize",
          "authorization_endpoint": "https://auth2.example/authorize",
          "token_endpoint": "https://auth1.example/token",
          "token_endpoint": "https://auth2.example/token",
          "token_endpoint_auth_methods_supported": ["private_key_jwt"],
          "token_endpoint_auth_methods_supported": ["none"],
          "token_endpoint_auth_signing_alg_values_supported": ["ES256"],
          "token_endpoint_auth_signing_alg_values_supported": ["HS256"],
          "revocation_endpoint": "https://auth1.example/revoke",
          "revocation_endpoint": "https://auth2.example/revoke",
          "introspection_endpoint": "https://auth1.example/introspect",
          "introspection_endpoint": "https://auth2.example/introspect",
          "pushed_authorization_request_endpoint": "https://auth1.example/par",
          "pushed_authorization_request_endpoint": "https://auth2.example/par",
          "require_pushed_authorization_requests": true,
          "require_pushed_authorization_requests": false,
          "dpop_signing_alg_values_supported": ["ES256"],
          "dpop_signing_alg_values_supported": ["ES384"],
          "client_id_metadata_document_supported": true,
          "client_id_metadata_document_supported": false,
          "protected_resources": ["https://pds1.example"],
          "protected_resources": ["https://pds2.example"]
        }
        """#
        let decoded = try assertEqualParity(AuthorizationServerMetadata.self, json: json)
        #expect(decoded.issuer == "https://auth1.example")
        #expect(decoded.scopesSupported == ["atproto"])
        #expect(decoded.subjectTypesSupported == ["public"])
        #expect(decoded.responseTypesSupported == ["code"])
        #expect(decoded.responseModesSupported == ["query"])
        #expect(decoded.grantTypesSupported == ["authorization_code"])
        #expect(decoded.codeChallengeMethodsSupported == ["S256"])
        #expect(decoded.uiLocalesSupported == ["en"])
        #expect(decoded.displayValuesSupported == ["page"])
        #expect(decoded.authorizationResponseIssParameterSupported == true)
        #expect(decoded.requestObjectSigningAlgValuesSupported == ["ES256"])
        #expect(decoded.requestObjectEncryptionAlgValuesSupported == ["ECDH-ES"])
        #expect(decoded.requestObjectEncryptionEncValuesSupported == ["A256GCM"])
        #expect(decoded.requestParameterSupported == true)
        #expect(decoded.requestUriParameterSupported == false)
        #expect(decoded.requireRequestUriRegistration == true)
        #expect(decoded.jwksUri == "https://auth1.example/jwks")
        #expect(decoded.authorizationEndpoint == "https://auth1.example/authorize")
        #expect(decoded.tokenEndpoint == "https://auth1.example/token")
        #expect(decoded.tokenEndpointAuthMethodsSupported == ["private_key_jwt"])
        #expect(decoded.tokenEndpointAuthSigningAlgValuesSupported == ["ES256"])
        #expect(decoded.revocationEndpoint == "https://auth1.example/revoke")
        #expect(decoded.introspectionEndpoint == "https://auth1.example/introspect")
        #expect(decoded.pushedAuthorizationRequestEndpoint == "https://auth1.example/par")
        #expect(decoded.requirePushedAuthorizationRequests == true)
        #expect(decoded.dpopSigningAlgValuesSupported == ["ES256"])
        #expect(decoded.clientIdMetadataDocumentSupported == true)
        #expect(decoded.protectedResources == ["https://pds1.example"])
    }

    @Test("AuthorizationServerMetadata: null-first optionals, escaped keys, and malformed duplicates")
    func authorizationServerMetadataEdgeCases() throws {
        let nullFirst = #"""
        {
          "issuer": "https://auth1.example",
          "\u0069ssuer": "https://auth2.example",
          "authorization_endpoint": "https://auth1.example/authorize",
          "token_endpoint": "https://auth1.example/token",
          "pushed_authorization_request_endpoint": "https://auth1.example/par",
          "scopes_supported": null,
          "scopes_supported": ["atproto"],
          "jwks_uri": null,
          "jwks_uri": "https://auth2.example/jwks",
          "require_pushed_authorization_requests": null,
          "require_pushed_authorization_requests": true,
          "dpop_signing_alg_values_supported": null,
          "dpop_signing_alg_values_supported": ["ES256"],
          "client_id_metadata_document_supported": null,
          "client_id_metadata_document_supported": false,
          "protected_resources": null,
          "protected_resources": ["https://pds2.example"]
        }
        """#
        let decoded = try assertEqualParity(AuthorizationServerMetadata.self, json: nullFirst)
        #expect(decoded.issuer == "https://auth1.example")
        #expect(decoded.scopesSupported == nil)
        #expect(decoded.jwksUri == nil)
        #expect(decoded.requirePushedAuthorizationRequests == nil)
        #expect(decoded.dpopSigningAlgValuesSupported == nil)
        #expect(decoded.clientIdMetadataDocumentSupported == nil)
        #expect(decoded.protectedResources == nil)

        assertBothThrow(
            AuthorizationServerMetadata.self,
            json: #"""
            {
              "issuer": "https://auth1.example",
              "authorization_endpoint": "https://auth1.example/authorize",
              "token_endpoint": "https://auth1.example/token",
              "pushed_authorization_request_endpoint": "https://auth1.example/par",
              "scopes_supported": ["atproto"],
              "scopes_supported": ["unterminated
            }
            """#
        )
    }

    // MARK: - ProtectedResourceMetadata

    @Test("ProtectedResourceMetadata: duplicate keys, null-first optionals, and malformed duplicates")
    func protectedResourceMetadataDuplicateKeys() throws {
        let json = #"""
        {
          "resource": "https://pds1.example",
          "resource": "https://pds2.example",
          "authorization_servers": ["https://auth1.example"],
          "authorization_servers": ["https://auth2.example"],
          "scopes_supported": ["atproto"],
          "scopes_supported": ["other"],
          "bearer_methods_supported": ["header"],
          "bearer_methods_supported": ["body"],
          "resource_documentation": "https://docs1.example",
          "resource_documentation": "https://docs2.example"
        }
        """#
        let decoded = try assertEqualParity(ProtectedResourceMetadata.self, json: json)
        #expect(decoded.resource == URL(string: "https://pds1.example"))
        let expectedAuthServer = try #require(URL(string: "https://auth1.example"))
        #expect(decoded.authorizationServers == [expectedAuthServer])
        #expect(decoded.scopesSupported == ["atproto"])
        #expect(decoded.bearerMethodsSupported == ["header"])
        #expect(decoded.resourceDocumentation == URL(string: "https://docs1.example"))

        let nullFirst = #"""
        {
          "resource": "https://pds1.example",
          "authorization_servers": ["https://auth1.example"],
          "scopes_supported": null,
          "scopes_supported": ["atproto"],
          "bearer_methods_supported": null,
          "bearer_methods_supported": ["header"],
          "resource_documentation": null,
          "resource_documentation": "https://docs2.example"
        }
        """#
        let decodedNull = try assertEqualParity(ProtectedResourceMetadata.self, json: nullFirst)
        #expect(decodedNull.scopesSupported == nil)
        #expect(decodedNull.bearerMethodsSupported == nil)
        #expect(decodedNull.resourceDocumentation == nil)

        // Valid first URL followed by an empty string (invalid URL, valid JSON string) succeeds on both.
        let invalidSecondURL = #"""
        {
          "resource": "https://pds1.example",
          "resource": "",
          "authorization_servers": ["https://auth1.example"],
          "resource_documentation": "https://docs1.example",
          "resource_documentation": ""
        }
        """#
        let decodedInvalidSecond = try assertEqualParity(ProtectedResourceMetadata.self, json: invalidSecondURL)
        #expect(decodedInvalidSecond.resource == URL(string: "https://pds1.example"))
        #expect(decodedInvalidSecond.resourceDocumentation == URL(string: "https://docs1.example"))

        assertBothThrow(
            ProtectedResourceMetadata.self,
            json: #"{"resource":"https://pds1.example","authorization_servers":["https://auth1.example"],"authorization_servers":[bad]}"#
        )
    }

    // MARK: - PARResponse, OAuthErrorResponse, XRPCErrorBody, ATProtoErrorResponse

    @Test("PARResponse: duplicate keys, null-first expires_in, and malformed duplicates")
    func parResponseDuplicateKeys() throws {
        let json = #"""
        {
          "request_uri": "urn:ietf:params:oauth:request_uri:first",
          "request_uri": "urn:ietf:params:oauth:request_uri:second",
          "expires_in": 60,
          "expires_in": 999
        }
        """#
        let decoded = try assertCustomParity(PARResponse.self, json: json, equal: parResponsesEqual)
        #expect(decoded.requestURI == "urn:ietf:params:oauth:request_uri:first")
        #expect(decoded.expiresIn == 60)

        let nullFirst = #"{"request_uri":"urn:first","expires_in":null,"expires_in":120}"#
        let decodedNull = try assertCustomParity(PARResponse.self, json: nullFirst, equal: parResponsesEqual)
        #expect(decodedNull.expiresIn == nil)

        let wrongSecond = #"{"request_uri":"urn:first","expires_in":60,"expires_in":"bad"}"#
        let decodedWrongSecond = try assertCustomParity(PARResponse.self, json: wrongSecond, equal: parResponsesEqual)
        #expect(decodedWrongSecond.expiresIn == 60)

        assertBothThrow(
            PARResponse.self,
            json: #"{"request_uri":"urn:first","request_uri":invalid}"#
        )
    }

    @Test("OAuthErrorResponse, XRPCErrorBody, ATProtoErrorResponse: duplicate keys & null-first parity")
    func errorResponseDuplicateKeys() throws {
        // OAuthErrorResponse
        let oauthDup = #"{"error":"use_dpop_nonce","error":"invalid_grant","error_description":"first","error_description":"second"}"#
        let oauthDecoded = try assertCustomParity(OAuthErrorResponse.self, json: oauthDup, equal: oauthErrorsEqual)
        #expect(oauthDecoded.error == "use_dpop_nonce")
        #expect(oauthDecoded.errorDescription == "first")

        let oauthNullFirst = #"{"error":"invalid_request","error_description":null,"error_description":"second"}"#
        let oauthNullDecoded = try assertCustomParity(OAuthErrorResponse.self, json: oauthNullFirst, equal: oauthErrorsEqual)
        #expect(oauthNullDecoded.errorDescription == nil)

        assertBothThrow(
            OAuthErrorResponse.self,
            json: #"{"error":"invalid_request","error":fal}"#
        )

        // XRPCErrorBody
        let xrpcDup = #"{"error":"ExpiredToken","error":"Other","message":"first msg","message":"second msg"}"#
        let xrpcDecoded = try assertCustomParity(XRPCErrorBody.self, json: xrpcDup, equal: xrpcErrorsEqual)
        #expect(xrpcDecoded.error == "ExpiredToken")
        #expect(xrpcDecoded.message == "first msg")

        let xrpcNullFirst = #"{"error":"ExpiredToken","message":null,"message":"second msg"}"#
        let xrpcNullDecoded = try assertCustomParity(XRPCErrorBody.self, json: xrpcNullFirst, equal: xrpcErrorsEqual)
        #expect(xrpcNullDecoded.message == nil)

        assertBothThrow(
            XRPCErrorBody.self,
            json: #"{"error":"ExpiredToken","message":"ok","message":nul}"#
        )

        // ATProtoErrorResponse
        let atprotoDup = #"{"error":"InvalidRequest","error":"RateLimitExceeded","message":"first","message":"second"}"#
        let atprotoDecoded = try assertCustomParity(ATProtoErrorResponse.self, json: atprotoDup, equal: atprotoErrorsEqual)
        #expect(atprotoDecoded.error == "InvalidRequest")
        #expect(atprotoDecoded.message == "first")

        let atprotoNullFirst = #"{"error":"InvalidRequest","message":null,"message":"second"}"#
        let atprotoNullDecoded = try assertCustomParity(ATProtoErrorResponse.self, json: atprotoNullFirst, equal: atprotoErrorsEqual)
        #expect(atprotoNullDecoded.message == nil)

        assertBothThrow(
            ATProtoErrorResponse.self,
            json: #"{"error":"InvalidRequest","error":{"unclosed":1}"#
        )
    }

    // MARK: - Service, VerificationMethod, DIDDocument & _ServiceSlot

    @Test("Service: duplicate keys, object-second endpoint, and malformed duplicates")
    func serviceDuplicateKeys() throws {
        let json = #"""
        {
          "id": "#atproto_pds",
          "id": "#other",
          "type": "AtprotoPersonalDataServer",
          "type": "OtherType",
          "serviceEndpoint": "https://pds1.example",
          "serviceEndpoint": "https://pds2.example"
        }
        """#
        let decoded = try assertEqualParity(Service.self, json: json)
        #expect(decoded.id == "#atproto_pds")
        #expect(decoded.type == "AtprotoPersonalDataServer")
        #expect(decoded.serviceEndpoint == "https://pds1.example")

        // Valid string endpoint first followed by object endpoint must still decode as readable Service.
        let objectSecond = #"""
        {
          "id": "#atproto_pds",
          "type": "AtprotoPersonalDataServer",
          "serviceEndpoint": "https://pds1.example",
          "serviceEndpoint": {"uri": "https://pds2.example"}
        }
        """#
        let decodedObjSecond = try assertEqualParity(Service.self, json: objectSecond)
        #expect(decodedObjSecond.serviceEndpoint == "https://pds1.example")

        assertBothThrow(
            Service.self,
            json: ##"{"id":"#a","type":"T","serviceEndpoint":"https://pds1.example","serviceEndpoint":bad}"##
        )
    }

    @Test("VerificationMethod: duplicate keys, null-first publicKeyMultibase, and malformed duplicates")
    func verificationMethodDuplicateKeys() throws {
        let json = #"""
        {
          "id": "did:plc:alice#atproto",
          "id": "did:plc:bob#atproto",
          "type": "Multikey",
          "type": "Legacy",
          "controller": "did:plc:alice",
          "controller": "did:plc:bob",
          "publicKeyMultibase": "zFirstKey",
          "publicKeyMultibase": "zSecondKey"
        }
        """#
        let decoded = try assertEqualParity(VerificationMethod.self, json: json)
        #expect(decoded.id == "did:plc:alice#atproto")
        #expect(decoded.type == "Multikey")
        #expect(decoded.controller == "did:plc:alice")
        #expect(decoded.publicKeyMultibase == "zFirstKey")

        let nullFirst = #"""
        {
          "id": "#atproto",
          "type": "Multikey",
          "controller": "did:plc:alice",
          "publicKeyMultibase": null,
          "publicKeyMultibase": "zSecondKey"
        }
        """#
        let decodedNull = try assertEqualParity(VerificationMethod.self, json: nullFirst)
        #expect(decodedNull.publicKeyMultibase == "")

        assertBothThrow(
            VerificationMethod.self,
            json: ##"{"id":"#atproto","type":"Multikey","controller":"did:plc:alice","controller":tru}"##
        )
    }

    @Test("DIDDocument & _ServiceSlot: duplicate fields, null-first arrays, unreadable slots, and malformed duplicates")
    func didDocumentDuplicateKeys() throws {
        let json = #"""
        {
          "@context": ["https://www.w3.org/ns/did/v1"],
          "@context": "https://second.example/ctx",
          "id": "did:plc:first",
          "id": "did:plc:second",
          "alsoKnownAs": ["at://alice.example"],
          "alsoKnownAs": ["at://bob.example"],
          "verificationMethod": [
            {
              "id": "did:plc:first#atproto",
              "id": "did:plc:second#atproto",
              "type": "Multikey",
              "controller": "did:plc:first",
              "publicKeyMultibase": "zFirstKey",
              "publicKeyMultibase": "zSecondKey"
            }
          ],
          "verificationMethod": [],
          "service": [
            {
              "id": "#atproto_pds",
              "id": "#ignored",
              "type": "AtprotoPersonalDataServer",
              "type": "Other",
              "serviceEndpoint": "https://pds1.example",
              "serviceEndpoint": "https://pds2.example"
            },
            {
              "id": "#unreadable_first",
              "id": "#unreadable_second",
              "type": "FirstUnreadableType",
              "type": "SecondUnreadableType",
              "serviceEndpoint": {"uri": "https://not-a-string.example"}
            },
            {
              "id": "#unreadable_null_type",
              "type": null,
              "type": "ShouldBeIgnored",
              "serviceEndpoint": 12345
            },
            {
              "id": "#unreadable_num_type",
              "type": 999,
              "type": "ShouldAlsoBeIgnored",
              "serviceEndpoint": {"nested": true}
            },
            {
              "id": "#obj_first_then_str",
              "type": "AtprotoPersonalDataServer",
              "serviceEndpoint": {"uri": "https://first-object.example"},
              "serviceEndpoint": "https://second-string.example"
            }
          ],
          "service": []
        }
        """#
        let decoded = try assertEqualParity(DIDDocument.self, json: json)
        #expect(decoded.context == ["https://www.w3.org/ns/did/v1"])
        #expect(decoded.id == "did:plc:first")
        #expect(decoded.alsoKnownAs == ["at://alice.example"])
        #expect(decoded.verificationMethod.count == 1)
        #expect(decoded.verificationMethod[0].id == "did:plc:first#atproto")
        #expect(decoded.verificationMethod[0].publicKeyMultibase == "zFirstKey")
        #expect(decoded.service.count == 1)
        #expect(decoded.service[0].id == "#atproto_pds")
        #expect(decoded.service[0].serviceEndpoint == "https://pds1.example")
        #expect(decoded.unreadableServices.count == 4)
        #expect(decoded.unreadableServices[0] == .init(position: 1, id: "#unreadable_first", type: "FirstUnreadableType"))
        #expect(decoded.unreadableServices[1] == .init(position: 2, id: "#unreadable_null_type", type: nil))
        #expect(decoded.unreadableServices[2] == .init(position: 3, id: "#unreadable_num_type", type: nil))
        #expect(decoded.unreadableServices[3] == .init(position: 4, id: "#obj_first_then_str", type: "AtprotoPersonalDataServer"))

        // Explicit null-first on all tolerant array/context fields must stay empty even when followed by valid values.
        let nullFirst = #"""
        {
          "@context": null,
          "@context": "https://www.w3.org/ns/did/v1",
          "id": "did:plc:alice",
          "alsoKnownAs": null,
          "alsoKnownAs": ["at://alice.example"],
          "verificationMethod": null,
          "verificationMethod": [{"id":"#k","type":"Multikey","controller":"did:plc:alice","publicKeyMultibase":"zKey"}],
          "service": 123,
          "service": [{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://pds.example"}]
        }
        """#
        let decodedNull = try assertEqualParity(DIDDocument.self, json: nullFirst)
        #expect(decodedNull.context.isEmpty)
        #expect(decodedNull.alsoKnownAs.isEmpty)
        #expect(decodedNull.verificationMethod.isEmpty)
        #expect(decodedNull.service.isEmpty)
        #expect(decodedNull.unreadableServices.isEmpty)

        // Single-string @context first followed by array @context keeps the single string.
        let singleStringContext = #"""
        {
          "@context": "https://single.example/ctx",
          "@context": ["https://array.example/ctx"],
          "id": "did:plc:alice"
        }
        """#
        let decodedSingleCtx = try assertEqualParity(DIDDocument.self, json: singleStringContext)
        #expect(decodedSingleCtx.context == ["https://single.example/ctx"])

        // Malformed JSON inside a duplicate field must fail on both backends.
        assertBothThrow(
            DIDDocument.self,
            json: #"{"id":"did:plc:alice","alsoKnownAs":["at://a"],"alsoKnownAs":[bad]}"#
        )
        assertBothThrow(
            DIDDocument.self,
            json: #"{"id":"did:plc:alice","service":[],"service":[{"id":}]}"#
        )
    }

    // MARK: - Blob, Bytes, ATProtoLink & CID

    @Test("Blob: modern & legacy duplicate keys, null-first cid, and malformed duplicates")
    func blobDuplicateKeys() throws {
        let modernDup = """
        {
          "$type": "blob",
          "$type": "not-a-blob",
          "ref": {"$link": "\(Self.cid1)", "$link": "\(Self.cid2)"},
          "ref": {"$link": "\(Self.cid2)"},
          "mimeType": "image/png",
          "mimeType": "image/jpeg",
          "size": 1024,
          "size": 2048,
          "cid": "cid-first",
          "cid": "cid-second"
        }
        """
        let decodedModern = try assertEqualParity(Blob.self, json: modernDup)
        #expect(decodedModern.type == "blob")
        #expect(decodedModern.ref?.cid.string == Self.cid1)
        #expect(decodedModern.mimeType == "image/png")
        #expect(decodedModern.size == 1024)
        #expect(decodedModern.cid == "cid-first")

        let modernNullCid = """
        {
          "$type": "blob",
          "ref": {"$link": "\(Self.cid1)"},
          "mimeType": "image/png",
          "size": 512,
          "cid": null,
          "cid": "cid-second"
        }
        """
        let decodedNullCid = try assertEqualParity(Blob.self, json: modernNullCid)
        #expect(decodedNullCid.cid == nil)

        // First $type wrong followed by "blob" must throw on both backends.
        assertBothThrow(
            Blob.self,
            json: """
            {"$type":"other","$type":"blob","ref":{"$link":"\(Self.cid1)"},"mimeType":"image/png","size":10}
            """
        )

        // Legacy blob format with duplicate cid & mimeType.
        let legacyDup = """
        {
          "cid": "\(Self.cid1)",
          "cid": "\(Self.cid2)",
          "mimeType": "image/webp",
          "mimeType": "image/png"
        }
        """
        let decodedLegacy = try assertEqualParity(Blob.self, json: legacyDup)
        #expect(decodedLegacy.isLegacy == true)
        #expect(decodedLegacy.cid == Self.cid1)
        #expect(decodedLegacy.mimeType == "image/webp")
        #expect(decodedLegacy.size == -1)

        // Legacy blob with null-first cid followed by valid cid must throw on both backends.
        assertBothThrow(
            Blob.self,
            json: #"{"cid":null,"cid":"\#(Self.cid1)","mimeType":"image/png"}"#
        )

        // Malformed duplicate value must throw on both backends.
        assertBothThrow(
            Blob.self,
            json: """
            {"$type":"blob","ref":{"$link":"\(Self.cid1)"},"ref":{bad},"mimeType":"image/png","size":10}
            """
        )
    }

    @Test("Bytes: duplicate $bytes keeps first occurrence and rejects malformed duplicates")
    func bytesDuplicateKeys() throws {
        let firstB64 = Data("hello".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let secondB64 = Data("world".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")

        let dup = #"{"$bytes":"\#(firstB64)","$bytes":"\#(secondB64)"}"#
        let decoded = try assertEqualParity(Bytes.self, json: dup)
        #expect(decoded.data == Data("hello".utf8))

        // Valid first followed by invalid base64 (still valid JSON string) succeeds on both.
        let invalidSecond = #"{"$bytes":"\#(firstB64)","$bytes":"***not-base64***"}"#
        let decodedInvalidSecond = try assertEqualParity(Bytes.self, json: invalidSecond)
        #expect(decodedInvalidSecond.data == Data("hello".utf8))

        // Invalid base64 first followed by valid base64 throws on both.
        assertBothThrow(
            Bytes.self,
            json: #"{"$bytes":"***not-base64***","$bytes":"\#(firstB64)"}"#
        )

        // Malformed JSON in duplicate value throws on both.
        assertBothThrow(
            Bytes.self,
            json: #"{"$bytes":"\#(firstB64)","$bytes":tru}"#
        )
    }

    @Test("ATProtoLink & CID object form: duplicate $link keeps first CID and rejects malformed duplicates")
    func linkAndCIDDuplicateKeys() throws {
        let dup = #"{"$link":"\#(Self.cid1)","$link":"\#(Self.cid2)"}"#
        let decodedLink = try assertEqualParity(ATProtoLink.self, json: dup)
        #expect(decodedLink.cid.string == Self.cid1)

        let decodedCID = try assertEqualParity(CID.self, json: dup)
        #expect(decodedCID.string == Self.cid1)

        // Valid first followed by non-CID JSON value succeeds on both backends.
        let wrongSecond = #"{"$link":"\#(Self.cid1)","$link":12345}"#
        let linkWrongSecond = try assertEqualParity(ATProtoLink.self, json: wrongSecond)
        #expect(linkWrongSecond.cid.string == Self.cid1)
        let cidWrongSecond = try assertEqualParity(CID.self, json: wrongSecond)
        #expect(cidWrongSecond.string == Self.cid1)

        // Invalid first followed by valid CID throws on both backends.
        let invalidFirst = #"{"$link":"not-a-cid","$link":"\#(Self.cid1)"}"#
        assertBothThrow(ATProtoLink.self, json: invalidFirst)
        assertBothThrow(CID.self, json: invalidFirst)

        // Malformed JSON in duplicate $link throws on both backends.
        let malformedSecond = #"{"$link":"\#(Self.cid1)","$link":invalid}"#
        assertBothThrow(ATProtoLink.self, json: malformedSecond)
        assertBothThrow(CID.self, json: malformedSecond)
    }
}
