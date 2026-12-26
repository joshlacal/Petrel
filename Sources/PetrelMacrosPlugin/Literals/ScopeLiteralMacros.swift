import PetrelOAuthScopes
import SwiftSyntax
import SwiftSyntaxMacros

public struct ScopeLiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "scope")
        do {
            let parsed = try ATProtoScope.parse(value)
            return "\(raw: scopeExpression(parsed))"
        } catch {
            throw LiteralMacroSupport.syntaxError(
                "Invalid OAuth scope: \(error.description)",
                id: "invalidScope",
                at: expr
            )
        }
    }

    static func scopeExpression(_ scope: ATProtoScope) -> String {
        if let literal = literalScopeExpression(scope) {
            return literal
        }
        switch scope {
        case .atproto, .transitionEmail, .transitionGeneric, .transitionChatBsky:
            return literalScopeExpression(scope) ?? "Petrel.ATProtoScope.atproto"
        case let .account(permission):
            let attr = accountAttributeExpr(permission.attr)
            let actions = "[" + permission.action.map(accountActionExpr).joined(separator: ", ") + "]"
            let params = parameterValuesExpr(permission.scopeParameters)
            return "Petrel.ATProtoScope.account(Petrel.AccountPermission(_petrelMacroValidatedAttr: \(attr), action: \(actions), parameters: \(params)))"
        case let .blob(permission):
            let accepts = "[" + permission.accept.map(acceptPatternExpr).joined(separator: ", ") + "]"
            let params = parameterValuesExpr(permission.scopeParameters)
            return "Petrel.ATProtoScope.blob(Petrel.BlobPermission(_petrelMacroValidatedAccept: \(accepts), parameters: \(params)))"
        case let .identity(permission):
            let attr = identityAttributeExpr(permission.attr)
            let params = parameterValuesExpr(permission.scopeParameters)
            return "Petrel.ATProtoScope.identity(Petrel.IdentityPermission(_petrelMacroValidatedAttr: \(attr), parameters: \(params)))"
        case let .include(include):
            let nsid = LiteralMacroSupport.swiftStringLiteral(include.nsid)
            let aud = include.aud.map(audParamExpr) ?? "nil"
            let params = parameterValuesExpr(include.scopeParameters)
            return "Petrel.ATProtoScope.include(Petrel.IncludeScope(_petrelMacroValidatedNSID: \(nsid), aud: \(aud), parameters: \(params)))"
        case let .repo(permission):
            let collections = "[" + permission.collection.map(collectionParamExpr).joined(separator: ", ") + "]"
            let actions = "[" + permission.action.map(repoActionExpr).joined(separator: ", ") + "]"
            let params = parameterValuesExpr(permission.scopeParameters)
            return "Petrel.ATProtoScope.repo(Petrel.RepoPermission(_petrelMacroValidatedCollection: \(collections), action: \(actions), parameters: \(params)))"
        case let .rpc(permission):
            let aud = audParamExpr(permission.aud)
            let lxms = "[" + permission.lxm.map(lxmParamExpr).joined(separator: ", ") + "]"
            let params = parameterValuesExpr(permission.scopeParameters)
            return "Petrel.ATProtoScope.rpc(Petrel.RpcPermission(_petrelMacroValidatedAud: \(aud), lxm: \(lxms), parameters: \(params)))"
        case let .space(permission):
            let spaceType = spaceTypeParamExpr(permission.spaceType)
            let authority = spaceAuthorityParamExpr(permission.authority)
            let skey = spaceKeyParamExpr(permission.skey)
            let collections = "[" + permission.collection.map(collectionParamExpr).joined(separator: ", ") + "]"
            let actions = "[" + permission.action.map(spaceActionExpr).joined(separator: ", ") + "]"
            let manage = "[" + permission.manage.map(spaceManageOpExpr).joined(separator: ", ") + "]"
            let params = parameterValuesExpr(permission.scopeParameters)
            return "Petrel.ATProtoScope.space(Petrel.SpacePermission(_petrelMacroValidatedSpaceType: \(spaceType), authority: \(authority), skey: \(skey), collection: \(collections), action: \(actions), manage: \(manage), parameters: \(params)))"
        }
    }

    private static func literalScopeExpression(_ scope: ATProtoScope) -> String? {
        switch scope {
        case .atproto: "Petrel.ATProtoScope.atproto"
        case .transitionEmail: "Petrel.ATProtoScope.transitionEmail"
        case .transitionGeneric: "Petrel.ATProtoScope.transitionGeneric"
        case .transitionChatBsky: "Petrel.ATProtoScope.transitionChatBsky"
        default: nil
        }
    }

    private static func parameterValuesExpr(_ values: ScopeParameterValues) -> String {
        let entries = values._petrelMacroEntries.map { entry -> String in
            let keyLit = LiteralMacroSupport.swiftStringLiteral(entry.key)
            let valuesLit = LiteralMacroSupport.swiftStringArrayLiteral(entry.values)
            let prov: String = switch entry.provenance {
            case .stated: ".stated"
            case .defaulted: ".defaulted"
            }
            return "(\(keyLit), \(valuesLit), \(prov))"
        }
        return "Petrel.ScopeParameterValues(_petrelMacroEntries: [\(entries.joined(separator: ", "))])"
    }

    private static func accountAttributeExpr(_ attr: AccountAttribute) -> String {
        switch attr {
        case .email: ".email"
        case .repo: ".repo"
        case .status: ".status"
        }
    }

    private static func accountActionExpr(_ action: AccountAction) -> String {
        switch action {
        case .read: ".read"
        case .manage: ".manage"
        }
    }

    private static func identityAttributeExpr(_ attr: IdentityAttribute) -> String {
        switch attr {
        case .handle: ".handle"
        case .any: ".any"
        }
    }

    private static func repoActionExpr(_ action: RepoAction) -> String {
        switch action {
        case .create: ".create"
        case .update: ".update"
        case .delete: ".delete"
        }
    }

    private static func collectionParamExpr(_ param: CollectionParam) -> String {
        switch param {
        case .any: ".any"
        case let .nsid(value): ".nsid(\(LiteralMacroSupport.swiftStringLiteral(value)))"
        }
    }

    private static func lxmParamExpr(_ param: LxmParam) -> String {
        switch param {
        case .any: ".any"
        case let .nsid(value): ".nsid(\(LiteralMacroSupport.swiftStringLiteral(value)))"
        }
    }

    private static func audParamExpr(_ param: AudParam) -> String {
        switch param {
        case .any: ".any"
        case let .service(value): ".service(\(LiteralMacroSupport.swiftStringLiteral(value)))"
        }
    }

    private static func acceptPatternExpr(_ pattern: AcceptPattern) -> String {
        switch pattern {
        case .any: ".any"
        case let .type(t): ".type(\(LiteralMacroSupport.swiftStringLiteral(t)))"
        case let .exact(t, s):
            ".exact(\(LiteralMacroSupport.swiftStringLiteral(t)), \(LiteralMacroSupport.swiftStringLiteral(s)))"
        }
    }

    private static func spaceTypeParamExpr(_ param: SpaceTypeParam) -> String {
        switch param {
        case .any: ".any"
        case let .nsid(value): ".nsid(\(LiteralMacroSupport.swiftStringLiteral(value)))"
        }
    }

    private static func spaceAuthorityParamExpr(_ param: SpaceAuthorityParam) -> String {
        switch param {
        case .any: ".any"
        case .selfAuthority: ".selfAuthority"
        case let .did(value): ".did(\(LiteralMacroSupport.swiftStringLiteral(value)))"
        }
    }

    private static func spaceKeyParamExpr(_ param: SpaceKeyParam) -> String {
        switch param {
        case .any: ".any"
        case let .recordKey(value): ".recordKey(\(LiteralMacroSupport.swiftStringLiteral(value)))"
        }
    }

    private static func spaceActionExpr(_ action: SpaceAction) -> String {
        switch action {
        case .readSelf: ".readSelf"
        case .read: ".read"
        case .create: ".create"
        case .update: ".update"
        case .delete: ".delete"
        }
    }

    private static func spaceManageOpExpr(_ op: SpaceManageOp) -> String {
        switch op {
        case .create: ".create"
        case .update: ".update"
        case .delete: ".delete"
        }
    }
}

public struct ScopeSetLiteralMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax,
        in _: some MacroExpansionContext
    ) throws -> ExprSyntax {
        let (value, expr) = try LiteralMacroSupport.extractStaticStringLiteral(from: node, macroName: "scopeSet")
        let tokens = value.scopeTokens
        for token in tokens {
            do {
                _ = try ATProtoScope.parse(token)
            } catch {
                throw LiteralMacroSupport.syntaxError(
                    "Invalid OAuth scope \(LiteralMacroSupport.swiftStringLiteral(token)): \(error.description)",
                    id: "invalidScopeSet",
                    at: expr
                )
            }
        }
        let parsedSet: ATProtoScopeSet
        do {
            parsedSet = try ATProtoScopeSet(strict: value)
        } catch {
            throw LiteralMacroSupport.syntaxError(
                "Invalid OAuth scope set: \(error.description)",
                id: "invalidScopeSet",
                at: expr
            )
        }
        let rawScopesLit = LiteralMacroSupport.swiftStringArrayLiteral(parsedSet.rawScopes.sorted())
        let grantsLit = "[" + parsedSet.scopes.map(ScopeLiteralMacro.scopeExpression).joined(separator: ", ") + "]"
        return "Petrel.ATProtoScopeSet(_petrelMacroValidatedRawScopes: \(raw: rawScopesLit), grants: \(raw: grantsLit))"
    }
}
