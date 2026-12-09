// Intentionally imports ONLY `Petrel` and `Testing` — NO `Foundation`, `NewCodable`, or `PetrelCore`.
// Verifies every attached macro expands to self-contained code that compiles in downstream files
// without requiring explicit `import Foundation`.

import Petrel
import Testing

@ATProtoObject(typeIdentifier: "com.example.noimport.defs#item")
public struct PetrelOnlyObject {
    public let name: String
    public let count: Int?
}

@ATProtoUnion
public enum PetrelOnlyOpenUnion {
    @UnionCase("com.example.noimport.defs#item")
    case item(PetrelOnlyObject)
}

@ATProtoUnion(closed: true)
public enum PetrelOnlyClosedUnion {
    @UnionCase("com.example.noimport.defs#item")
    case item(PetrelOnlyObject)
}

@ATProtoRecord("com.example.noimport.entry", key: .tid)
public struct PetrelOnlyRecord {
    public let title: String
    public let body: PetrelOnlyOpenUnion?
    @Indirect public var parent: PetrelOnlyObject?
}

@Parametrizable
public struct PetrelOnlyQueryParams {
    public let q: String
    @QueryName("max-results")
    public let maxResults: Int?
}

@PetrelWireCodable(keyStrategy: .snakeCase)
public struct PetrelOnlyWireCodable: Codable, Equatable, Sendable {
    public let accessToken: String
    public let expiresIn: Int?
}

@PetrelWireCodable(keyStrategy: .snakeCase, decodableOnly: true)
struct PetrelOnlyWireDecodable: Decodable, Equatable, Sendable {
    let errorCode: String
}

@PetrelFastJSON
public struct PetrelOnlyFastJSON: Codable, Equatable, Sendable {
    public let label: String
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension PetrelOnlyFastJSON: PetrelJSONCodable {
    public static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> PetrelOnlyFastJSON {
        try decoder.decodeStruct { sd throws(CodingError.Decoding) in
            var label: String?
            try sd.decodeEachKeyAndValue { key, val throws(CodingError.Decoding) -> Void in
                if key == "label" {
                    label = try val.decode(String.self)
                }
            }
            guard let label else { throw CodingError.keyNotFound("label", at: sd.codingPath) }
            return PetrelOnlyFastJSON(label: label)
        }
    }

    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        try encoder.encodeDictionary { d throws(CodingError.Encoding) in
            try d.encode(key: "label", value: label)
        }
    }
}

@PetrelFastJSON(decodableOnly: true)
struct PetrelOnlyFastJSONDecodable: Decodable, Equatable, Sendable {
    let ok: Bool
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension PetrelOnlyFastJSONDecodable: PetrelJSONDecodable {
    static func decode(
        from decoder: inout some JSONDecoderProtocol & ~Escapable
    ) throws(CodingError.Decoding) -> PetrelOnlyFastJSONDecodable {
        try decoder.decodeStruct { sd throws(CodingError.Decoding) in
            var ok: Bool?
            try sd.decodeEachKeyAndValue { key, val throws(CodingError.Decoding) -> Void in
                if key == "ok" {
                    ok = try val.decode(Bool.self)
                }
            }
            guard let ok else { throw CodingError.keyNotFound("ok", at: sd.codingPath) }
            return PetrelOnlyFastJSONDecodable(ok: ok)
        }
    }
}

@Suite("Petrel-Only Import (No Foundation) Compilation & Runtime Tests")
struct PetrelOnlyImportTests {
    @Test("All 6 attached macros compile and round-trip with only `import Petrel`")
    func allMacrosCompileAndRunWithoutFoundationImport() throws {
        let obj = PetrelOnlyObject(name: "alpha", count: 3)
        let record = PetrelOnlyRecord(title: "hello", body: .item(obj), parent: obj)
        let recordBytes = try PetrelJSON.encode(record)
        let decodedRecord = try PetrelJSON.decode(PetrelOnlyRecord.self, from: recordBytes)
        #expect(decodedRecord == record)
        #expect(decodedRecord.body?.item == obj)
        #expect(decodedRecord.parent == obj)

        let closedUnion = PetrelOnlyClosedUnion.item(obj)
        let closedBytes = try PetrelJSON.encode(closedUnion)
        #expect(try PetrelJSON.decode(PetrelOnlyClosedUnion.self, from: closedBytes) == closedUnion)

        let params = PetrelOnlyQueryParams(q: "swift", maxResults: 10)
        let items = params.asQueryItems()
        #expect(items.count == 2)
        #expect(items[0].name == "q")
        #expect(items[0].value == "swift")
        #expect(items[1].name == "max-results")
        #expect(items[1].value == "10")

        let wire = PetrelOnlyWireCodable(accessToken: "tok", expiresIn: 60)
        let wireBytes = try PetrelJSON.encode(wire)
        #expect(try PetrelJSON.decode(PetrelOnlyWireCodable.self, from: wireBytes) == wire)

        let decOnlyBytes = _PetrelMacroData(#"{"error_code":"bad"}"#.utf8)
        let decOnly = try PetrelJSON.decode(PetrelOnlyWireDecodable.self, from: decOnlyBytes)
        #expect(decOnly == PetrelOnlyWireDecodable(errorCode: "bad"))

        let fast = PetrelOnlyFastJSON(label: "fast")
        let fastBytes = try PetrelJSON.encode(fast)
        #expect(try PetrelJSON.decode(PetrelOnlyFastJSON.self, from: fastBytes) == fast)

        let fastDecBytes = _PetrelMacroData(#"{"ok":true}"#.utf8)
        let fastDec = try PetrelJSON.decode(PetrelOnlyFastJSONDecodable.self, from: fastDecBytes)
        #expect(fastDec == PetrelOnlyFastJSONDecodable(ok: true))
    }
}
