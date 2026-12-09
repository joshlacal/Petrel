import Foundation
import PetrelSyntaxCore
import SwiftSyntax
import SwiftSyntaxMacros

public struct ATURILiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "atURI")
        switch ATURISyntax.parseATURI(value, grammar: .restrictedOrSpace, acceptingLegacySpaceForm: false) {
        case let .success(parsed):
            let origLit = LiteralMacroSupport.swiftStringLiteral(value)
            if let space = parsed.space {
                let spaceDIDLit = LiteralMacroSupport.swiftStringLiteral(space.spaceDID)
                let spaceTypeLit = LiteralMacroSupport.swiftStringLiteral(space.spaceType)
                let skeyLit = LiteralMacroSupport.swiftStringLiteral(space.skey)
                let authorLit = LiteralMacroSupport.swiftOptionalStringLiteral(space.authorDID)
                let collectionLit = LiteralMacroSupport.swiftOptionalStringLiteral(space.collection)
                let recordKeyLit = LiteralMacroSupport.swiftOptionalStringLiteral(space.recordKey)
                return """
                Petrel.ATProtocolURI(_petrelMacroValidatedSpace: \(raw: origLit), spaceDID: \(raw: spaceDIDLit), spaceDIDMethodEnd: \(raw: space.spaceDIDMethodEnd), spaceDIDSecondColon: \(raw: space.spaceDIDSecondColon), spaceType: \(raw: spaceTypeLit), skey: \(raw: skeyLit), authorDID: \(raw: authorLit), collection: \(raw: collectionLit), recordKey: \(raw: recordKeyLit))
                """
            } else {
                return """
                Petrel.ATProtocolURI(_petrelMacroValidated: \(raw: origLit), slash1: \(raw: parsed.slash1), slash2: \(raw: parsed.slash2), didMethodEnd: \(raw: parsed.didMethodEnd), didSecondColon: \(raw: parsed.didSecondColon), flags: \(raw: parsed.flags))
                """
            }
        case let .failure(failure):
            throw LiteralMacroSupport.syntaxError("Invalid AT-URI: \(failure.reason)", id: "invalidATURI", at: expr)
        }
    }
}

public struct SpaceRefLiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "spaceRef")
        switch ATURISyntax.parseSpaceRef(value) {
        case let .success(parsed):
            let didLit = LiteralMacroSupport.swiftStringLiteral(parsed.spaceDID)
            let typeLit = LiteralMacroSupport.swiftStringLiteral(parsed.spaceType)
            let skeyLit = LiteralMacroSupport.swiftStringLiteral(parsed.skey)
            return "Petrel.SpaceRef(_petrelMacroValidatedSpaceDID: \(raw: didLit), spaceType: \(raw: typeLit), skey: \(raw: skeyLit))"
        case let .failure(failure):
            throw LiteralMacroSupport.syntaxError("Invalid space ref: \(failure.reason)", id: "invalidSpaceRef", at: expr)
        }
    }
}

public struct URILiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "uri")
        if let reason = ATProtoSyntax.uriFailure(value) {
            throw LiteralMacroSupport.syntaxError("Invalid URI: \(reason)", id: "invalidURI", at: expr)
        }
        let lit = LiteralMacroSupport.swiftStringLiteral(value)
        return "Petrel.URI(_petrelMacroValidated: \(raw: lit))"
    }
}

public struct CIDLiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "cid")
        if let reason = ATProtoSyntax.cidFailure(value) {
            throw LiteralMacroSupport.syntaxError("Invalid CID: \(reason)", id: "invalidCID", at: expr)
        }
        let lit = LiteralMacroSupport.swiftStringLiteral(value)
        return "Petrel.CIDString(_petrelMacroValidated: \(raw: lit))"
    }
}

public struct URLLiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "url")
        if let reason = validateURL(value) {
            throw LiteralMacroSupport.syntaxError("Invalid URL: \(reason)", id: "invalidURL", at: expr)
        }
        let lit = LiteralMacroSupport.swiftStringLiteral(value)
        return "Petrel._petrelMacroValidatedURL(\(raw: lit))"
    }

    static func validateURL(_ value: String) -> String? {
        guard !value.isEmpty else {
            return "is empty"
        }
        if let reason = ATProtoSyntax.uriFailure(value) {
            return reason
        }
        guard let url = URL(string: value, encodingInvalidCharacters: false) else {
            return "is not a valid URL"
        }
        guard let scheme = url.scheme, !scheme.isEmpty else {
            return "has no scheme"
        }
        switch scheme.lowercased() {
        case "http", "https", "ws", "wss":
            guard let components = URLComponents(string: value, encodingInvalidCharacters: false) else {
                return "is not a valid URL"
            }
            guard let host = components.host, !host.isEmpty else {
                return "URL with \"\(scheme)\" scheme must include a host"
            }
            if let port = components.port, !(1 ... 65535).contains(port) {
                return "port \(port) is out of range (1...65535)"
            }
        default:
            break
        }
        return nil
    }
}
