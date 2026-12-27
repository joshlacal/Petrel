//
//  SpaceHostResolver+Keys.swift
//  Petrel
//

import Foundation
import PetrelCrypto

public extension SpaceHostResolver {
    /// Resolve the author's sole P-256 KEM method from the exact account DID.
    /// PLC can publish the legacy raw-point representation as well as Multikey.
    static func authorKEMKey(from document: DIDDocument, expectedDID: String) throws -> String {
        let candidates = document.verificationMethod.filter {
            $0.id == "#atproto_kem" || $0.id == expectedDID + "#atproto_kem"
        }
        guard document.id == expectedDID, candidates.count == 1,
              let method = candidates.first, method.controller == expectedDID
        else {
            throw SpaceVerificationError.missingKEMKey
        }
        switch method.type {
        case "Multikey":
            return try P256DIDKey("did:key:" + method.publicKeyMultibase).value
        case "EcdsaSecp256r1VerificationKey2019":
            let key = try PLCDIDKeyCodec.decodeLegacyMultibase(method.publicKeyMultibase, curve: .p256)
            guard case .p256 = key else { throw SpaceVerificationError.missingKEMKey }
            return key.didKey
        default:
            throw SpaceVerificationError.missingKEMKey
        }
    }

    /// Resolve the authority's sole `#atproto` signing verification method from the exact account DID.
    /// Supports both Multikey (`P-256` and `secp256k1`) and legacy W3C verification method encodings.
    static func authoritySigningKey(
        from document: DIDDocument,
        expectedDID: String
    ) throws -> ATProtoJWTVerificationKey {
        let candidates = document.verificationMethod.filter {
            $0.id == "#atproto" || $0.id == expectedDID + "#atproto"
        }
        guard document.id == expectedDID, candidates.count == 1,
              let method = candidates.first, method.controller == expectedDID
        else {
            throw SpaceVerificationError.missingSigningKey
        }
        // `candidates.count == 1` above makes "first valid key" and "the only key" the same
        // thing; the decoding rules are the ones every DID document shares.
        guard let plcKey = document.verificationKeys(withID: "#atproto").first else {
            throw SpaceVerificationError.missingSigningKey
        }
        return ATProtoJWTVerificationKey(plcKey)
    }
}
