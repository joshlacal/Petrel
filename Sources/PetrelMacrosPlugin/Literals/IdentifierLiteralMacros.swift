import PetrelSyntaxCore
import SwiftSyntax
import SwiftSyntaxMacros

public struct DIDLiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "did")
        switch withSyntaxSpan(value, ATProtoSyntax.parseDIDOffsets) {
        case let .success(offsets):
            return "\(raw: didExpression(value, methodEnd: offsets.methodEnd, secondColon: offsets.secondColon))"
        case let .failure(failure):
            throw LiteralMacroSupport.syntaxError("Invalid DID: \(failure.reason)", id: "invalidDID", at: expr)
        }
    }

    static func didExpression(_ value: String, methodEnd: Int, secondColon: Int) -> String {
        let lit = LiteralMacroSupport.swiftStringLiteral(value)
        return "Petrel.DID(_petrelMacroValidated: \(lit), methodEnd: \(methodEnd), secondColon: \(secondColon))"
    }
}

public struct HandleLiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "handle")
        switch withSyntaxSpan(value, ATProtoSyntax.validateHandleBytes) {
        case let .success(hasUppercase):
            return "\(raw: handleExpression(value, hasUppercase: hasUppercase))"
        case let .failure(failure):
            throw LiteralMacroSupport.syntaxError("Invalid handle: \(failure.reason)", id: "invalidHandle", at: expr)
        }
    }

    static func handleExpression(_ value: String, hasUppercase: Bool) -> String {
        let wireLit = LiteralMacroSupport.swiftStringLiteral(value)
        if !hasUppercase {
            return "Petrel.Handle(_petrelMacroValidated: \(wireLit))"
        }
        let lowerLit = LiteralMacroSupport.swiftStringLiteral(ATProtoSyntax.asciiLowercase(value))
        return "Petrel.Handle(_petrelMacroValidatedWire: \(wireLit), normalized: \(lowerLit))"
    }
}

public struct ATIdentifierLiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "atIdentifier")
        if value.utf8.starts(with: "did:".utf8) {
            switch withSyntaxSpan(value, ATProtoSyntax.parseDIDOffsets) {
            case let .success(offsets):
                let didExpr = DIDLiteralMacro.didExpression(
                    value,
                    methodEnd: offsets.methodEnd,
                    secondColon: offsets.secondColon
                )
                return "Petrel.ATIdentifier.did(\(raw: didExpr))"
            case let .failure(failure):
                throw LiteralMacroSupport.syntaxError("Invalid DID: \(failure.reason)", id: "invalidDID", at: expr)
            }
        } else {
            switch withSyntaxSpan(value, ATProtoSyntax.validateHandleBytes) {
            case let .success(hasUppercase):
                let handleExpr = HandleLiteralMacro.handleExpression(value, hasUppercase: hasUppercase)
                return "Petrel.ATIdentifier.handle(\(raw: handleExpr))"
            case let .failure(failure):
                throw LiteralMacroSupport.syntaxError(
                    "Invalid handle: \(failure.reason)",
                    id: "invalidHandle",
                    at: expr
                )
            }
        }
    }
}

public struct NSIDLiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "nsid")
        let result: Result<(authority: String, name: String), SyntaxFailure> = withSyntaxSpan(value) { bytes in
            switch ATProtoSyntax.validateNSIDBytes(bytes) {
            case let .success(lastDot):
                let authority = bytes.extracting(0 ..< lastDot).withUnsafeBufferPointer {
                    String(decoding: $0, as: UTF8.self)
                }
                let name = bytes.extracting((lastDot + 1) ..< bytes.count).withUnsafeBufferPointer {
                    String(decoding: $0, as: UTF8.self)
                }
                return .success((authority, name))
            case let .failure(failure):
                return .failure(failure)
            }
        }
        switch result {
        case let .success(parts):
            let lit = LiteralMacroSupport.swiftStringLiteral(value)
            let authLit = LiteralMacroSupport.swiftStringLiteral(parts.authority)
            let nameLit = LiteralMacroSupport.swiftStringLiteral(parts.name)
            return "Petrel.NSID(_petrelMacroValidated: \(raw: lit), authority: \(raw: authLit), name: \(raw: nameLit))"
        case let .failure(failure):
            throw LiteralMacroSupport.syntaxError("Invalid NSID: \(failure.reason)", id: "invalidNSID", at: expr)
        }
    }
}

public struct RecordKeyLiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "rkey")
        if let reason = ATProtoSyntax.recordKeyFailure(value) {
            throw LiteralMacroSupport.syntaxError("Invalid record key: \(reason)", id: "invalidRecordKey", at: expr)
        }
        let lit = LiteralMacroSupport.swiftStringLiteral(value)
        return "Petrel.RecordKey(_petrelMacroValidated: \(raw: lit))"
    }
}

public struct TIDLiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "tid")
        switch ATProtoSyntax.tidValue(value) {
        case let .success(decoded):
            let lit = LiteralMacroSupport.swiftStringLiteral(value)
            return "Petrel.TID(_petrelMacroValidatedValue: \(raw: decoded), originalString: \(raw: lit))"
        case let .failure(failure):
            throw LiteralMacroSupport.syntaxError("Invalid TID: \(failure.reason)", id: "invalidTID", at: expr)
        }
    }
}
