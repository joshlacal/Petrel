import Foundation
import PetrelCrypto
import PetrelSyntaxCore
import SwiftSyntax
import SwiftSyntaxMacros

public struct ATDateLiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "atDate")
        switch DatetimeSyntax.parseClassified(value) {
        case let .success(parsed):
            let ts = String(parsed.date.timeIntervalSince1970)
            switch parsed.kind {
            case .canonicalMillisZ:
                return "Petrel.ATProtocolDate(_petrelMacroValidatedCanonicalMillisZ: \(raw: ts))"
            case .canonicalSecondsZ:
                return "Petrel.ATProtocolDate(_petrelMacroValidatedCanonicalSecondsZ: \(raw: ts))"
            case .other:
                let lit = LiteralMacroSupport.swiftStringLiteral(value)
                return "Petrel.ATProtocolDate(_petrelMacroValidatedVerbatim: \(raw: lit), timeIntervalSince1970: \(raw: ts))"
            }
        case let .failure(failure):
            throw LiteralMacroSupport.syntaxError("Invalid datetime: \(failure.reason)", id: "invalidDatetime", at: expr)
        }
    }
}

public struct LanguageTagLiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "languageTag")
        switch LanguageTagSyntax.parse(value) {
        case let .success(parsed):
            if let strictFailure = parsed.strictFailure {
                throw LiteralMacroSupport.syntaxError(
                    "Invalid language tag: \(strictFailure)",
                    id: "invalidLanguageTag",
                    at: expr
                )
            }
            let c = parsed.components
            var args: [String] = ["_petrelMacroValidated: \(LiteralMacroSupport.swiftStringLiteral(c.rawValue))"]
            if let language = c.language {
                args.append("language: \(LiteralMacroSupport.swiftStringLiteral(language))")
            }
            if !c.extendedLanguages.isEmpty {
                args.append("extendedLanguages: \(LiteralMacroSupport.swiftStringArrayLiteral(c.extendedLanguages))")
            }
            if let script = c.script {
                args.append("script: \(LiteralMacroSupport.swiftStringLiteral(script))")
            }
            if let region = c.region {
                args.append("region: \(LiteralMacroSupport.swiftStringLiteral(region))")
            }
            if !c.variants.isEmpty {
                args.append("variants: \(LiteralMacroSupport.swiftStringArrayLiteral(c.variants))")
            }
            if !c.extensions.isEmpty {
                args.append("extensions: \(LiteralMacroSupport.swiftStringArrayLiteral(c.extensions))")
            }
            if let privateUse = c.privateUse {
                args.append("privateUse: \(LiteralMacroSupport.swiftStringLiteral(privateUse))")
            }
            if c.isGrandfathered {
                args.append("isGrandfathered: true")
            }
            return "Petrel.LanguageTag(\(raw: args.joined(separator: ", ")))"
        case let .failure(failure):
            throw LiteralMacroSupport.syntaxError(
                "Invalid language tag: \(failure.reason)",
                id: "invalidLanguageTag",
                at: expr
            )
        }
    }
}

public struct ServiceRefLiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "serviceRef")
        switch ServiceAuthSyntax.splitDIDReferenceWithReason(value) {
        case let .success(parts):
            let didLit = LiteralMacroSupport.swiftStringLiteral(parts.did)
            let serviceLit = LiteralMacroSupport.swiftOptionalStringLiteral(parts.fragment)
            return "Petrel.ATProtoServiceReference(_petrelMacroValidatedDID: \(raw: didLit), serviceID: \(raw: serviceLit))"
        case let .failure(failure):
            throw LiteralMacroSupport.syntaxError(
                "Invalid service reference: \(failure.reason)",
                id: "invalidServiceRef",
                at: expr
            )
        }
    }
}
