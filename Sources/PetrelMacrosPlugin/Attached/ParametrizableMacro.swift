import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

// MARK: - Peer Marker: @QueryName

public struct QueryNameMacro: PeerMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard declaration.is(VariableDeclSyntax.self) else {
            emitMacroError(
                "queryNameInvalidTarget",
                "@QueryName can only be applied to stored properties",
                at: node,
                in: context
            )
            return []
        }
        guard let args = attributeArguments(of: node),
              let first = args.first,
              let wireName = extractStaticStringLiteral(first.expression),
              !wireName.isEmpty
        else {
            emitMacroError(
                "queryNameInvalidValue",
                "@QueryName requires a non-empty static string literal wire parameter name",
                at: node,
                in: context
            )
            return []
        }
        return []
    }
}

// MARK: - @Parametrizable

private struct QueryProperty {
    let ident: String
    let identBare: String
    let wireName: String
    let hasCustomWireName: Bool
}

public struct ParametrizableMacro: MemberMacro, ExtensionMacro {
    private static func extractProperties(
        from structDecl: StructDeclSyntax,
        in context: some MacroExpansionContext,
        diagnose: Bool
    ) -> [QueryProperty]? {
        func fail(_ id: String, _ message: String, at node: some SyntaxProtocol) {
            if diagnose { emitMacroError(id, message, at: node, in: context) }
        }

        var properties: [QueryProperty] = []
        var seenWireNames: Set<String> = []
        var hadError = false

        for member in structDecl.memberBlock.members {
            guard let varDecl = member.decl.as(VariableDeclSyntax.self) else { continue }
            if isStaticOrClass(varDecl) { continue }

            let queryNameAttr = findAttribute(named: "QueryName", in: varDecl.attributes)
            var customWireName: String?
            if let queryNameAttr {
                if let args = attributeArguments(of: queryNameAttr),
                   let first = args.first,
                   let name = extractStaticStringLiteral(first.expression),
                   !name.isEmpty
                {
                    customWireName = name
                } else {
                    hadError = true
                    continue
                }
            }

            for binding in varDecl.bindings {
                guard isStoredBinding(binding) else { continue }
                guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self) else {
                    fail(
                        "parametrizableUnsupportedPattern",
                        "Stored properties in @Parametrizable must use simple identifier bindings",
                        at: binding.pattern
                    )
                    hadError = true
                    continue
                }
                let ident = pattern.identifier.trimmedDescription
                let identBare = stripBackticks(ident)
                let wireName = customWireName ?? identBare

                if !seenWireNames.insert(wireName).inserted {
                    fail(
                        "parametrizableDuplicateWireName",
                        "Duplicate query parameter name \"\(wireName)\" in \(structDecl.name.text)",
                        at: queryNameAttr.map(Syntax.init) ?? Syntax(binding)
                    )
                    hadError = true
                    continue
                }

                properties.append(
                    QueryProperty(
                        ident: ident,
                        identBare: identBare,
                        wireName: wireName,
                        hasCustomWireName: customWireName != nil && customWireName != identBare
                    )
                )
            }
        }

        return hadError ? nil : properties
    }

    public static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo _: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let structDecl = declaration.as(StructDeclSyntax.self) else {
            emitMacroError(
                "parametrizableRequiresStruct",
                "@Parametrizable can only be applied to a struct",
                at: node,
                in: context
            )
            return []
        }
        guard let properties = extractProperties(from: structDecl, in: context, diagnose: true) else {
            return []
        }

        let access = MacroAccessLevel.of(structDecl).prefix
        var decls: [DeclSyntax] = []

        let renamed = properties.filter(\.hasCustomWireName)
        if !renamed.isEmpty {
            let entries = renamed.map {
                "\"\(escapeSwiftString($0.identBare))\": \"\(escapeSwiftString($0.wireName))\""
            }.joined(separator: ", ")
            decls.append(
                DeclSyntax(
                    """
                    \(raw: access)static var queryParameterNames: [String: String] {
                        [\(raw: entries)]
                    }
                    """
                )
            )
        }

        if properties.isEmpty {
            decls.append(
                DeclSyntax(
                    """
                    \(raw: access)func asQueryItems() -> [_PetrelMacroURLQueryItem] {
                        []
                    }
                    """
                )
            )
        } else {
            var lines: [String] = [
                "var items: [_PetrelMacroURLQueryItem] = []",
                "items.reserveCapacity(\(properties.count))",
            ]
            for prop in properties {
                let escapedWire = escapeSwiftString(prop.wireName)
                lines.append("_PetrelQueryItemEncoder.append(self.\(prop.ident), name: \"\(escapedWire)\", to: &items)")
            }
            lines.append("return items")

            decls.append(
                DeclSyntax(
                    """
                    \(raw: access)func asQueryItems() -> [_PetrelMacroURLQueryItem] {
                        \(raw: lines.joined(separator: "\n    "))
                    }
                    """
                )
            )
        }

        return decls
    }

    public static func expansion(
        of _: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo _: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        guard let structDecl = declaration.as(StructDeclSyntax.self),
              extractProperties(from: structDecl, in: context, diagnose: false) != nil
        else {
            return []
        }

        let existing = existingConformanceNames(of: structDecl)
        let needed = ["Parametrizable", "Sendable"].filter { !existing.contains($0) }
        guard !needed.isEmpty else { return [] }

        let extDecl: DeclSyntax = "extension \(type.trimmed): \(raw: needed.joined(separator: ", ")) {}"
        return extDecl.as(ExtensionDeclSyntax.self).map { [$0] } ?? []
    }
}
