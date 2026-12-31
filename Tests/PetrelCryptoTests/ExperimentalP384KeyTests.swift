#if ExperimentalPQC
import Crypto
import Foundation
import Testing
@testable import PetrelCrypto

@Suite("Experimental P-384 (0x1201) readiness")
struct ExperimentalP384KeyTests {
    @Test func didKeyAndES384VerifyRoundTrip() throws {
        let sk = P384.Signing.PrivateKey()
        let pk = ExperimentalP384PublicKey(sk.publicKey)
        let bytes = pk.multikeyBytes()
        #expect(bytes.count == 51)
        #expect(bytes[0] == 0x81 && bytes[1] == 0x24)

        let did = pk.toDIDKey()
        #expect(did.hasPrefix("did:key:z"))
        let decoded = try ExperimentalP384PublicKey.fromDIDKey(did)
        #expect(decoded == pk)

        let msg = Data("p384-swift-test".utf8)
        let sig = try sk.signature(for: msg).rawRepresentation
        #expect(sig.count == 96)
        #expect(decoded.isValidSignature(sig, for: msg))
        #expect(!decoded.isValidSignature(sig, for: Data("wrong".utf8)))
    }

    @Test func rejectsUnsupportedMulticodecPrefix() {
        var bad = Data([0x80, 0x24])
        bad.append(Data(repeating: 0x02, count: 49))
        #expect(throws: ExperimentalP384KeyError.unsupportedMulticodecPrefix) {
            _ = try ExperimentalP384PublicKey.fromMultikeyBytes(bad)
        }
    }
}
#endif
