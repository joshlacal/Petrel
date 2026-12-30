import Crypto
import Foundation
import PetrelCrypto
@testable import PetrelPLC
import Testing

@Suite("PLC signed identity payload handling")
struct PLCSignedPayloadTests {
    private let signingKey: P256.Signing.PrivateKey
    private let rotationKey: P256.Signing.PrivateKey

    init() throws {
        signingKey = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 7, count: 32))
        rotationKey = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 9, count: 32))
    }

    private func makeSignedGenesis() throws -> PLCSignedOperation {
        let unsigned = try PLCATProfile.regularOperation(
            handle: "alice.example.com",
            signingPublicKey: signingKey.publicKey,
            rotationPublicKeys: [rotationKey.publicKey],
            pdsOrigin: try #require(URL(string: "https://pds.example.com")),
            prev: nil
        )
        return try PLCOperationCodec.sign(.regular(unsigned), using: rotationKey)
    }

    @Test("decodeSignedJSON rejects escaped duplicate sig keys, trailing data, and non-base64url signatures")
    func decodeSignedJSONStrictPayloadHandling() throws {
        let signed = try makeSignedGenesis()
        let canonicalJSON = try signed.canonicalJSON
        let canonicalText = try #require(String(bytes: canonicalJSON, encoding: .utf8))

        let escapedDuplicateSig = canonicalText.replacingOccurrences(
            of: #""sig":""#,
            with: #""si\u0067":"placeholder","sig":""#
        )
        #expect(throws: PetrelPLCError.malformed("PLC JSON contains a duplicate map key")) {
            try PLCOperationCodec.decodeSignedJSON(Data(escapedDuplicateSig.utf8))
        }

        var trailingJSON = canonicalJSON
        trailingJSON.append(contentsOf: " {}".utf8)
        #expect(throws: PetrelPLCError.malformed("PLC JSON is malformed")) {
            try PLCOperationCodec.decodeSignedJSON(trailingJSON)
        }

        var object = try #require(JSONSerialization.jsonObject(with: canonicalJSON) as? [String: Any])
        for invalidSig in ["", String(repeating: "+", count: 86), String(repeating: "/", count: 86)] {
            object["sig"] = invalidSig
            let invalidJSON = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            #expect(throws: PetrelPLCError.malformed("PLC operation signature encoding is invalid")) {
                try PLCOperationCodec.decodeSignedJSON(invalidJSON)
            }
        }
    }

    @Test("reconstructGenesis round-trips canonical signatures and rejects non-canonical encoding")
    func reconstructGenesisCanonicalSignatures() throws {
        let signed = try makeSignedGenesis()
        let did = try PLCOperationCodec.genesisDID(for: signed)
        let signingDIDKey = P256DIDKey(publicKey: signingKey.publicKey).value
        let rotationDIDKey = P256DIDKey(publicKey: rotationKey.publicKey).value

        let reconstructed = try PLCOperationCodec.reconstructGenesis(
            signingDIDKey: signingDIDKey,
            rotationDIDKey: rotationDIDKey,
            canonicalHandle: "alice.example.com",
            pdsOrigin: "https://pds.example.com",
            signature: signed.signature
        )
        #expect(reconstructed == signed)
        try PLCOperationCodec.verifyGenesis(reconstructed, expectedDID: did)

        #expect(throws: PetrelPLCError.malformed("PLC operation signature encoding is invalid")) {
            try PLCOperationCodec.reconstructGenesis(
                signingDIDKey: signingDIDKey,
                rotationDIDKey: rotationDIDKey,
                canonicalHandle: "alice.example.com",
                pdsOrigin: "https://pds.example.com",
                signature: signed.signature + "="
            )
        }
    }

    @Test("audit log and export decoders enforce strict JSON over signed identity payloads")
    func auditLogAndExportStrictJSONHandling() throws {
        let signed = try makeSignedGenesis()
        let did = try PLCOperationCodec.genesisDID(for: signed)
        let cid = try signed.cid.string
        let canonicalText = try #require(String(bytes: try signed.canonicalJSON, encoding: .utf8))
        let escapedDuplicateSig = canonicalText.replacingOccurrences(
            of: #""sig":""#,
            with: #""si\u0067":"placeholder","sig":""#
        )
        let createdAt = "2026-01-01T00:00:00.000Z"

        let duplicateAuditJSON = """
        [{"did":"\(did)","operation":\(escapedDuplicateSig),"cid":"\(cid)","nullified":false,"createdAt":"\(createdAt)"}]
        """
        #expect(throws: PetrelPLCError.malformed("PLC JSON contains a duplicate map key")) {
            try PLCAuditLogVerifier.decode(Data(duplicateAuditJSON.utf8), did: did)
        }

        let validExportLine = """
        {"did":"\(did)","operation":\(canonicalText),"cid":"\(cid)","nullified":false,"createdAt":"\(createdAt)"}
        """
        let decodedExport = try PLCExportEntry(jsonLine: Data(validExportLine.utf8))
        #expect(decodedExport.operation == signed)
        try PLCOperationCodec.verifyGenesis(decodedExport.operation, expectedDID: did)

        let duplicateExportLine = """
        {"did":"\(did)","operation":\(escapedDuplicateSig),"cid":"\(cid)","nullified":false,"createdAt":"\(createdAt)"}
        """
        #expect(throws: PetrelPLCError.malformed("PLC JSON contains a duplicate map key")) {
            try PLCExportEntry(jsonLine: Data(duplicateExportLine.utf8))
        }
    }
}
