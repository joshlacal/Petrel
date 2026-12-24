import PetrelMacrosPlugin
import SwiftSyntaxMacros
import SwiftSyntaxMacrosTestSupport
import XCTest

final class UnionAndPropertyMacroTests: XCTestCase {
    // MARK: - @ATProtoUnion Diagnostics

    func testATProtoUnionRejectsMissingUnionCaseAttribute() {
        assertMacroExpansion(
            """
            @ATProtoUnion
            public enum BadUnion {
                case foo(String)
            }
            """,
            expandedSource: """
            public enum BadUnion {
                case foo(String)
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Case 'foo' in @ATProtoUnion requires a @UnionCase(\"<typeIdentifier>\") attribute",
                    line: 3,
                    column: 10
                ),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoUnionRejectsDuplicateTypeIdentifier() {
        assertMacroExpansion(
            """
            @ATProtoUnion
            public enum DupUnion {
                @UnionCase("com.example.embed#a")
                case first(String)
                @UnionCase("com.example.embed#a")
                case second(Int)
            }
            """,
            expandedSource: """
            public enum DupUnion {
                case first(String)
                case second(Int)
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Duplicate @UnionCase typeIdentifier \"com.example.embed#a\" in DupUnion",
                    line: 5,
                    column: 16
                ),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoUnionRejectsInvalidUnionCaseTypeID() {
        assertMacroExpansion(
            """
            @ATProtoUnion
            public enum BadTagUnion {
                @UnionCase("not-an-nsid")
                case first(String)
            }
            """,
            expandedSource: """
            public enum BadTagUnion {
                case first(String)
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Invalid @UnionCase typeIdentifier \"not-an-nsid\": needs at least three segments",
                    line: 3,
                    column: 16
                ),
            ],
            macros: allAttachedMacros
        )
    }

    func testATProtoUnionRejectsUnexpectedInClosedUnion() {
        assertMacroExpansion(
            """
            @ATProtoUnion(closed: true)
            public enum ClosedUnion {
                @UnionCase("com.example.embed#a")
                case first(String)
                case unexpected(ATProtocolUnknown)
            }
            """,
            expandedSource: """
            public enum ClosedUnion {
                case first(String)
                case unexpected(ATProtocolUnknown)
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Closed @ATProtoUnion cannot declare an 'unexpected' case without @UnionCase",
                    line: 5,
                    column: 10
                ),
            ],
            macros: allAttachedMacros
        )
    }

    // MARK: - @Indirect Expansion & Diagnostics

    func testIndirectExpandsOptionalVarAccessorAndPeer() {
        assertMacroExpansion(
            """
            public struct Node {
                @Indirect public var parent: Node?
            }
            """,
            expandedSource: """
            public struct Node {
                public var parent: Node? {
                    get {
                        _parent?.value
                    }
                    set {
                        _parent = newValue.map(IndirectBox.init)
                    }
                }

                var _parent: IndirectBox<Node>?
            }
            """,
            macros: allAttachedMacros,
            indentationWidth: .spaces(4)
        )
    }

    func testIndirectRejectsLetProperty() {
        assertMacroExpansion(
            """
            public struct Node {
                @Indirect public let parent: Node?
            }
            """,
            expandedSource: """
            public struct Node {
                public let parent: Node?
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "@Indirect requires a 'var' declaration so it can be synthesized as a computed property backed by IndirectBox; change 'let' to 'var'",
                    line: 2,
                    column: 22
                ),
            ],
            macros: allAttachedMacros
        )
    }

    // MARK: - @Parametrizable Expansion & Diagnostics

    func testParametrizableExpansionWithQueryName() {
        assertMacroExpansion(
            """
            @Parametrizable
            public struct SearchParams {
                public let q: String
                @QueryName("max-age")
                public let maxAge: Int?
            }
            """,
            expandedSource: """
            public struct SearchParams {
                public let q: String
                public let maxAge: Int?

                public static var queryParameterNames: [String: String] {
                    ["maxAge": "max-age"]
                }

                public func asQueryItems() -> [_PetrelMacroURLQueryItem] {
                    var items: [_PetrelMacroURLQueryItem] = []
                    items.reserveCapacity(2)
                    _PetrelQueryItemEncoder.append(self.q, name: "q", to: &items)
                    _PetrelQueryItemEncoder.append(self.maxAge, name: "max-age", to: &items)
                    return items
                }
            }

            extension SearchParams: Parametrizable, Sendable {
            }
            """,
            macros: allAttachedMacros,
            indentationWidth: .spaces(4)
        )
    }

    func testParametrizableRejectsDuplicateQueryName() {
        assertMacroExpansion(
            """
            @Parametrizable
            public struct DupParams {
                public let q: String
                @QueryName("q")
                public let query: String?
            }
            """,
            expandedSource: """
            public struct DupParams {
                public let q: String
                public let query: String?
            }
            """,
            diagnostics: [
                DiagnosticSpec(
                    message: "Duplicate query parameter name \"q\" in DupParams",
                    line: 4,
                    column: 5
                ),
            ],
            macros: allAttachedMacros
        )
    }
}
