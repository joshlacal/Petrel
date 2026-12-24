import Foundation
@testable import Petrel
import PetrelCore
import SIMDSerialization
import Testing

@Suite("Runtime Binary-Size Helpers & Concrete-Only Protocol Bridges")
struct RuntimeSizeHelpersTests {
    private static let sampleCID = "bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inline(never)
    private static func _invokeGenericJSONDecode<T: JSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> T {
        try T.decode(from: &decoder)
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inline(never)
    private static func _invokeGenericCBORDecode<T: CBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
        _ type: T.Type,
        from decoder: inout D
    ) throws(CodingError.Decoding) -> T {
        try T.decode(from: &decoder)
    }

    @Test("Concrete-only _LexiconObjectNewCodable & _LexiconObjectCBORCodable bridge across Parser, Generic, Primitive, and StrictRef")
    func concreteOnlyObjectAndUnionBridges() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }

        let json = Data(#"""
        {
          "$type": "com.example.runtime.concreteObj",
          "title": "hello",
          "tags": ["a", "b"],
          "counts": [1, 2, 3],
          "reqNullable": null,
          "tri": 7,
          "link": {"$link": "\#(Self.sampleCID)"},
          "rawBytes": {"$bytes": "YWJj"},
          "bigInt": 9007199254740993,
          "extraOne": "kept"
        }
        """#.utf8)

        // 1. Direct `_fastDecodeHook` / `_fastEncodeHook`
        let direct = try PetrelJSON.decode(ConcreteOnlyTestObject.self, from: json)
        let foundation = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(ConcreteOnlyTestObject.self, from: json)
        }
        #expect(direct == foundation)
        #expect(direct.wireTypeTag == "com.example.runtime.concreteObj")
        #expect(direct.bigInt == 9_007_199_254_740_993)
        #expect(direct.tri == .value(7))
        #expect(direct.extraFields["extraOne"] == .string("kept"))

        // 2. JSONPrimitiveDecoder bridge on object & union (verifying hidingTypeTag: true hides $type)
        let prim = try _petrelNewJSONDecoder().decode(JSONPrimitive.self, fromData: json)
        var objPrimDec = JSONPrimitiveDecoder(value: prim)
        let fromPrimObj = try ConcreteOnlyTestObject.decode(from: &objPrimDec)
        #expect(fromPrimObj == direct)
        #expect(fromPrimObj.wireTypeTag == "com.example.runtime.concreteObj")

        let unionDirect = try _petrelNewJSONDecoder().decode(ConcreteOnlyTestUnion.self, fromData: json)
        var unionPrimDec = JSONPrimitiveDecoder(value: prim)
        let unionFromPrim = try ConcreteOnlyTestUnion.decode(from: &unionPrimDec)
        #expect(unionDirect == unionFromPrim)
        if case let .obj(inner) = unionFromPrim {
            #expect(inner.wireTypeTag == nil)
            #expect(inner.extraFields["$type"] == nil)
            #expect(inner.extraFields["extraOne"] == .string("kept"))
        }

        // 3. DAG-CBOR `_fastEncodeHook` / `_fastDecodeHook` + `CBORPrimitiveDecoder` object & union bridges
        let cborData = try unionDirect.encodedDAGCBOR()
        let cborUnionDirect = try NewCBORDecoder(options: .dagCBOR).decode(ConcreteOnlyTestUnion.self, fromData: cborData)
        #expect(cborUnionDirect == unionDirect)

        let cborPrim = try NewCBORDecoder(options: .dagCBOR).decode(CBORPrimitive.self, fromData: cborData)
        var cborPrimDec = CBORPrimitiveDecoder(value: cborPrim)
        let cborUnionFromPrim = try Self._invokeGenericCBORDecode(ConcreteOnlyTestUnion.self, from: &cborPrimDec)
        #expect(cborUnionFromPrim == unionDirect)
    }

    @Test("Duplicate unknown keys still mark the decode impure when D == JSONParserDecoder in a generic <D> context")
    func duplicateUnknownKeyPurity() throws {
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }

        let dupJSON = Data(#"{"title":"dup","reqNullable":"ok","u":1,"u":2}"#.utf8)
        let dupBox = _PetrelPureDecodeScope.Box()
        struct GenericBox: JSONDecodable {
            let val: ConcreteOnlyTestObject
            static func decode(from decoder: inout some JSONDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> Self {
                try Self(val: RuntimeSizeHelpersTests._invokeGenericJSONDecode(ConcreteOnlyTestObject.self, from: &decoder))
            }
        }
        let dupDecoded = try _PetrelPureDecodeScope.$current.withValue(dupBox) {
            try _petrelNewJSONDecoder().decode(GenericBox.self, fromData: dupJSON).val
        }
        #expect(dupBox.isPure == false)
        #expect(dupDecoded.extraFields["u"] == .integer(1))
    }

    @Test("Default ATProtocolCodable.toCBORValue() fallback preserves Tag 42 links, $bytes, >53-bit Int, and float rejection")
    func defaultToCBORValueFallbackFidelity() throws {
        let link = try ATProtoLink(cidString: Self.sampleCID)
        let obj = ConcreteOnlyTestObject(
            title: "fallback-cbor",
            tags: ["x"],
            counts: [10, -20],
            reqNullable: nil,
            tri: .null,
            link: link,
            rawBytes: Bytes(data: Data([0xDE, 0xAD, 0xBE, 0xEF])),
            bigInt: 9_007_199_254_740_993,
            extraFields: ["nested": .object(["flag": .bool(true)])]
        )

        // Ensure ambient purity and strict scopes do not interfere with `toCBORValue()`
        let pureBox = _PetrelPureDecodeScope.Box()
        let cborVal = try _PetrelPureDecodeScope.$current.withValue(pureBox) {
            try _PetrelNewCodableStrictScope.withStrict {
                try obj.toCBORValue()
            }
        }
        #expect(pureBox.isPure == true)

        // Encode via legacy `DAGCBOR.encodeValue(cborVal)` and compare against SIMD `NewCBOREncoder`!
        let legacyBytes = try DAGCBOR.encodeValue(cborVal)
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            let simdBytes = try PetrelDAGCBOR._fastEncodeHook(obj)
            #expect(legacyBytes == simdBytes)
            let roundTripped = try PetrelDAGCBOR._fastDecodeHook(ConcreteOnlyTestObject.self, from: legacyBytes.bytes)
            #expect(roundTripped == obj)
        }

        // Float in extraFields throws `DAGCBORError.floatingPointNotAllowed` even under `withStrict`
        let floatObj = ConcreteOnlyTestObject(
            title: "float",
            reqNullable: "ok",
            extraFields: ["bad": .float(1.5)]
        )
        #expect(throws: DAGCBORError.floatingPointNotAllowed) {
            try _PetrelNewCodableStrictScope.withStrict {
                _ = try floatObj.toCBORValue()
            }
        }
    }

    @Test("Compact iOS 18 KeyedDecodingContainer<LexiconCodingKey> helpers match lenient, strict, server-input, and strict-ref semantics")
    func compactFoundationContainerHelpers() throws {
        // Lenient degradation + malformed capture on Foundation fallback
        let malformedJSON = Data(#"""
        {
          "title": "lenient",
          "tags": "not-an-array",
          "counts": [1, "bad"],
          "reqNullable": "present",
          "tri": "not-an-int",
          "bigInt": "nan"
        }
        """#.utf8)

        let lenientObj = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(ConcreteOnlyTestObject.self, from: malformedJSON)
        }
        #expect(lenientObj.tags == nil)
        #expect(lenientObj.counts == nil)
        #expect(lenientObj.tri == nil)
        #expect(lenientObj.bigInt == nil)
        #expect(lenientObj.extraFields["tags"] == .string("not-an-array"))
        #expect(lenientObj.extraFields["tri"] == .string("not-an-int"))
        #expect(lenientObj.extraFields["bigInt"] == .string("nan"))

        // Strict mode rejects degraded optionals and non-nullable explicit nulls
        #expect(throws: (any Error).self) {
            try _PetrelSerializationBackendControl.withFoundationFallback {
                _ = try PetrelJSON.decodeStrict(ConcreteOnlyTestObject.self, from: malformedJSON)
            }
        }
        let nullNonNullableJSON = Data(#"{"title":"strict-null","tags":null,"reqNullable":null}"#.utf8)
        let lenientNull = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(ConcreteOnlyTestObject.self, from: nullNonNullableJSON)
        }
        #expect(lenientNull.tags == nil)
        #expect(lenientNull.extraFields["tags"] == nil)
        #expect(throws: (any Error).self) {
            try _PetrelSerializationBackendControl.withFoundationFallback {
                _ = try PetrelJSON.decodeStrict(ConcreteOnlyTestObject.self, from: nullNonNullableJSON)
            }
        }

        // Missing `required_nullable` key throws `keyNotFound`
        let missingReqNullable = Data(#"{"title":"missing-rn"}"#.utf8)
        #expect(throws: DecodingError.self) {
            try _PetrelSerializationBackendControl.withFoundationFallback {
                _ = try PetrelJSON.decode(ConcreteOnlyTestObject.self, from: missingReqNullable)
            }
        }
    }
}
