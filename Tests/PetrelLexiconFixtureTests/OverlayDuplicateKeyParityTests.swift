import Foundation
@testable import Petrel
import PetrelLexiconFixture
import PetrelOzone
import Testing

/// Verifies OS-version parity (iOS 26+ `NewCodable` vs iOS 18–25 Foundation `JSONDecoder`)
/// for duplicate JSON object keys on generated overlay structs in `PetrelOzone` and
/// `PetrelLexiconFixture` (including tri-state `ATProtoNullable` and wide 26-field records).
@Suite("Overlay (PetrelOzone & PetrelLexiconFixture) Duplicate Key Parity Tests")
struct OverlayDuplicateKeyParityTests {
    private static let ts1 = "2026-07-15T12:00:00.000Z"
    private static let ts2 = "2026-08-15T12:00:00.000Z"
    private static let cid1 = "bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"
    private static let cid2 = "bafkreiclp443lavogvhj3d2ob2cxbfuscni2k5jk7bebjzg7khl3esabwq"

    private func assertEqualParity<T: Decodable & Equatable>(
        _ type: T.Type,
        json: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> T {
        let data = Data(json.utf8)
        let nc = try PetrelJSON.decode(type, from: data)
        let foundation = try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(type, from: data)
        }
        #expect(nc == foundation, sourceLocation: sourceLocation)
        return nc
    }

    private func assertBothThrow<T: Decodable>(
        _ type: T.Type,
        json: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let data = Data(json.utf8)
        #expect(throws: (any Error).self, "NewCodable should reject input", sourceLocation: sourceLocation) {
            _ = try PetrelJSON.decode(type, from: data)
        }
        #expect(throws: (any Error).self, "Foundation should reject input", sourceLocation: sourceLocation) {
            _ = try _PetrelSerializationBackendControl.withFoundationFallback {
                try PetrelJSON.decode(type, from: data)
            }
        }
    }

    // MARK: - PetrelOzone

    @Test("PetrelOzone ToolsOzoneSetDefs.Set: duplicate required, null-first optional, extraFields, and malformed duplicates")
    func ozoneSetDuplicateKeys() throws {
        let json = """
        {
          "name": "first-set",
          "name": "second-set",
          "description": null,
          "description": "second description",
          "extraFlag": true,
          "extraFlag": false
        }
        """
        let decoded = try assertEqualParity(ToolsOzoneSetDefs.Set.self, json: json)
        #expect(decoded.name == "first-set")
        #expect(decoded.description == nil)
        #expect(decoded.extraFields["extraFlag"] == .bool(true))

        let nonNullFirst = """
        {
          "name": "first-set",
          "description": "first description",
          "description": null
        }
        """
        let decodedNonNull = try assertEqualParity(ToolsOzoneSetDefs.Set.self, json: nonNullFirst)
        #expect(decodedNonNull.description == "first description")

        assertBothThrow(
            ToolsOzoneSetDefs.Set.self,
            json: #"{"name":"first-set","name":invalid}"#
        )
    }

    @Test("PetrelOzone ToolsOzoneSetDefs.SetView: duplicate fields and dates resolve first-occurrence-wins")
    func ozoneSetViewDuplicateKeys() throws {
        let json = """
        {
          "name": "blocked-domains",
          "name": "other-domains",
          "description": "first desc",
          "description": "second desc",
          "setSize": 10,
          "setSize": 999,
          "createdAt": "\(Self.ts1)",
          "createdAt": "\(Self.ts2)",
          "updatedAt": "\(Self.ts1)",
          "updatedAt": "\(Self.ts2)"
        }
        """
        let view = try assertEqualParity(ToolsOzoneSetDefs.SetView.self, json: json)
        #expect(view.name == "blocked-domains")
        #expect(view.description == "first desc")
        #expect(view.setSize == 10)
        #expect(view.createdAt.iso8601String == Self.ts1)
        #expect(view.updatedAt.iso8601String == Self.ts1)
    }

    // MARK: - PetrelLexiconFixture

    @Test("PetrelLexiconFixture ExampleLexiconRecord: 26-field struct with tri-state ATProtoNullable resolves first-wins")
    func fixtureRecordDuplicateKeys() throws {
        // Explicit `null` first on tri-state `nullableString` must remain `.null` (not overwritten by `"second"`).
        let nullFirst = """
        {
          "integer": 7,
          "integer": 99,
          "boolean": true,
          "boolean": false,
          "string": null,
          "string": "second-string",
          "nullableString": null,
          "nullableString": "second-nullable",
          "array": [1, 2],
          "array": [3, 4],
          "undeclared": "extra-first",
          "undeclared": "extra-second"
        }
        """
        let recordNull = try assertEqualParity(ExampleLexiconRecord.self, json: nullFirst)
        #expect(recordNull.integer == 7)
        #expect(recordNull.boolean == true)
        #expect(recordNull.string == nil)
        #expect(recordNull.nullableString == .null)
        #expect(recordNull.array == [1, 2])
        #expect(recordNull.extraFields["undeclared"] == .string("extra-first"))

        // Non-null first on tri-state `nullableString` must remain `.value("first")` (not overwritten by `null`).
        let valueFirst = """
        {
          "integer": 7,
          "nullableString": "first-nullable",
          "nullableString": null
        }
        """
        let recordVal = try assertEqualParity(ExampleLexiconRecord.self, json: valueFirst)
        #expect(recordVal.nullableString == .value("first-nullable"))

        assertBothThrow(
            ExampleLexiconRecord.self,
            json: #"{"integer":7,"integer":[1,2}"#
        )
    }

    @Test("PetrelLexiconFixture ComExampleWidgetDefs.Gadget: nested inline object, tri-state date, and duplicate $type")
    func fixtureGadgetDuplicateKeys() throws {
        let json = """
        {
          "$type": "com.example.widget.defs#gadget",
          "$type": "com.example.other",
          "id": "3k2yihcrp6f2c",
          "id": "3k2yihcrp6f2d",
          "meta": {
            "label": "first-label",
            "label": "second-label"
          },
          "meta": {
            "label": "shadowed-meta"
          },
          "head": {"$link": "\(Self.cid1)"},
          "head": {"$link": "\(Self.cid2)"},
          "retiredAt": null,
          "retiredAt": "\(Self.ts2)"
        }
        """
        let gadget = try assertEqualParity(ComExampleWidgetDefs.Gadget.self, json: json)
        #expect(gadget.id.description == "3k2yihcrp6f2c")
        #expect(gadget.meta.label == "first-label")
        #expect(gadget.head.cid.string == Self.cid1)
        #expect(gadget.retiredAt == .null)
    }
}
