import Foundation
import Petrel
import PetrelCore
import Testing

@Suite("Dynamic value key decoding")
struct ATProtocolValueContainerKeyDecodingTests {
    private func decodeData(_ json: String, using decoder: JSONDecoder = JSONDecoder()) throws -> ATProtoData {
        try decoder.decode(ATProtoData.self, from: Data(json.utf8))
    }

    private func decodeUnknown(_ json: String, using decoder: JSONDecoder = JSONDecoder()) throws -> ATProtocolUnknown {
        try decoder.decode(ATProtocolUnknown.self, from: Data(json.utf8))
    }

    @Test("Snake-case strategy applies recursively to dynamic object keys")
    func snakeCaseKeys() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let result = try decodeData(
            #"{"outer_value":{"display_name":"name","null_value":null},"array_values":[{"inner_count":7},null],"empty_object":{}}"#,
            using: decoder
        )
        #expect(result == .object([
            "outerValue": .object(["displayName": .string("name"), "nullValue": .null]),
            "arrayValues": .array([.object(["innerCount": .integer(7)]), .null]),
            "emptyObject": .object([:]),
        ]))
    }

    @Test("Custom key mapping feeds both raw traversal and type discovery")
    func customMappedKeys() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .custom { path in
            let wireKey = path.last?.stringValue ?? ""
            let mapped: String
            if wireKey == "wire_type" {
                mapped = "$type"
            } else if wireKey.hasPrefix("wire_") {
                mapped = String(wireKey.dropFirst(5))
            } else {
                mapped = wireKey
            }
            return DynamicValueTestCodingKey(stringValue: mapped)
        }
        let raw: ATProtoData = .object([
            "$type": .string("example.tests.future"),
            "payload": .array([.object(["name": .string("kept"), "nil": .null])]),
        ])
        let result = try decodeUnknown(
            #"{"wire_type":"example.tests.future","wire_payload":[{"wire_name":"kept","wire_nil":null}]}"#,
            using: decoder
        )
        #expect(!result.isTyped)
        #expect(result.typeIdentifier == "example.tests.future")
        #expect(result.rawData == raw)
    }

    @Test("Special objects require exactly one key including null-valued siblings")
    func exactSpecialObjectsAndLookalikes() throws {
        let cid = CID.fromDAGCBOR(Data("cached-key-test".utf8))
        #expect(try decodeData(#"{"$link":"\#(cid.string)"}"#) == .link(ATProtoLink(cid: cid)))
        #expect(try decodeData(#"{"$bytes":"AAH/"}"#) == .bytes(Bytes(data: Data([0, 1, 255]))))
        #expect(try decodeData(#"{"$bytes":"not-base64!","extra":null}"#) == .object([
            "$bytes": .string("not-base64!"), "extra": .null,
        ]))
        #expect(try decodeData(#"{"$link":"not-a-cid","extra":true}"#) == .object([
            "$link": .string("not-a-cid"), "extra": .bool(true),
        ]))
        #expect(try decodeData(#"{"ordinary":null}"#) == .object(["ordinary": .null]))
        for json in [#"{"$bytes":"not-base64!"}"#, #"{"$link":"not-a-cid"}"#] {
            #expect(throws: (any Error).self) { try decodeData(json) }
        }
    }

    @Test("Heterogeneous arrays retain null positions and signed integer boundaries")
    func mixedArrayAndNumericBounds() throws {
        let json = #"[null,true,false,"text",-9223372036854775808,9223372036854775807,[],{},[null,{"present":null}]]"#
        let expected: ATProtoData = .array([
            .null, .bool(true), .bool(false), .string("text"),
            .integer(Int.min), .integer(Int.max), .array([]), .object([:]),
            .array([.null, .object(["present": .null])]),
        ])
        #expect(try decodeData(json) == expected)
        #expect(try decodeData(#"{"values":\#(json),"present":null}"#) == .object([
            "values": expected, "present": .null,
        ]))
        for number in ["9223372036854775808", "-9223372036854775809", "18446744073709551615"] {
            for document in [number, "[null,\(number)]", "{\"value\":\(number)}"] {
                #expect(throws: (any Error).self) { try decodeData(document) }
            }
        }
        // A fractional number is kept as `.float` by lenient decoding (a peer may write
        // one in an untyped position) and refused by strict decoding.
        #expect(try decodeData("1.5") == .float(1.5))
        #expect(try decodeData("[null,1.5]") == .array([.null, .float(1.5)]))
        #expect(try decodeData(#"{"value":1.5}"#) == .object(["value": .float(1.5)]))
        for document in ["1.5", "[null,1.5]", #"{"value":1.5}"#] {
            #expect(throws: (any Error).self) {
                try decodeData(document, using: ATProtoDecoding.strictJSONDecoder())
            }
        }
    }

    @Test("In-memory child decoding preserves pure ATProtoData and hydrates ATProtocolUnknown")
    func inMemorySemanticCases() throws {
        let postData: ATProtoData = .object([
            "$type": .string("app.bsky.feed.post"),
            "text": .string("kept"),
            "createdAt": .string("2026-07-15T12:00:00.000Z"),
        ])
        let futureData: ATProtoData = .object([
            "$type": .string("example.tests.future"),
            "present": .null,
            "nested": .array([.integer(Int.max), .bool(false)]),
        ])
        let bytes: ATProtoData = .bytes(Bytes(data: Data([0, 127, 255])))
        let link: ATProtoData = .link(ATProtoLink(cid: CID.fromDAGCBOR(Data("in-memory".utf8))))
        let values: [ATProtoData] = [postData, futureData, .null, bytes, link]
        let original: ATProtoData = .object([
            "known": postData, "unknown": futureData, "values": .array(values),
        ])

        let decodedData = try ATProtoData(from: ATProtoDataDecoder(value: original))
        #expect(decodedData == original)
        #expect(try ATProtoData(from: ATProtoDataDecoder(value: .array(values))) == .array(values))

        let hydratedKnown = try ATProtocolUnknown(from: ATProtoDataDecoder(value: postData))
        #expect(hydratedKnown.decoded(AppBskyFeedPost.self)?.text == "kept")

        let hydratedFuture = try ATProtocolUnknown(from: ATProtoDataDecoder(value: futureData))
        #expect(!hydratedFuture.isTyped)
        #expect(hydratedFuture.typeIdentifier == "example.tests.future")
        #expect(hydratedFuture.rawData?["present"] == .null)
        #expect(hydratedFuture.rawData?["absent"] == nil)
    }
}

private struct DynamicValueTestCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? {
        nil
    }

    init(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        return nil
    }
}
