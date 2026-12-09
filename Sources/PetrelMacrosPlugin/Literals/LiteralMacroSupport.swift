import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxMacros

struct PetrelMacroDiagnostic: DiagnosticMessage, Error {
    let message: String
    let diagnosticID: MessageID
    let severity: DiagnosticSeverity

    init(_ message: String, id: String, severity: DiagnosticSeverity = .error) {
        self.message = message
        diagnosticID = MessageID(domain: "PetrelMacrosPlugin", id: id)
        self.severity = severity
    }
}

enum LiteralMacroSupport {
    static func extractStaticStringLiteral(
        from node: some FreestandingMacroExpansionSyntax,
        macroName: String
    ) throws -> (value: String, expression: ExprSyntax) {
        guard node.arguments.count == 1, let argument = node.arguments.first else {
            throw DiagnosticsError(diagnostics: [
                Diagnostic(
                    node: Syntax(node),
                    message: PetrelMacroDiagnostic(
                        "#\(macroName) requires a single static string literal argument",
                        id: "invalidArgumentCount"
                    )
                ),
            ])
        }

        guard let stringLiteral = argument.expression.as(StringLiteralExprSyntax.self),
              let value = stringLiteral.representedLiteralValue
        else {
            throw DiagnosticsError(diagnostics: [
                Diagnostic(
                    node: Syntax(argument.expression),
                    message: PetrelMacroDiagnostic(
                        "#\(macroName) requires a static string literal without interpolation",
                        id: "requiresStaticStringLiteral"
                    )
                ),
            ])
        }

        return (value, argument.expression)
    }

    static func syntaxError(
        _ message: String,
        id: String,
        at expression: ExprSyntax
    ) -> DiagnosticsError {
        DiagnosticsError(diagnostics: [
            Diagnostic(
                node: Syntax(expression),
                message: PetrelMacroDiagnostic(message, id: id)
            ),
        ])
    }

    static func swiftStringLiteral(_ string: String) -> String {
        var out = "\""
        out.reserveCapacity(string.utf8.count + 2)
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\\":
                out += "\\\\"
            case "\"":
                out += "\\\""
            case "\n":
                out += "\\n"
            case "\r":
                out += "\\r"
            case "\t":
                out += "\\t"
            case "\0":
                out += "\\0"
            default:
                let v = scalar.value
                if v < 0x20 || v == 0x7F {
                    let hex = String(v, radix: 16, uppercase: true)
                    out += "\\u{\(hex)}"
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }

    static func swiftOptionalStringLiteral(_ value: String?) -> String {
        value.map(swiftStringLiteral) ?? "nil"
    }

    static func swiftStringArrayLiteral(_ values: [String]) -> String {
        "[" + values.map(swiftStringLiteral).joined(separator: ", ") + "]"
    }
}
