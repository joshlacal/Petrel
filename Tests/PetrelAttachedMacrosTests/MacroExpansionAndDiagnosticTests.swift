import PetrelMacrosPlugin
import SwiftSyntaxMacros
import SwiftSyntaxMacrosTestSupport
import XCTest

/// Every attached macro, shared by the expansion test classes in this target.
let allAttachedMacros: [String: any Macro.Type] = [
    "ATProtoRecord": ATProtoRecordMacro.self,
    "ATProtoObject": ATProtoObjectMacro.self,
    "LexiconKey": LexiconKeyMacro.self,
    "Indirect": IndirectMacro.self,
    "ATProtoUnion": ATProtoUnionMacro.self,
    "UnionCase": UnionCaseMacro.self,
    "Parametrizable": ParametrizableMacro.self,
    "QueryName": QueryNameMacro.self,
    "PetrelFastJSON": PetrelFastJSONMacro.self,
    "PetrelWireCodable": PetrelWireCodableMacro.self,
]

final class MacroExpansionAndDiagnosticTests: XCTestCase {
    // MARK: - @ATProtoRecord NSID Diagnostics

    func testATProtoRecordRejectsEmptyNSID() {
        assertMacroExpansion(
            """
            @ATProtoRecord("")
            public struct BadRecord {
                public let text: String
            }
            """,
            expandedSource: """
            public struct BadRecord {
                public let text: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid NSID \"\": is empty", line: 1, column: 16),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsTwoSegmentNSID() {
        assertMacroExpansion(
            """
            @ATProtoRecord("com.example")
            public struct BadRecord {
                public let text: String
            }
            """,
            expandedSource: """
            public struct BadRecord {
                public let text: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid NSID \"com.example\": needs at least three segments", line: 1, column: 16),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsHyphenInNameSegment() {
        assertMacroExpansion(
            """
            @ATProtoRecord("com.example.bad-name")
            public struct BadRecord {
                public let text: String
            }
            """,
            expandedSource: """
            public struct BadRecord {
                public let text: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid NSID \"com.example.bad-name\": name segment must contain only letters and digits", line: 1, column: 16),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsFragmentInRecordNSID() {
        assertMacroExpansion(
            """
            @ATProtoRecord("com.example.defs#card")
            public struct BadRecord {
                public let text: String
            }
            """,
            expandedSource: """
            public struct BadRecord {
                public let text: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid NSID \"com.example.defs#card\": contains a character outside A-Z a-z 0-9 . -", line: 1, column: 16),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsLeadingDigitInFirstSegment() {
        assertMacroExpansion(
            """
            @ATProtoRecord("1com.example.note")
            public struct BadRecord {
                public let text: String
            }
            """,
            expandedSource: """
            public struct BadRecord {
                public let text: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "Invalid NSID \"1com.example.note\": first segment must start with a letter", line: 1, column: 16),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsInterpolatedNSID() {
        assertMacroExpansion(
            #"""
            @ATProtoRecord("\(ns).example.note")
            public struct BadRecord {
                public let text: String
            }
            """#,
            expandedSource: """
            public struct BadRecord {
                public let text: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "@ATProtoRecord NSID must be a static string literal without interpolation",
                    line: 1,
                    column: 16
                ),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsClassTarget() {
        assertMacroExpansion(
            """
            @ATProtoRecord("com.example.note")
            public class NotAStruct {
                public let text: String
            }
            """,
            expandedSource: """
            public class NotAStruct {
                public let text: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(message: "@ATProtoRecord can only be applied to a struct", line: 1, column: 1),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsLetWithInitializer() {
        assertMacroExpansion(
            """
            @ATProtoRecord("com.example.note")
            public struct BadRecord {
                public let count: Int = 0
            }
            """,
            expandedSource: """
            public struct BadRecord {
                public let count: Int = 0
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Stored 'let' property 'count' cannot have an inline initial value because it must be initialized during decoding; use 'var' for a default value or omit the initializer",
                    line: 3,
                    column: 16
                ),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoRecordRejectsReservedDollarTypeWireKey() {
        assertMacroExpansion(
            """
            @ATProtoRecord("com.example.note")
            public struct BadRecord {
                @LexiconKey("$type")
                public let kind: String
            }
            """,
            expandedSource: """
            public struct BadRecord {
                public let kind: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Wire key '$type' is reserved for the AT Protocol type discriminator",
                    line: 3,
                    column: 5
                ),
            ],
            macros: allAttachedMacros
        )
    }

    // MARK: - @ATProtoObject Diagnostics

    func testATProtoObjectRejectsInvalidTypeIdentifierFragment() {
        assertMacroExpansion(
            """
            @ATProtoObject(typeIdentifier: "com.example.defs#1bad")
            public struct BadObject {
                public let title: String
            }
            """,
            expandedSource: """
            public struct BadObject {
                public let title: String
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Invalid Lexicon typeIdentifier \"com.example.defs#1bad\": fragment after '#' must start with a letter",
                    line: 1,
                    column: 32
                ),
            ],
            macros: allAttachedMacros
        )
    }
}
