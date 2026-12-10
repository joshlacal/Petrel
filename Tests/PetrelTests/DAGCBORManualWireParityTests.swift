import Foundation
@testable import Petrel
import SIMDSerialization
import Testing

@Suite("Manual DAG-CBOR wire compatibility")
struct DAGCBORManualWireParityTests {
    @Test("Both binary backends produce identical DID document bytes and CIDs")
    func didDocumentOptionalCollections() throws {
        let service = Service(id: "#pds", type: "AtprotoPersonalDataServer", serviceEndpoint: "https://pds.example.com")
        let method = VerificationMethod(id: "#key", type: "Multikey", controller: "did:plc:test", publicKeyMultibase: "z123")

        for mask in 0 ..< 8 {
            let document = DIDDocument(
                context: mask == 0 ? [] : ["https://www.w3.org/ns/did/v1"],
                id: "did:plc:test",
                alsoKnownAs: mask & 1 == 0 ? [] : ["at://alice.example.com"],
                verificationMethod: mask & 2 == 0 ? [] : [method],
                service: mask & 4 == 0 ? [] : [service]
            )
            let legacy = try _PetrelSerializationBackendControl.withFoundationFallback {
                try document.encodedDAGCBOR()
            }
            let encoded = try document.encodedDAGCBOR()
            #expect(encoded == legacy)
            #expect(CID.fromDAGCBOR(encoded) == CID.fromDAGCBOR(legacy))
            #expect(try DIDDocument.decodedFromDAGCBOR(legacy) == document)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("Dynamic CBOR values round-trip links and byte strings at the same nesting level")
    func dynamicLinksAndBytes() throws {
        let link = ATProtoLink(cid: CID.fromDAGCBOR(Data("nested link".utf8)))
        let bytes = Data([0, 1, 255])
        let encoded = try DAGCBOR.encodeValue([link, bytes] as [Any])
        let decoded = try PetrelDAGCBOR.decodeNewCodable(JSONValue.self, from: encoded)
        let array = try #require(decoded.value as? [Any])
        #expect(array.count == 2)
        #expect(array.first as? ATProtoLink == link)
        #expect(array.last as? Data == bytes)
        #expect(try PetrelDAGCBOR.encodeNewCodable(decoded) == encoded)
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("Lazy binary capture checks canonical bytes even inside a generic RFC 8949 decoder")
    func lazyNestedCaptureChecksWireProfile() throws {
        // An indefinite-length array is valid RFC 8949, but not canonical DAG-CBOR.
        let noncanonical = Data([0x81, 0x9F, 0x01, 0xFF])
        let canonical = Data([0x81, 0x81, 0x01])
        try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            #expect(throws: (any Error).self) {
                _ = try PetrelDAGCBOR.decodeNewCodable([ATProtocolUnknown].self, from: noncanonical, options: .rfc8949)
            }
            let values = try PetrelDAGCBOR.decodeNewCodable([ATProtocolUnknown].self, from: canonical, options: .rfc8949)
            #expect(try PetrelDAGCBOR.encodeNewCodable(values) == canonical)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("Lazy capture defers a large integer's range check until repository encoding")
    func lazyIntegerUsesDestinationPolicy() throws {
        let unsigned = Data([0x1B] + Array(repeating: UInt8.max, count: 8))
        let value = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try ATProtocolUnknown.decodedFromDAGCBOR(unsigned)
        }
        #expect(try PetrelDAGCBOR.encodeNewCodable(value, options: .dagCBOR) == unsigned)
        #expect(throws: (any Error).self) { _ = try value.encodedDAGCBOR() }
    }
}
