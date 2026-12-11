import Testing
@testable import PetrelGenModel

@Test func keepsKeyOrderAndNumberText() throws {
    let value = try JSONValue.parse(Array(#"{"b":1,"a":2.50,"c":{"z":true,"y":null}}"#.utf8))
    #expect(value.objectValue?.keys == ["b", "a", "c"])
    #expect(value["a"] == .number("2.50"))
    #expect(value["c"]?.objectValue?.keys == ["z", "y"])
}

@Test func rejectsDuplicateKeys() {
    #expect(throws: LexiconModelError.duplicateKey("a")) {
        _ = try JSONValue.parse(Array(#"{"a":1,"a":2}"#.utf8))
    }
}
