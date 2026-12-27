import Foundation
import Petrel
import PetrelCrypto
import PetrelOAuthScopes

/// Mints short-lived founder admission JWTs accepted by
/// `org.atgrp.internal.redeemAdmission` on `bluesky-social/group-host`.
///
/// A founder admission is shaped like an ATProto inter-service auth JWT signed
/// by an app listed in the host's `FOUNDER_ISSUERS`, plus a `sub` claim naming
/// the account DID being admitted as a founder:
/// - header: `{"alg": "ES256"|"ES256K", "typ": "JWT", "kid"?: "#..."}`
/// - claims: `{"iss": <issuerDID>, "sub": <subjectDID>, "aud": <hostDID#atgrp>, "lxm": "org.atgrp.internal.redeemAdmission", "iat": <sec>, "exp": <sec>, "jti": <hex>}`
public enum FounderAdmission {
    /// Default admission token lifetime (5 minutes).
    public static let defaultLifetime: TimeInterval = 300
    /// Maximum admission token lifetime (1 hour, matching service auth ceilings).
    public static let maximumLifetime: TimeInterval = 3600

    private struct Header: Encodable {
        let alg: String
        let typ: String
        let kid: String?
    }

    private struct Claims: Encodable {
        let iss: String
        let sub: String
        let aud: String
        let lxm: String
        let iat: Int64
        let exp: Int64
        let jti: String
    }

    /// Mints a signed founder admission JWT vouching for `subjectDID` on `host`.
    ///
    /// - Parameters:
    ///   - issuerDID: The app/service DID listed in the host's `FOUNDER_ISSUERS`.
    ///   - subjectDID: The DID of the person being admitted as a founder.
    ///   - host: The target group host configuration (audience defaults to `<host.serviceDID>#atgrp`).
    ///   - signer: The issuer's ATProto signing key (`P256Keypair`, `K256Keypair`, Secure Enclave, or remote signer).
    ///   - keyID: Optional `#fragment` header `kid` when signing with a non-default verification method.
    ///   - nonce: Optional `jti`; generates 16 random hex-encoded bytes when `nil`.
    ///   - now: Current timestamp for `iat`.
    ///   - lifetime: Whole seconds until `exp` (`1...3600`, default `300`).
    /// - Returns: Compact signed JWT string for `org.atgrp.internal.redeemAdmission`.
    public static func create(
        issuerDID: String,
        subjectDID: String,
        host: GroupHostConfiguration,
        signer: any ATProtoSigner,
        keyID: String? = nil,
        nonce: String? = nil,
        now: Date = Date(),
        lifetime: TimeInterval = defaultLifetime
    ) async throws -> String {
        try await create(
            issuerDID: issuerDID,
            subjectDID: subjectDID,
            audience: host.proxyHeaderValue,
            signer: signer,
            keyID: keyID,
            nonce: nonce,
            now: now,
            lifetime: lifetime
        )
    }

    /// Mints a signed founder admission JWT with an explicit `audience` (`did` or `did#atgrp`).
    public static func create(
        issuerDID: String,
        subjectDID: String,
        audience: String,
        signer: any ATProtoSigner,
        keyID: String? = nil,
        nonce: String? = nil,
        now: Date = Date(),
        lifetime: TimeInterval = defaultLifetime
    ) async throws -> String {
        guard AtprotoSyntax.isValidDID(issuerDID) else {
            throw GroupHostError.invalidFounderAdmission("issuerDID must be a valid DID")
        }
        guard AtprotoSyntax.isValidDID(subjectDID) else {
            throw GroupHostError.invalidFounderAdmission("subjectDID must be a valid DID")
        }
        guard AtprotoSyntax.isValidDID(audience) || AtprotoSyntax.isValidDIDRefAbsolute(audience) else {
            throw GroupHostError.invalidFounderAdmission("audience must be a valid DID or DID#service reference")
        }
        if let keyID, !keyID.hasPrefix("#") || keyID.count < 2 {
            throw GroupHostError.invalidFounderAdmission("keyID must be a non-empty fragment starting with '#'")
        }
        guard lifetime.isFinite, lifetime >= 1, lifetime <= maximumLifetime,
              lifetime.rounded(.towardZero) == lifetime
        else {
            throw GroupHostError.invalidFounderAdmission(
                "lifetime must be a whole number of seconds between 1 and \(Int(maximumLifetime))"
            )
        }
        let iat = Int64(now.timeIntervalSince1970.rounded(.down))
        let exp = iat + Int64(lifetime)
        let jti = nonce ?? Hex.encode(ATProtoCrypto.randomBytes(count: 16))
        guard !jti.isEmpty, jti.utf8.count <= 256 else {
            throw GroupHostError.invalidFounderAdmission("nonce must be 1...256 bytes")
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let headerData = try encoder.encode(Header(alg: signer.jwtAlgorithm, typ: "JWT", kid: keyID))
        let claimsData = try encoder.encode(
            Claims(
                iss: issuerDID,
                sub: subjectDID,
                aud: audience,
                lxm: GroupHostMethod.redeemAdmission,
                iat: iat,
                exp: exp,
                jti: jti
            )
        )
        let signingInput = "\(JWTBase64URL.encode(headerData)).\(JWTBase64URL.encode(claimsData))"
        let signature = try await signer.sign(Data(signingInput.utf8))
        guard ATProtoSignature.isCanonical(signature, curve: signer.curve) else {
            throw PetrelCryptoError.malformed("signer did not return a 64-byte compact low-S signature")
        }
        return "\(signingInput).\(JWTBase64URL.encode(signature))"
    }
}
