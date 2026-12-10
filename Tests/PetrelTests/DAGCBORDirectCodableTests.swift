import Foundation
@testable import Petrel
@testable import PetrelCore
import SIMDSerialization
import Testing

@Suite("Direct DAG-CBOR SIMDSerialization wiring")
struct DAGCBORDirectCodableTests {
    private static func makeBlessedCID(seed: String) -> CID {
        CID.fromDAGCBOR(Data(seed.utf8))
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("ATProtoLink encodes as Tag 42 while bare CID encodes as text string")
    func linkVsCIDRepresentation() throws {
        let cid = Self.makeBlessedCID(seed: "link-vs-cid")
        let link = ATProtoLink(cid: cid)

        let linkCBOR = try PetrelDAGCBOR.encodeNewCodable(link)
        #expect(linkCBOR == (try link.encodedDAGCBOR()))
        // Tag 42 = 0xd8 0x2a, byte string header 0x58 0x25 (37 bytes), 0x00 multibase prefix
        #expect(linkCBOR.prefix(5) == Data([0xD8, 0x2A, 0x58, 0x25, 0x00]))
        let decodedLink = try PetrelDAGCBOR.decodeNewCodable(ATProtoLink.self, from: linkCBOR)
        #expect(decodedLink == link)

        let cidCBOR = try PetrelDAGCBOR.encodeNewCodable(cid)
        #expect(cidCBOR == (try DAGCBOR.encodeValue(cid)))
        #expect(cidCBOR.first == 0x78) // major-3 text string of length >= 24 (59 bytes)
        let decodedCID = try PetrelDAGCBOR.decodeNewCodable(CID.self, from: cidCBOR)
        #expect(decodedCID == cid)
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("Blob and Bytes DAG-CBOR encoding matches canonical toCBORValue bytes")
    func blobAndBytesCanonicalWireParity() throws {
        let cid = Self.makeBlessedCID(seed: "blob-parity")
        let blob = Blob(
            type: "blob",
            ref: ATProtoLink(cid: cid),
            mimeType: "image/png",
            size: 12345
        )
        let directBlob = try PetrelDAGCBOR.encodeNewCodable(blob)
        let legacyBlob = try DAGCBOR.encodeValue(blob.toCBORValue())
        #expect(directBlob == legacyBlob)
        #expect(try PetrelDAGCBOR.decodeNewCodable(Blob.self, from: directBlob) == blob)

        let legacyRefBlob = Blob(
            type: "blob",
            ref: nil,
            mimeType: "image/jpeg",
            size: -1,
            cid: cid.string
        )
        let directLegacyBlob = try PetrelDAGCBOR.encodeNewCodable(legacyRefBlob)
        let legacyEncodedLegacyBlob = try DAGCBOR.encodeValue(legacyRefBlob.toCBORValue())
        #expect(directLegacyBlob == legacyEncodedLegacyBlob)
        #expect(try PetrelDAGCBOR.decodeNewCodable(Blob.self, from: directLegacyBlob) == legacyRefBlob)

        let bytesVal = Bytes(data: Data([0x01, 0x02, 0xFF, 0x00]))
        let directBytes = try PetrelDAGCBOR.encodeNewCodable(bytesVal)
        #expect(directBytes == Data([0x44, 0x01, 0x02, 0xFF, 0x00]))
        #expect(try PetrelDAGCBOR.decodeNewCodable(Bytes.self, from: directBytes) == bytesVal)
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("All validated ATProto syntax leaf types round-trip through PetrelDAGCBOR")
    func validatedLeafTypesRoundTrip() throws {
        let did = try DID(didString: "did:plc:ewvi7nxzyoun6zhxrhs64oiz")
        let handle = try Handle(handleString: "bsky.app")
        let identifier = try ATIdentifier(string: "did:plc:ewvi7nxzyoun6zhxrhs64oiz")
        let nsid = try NSID(nsidString: "app.bsky.feed.post")
        let rkey = try RecordKey(keyString: "self")
        let tid = try TID(tidString: "3jzfcijpj2z2a")
        let atURI = try ATProtocolURI(uriString: "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/self")
        let spaceRef = try SpaceRef(uriString: "at:space/did:plc:asdf123/com.example.group/default")
        let uri = URI(uriString: "https://catbird.blue")
        let cidStr = try CIDString(cidString: Self.makeBlessedCID(seed: "cid-string").string)
        let date = ATProtocolDate(date: Date(timeIntervalSince1970: 1_700_000_000.123))
        let lang = LanguageCodeContainer(languageCode: "en-US")

        #expect(try PetrelDAGCBOR.decodeNewCodable(DID.self, from: PetrelDAGCBOR.encodeNewCodable(did)) == did)
        #expect(try PetrelDAGCBOR.decodeNewCodable(Handle.self, from: PetrelDAGCBOR.encodeNewCodable(handle)) == handle)
        #expect(try PetrelDAGCBOR.decodeNewCodable(ATIdentifier.self, from: PetrelDAGCBOR.encodeNewCodable(identifier)) == identifier)
        #expect(try PetrelDAGCBOR.decodeNewCodable(NSID.self, from: PetrelDAGCBOR.encodeNewCodable(nsid)) == nsid)
        #expect(try PetrelDAGCBOR.decodeNewCodable(RecordKey.self, from: PetrelDAGCBOR.encodeNewCodable(rkey)) == rkey)
        #expect(try PetrelDAGCBOR.decodeNewCodable(TID.self, from: PetrelDAGCBOR.encodeNewCodable(tid)) == tid)
        #expect(try PetrelDAGCBOR.decodeNewCodable(ATProtocolURI.self, from: PetrelDAGCBOR.encodeNewCodable(atURI)) == atURI)
        #expect(try PetrelDAGCBOR.decodeNewCodable(SpaceRef.self, from: PetrelDAGCBOR.encodeNewCodable(spaceRef)) == spaceRef)
        #expect(try PetrelDAGCBOR.decodeNewCodable(URI.self, from: PetrelDAGCBOR.encodeNewCodable(uri)) == uri)
        #expect(try PetrelDAGCBOR.decodeNewCodable(CIDString.self, from: PetrelDAGCBOR.encodeNewCodable(cidStr)) == cidStr)
        #expect(try PetrelDAGCBOR.decodeNewCodable(ATProtocolDate.self, from: PetrelDAGCBOR.encodeNewCodable(date)) == date)
        #expect(try PetrelDAGCBOR.decodeNewCodable(LanguageCodeContainer.self, from: PetrelDAGCBOR.encodeNewCodable(lang)) == lang)
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("ATProtocolUnknown lazy .rawDAGCBOR slice capture, Hashable/Equatable cross-parity, and _appendUncheckedRawCBOR")
    func unknownLazyRawDAGCBORParity() throws {
        let cid = Self.makeBlessedCID(seed: "lazy-unknown")
        let dataValue: ATProtoData = .object([
            "$type": .string("com.example.custom.record"),
            "title": .string("hello"),
            "link": .link(ATProtoLink(cid: cid)),
            "bytes": .bytes(Bytes(data: Data([0xAA, 0xBB]))),
            "count": .integer(42),
        ])
        let cborBytes = try dataValue.encodedDAGCBOR()
        let jsonBytes = try PetrelJSON.encode(dataValue)

        let lazyCBOR: ATProtocolUnknown = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try ATProtocolUnknown.decodedFromDAGCBOR(cborBytes)
        }
        guard case let .rawDAGCBOR(capturedBytes) = lazyCBOR._storage else {
            Issue.record("Expected .rawDAGCBOR storage in .lazy mode")
            return
        }
        #expect(capturedBytes == cborBytes)
        #expect(lazyCBOR.typeIdentifier == "com.example.custom.record")
        #expect(lazyCBOR.decodingFailure == nil)
        #expect(try lazyCBOR.encodedDAGCBOR() == cborBytes)

        let lazyJSON: ATProtocolUnknown = try ATProtoDecoding.withUnknownDecodingMode(.lazy) {
            try JSONCoders.decode(ATProtocolUnknown.self, from: jsonBytes)
        }
        let eagerData = ATProtocolUnknown(data: dataValue)
        #expect(lazyCBOR == eagerData)
        #expect(lazyCBOR == lazyJSON)
        #expect(lazyCBOR.hashValue == eagerData.hashValue)
        #expect(lazyCBOR.hashValue == lazyJSON.hashValue)
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private enum _SyntheticEventMessage: Codable, Sendable, _PetrelCBOREventStreamMessage {
        struct Ping: Codable, Sendable, Equatable, PetrelCBORCodable {
            let seq: Int64
            let tag: String

            static func decode<D: CBORDecoderProtocol & ~Escapable>(
                from decoder: inout D
            ) throws(CodingError.Decoding) -> Self {
                try decoder.decodeStruct { s throws(CodingError.Decoding) in
                    var seqVal: Int64?
                    var tagVal: String?
                    try s.decodeEachKeyAndValue { k, v throws(CodingError.Decoding) in
                        if k == "seq" { seqVal = try v.decode(Int64.self) }
                        else if k == "tag" { tagVal = try v.decode(String.self) }
                        else { _ = try v.decodeCBORPrimitive() }
                    }
                    guard let seqVal, let tagVal else {
                        throw CodingError.dataCorrupted(at: s.codingPath, debugDescription: "Missing ping fields")
                    }
                    return Self(seq: seqVal, tag: tagVal)
                }
            }

            func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
                try encoder.encodeDictionary(elementCount: 2) { d throws(CodingError.Encoding) in
                    try d.encode(key: "seq", value: seq)
                    try d.encode(key: "tag", value: tag)
                }
            }
        }

        case ping(Ping)

        static var knownMessageTypes: Set<String> {
            ["com.example.stream#ping"]
        }

        static func decodeEventStreamPayload(
            typeTag: UTF8Span,
            from decoder: inout CBORParserDecoder
        ) throws(CodingError.Decoding) -> _SyntheticEventMessage {
            let tag = String(copying: typeTag)
            guard tag == "com.example.stream#ping" else {
                throw CodingError.dataCorrupted(at: decoder.codingPath, debugDescription: "Unknown type \(tag)")
            }
            return .ping(try decoder.decode(Ping.self))
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("Direct binary _petrelDecodeEventStreamFrame handles messages, errors, unknown op, and unknown type")
    func directEventStreamFrameDecoding() throws {
        // Header: {"op": 1, "t": "#ping"}, Payload: {"seq": 99, "tag": "ok"}
        let header = try DAGCBOR.encodeValue(["op": 1, "t": "#ping"] as [String: Any])
        let payload = try DAGCBOR.encodeValue(["seq": 99, "tag": "ok"] as [String: Any])
        let frameData = header + payload

        let result = try ATProtoWebSocketFrameDecoder._petrelDecodeEventStreamFrame(
            frameData,
            as: _SyntheticEventMessage.self,
            defaultLexicon: "com.example.stream",
            includeSequence: true
        )
        guard case let .message(.ping(ping), messageType, sequence) = result else {
            Issue.record("Expected .message(.ping), got \(result)")
            return
        }
        #expect(messageType == "com.example.stream#ping")
        #expect(sequence == 99)
        #expect(ping == .init(seq: 99, tag: "ok"))

        let errHeader = try DAGCBOR.encodeValue(["op": -1] as [String: Any])
        let errPayload = try DAGCBOR.encodeValue(["error": "ConsumerTooSlow", "message": "lagging"] as [String: Any])
        let errRes = try ATProtoWebSocketFrameDecoder._petrelDecodeEventStreamFrame(
            errHeader + errPayload,
            as: _SyntheticEventMessage.self,
            defaultLexicon: "com.example.stream"
        )
        guard case let .error(streamError) = errRes else {
            Issue.record("Expected .error")
            return
        }
        #expect(streamError == .consumerTooSlow(message: "lagging"))

        let unknownOpHeader = try DAGCBOR.encodeValue(["op": 7, "t": "#ping"] as [String: Any])
        let unknownOpRes = try ATProtoWebSocketFrameDecoder._petrelDecodeEventStreamFrame(
            unknownOpHeader + payload,
            as: _SyntheticEventMessage.self,
            defaultLexicon: "com.example.stream"
        )
        guard case let .unknownOperation(op) = unknownOpRes else {
            Issue.record("Expected .unknownOperation")
            return
        }
        #expect(op == 7)

        let unknownTypeHeader = try DAGCBOR.encodeValue(["op": 1, "t": "#future"] as [String: Any])
        let unknownTypeRes = try ATProtoWebSocketFrameDecoder._petrelDecodeEventStreamFrame(
            unknownTypeHeader + payload,
            as: _SyntheticEventMessage.self,
            defaultLexicon: "com.example.stream",
            includeSequence: true
        )
        guard case let .unknownMessageType(resolved, seq) = unknownTypeRes else {
            Issue.record("Expected .unknownMessageType")
            return
        }
        #expect(resolved == "com.example.stream#future")
        #expect(seq == 99)
    }
}
