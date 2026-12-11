@testable import PetrelGenModel
@testable import PetrelGenSwift
import Testing

/// Expected values are what the Python generator returns for the same inputs.
struct LexiconFileGeneratorTests {
    @Test func splitsOnlyValidNSIDs() {
        let split = LexiconFileGenerator.splitValidNSID("com.atproto.repo.strongRef")
        #expect(split?.authority == "com.atproto.repo")
        #expect(split?.name == "strongRef")
        for invalid in ["app.bsky", "1a.b.c", "a.b-.c", "a.b.c-d"] {
            #expect(LexiconFileGenerator.splitValidNSID(invalid) == nil)
        }
    }

    @Test func closedEnumCaseIdentifiers() {
        #expect(LexiconFileGenerator.caseIdentifier("app-password") == "value_app_u2d_password")
        #expect(LexiconFileGenerator.caseIdentifier("a b") == "value_a_u20_b")
        #expect(LexiconFileGenerator.caseIdentifier("é") == "value__ue9_")
    }

    @Test func postProcessMovesGluedDeclarationsToTheirOwnLine() {
        let input = "\n\n  x}public struct A {}\n// y}public struct B\nfoo  public indirect enum C\n/public enum D"
        #expect(LexiconFileGenerator.postProcess(input) == "x}\npublic struct A {}\n// y}public struct B\nfoo\npublic indirect enum C\n/public enum D")
    }

    @Test func jsonDumpsMatchesPythonEscaping() {
        #expect(Python.jsonDumps("\u{E9}\u{1F600}\u{7F}") == #""\u00e9\ud83d\ude00\u007f""#)
        #expect(Python.jsonDumps("é", ensureASCII: false) == "\"é\"")
    }
}
