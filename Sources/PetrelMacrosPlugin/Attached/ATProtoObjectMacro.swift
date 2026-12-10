import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

// MARK: - Peer Marker: @LexiconKey

public struct LexiconKeyMacro: PeerMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard declaration.is(VariableDeclSyntax.self) else {
            emitMacroError(
                "lexiconKeyInvalidTarget",
                "@LexiconKey can only be applied to stored properties",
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
                "lexiconKeyInvalidName",
                "@LexiconKey requires a non-empty static string literal wire key name",
                at: node,
                in: context
            )
            return []
        }
        return []
    }
}

// MARK: - Accessor + Peer Macro: @Indirect

public struct IndirectMacro: AccessorMacro, PeerMacro {
    private static func validateIndirectProperty(
        attribute: AttributeSyntax,
        declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) -> (identBare: String, typeInfo: ParsedTypeInfo)? {
        guard let varDecl = declaration.as(VariableDeclSyntax.self) else {
            emitMacroError(
                "indirectInvalidTarget",
                "@Indirect can only be applied to a stored 'var' property",
                at: attribute,
                in: context
            )
            return nil
        }
        guard varDecl.bindingSpecifier.tokenKind == .keyword(.var) else {
            emitMacroError(
                "indirectRequiresVar",
                "@Indirect requires a 'var' declaration so it can be synthesized as a computed property backed by IndirectBox; change 'let' to 'var'",
                at: varDecl.bindingSpecifier,
                in: context
            )
            return nil
        }
        guard !isStaticOrClass(varDecl) else {
            emitMacroError(
                "indirectStatic",
                "@Indirect cannot be applied to static or class properties",
                at: attribute,
                in: context
            )
            return nil
        }
        guard varDecl.bindings.count == 1, let binding = varDecl.bindings.first else {
            emitMacroError(
                "indirectSingleBinding",
                "@Indirect must be applied to a single property declaration",
                at: varDecl,
                in: context
            )
            return nil
        }
        if binding.initializer != nil {
            emitMacroError(
                "indirectInitializer",
                "@Indirect properties cannot declare an inline initial value; optional @Indirect properties automatically default to nil in the synthesized initializer",
                at: binding,
                in: context
            )
            return nil
        }
        guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self) else {
            emitMacroError(
                "indirectPattern",
                "@Indirect requires a simple identifier property",
                at: binding.pattern,
                in: context
            )
            return nil
        }
        guard let typeAnnotation = binding.typeAnnotation else {
            emitMacroError(
                "indirectMissingType",
                "@Indirect property '\(pattern.identifier.text)' requires an explicit type annotation",
                at: binding,
                in: context
            )
            return nil
        }
        return (stripBackticks(pattern.identifier.text), ParsedTypeInfo(typeAnnotation.type))
    }

    public static func expansion(
        of node: AttributeSyntax,
        providingAccessorsOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [AccessorDeclSyntax] {
        guard let (bare, typeInfo) = validateIndirectProperty(
            attribute: node,
            declaration: declaration,
            in: context
        ) else {
            return []
        }
        let storage = "_\(bare)"
        if typeInfo.isOptional {
            return [
                AccessorDeclSyntax("get { \(raw: storage)?.value }"),
                AccessorDeclSyntax("set { \(raw: storage) = newValue.map(IndirectBox.init) }"),
            ]
        } else {
            return [
                AccessorDeclSyntax("get { \(raw: storage).value }"),
                AccessorDeclSyntax("set { \(raw: storage) = IndirectBox(newValue) }"),
            ]
        }
    }

    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let varDecl = declaration.as(VariableDeclSyntax.self),
              varDecl.bindingSpecifier.tokenKind == .keyword(.var),
              !isStaticOrClass(varDecl),
              varDecl.bindings.count == 1,
              let binding = varDecl.bindings.first,
              binding.initializer == nil,
              let pattern = binding.pattern.as(IdentifierPatternSyntax.self),
              let typeAnnotation = binding.typeAnnotation
        else {
            // Diagnostics are already emitted by the AccessorMacro pass to avoid duplicates.
            return []
        }
        let bare = stripBackticks(pattern.identifier.text)
        let typeInfo = ParsedTypeInfo(typeAnnotation.type)
        let optSuffix = typeInfo.isOptional ? "?" : ""
        // Omit access modifier so the backing box inherits the enclosing struct's visibility
        // (internal for public/internal structs, private for private structs).
        return [
            DeclSyntax("var _\(raw: bare): IndirectBox<\(raw: typeInfo.unwrappedType)>\(raw: optSuffix)"),
        ]
    }
}

// MARK: - Shared Property Representation

private struct LexiconProperty {
    let ident: String          // As written (may be backticked)
    let identBare: String      // Without backticks
    let caseName: String       // Safe enum case identifier for CodingKeys / _NewCodableFields
    let wireName: String       // JSON / DAG-CBOR wire key
    let typeInfo: ParsedTypeInfo
    let isBoxed: Bool          // @Indirect
    let defaultExpr: String?   // Explicit default initializer expression on `var`
    let isLet: Bool

    var storageExpr: String {
        isBoxed ? "_\(identBare)" : ident
    }

    func readExpr(receiver: String = "self") -> String {
        if isBoxed {
            return "\(receiver)._\(identBare)\(typeInfo.isOptional ? "?" : "").value"
        }
        return "\(receiver).\(ident)"
    }

    func assignExpr(_ valueExpr: String, optionalValue: Bool = false) -> String {
        if isBoxed {
            if optionalValue {
                return "self._\(identBare) = (\(valueExpr)).map { IndirectBox($0) }"
            }
            return "self._\(identBare) = IndirectBox(\(valueExpr))"
        }
        return "self.\(ident) = \(valueExpr)"
    }

    var assignNilExpr: String {
        "self.\(storageExpr) = nil"
    }

    var keyNeedsRawValue: Bool {
        stripBackticks(caseName) != wireName
    }
}

// MARK: - Shared Object/Record Codegen

private struct LexiconObjectConfig {
    let isRecord: Bool
    let typeIdentifier: String
    let recordKeyExpr: String?
    let preserveExtraFields: Bool

    var keepsTag: Bool {
        preserveExtraFields && !isRecord
    }
}

private enum LexiconObjectGenerator {
    static func parseRecordConfig(
        from node: AttributeSyntax,
        in context: some MacroExpansionContext,
        diagnose: Bool = true
    ) -> LexiconObjectConfig? {
        func fail(_ id: String, _ message: String, at errorNode: some SyntaxProtocol) {
            if diagnose { emitMacroError(id, message, at: errorNode, in: context) }
        }

        guard let args = attributeArguments(of: node), !args.isEmpty else {
            fail(
                "atprotoRecordMissingNSID",
                "@ATProtoRecord requires a static NSID string literal argument, e.g. @ATProtoRecord(\"com.example.note\")",
                at: node
            )
            return nil
        }

        var nsid: String?
        var recordKeyExpr = "LexiconRecordKeyType.tid"
        var preserveExtraFields = true

        for arg in args {
            let label = arg.label?.text
            switch label {
            case nil:
                guard let value = extractStaticStringLiteral(arg.expression) else {
                    fail(
                        "atprotoRecordDynamicNSID",
                        "@ATProtoRecord NSID must be a static string literal without interpolation",
                        at: arg.expression
                    )
                    return nil
                }
                if let failure = NSIDValidation.validateNSID(value) {
                    fail(
                        "atprotoRecordInvalidNSID",
                        "Invalid NSID \"\(value)\": \(failure)",
                        at: arg.expression
                    )
                    return nil
                }
                nsid = value

            case "key":
                guard let parsedKey = parseRecordKeyExpr(arg.expression, in: context, diagnose: diagnose) else {
                    return nil
                }
                recordKeyExpr = parsedKey

            case "preserveExtraFields":
                guard let flag = extractBoolLiteral(arg.expression) else {
                    fail(
                        "atprotoRecordInvalidPreserveExtraFields",
                        "'preserveExtraFields' must be a static Bool literal (true or false)",
                        at: arg.expression
                    )
                    return nil
                }
                preserveExtraFields = flag

            default:
                fail(
                    "atprotoRecordUnknownArg",
                    "Unknown argument '\(label ?? "")' in @ATProtoRecord",
                    at: arg
                )
                return nil
            }
        }

        guard let validNSID = nsid else {
            fail(
                "atprotoRecordMissingNSID",
                "@ATProtoRecord requires a static NSID string literal as its first argument",
                at: node
            )
            return nil
        }

        return LexiconObjectConfig(
            isRecord: true,
            typeIdentifier: validNSID,
            recordKeyExpr: recordKeyExpr,
            preserveExtraFields: preserveExtraFields
        )
    }

    static func parseObjectConfig(
        from node: AttributeSyntax,
        in context: some MacroExpansionContext,
        diagnose: Bool = true
    ) -> LexiconObjectConfig? {
        func fail(_ id: String, _ message: String, at errorNode: some SyntaxProtocol) {
            if diagnose { emitMacroError(id, message, at: errorNode, in: context) }
        }

        var typeIdentifier = ""
        var preserveExtraFields = true

        if let args = attributeArguments(of: node) {
            for arg in args {
                let label = arg.label?.text
                switch label {
                case "typeIdentifier", nil:
                    if arg.expression.is(NilLiteralExprSyntax.self) {
                        typeIdentifier = ""
                    } else if let value = extractStaticStringLiteral(arg.expression) {
                        if let failure = NSIDValidation.validateTypeIdentifier(value) {
                            fail(
                                "atprotoObjectInvalidTypeIdentifier",
                                "Invalid Lexicon typeIdentifier \"\(value)\": \(failure)",
                                at: arg.expression
                            )
                            return nil
                        }
                        typeIdentifier = value
                    } else {
                        fail(
                            "atprotoObjectDynamicTypeIdentifier",
                            "@ATProtoObject 'typeIdentifier' must be a static string literal or nil",
                            at: arg.expression
                        )
                        return nil
                    }

                case "preserveExtraFields":
                    guard let flag = extractBoolLiteral(arg.expression) else {
                        fail(
                            "atprotoObjectInvalidPreserveExtraFields",
                            "'preserveExtraFields' must be a static Bool literal (true or false)",
                            at: arg.expression
                        )
                        return nil
                    }
                    preserveExtraFields = flag

                default:
                    fail(
                        "atprotoObjectUnknownArg",
                        "Unknown argument '\(label ?? "")' in @ATProtoObject",
                        at: arg
                    )
                    return nil
                }
            }
        }

        return LexiconObjectConfig(
            isRecord: false,
            typeIdentifier: typeIdentifier,
            recordKeyExpr: nil,
            preserveExtraFields: preserveExtraFields
        )
    }

    private static func parseRecordKeyExpr(
        _ expr: ExprSyntax,
        in context: some MacroExpansionContext,
        diagnose: Bool
    ) -> String? {
        func fail(_ id: String, _ message: String, at errorNode: some SyntaxProtocol) {
            if diagnose { emitMacroError(id, message, at: errorNode, in: context) }
        }

        if let member = expr.as(MemberAccessExprSyntax.self) {
            let name = member.declName.baseName.text
            switch name {
            case "tid": return "LexiconRecordKeyType.tid"
            case "nsid": return "LexiconRecordKeyType.nsid"
            case "any": return "LexiconRecordKeyType.any"
            default:
                fail(
                    "atprotoRecordInvalidKey",
                    "Unsupported LexiconRecordKeyKind '.\(name)'; expected .tid, .nsid, .any, .literal(\"...\"), or .other(\"...\")",
                    at: expr
                )
                return nil
            }
        }
        if let call = expr.as(FunctionCallExprSyntax.self),
           let member = call.calledExpression.as(MemberAccessExprSyntax.self)
        {
            let name = member.declName.baseName.text
            guard (name == "literal" || name == "other"),
                  call.arguments.count == 1,
                  let argExpr = call.arguments.first?.expression,
                  let value = extractStaticStringLiteral(argExpr),
                  !value.isEmpty
            else {
                fail(
                    "atprotoRecordInvalidKey",
                    "Record key '.\(name)(...)' requires a non-empty static string literal",
                    at: expr
                )
                return nil
            }
            return "LexiconRecordKeyType.\(name)(\"\(escapeSwiftString(value))\")"
        }
        fail(
            "atprotoRecordInvalidKey",
            "@ATProtoRecord 'key' must be .tid, .nsid, .any, .literal(\"...\"), or .other(\"...\")",
            at: expr
        )
        return nil
    }

    static func extractProperties(
        from structDecl: StructDeclSyntax,
        config: LexiconObjectConfig,
        in context: some MacroExpansionContext,
        diagnose: Bool = true
    ) -> [LexiconProperty]? {
        func fail(_ id: String, _ message: String, at errorNode: some SyntaxProtocol) {
            if diagnose { emitMacroError(id, message, at: errorNode, in: context) }
        }
        var properties: [LexiconProperty] = []
        var seenWireNames: Set<String> = []
        var hadError = false

        for member in structDecl.memberBlock.members {
            guard let varDecl = member.decl.as(VariableDeclSyntax.self) else { continue }
            if isStaticOrClass(varDecl) { continue }

            let isIndirect = findAttribute(named: "Indirect", in: varDecl.attributes) != nil
            let lexiconKeyAttr = findAttribute(named: "LexiconKey", in: varDecl.attributes)
            let isLet = varDecl.bindingSpecifier.tokenKind == .keyword(.let)

            var customWireName: String?
            if let lexiconKeyAttr {
                if let args = attributeArguments(of: lexiconKeyAttr),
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
                // @Indirect properties are turned into computed properties by IndirectMacro,
                // so treat them as stored fields owned by the struct.
                if !isIndirect && !isStoredBinding(binding) {
                    continue
                }
                guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self) else {
                    fail(
                        "lexiconUnsupportedPattern",
                        "Stored properties in @ATProtoRecord/@ATProtoObject must use simple identifier bindings",
                        at: binding.pattern
                    )
                    hadError = true
                    continue
                }
                guard let typeAnnotation = binding.typeAnnotation else {
                    fail(
                        "lexiconMissingType",
                        "Property '\(pattern.identifier.text)' must have an explicit type annotation",
                        at: binding
                    )
                    hadError = true
                    continue
                }

                let ident = pattern.identifier.trimmedDescription
                let identBare = stripBackticks(ident)

                if config.preserveExtraFields && identBare == "extraFields" {
                    fail(
                        "lexiconDuplicateExtraFields",
                        "'extraFields' is synthesized automatically when preserveExtraFields is true; remove it or pass preserveExtraFields: false",
                        at: binding
                    )
                    hadError = true
                    continue
                }

                if isLet && binding.initializer != nil {
                    fail(
                        "lexiconLetInitializer",
                        "Stored 'let' property '\(identBare)' cannot have an inline initial value because it must be initialized during decoding; use 'var' for a default value or omit the initializer",
                        at: binding
                    )
                    hadError = true
                    continue
                }

                let wireName = customWireName ?? identBare
                if wireName == "$type" {
                    fail(
                        "lexiconReservedWireKey",
                        "Wire key '$type' is reserved for the AT Protocol type discriminator",
                        at: lexiconKeyAttr.map(Syntax.init) ?? Syntax(binding)
                    )
                    hadError = true
                    continue
                }
                if !seenWireNames.insert(wireName).inserted {
                    fail(
                        "lexiconDuplicateWireKey",
                        "Duplicate wire key \"\(wireName)\" in \(structDecl.name.text)",
                        at: lexiconKeyAttr.map(Syntax.init) ?? Syntax(binding)
                    )
                    hadError = true
                    continue
                }

                let reservedCaseNames: Set<String> = ["_petrelDollarType", "_petrelUnknown"]
                let caseName = reservedCaseNames.contains(identBare)
                    ? "_field_\(identBare)"
                    : safeIdentifier(identBare)

                properties.append(
                    LexiconProperty(
                        ident: ident,
                        identBare: identBare,
                        caseName: caseName,
                        wireName: wireName,
                        typeInfo: ParsedTypeInfo(typeAnnotation.type),
                        isBoxed: isIndirect,
                        defaultExpr: binding.initializer?.value.trimmedDescription,
                        isLet: isLet
                    )
                )
            }
        }

        return hadError ? nil : properties
    }

    static func expandMembers(
        structDecl: StructDeclSyntax,
        config: LexiconObjectConfig,
        in context: some MacroExpansionContext
    ) -> [DeclSyntax] {
        guard let properties = extractProperties(from: structDecl, config: config, in: context) else {
            return []
        }

        let access = MacroAccessLevel.of(structDecl).prefix
        let hasBoxed = properties.contains { $0.isBoxed }
        let keepsTag = config.keepsTag
        let hasOptionals = properties.contains { $0.typeInfo.isOptional }
        let usesStrictFlag = hasOptionals

        var decls: [DeclSyntax] = []

        // 1. typeIdentifier & recordKeyType
        decls.append(
            DeclSyntax("\(raw: access)static let typeIdentifier = \"\(raw: escapeSwiftString(config.typeIdentifier))\"")
        )
        if let recordKeyExpr = config.recordKeyExpr {
            decls.append(
                DeclSyntax("\(raw: access)static let recordKeyType: LexiconRecordKeyType = \(raw: recordKeyExpr)")
            )
        }

        // 2. extraFields & wireTypeTag storage
        if config.preserveExtraFields {
            decls.append(
                DeclSyntax("\(raw: access)let extraFields: [String: ATProtoData]")
            )
        }
        if keepsTag {
            decls.append(
                DeclSyntax("private let wireTypeTag: String?")
            )
        }

        // 3. Public memberwise initializer with defaults
        decls.append(buildMemberwiseInit(properties: properties, config: config, access: access))

        // 4. Direct-storage private initializer (when boxed or keeping wireTypeTag)
        if keepsTag || hasBoxed {
            decls.append(buildDirectStorageInit(properties: properties, config: config))
        }

        // 5. Foundation Codable & _LexiconObjectCodable
        decls.append(buildFoundationInitFromDecoder(access: access))
        decls.append(
            buildLexiconContainerInit(
                properties: properties,
                config: config,
                access: access,
                usesStrictFlag: usesStrictFlag
            )
        )
        decls.append(
            DeclSyntax(
                """
                \(raw: access)func encode(to encoder: Encoder) throws {
                    try _encode(to: encoder, withTypeTag: nil)
                }
                """
            )
        )
        decls.append(buildFoundationEncode(properties: properties, config: config, access: access))

        // 6. OS 26+ NewCodable (_NewCodableFields, _decodeNewCodable generic + concrete, _encodeNewCodable)
        decls.append(buildNewCodableFieldsEnum(properties: properties, config: config))
        decls.append(
            buildDecodeNewCodable(
                properties: properties,
                config: config,
                access: access,
                usesStrictFlag: usesStrictFlag
            )
        )
        decls.append(
            buildDecodeNewCodableConcrete(
                properties: properties,
                config: config,
                access: access,
                usesStrictFlag: usesStrictFlag
            )
        )
        decls.append(buildEncodeNewCodable(properties: properties, config: config, access: access))

        // 6b. OS 26+ DAG-CBOR (_decodeDAGCBOR generic + concrete, _encodeDAGCBOR)
        decls.append(
            buildDecodeDAGCBOR(
                properties: properties,
                config: config,
                access: access,
                usesStrictFlag: usesStrictFlag
            )
        )
        decls.append(
            buildDecodeDAGCBORConcrete(
                properties: properties,
                config: config,
                access: access,
                usesStrictFlag: usesStrictFlag
            )
        )
        if config.preserveExtraFields {
            decls.append(
                buildEncodeDAGCBORWithExtraFields(
                    properties: properties,
                    config: config
                )
            )
        }
        decls.append(buildEncodeDAGCBOR(properties: properties, config: config, access: access))

        // 7. Hashable, Equatable, ATProtocolValue.isEqual(to:)
        decls.append(buildHashInto(properties: properties, config: config, access: access))
        decls.append(buildIsEqual(properties: properties, config: config, access: access))
        decls.append(buildEqualityOperator(properties: properties, config: config, access: access))

        // 8. Canonical DAG-CBOR toCBORValue()
        decls.append(buildToCBORValue(properties: properties, config: config, access: access))

        // 9. knownFieldKeys, hasValue(forField:), CodingKeys
        if config.preserveExtraFields {
            let keysList = (["\"$type\""] + properties.map { "\"\(escapeSwiftString($0.wireName))\"" }).joined(separator: ", ")
            decls.append(
                DeclSyntax("private static let knownFieldKeys: Swift.Set<String> = [\(raw: keysList)]")
            )
            decls.append(buildHasValueHelper(properties: properties, config: config))
        }
        decls.append(buildCodingKeysEnum(properties: properties, config: config))

        return decls
    }

    static func expandExtensions(
        of type: some TypeSyntaxProtocol,
        structDecl: StructDeclSyntax,
        in context: some MacroExpansionContext
    ) -> [ExtensionDeclSyntax] {
        let access = MacroAccessLevel.of(structDecl).prefix
        let existing = existingConformanceNames(of: structDecl)

        let unconditionalProtocols = [
            "ATProtocolValue",
            "ATProtocolCodable",
            "_LexiconObjectCodable",
            "_PetrelFastJSONCodable",
            "_PetrelFastDAGCBORCodable",
            "Equatable",
            "Hashable",
            "Sendable",
        ].filter { !existing.contains($0) }

        var extensions: [ExtensionDeclSyntax] = []

        let inheritanceClause = unconditionalProtocols.isEmpty
            ? ""
            : ": " + unconditionalProtocols.joined(separator: ", ")

        let fastCodableExt: DeclSyntax = """
        extension \(type.trimmed)\(raw: inheritanceClause) {
            \(raw: access)static func _petrelFastDecodeJSON(from data: _PetrelMacroData) throws -> Self? {
                if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                    return try PetrelJSON.decodeNewCodable(Self.self, from: data)
                }
                return nil
            }

            \(raw: access)func _petrelFastEncodeJSON() throws -> _PetrelMacroData? {
                if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                    return try PetrelJSON.encodeNewCodable(self)
                }
                return nil
            }

            \(raw: access)static func _petrelFastDecodeDAGCBOR(from bytes: RawSpan) throws -> Self? {
                if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                    return try PetrelDAGCBOR.decodeNewCodable(Self.self, from: bytes)
                }
                return nil
            }

            \(raw: access)func _petrelFastEncodeDAGCBOR() throws -> _PetrelMacroData? {
                if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                    return try PetrelDAGCBOR.encodeNewCodable(self)
                }
                return nil
            }
        }
        """
        if let ext = fastCodableExt.as(ExtensionDeclSyntax.self) {
            extensions.append(ext)
        }

        if !existing.contains("_LexiconObjectNewCodable") {
            let ncExt: DeclSyntax = """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            extension \(type.trimmed): _LexiconObjectNewCodable {}
            """
            if let ext = ncExt.as(ExtensionDeclSyntax.self) {
                extensions.append(ext)
            }
        }

        if !existing.contains("_LexiconObjectCBORCodable") {
            let cborExt: DeclSyntax = """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            extension \(type.trimmed): _LexiconObjectCBORCodable {}
            """
            if let ext = cborExt.as(ExtensionDeclSyntax.self) {
                extensions.append(ext)
            }
        }

        return extensions
    }

    // MARK: - Individual Member Builders

    private static func buildMemberwiseInit(
        properties: [LexiconProperty],
        config: LexiconObjectConfig,
        access: String
    ) -> DeclSyntax {
        var params: [String] = []
        var bodyLines: [String] = []

        for prop in properties {
            let defaultSuffix: String
            if let explicitDefault = prop.defaultExpr {
                defaultSuffix = " = \(explicitDefault)"
            } else if prop.typeInfo.isOptional {
                defaultSuffix = " = nil"
            } else {
                defaultSuffix = ""
            }
            params.append("\(prop.ident): \(prop.typeInfo.originalType)\(defaultSuffix)")
            bodyLines.append(prop.assignExpr(prop.ident, optionalValue: prop.typeInfo.isOptional))
        }

        if config.preserveExtraFields {
            params.append("extraFields: [String: ATProtoData] = [:]")
            bodyLines.append("self.extraFields = extraFields")
        }
        if config.keepsTag {
            bodyLines.append("self.wireTypeTag = nil")
        }

        let paramList = params.joined(separator: ",\n    ")
        let body = bodyLines.joined(separator: "\n    ")
        if params.isEmpty {
            return DeclSyntax(
                """
                \(raw: access)init() {
                    \(raw: body)
                }
                """
            )
        }
        return DeclSyntax(
            """
            \(raw: access)init(
                \(raw: paramList)
            ) {
                \(raw: body)
            }
            """
        )
    }

    private static func buildDirectStorageInit(
        properties: [LexiconProperty],
        config: LexiconObjectConfig
    ) -> DeclSyntax {
        var params: [String] = []
        var bodyLines: [String] = []

        for prop in properties {
            if prop.isBoxed {
                let opt = prop.typeInfo.isOptional ? "?" : ""
                params.append("\(prop.ident): IndirectBox<\(prop.typeInfo.unwrappedType)>\(opt)")
                bodyLines.append("self._\(prop.identBare) = \(prop.ident)")
            } else {
                params.append("\(prop.ident): \(prop.typeInfo.originalType)")
                bodyLines.append("self.\(prop.ident) = \(prop.ident)")
            }
        }
        if config.preserveExtraFields {
            params.append("extraFields: [String: ATProtoData]")
            bodyLines.append("self.extraFields = extraFields")
        }
        if config.keepsTag {
            params.append("_wireTypeTag: String?")
            bodyLines.append("self.wireTypeTag = _wireTypeTag")
        } else {
            params.append("_petrelDirectStorage _: ()")
        }

        let paramList = params.joined(separator: ",\n    ")
        let body = bodyLines.joined(separator: "\n    ")
        return DeclSyntax(
            """
            private init(
                \(raw: paramList)
            ) {
                \(raw: body)
            }
            """
        )
    }

    private static func buildFoundationInitFromDecoder(access: String) -> DeclSyntax {
        DeclSyntax(
            """
            @_optimize(size)
            \(raw: access)init(from decoder: Decoder) throws {
                let strict = decoder.isATProtoStrictDecoding
                if let unionDecoder = decoder as? ATProtoUnionMemberDecoder {
                    self = try .init(
                        _lexiconContainer: unionDecoder._baseContainer(keyedBy: LexiconCodingKey.self),
                        strict: strict,
                        hidingTypeTag: true
                    )
                } else {
                    self = try .init(
                        _lexiconContainer: decoder.container(keyedBy: LexiconCodingKey.self),
                        strict: strict,
                        hidingTypeTag: false
                    )
                }
            }
            """
        )
    }

    private static func buildLexiconContainerInit(
        properties: [LexiconProperty],
        config: LexiconObjectConfig,
        access: String,
        usesStrictFlag: Bool
    ) -> DeclSyntax {
        let usesContainer = !properties.isEmpty || config.preserveExtraFields
        let containerParam = usesContainer ? "container" : "_"
        let strictParam = usesStrictFlag ? "strict" : "strict _"
        let hidingParam = config.keepsTag ? "hidingTypeTag" : "hidingTypeTag _"
        let keepsMalformed = config.preserveExtraFields && properties.contains { $0.typeInfo.isOptional }

        var bodyLines: [String] = []
        if keepsMalformed {
            bodyLines.append("var malformedFields: Swift.Set<String> = []")
        }

        for prop in properties {
            let escapedWire = escapeSwiftString(prop.wireName)
            if prop.typeInfo.isOptional {
                let decodeStmt: String
                if prop.typeInfo.isTriState, let wrapped = prop.typeInfo.triStateWrappedType {
                    decodeStmt = """
                    if container.contains("\(escapedWire)") {
                        if try container.decodeNil(forKey: "\(escapedWire)") {
                            \(prop.assignExpr("\(prop.typeInfo.unwrappedType).null"))
                        } else {
                            \(prop.assignExpr("\(prop.typeInfo.unwrappedType).value(try container.decode(\(wrapped).self, forKey: \"\(escapedWire)\"))"))
                        }
                    } else {
                        \(prop.assignNilExpr)
                    }
                    """
                } else {
                    let expr: String
                    if prop.typeInfo.isStringArray {
                        expr = "try container.decodeIfPresent(_LexiconStringArray.self, forKey: \"\(escapedWire)\", rejectingNull: strict)?.values"
                    } else if prop.typeInfo.isIntArray {
                        expr = "try container.decodeIfPresent(_LexiconIntArray.self, forKey: \"\(escapedWire)\", rejectingNull: strict)?.values"
                    } else {
                        expr = "try container.decodeIfPresent(\(prop.typeInfo.unwrappedType).self, forKey: \"\(escapedWire)\", rejectingNull: strict)"
                    }
                    decodeStmt = prop.assignExpr(expr, optionalValue: true)
                }

                var catchLines = [
                    "guard !strict else { throw error }",
                    "_LexiconDecodeDiagnostics.optionalPropertyDegraded(\"\(escapedWire)\", error)",
                    prop.assignNilExpr,
                ]
                if keepsMalformed {
                    catchLines.append("malformedFields.insert(\"\(escapedWire)\")")
                }

                bodyLines.append(
                    """
                    do {
                        \(decodeStmt)
                    } catch {
                        \(catchLines.joined(separator: "\n    "))
                    }
                    """
                )
            } else {
                let expr: String
                if prop.typeInfo.isStringArray {
                    expr = "try container.decode(_LexiconStringArray.self, forKey: \"\(escapedWire)\").values"
                } else if prop.typeInfo.isIntArray {
                    expr = "try container.decode(_LexiconIntArray.self, forKey: \"\(escapedWire)\").values"
                } else {
                    expr = "try container.decode(\(prop.typeInfo.unwrappedType).self, forKey: \"\(escapedWire)\")"
                }
                bodyLines.append(prop.assignExpr(expr))
            }
        }

        if config.preserveExtraFields {
            if keepsMalformed {
                bodyLines.append(
                    "self.extraFields = try ATProtoData._decodeExtraFields(from: container, knownKeys: Self.knownFieldKeys, keepingMalformed: malformedFields)"
                )
            } else {
                bodyLines.append(
                    "self.extraFields = try ATProtoData._decodeExtraFields(from: container, knownKeys: Self.knownFieldKeys)"
                )
            }
        }
        if config.keepsTag {
            bodyLines.append(
                "self.wireTypeTag = ATProtoData._decodeTypeTag(from: container, hidingTypeTag: hidingTypeTag)"
            )
        }

        let body = bodyLines.joined(separator: "\n    ")
        return DeclSyntax(
            """
            @_optimize(size)
            \(raw: access)init(
                _lexiconContainer \(raw: containerParam): KeyedDecodingContainer<LexiconCodingKey>,
                \(raw: strictParam): Bool,
                \(raw: hidingParam): Bool
            ) throws {
                \(raw: body)
            }
            """
        )
    }

    private static func buildFoundationEncode(
        properties: [LexiconProperty],
        config: LexiconObjectConfig,
        access: String
    ) -> DeclSyntax {
        let typeTagParam = config.isRecord ? "withTypeTag _: String?" : "withTypeTag typeTag: String?"
        var bodyLines: [String] = []

        bodyLines.append("var container = encoder.container(keyedBy: CodingKeys.self)")

        if config.isRecord {
            bodyLines.append("try container.encode(Self.typeIdentifier, forKey: ._petrelDollarType)")
        }

        for prop in properties {
            if prop.typeInfo.isOptional {
                bodyLines.append(
                    """
                    if let value = \(prop.readExpr()) {
                        try container.encode(value, forKey: .\(prop.caseName))
                    }
                    """
                )
            } else {
                bodyLines.append("try container.encode(\(prop.readExpr()), forKey: .\(prop.caseName))")
            }
        }

        if config.preserveExtraFields {
            bodyLines.append(
                """
                if !self.extraFields.isEmpty {
                    try ATProtoData.encodeExtraFields(self.extraFields, to: encoder, unlessSet: hasValue(forField:))
                }
                """
            )
        }

        if config.keepsTag {
            bodyLines.append(
                """
                if let tag = typeTag ?? self.wireTypeTag {
                    try container.encode(tag, forKey: ._petrelDollarType)
                }
                """
            )
        } else if !config.isRecord {
            bodyLines.append(
                """
                if let typeTag {
                    try container.encode(typeTag, forKey: ._petrelDollarType)
                }
                """
            )
        }

        let body = bodyLines.joined(separator: "\n    ")
        return DeclSyntax(
            """
            @_optimize(size)
            \(raw: access)func _encode(to encoder: Encoder, \(raw: typeTagParam)) throws {
                \(raw: body)
            }
            """
        )
    }

    private static func buildNewCodableFieldsEnum(
        properties: [LexiconProperty],
        config: LexiconObjectConfig
    ) -> DeclSyntax {
        var cases: [String] = properties.map { "case \($0.caseName)" }
        cases.append("case _petrelDollarType")
        cases.append("case _petrelUnknown")

        var staticStringCases: [String] = properties.map {
            "case .\($0.caseName): \"\(escapeSwiftString($0.wireName))\""
        }
        staticStringCases.append("case ._petrelDollarType: \"$type\"")
        staticStringCases.append("case ._petrelUnknown: \"$petrelUnknownField\"")

        let allKeysJSONSafe = properties.allSatisfy { isJSONSafeWireKey($0.wireName) }
        let conformance = fieldEnumConformance(allKeysJSONSafe: allKeysJSONSafe)

        var lookupEntries = properties.map { (wireName: $0.wireName, caseName: $0.caseName) }
        lookupEntries.append((wireName: "$type", caseName: "_petrelDollarType"))
        let fieldRawBytesMethod = renderPackedFieldRawBytesMethod(
            entries: lookupEntries,
            fieldTypeName: "_NewCodableFields",
            unknownCase: "_petrelUnknown"
        )

        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            private enum _NewCodableFields: \(raw: conformance) {
                \(raw: cases.joined(separator: "\n    "))

                @_transparent
                var staticString: StaticString {
                    switch self {
                    \(raw: staticStringCases.joined(separator: "\n        "))
                    }
                }

                \(raw: fieldRawBytesMethod)
            }
            """
        )
    }

    private static func seenVarName(bitIndex: Int, totalBits: Int) -> String {
        totalBits > 64 ? "_ncSeen\(bitIndex / 64)" : "_ncSeen"
    }

    private static func buildDecodeNewCodable(
        properties: [LexiconProperty],
        config: LexiconObjectConfig,
        access: String,
        usesStrictFlag: Bool
    ) -> DeclSyntax {
        let keepsTag = config.keepsTag
        let hasBoxed = properties.contains { $0.isBoxed }
        let hidingParam = keepsTag ? "hidingTypeTag: Bool" : "hidingTypeTag _: Bool"
        let totalSeenBits = properties.count + (keepsTag ? 1 : 0)

        var setupLines: [String] = []
        for prop in properties {
            if prop.isBoxed {
                setupLines.append("var _nc_\(prop.identBare): IndirectBox<\(prop.typeInfo.unwrappedType)>?")
            } else {
                setupLines.append("var _nc_\(prop.identBare): \(prop.typeInfo.unwrappedType)?")
            }
        }
        if config.preserveExtraFields {
            setupLines.append("var _ncExtraFields: [String: ATProtoData] = [:]")
        }
        if keepsTag {
            setupLines.append("var _ncWireTypeTag: String?")
        }
        if totalSeenBits > 64 {
            let wordCount = (totalSeenBits + 63) / 64
            for w in 0 ..< wordCount {
                setupLines.append("var _ncSeen\(w): UInt64 = 0")
            }
        } else if totalSeenBits > 32 {
            setupLines.append("var _ncSeen: UInt64 = 0")
        } else if totalSeenBits > 0 {
            setupLines.append("var _ncSeen: UInt32 = 0")
        }
        setupLines.append("var _field: _NewCodableFields = ._petrelUnknown")
        if config.preserveExtraFields {
            setupLines.append("var _ncUnknownKey: String?")
        }

        var fieldDecodeLines = ["_field = try fieldDecoder.decode(_NewCodableFields.self)"]
        if config.preserveExtraFields {
            fieldDecodeLines.append(
                """
                if _field == ._petrelUnknown {
                    _ncUnknownKey = try fieldDecoder.decode(_PetrelRawKeyField.self).key
                }
                """
            )
        }

        var switchCases: [String] = []
        for (idx, prop) in properties.enumerated() {
            let sVar = seenVarName(bitIndex: idx, totalBits: totalSeenBits)
            let sBit = idx % 64
            let escapedWire = escapeSwiftString(prop.wireName)
            let boxMap = prop.isBoxed ? ".map(IndirectBox.init)" : ""
            let decodeBody: String

            if prop.typeInfo.isData {
                if prop.typeInfo.isOptional {
                    let degradeExtra = config.preserveExtraFields
                        ? "extraFields: &_ncExtraFields"
                        : ""
                    if config.preserveExtraFields {
                        decodeBody = """
                        if try valueDecoder.decodeNil() {
                            if strict {
                                throw CodingError.dataCorrupted(at: valueDecoder.codingPath, debugDescription: "Property '\(escapedWire)' must not be null")
                            }
                            _nc_\(prop.identBare) = nil
                        } else {
                            switch valueDecoder.tryDecode({ d throws(CodingError.Decoding) -> _PetrelMacroData in
                                let b64 = try d.decode(String.self)
                                guard let rawData = _PetrelMacroData(base64Encoded: b64) else {
                                    throw CodingError.dataCorrupted(at: d.codingPath, debugDescription: "Invalid base64 data for '\(escapedWire)'")
                                }
                                return rawData
                            }) {
                            case let .success(rawData):
                                if !_ncExtraFields.isEmpty { _ncExtraFields.removeValue(forKey: "\(escapedWire)") }
                                _nc_\(prop.identBare) = \(prop.isBoxed ? "IndirectBox(rawData)" : "rawData")
                            case let .failure(err):
                                if strict { throw err }
                                _LexiconDecodeDiagnostics.optionalPropertyDegraded("\(escapedWire)", err)
                                if case let .success(raw) = valueDecoder.tryDecode({ d throws(CodingError.Decoding) in
                                    try ATProtoData.decode(from: &d)
                                }) {
                                    _ncExtraFields["\(escapedWire)"] = raw
                                }
                                _nc_\(prop.identBare) = nil
                            }
                        }
                        """
                    } else {
                        _ = degradeExtra
                        decodeBody = """
                        if try valueDecoder.decodeNil() {
                            if strict {
                                throw CodingError.dataCorrupted(at: valueDecoder.codingPath, debugDescription: "Property '\(escapedWire)' must not be null")
                            }
                            _nc_\(prop.identBare) = nil
                        } else {
                            switch valueDecoder.tryDecode({ d throws(CodingError.Decoding) -> _PetrelMacroData in
                                let b64 = try d.decode(String.self)
                                guard let rawData = _PetrelMacroData(base64Encoded: b64) else {
                                    throw CodingError.dataCorrupted(at: d.codingPath, debugDescription: "Invalid base64 data for '\(escapedWire)'")
                                }
                                return rawData
                            }) {
                            case let .success(rawData):
                                _nc_\(prop.identBare) = \(prop.isBoxed ? "IndirectBox(rawData)" : "rawData")
                            case let .failure(err):
                                if strict { throw err }
                                _LexiconDecodeDiagnostics.optionalPropertyDegraded("\(escapedWire)", err)
                                _nc_\(prop.identBare) = nil
                            }
                        }
                        """
                    }
                } else {
                    decodeBody = """
                    let b64 = try valueDecoder.decode(String.self)
                    guard let rawData = _PetrelMacroData(base64Encoded: b64) else {
                        throw CodingError.dataCorrupted(at: valueDecoder.codingPath, debugDescription: "Invalid base64 data for '\(escapedWire)'")
                    }
                    _nc_\(prop.identBare) = \(prop.isBoxed ? "IndirectBox(rawData)" : "rawData")
                    """
                }
            } else if prop.typeInfo.isTriState {
                if prop.typeInfo.isOptional {
                    if config.preserveExtraFields {
                        decodeBody = "_nc_\(prop.identBare) = try _LexiconNewCodableHelpers.decodeOptionalTriState(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &valueDecoder, strict: strict, extraFields: &_ncExtraFields)\(boxMap)"
                    } else {
                        decodeBody = "_nc_\(prop.identBare) = try _LexiconNewCodableHelpers.decodeOptionalTriStateNoExtra(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &valueDecoder, strict: strict)\(boxMap)"
                    }
                } else {
                    decodeBody = "_nc_\(prop.identBare) = \(prop.isBoxed ? "IndirectBox(" : "")try valueDecoder.decode(\(prop.typeInfo.unwrappedType).self)\(prop.isBoxed ? ")" : "")"
                }
            } else if prop.typeInfo.isOptional {
                if config.preserveExtraFields {
                    let helper = prop.typeInfo.isNullAware ? "decodeOptionalNullAware" : "decodeOptionalLenient"
                    decodeBody = "_nc_\(prop.identBare) = try _LexiconNewCodableHelpers.\(helper)(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &valueDecoder, strict: strict, rejectingNull: true, extraFields: &_ncExtraFields)\(boxMap)"
                } else {
                    let helper = prop.typeInfo.isNullAware ? "decodeOptionalNullAwareNoExtra" : "decodeOptionalLenientNoExtra"
                    decodeBody = "_nc_\(prop.identBare) = try _LexiconNewCodableHelpers.\(helper)(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &valueDecoder, strict: strict, rejectingNull: true)\(boxMap)"
                }
            } else {
                decodeBody = "_nc_\(prop.identBare) = \(prop.isBoxed ? "IndirectBox(" : "")try valueDecoder.decode(\(prop.typeInfo.unwrappedType).self)\(prop.isBoxed ? ")" : "")"
            }

            switchCases.append(
                """
                case .\(prop.caseName):
                    if (\(sVar) & (1 << \(sBit))) != 0 { return }
                    \(sVar) |= 1 << \(sBit)
                    \(decodeBody)
                """
            )
        }

        if keepsTag {
            let dtVar = seenVarName(bitIndex: properties.count, totalBits: totalSeenBits)
            let dtBit = properties.count % 64
            switchCases.append(
                """
                case ._petrelDollarType:
                    if !hidingTypeTag {
                        if (\(dtVar) & (1 << \(dtBit))) != 0 { return }
                        \(dtVar) |= 1 << \(dtBit)
                        _ncWireTypeTag = _LexiconNewCodableHelpers.decodeWireTypeTag(from: &valueDecoder)
                    }
                """
            )
        } else {
            switchCases.append(
                """
                case ._petrelDollarType:
                    break
                """
            )
        }

        if config.preserveExtraFields {
            switchCases.append(
                """
                case ._petrelUnknown:
                    guard let _ncKey = _ncUnknownKey else {
                        throw CodingError.dataCorrupted(at: valueDecoder.codingPath, debugDescription: "Unknown field value arrived without its key")
                    }
                    if _ncExtraFields.index(forKey: _ncKey) == nil {
                        _ncExtraFields[_ncKey] = try ATProtoData._decodeExtraFieldValue(from: &valueDecoder)
                    } else {
                        _PetrelPureDecodeScope.markImpure()
                    }
                """
            )
        } else {
            switchCases.append(
                """
                case ._petrelUnknown:
                    break
                """
            )
        }

        var requiredChecks: [String] = []
        for prop in properties where !prop.typeInfo.isOptional {
            let escapedWire = escapeSwiftString(prop.wireName)
            requiredChecks.append(
                """
                guard let _nc_\(prop.identBare) else {
                    try _LexiconNewCodableHelpers.throwMissingRequiredField("\(escapedWire)", at: structDecoder.codingPath)
                }
                """
            )
        }

        var initArgs: [String] = properties.map { "\($0.identBare): _nc_\($0.identBare)" }
        if config.preserveExtraFields {
            initArgs.append("extraFields: _ncExtraFields")
        }
        if keepsTag {
            initArgs.append("_wireTypeTag: _ncWireTypeTag")
        } else if hasBoxed {
            initArgs.append("_petrelDirectStorage: ()")
        }

        let strictLine = usesStrictFlag ? "let strict = _PetrelNewCodableStrictScope.isStrict\n    " : ""
        let constructExpr = initArgs.isEmpty ? "Self()" : "Self(\(initArgs.joined(separator: ", ")))"
        let valParam = (properties.isEmpty && !keepsTag && !config.preserveExtraFields) ? "_" : "valueDecoder"

        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            @inline(never)
            @_optimize(size)
            \(raw: access)static func _decodeNewCodable<D: JSONDecoderProtocol & ~Escapable>(
                from decoder: inout D,
                \(raw: hidingParam)
            ) throws(CodingError.Decoding) -> Self {
                \(raw: strictLine)return try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
                    \(raw: setupLines.joined(separator: "\n        "))
                    try structDecoder._decodeEachFieldCompact { fieldDecoder throws(CodingError.Decoding) in
                        \(raw: fieldDecodeLines.joined(separator: "\n            "))
                    } andValue: { \(raw: valParam) throws(CodingError.Decoding) in
                        switch _field {
                        \(raw: switchCases.joined(separator: "\n            "))
                        }
                    }
                    \(raw: requiredChecks.joined(separator: "\n        "))
                    return \(raw: constructExpr)
                }
            }
            """
        )
    }

    private static func fastDecodeExprForProperty(
        _ prop: LexiconProperty,
        preserveExtraFields: Bool
    ) -> String {
        let escapedWire = escapeSwiftString(prop.wireName)
        let boxMap = prop.isBoxed ? ".map(IndirectBox.init)" : ""
        if prop.typeInfo.isData {
            if prop.typeInfo.isOptional {
                if preserveExtraFields {
                    return "_nc_\(prop.identBare) = try _LexiconNewCodableHelpers.decodeOptionalDataFast(name: \"\(escapedWire)\", from: &_d, cursor: &_c, strict: strict, extraFields: &_ncExtraFields)\(boxMap)"
                }
                return "_nc_\(prop.identBare) = try _LexiconNewCodableHelpers.decodeOptionalDataNoExtraFast(name: \"\(escapedWire)\", from: &_d, cursor: &_c, strict: strict)\(boxMap)"
            }
            return "_nc_\(prop.identBare) = \(prop.isBoxed ? "IndirectBox(" : "")try _LexiconNewCodableHelpers.decodeRequiredDataFast(name: \"\(escapedWire)\", from: &_d)\(prop.isBoxed ? ")" : "")"
        }
        if prop.typeInfo.isTriState {
            if prop.typeInfo.isOptional {
                if preserveExtraFields {
                    return "_nc_\(prop.identBare) = try _LexiconNewCodableHelpers.decodeOptionalTriStateFast(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &_d, cursor: &_c, strict: strict, extraFields: &_ncExtraFields)\(boxMap)"
                }
                return "_nc_\(prop.identBare) = try _LexiconNewCodableHelpers.decodeOptionalTriStateNoExtraFast(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &_d, cursor: &_c, strict: strict)\(boxMap)"
            }
            return "_nc_\(prop.identBare) = \(prop.isBoxed ? "IndirectBox(" : "")try _d.decode(\(prop.typeInfo.unwrappedType).self)\(prop.isBoxed ? ")" : "")"
        }
        if prop.typeInfo.isOptional {
            if preserveExtraFields {
                let helper = prop.typeInfo.isNullAware ? "decodeOptionalNullAwareFast" : "decodeOptionalLenientFast"
                return "_nc_\(prop.identBare) = try _LexiconNewCodableHelpers.\(helper)(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &_d, cursor: &_c, strict: strict, rejectingNull: true, extraFields: &_ncExtraFields)\(boxMap)"
            }
            let helper = prop.typeInfo.isNullAware ? "decodeOptionalNullAwareNoExtraFast" : "decodeOptionalLenientNoExtraFast"
            return "_nc_\(prop.identBare) = try _LexiconNewCodableHelpers.\(helper)(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &_d, cursor: &_c, strict: strict, rejectingNull: true)\(boxMap)"
        }
        if !prop.isBoxed && isTrySpecPrimitiveType(prop.typeInfo.unwrappedType) {
            return "try _d._decodeField(into: &_nc_\(prop.identBare))"
        }
        return "_nc_\(prop.identBare) = \(prop.isBoxed ? "IndirectBox(" : "")try _d.decode(\(prop.typeInfo.unwrappedType).self)\(prop.isBoxed ? ")" : "")"
    }

    private static func buildDecodeNewCodableConcrete(
        properties: [LexiconProperty],
        config: LexiconObjectConfig,
        access: String,
        usesStrictFlag: Bool
    ) -> DeclSyntax {
        let keepsTag = config.keepsTag
        let hasBoxed = properties.contains { $0.isBoxed }
        let hidingParam = keepsTag ? "hidingTypeTag: Bool" : "hidingTypeTag _: Bool"
        let totalSeenBits = properties.count + (keepsTag ? 1 : 0)

        var setupLines: [String] = []
        for prop in properties {
            if prop.isBoxed {
                setupLines.append("var _nc_\(prop.identBare): IndirectBox<\(prop.typeInfo.unwrappedType)>?")
            } else {
                setupLines.append("var _nc_\(prop.identBare): \(prop.typeInfo.unwrappedType)?")
            }
        }
        if config.preserveExtraFields {
            setupLines.append("var _ncExtraFields: [String: ATProtoData] = [:]")
        }
        if keepsTag {
            setupLines.append("var _ncWireTypeTag: String?")
        }
        if totalSeenBits > 64 {
            let wordCount = (totalSeenBits + 63) / 64
            for w in 0 ..< wordCount {
                setupLines.append("var _ncSeen\(w): UInt64 = 0")
            }
        } else if totalSeenBits > 32 {
            setupLines.append("var _ncSeen: UInt64 = 0")
        } else if totalSeenBits > 0 {
            setupLines.append("var _ncSeen: UInt32 = 0")
        }

        // Speculative wire-order fast path (zero _readFieldKey, zero switch dispatch)
        var specLines: [String] = []
        if !properties.isEmpty && properties.count <= 24 {
            if keepsTag {
                let dtVar = seenVarName(bitIndex: properties.count, totalBits: totalSeenBits)
                let dtBit = properties.count % 64
                specLines.append(
                    """
                    if _d._tryMatchSpecKey("\\"$type\\":", cursor: _c) {
                        if !hidingTypeTag {
                            \(dtVar) |= 1 << \(dtBit)
                            _ncWireTypeTag = try _LexiconNewCodableHelpers.decodeWireTypeTagFast(from: &_d, cursor: &_c)
                        } else {
                            try _d._skipUnknownValue(&_c)
                        }
                        _c.hasMore = try _d._advanceObjectField(&_c)
                        if !_c.hasMore { break spec }
                    }
                    """
                )
            } else {
                specLines.append(
                    """
                    if _d._tryMatchSpecKey("\\"$type\\":", cursor: _c) {
                        try _d._skipUnknownValue(&_c)
                        _c.hasMore = try _d._advanceObjectField(&_c)
                        if !_c.hasMore { break spec }
                    }
                    """
                )
            }

            for (idx, prop) in properties.enumerated() {
                if !isJSONSafeWireKey(prop.wireName) {
                    specLines.append("break spec")
                    break
                }
                let escapedWire = escapeSwiftString(prop.wireName)
                let sVar = seenVarName(bitIndex: idx, totalBits: totalSeenBits)
                let sBit = idx % 64

                if !prop.typeInfo.isOptional {
                    if !prop.isBoxed && !prop.typeInfo.isData && !prop.typeInfo.isTriState && isTrySpecPrimitiveType(prop.typeInfo.unwrappedType) {
                        specLines.append(
                            """
                            if try _d._trySpecField("\\"\(escapedWire)\\":", into: &_nc_\(prop.identBare), cursor: &_c) {
                                \(sVar) |= 1 << \(sBit)
                                if !_c.hasMore { break spec }
                            } else {
                                break spec
                            }
                            """
                        )
                    } else {
                        let decodeExpr = fastDecodeExprForProperty(prop, preserveExtraFields: config.preserveExtraFields)
                        specLines.append(
                            """
                            if _d._tryMatchSpecKey("\\"\(escapedWire)\\":", cursor: _c) {
                                \(sVar) |= 1 << \(sBit)
                                \(decodeExpr)
                                _c.hasMore = try _d._advanceObjectField(&_c)
                                if !_c.hasMore { break spec }
                            } else {
                                break spec
                            }
                            """
                        )
                    }
                } else if !prop.isBoxed && !prop.typeInfo.isData && !prop.typeInfo.isTriState && !prop.typeInfo.isNullAware {
                    if config.preserveExtraFields {
                        specLines.append(
                            """
                            if try _LexiconNewCodableHelpers.trySpecOptionalLenientFast("\\"\(escapedWire)\\":", \(prop.typeInfo.unwrappedType).self, name: "\(escapedWire)", into: &_nc_\(prop.identBare), from: &_d, cursor: &_c, strict: strict, rejectingNull: true, extraFields: &_ncExtraFields) {
                                \(sVar) |= 1 << \(sBit)
                                if !_c.hasMore { break spec }
                            }
                            """
                        )
                    } else {
                        specLines.append(
                            """
                            if try _LexiconNewCodableHelpers.trySpecOptionalLenientNoExtraFast("\\"\(escapedWire)\\":", \(prop.typeInfo.unwrappedType).self, name: "\(escapedWire)", into: &_nc_\(prop.identBare), from: &_d, cursor: &_c, strict: strict, rejectingNull: true) {
                                \(sVar) |= 1 << \(sBit)
                                if !_c.hasMore { break spec }
                            }
                            """
                        )
                    }
                } else {
                    let decodeExpr = fastDecodeExprForProperty(prop, preserveExtraFields: config.preserveExtraFields)
                    specLines.append(
                        """
                        if _d._tryMatchSpecKey("\\"\(escapedWire)\\":", cursor: _c) {
                            \(sVar) |= 1 << \(sBit)
                            \(decodeExpr)
                            _c.hasMore = try _d._advanceObjectField(&_c)
                            if !_c.hasMore { break spec }
                        }
                        """
                    )
                }
            }
        }

        // Packed-UInt64 pull loop for out-of-order, extraFields, duplicates, or large structs
        var switchCases: [String] = []
        for (idx, prop) in properties.enumerated() {
            let sVar = seenVarName(bitIndex: idx, totalBits: totalSeenBits)
            let sBit = idx % 64
            let decodeExpr = fastDecodeExprForProperty(prop, preserveExtraFields: config.preserveExtraFields)
            switchCases.append(
                """
                case .\(prop.caseName):
                    if (\(sVar) & (1 << \(sBit))) != 0 {
                        try _d._skipUnknownValue(&_c)
                    } else {
                        \(sVar) |= 1 << \(sBit)
                        \(decodeExpr)
                    }
                """
            )
        }

        if keepsTag {
            let dtVar = seenVarName(bitIndex: properties.count, totalBits: totalSeenBits)
            let dtBit = properties.count % 64
            switchCases.append(
                """
                case ._petrelDollarType:
                    if !hidingTypeTag && (\(dtVar) & (1 << \(dtBit))) == 0 {
                        \(dtVar) |= 1 << \(dtBit)
                        _ncWireTypeTag = try _LexiconNewCodableHelpers.decodeWireTypeTagFast(from: &_d, cursor: &_c)
                    } else {
                        try _d._skipUnknownValue(&_c)
                    }
                """
            )
        } else {
            switchCases.append(
                """
                case ._petrelDollarType:
                    try _d._skipUnknownValue(&_c)
                """
            )
        }

        if config.preserveExtraFields {
            switchCases.append(
                """
                case ._petrelUnknown:
                    try _LexiconNewCodableHelpers.decodeUnknownExtraFieldFast(from: &_d, cursor: &_c, extraFields: &_ncExtraFields)
                """
            )
        } else {
            switchCases.append(
                """
                case ._petrelUnknown:
                    try _d._skipUnknownValue(&_c)
                """
            )
        }

        // Required-field validation: single bitwise mask check when totalSeenBits <= 64 and >= 2 required fields
        let requiredIndexed = properties.enumerated().filter { !$0.element.typeInfo.isOptional }
        let useBitmaskCheck = totalSeenBits <= 64
            && requiredIndexed.count >= 2
            && requiredIndexed.allSatisfy { !$0.element.wireName.contains("\0") }

        var requiredChecks: [String] = []
        if useBitmaskCheck {
            var mask: UInt64 = 0
            for (idx, _) in requiredIndexed {
                mask |= UInt64(1) << UInt64(idx)
            }
            let maxIdx = requiredIndexed.last!.offset
            var tableSlots: [String] = []
            for i in 0 ... maxIdx {
                if !properties[i].typeInfo.isOptional {
                    tableSlots.append(escapeSwiftString(properties[i].wireName))
                } else {
                    tableSlots.append("")
                }
            }
            let maskHex = "0x" + String(mask, radix: 16, uppercase: true)
            let nulTable = tableSlots.joined(separator: "\\0")
            requiredChecks.append(
                """
                if _slowPath((_ncSeen & \(maskHex)) != \(maskHex)) {
                    try _LexiconNewCodableHelpers.throwMissingRequiredField(
                        missingBit: (\(maskHex) & ~_ncSeen).trailingZeroBitCount,
                        nulSeparatedNames: "\(nulTable)",
                        at: _d.codingPath
                    )
                }
                """
            )
        } else {
            for (_, prop) in requiredIndexed {
                let escapedWire = escapeSwiftString(prop.wireName)
                requiredChecks.append(
                    """
                    guard let _nc_\(prop.identBare) else {
                        try _LexiconNewCodableHelpers.throwMissingRequiredField("\(escapedWire)", at: _d.codingPath)
                    }
                    """
                )
            }
        }

        var initArgs: [String] = properties.map { prop in
            if useBitmaskCheck && !prop.typeInfo.isOptional {
                return "\(prop.identBare): _nc_\(prop.identBare).unsafelyUnwrapped"
            }
            return "\(prop.identBare): _nc_\(prop.identBare)"
        }
        if config.preserveExtraFields {
            initArgs.append("extraFields: _ncExtraFields")
        }
        if keepsTag {
            initArgs.append("_wireTypeTag: _ncWireTypeTag")
        } else if hasBoxed {
            initArgs.append("_petrelDirectStorage: ()")
        }

        let strictLine = usesStrictFlag ? "let strict = _PetrelNewCodableStrictScope.isStrict\n    " : ""
        let constructExpr = initArgs.isEmpty ? "Self()" : "Self(\(initArgs.joined(separator: ", ")))"

        let specBlock = specLines.isEmpty
            ? ""
            : """
            if _c.hasMore {
                spec: do {
                    \(specLines.joined(separator: "\n            "))
                }
            }
            """

        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            \(raw: access)static func _decodeNewCodable(
                from decoder: inout JSONParserDecoder,
                \(raw: hidingParam)
            ) throws(CodingError.Decoding) -> Self {
                \(raw: strictLine)return try decoder._decodeStructFast { _d, _c throws(CodingError.Decoding) in
                    \(raw: setupLines.joined(separator: "\n        "))
                    \(raw: specBlock)
                    while _c.hasMore {
                        switch try _d._readFieldKey(_NewCodableFields.self) {
                        \(raw: switchCases.joined(separator: "\n            "))
                        }
                        _c.hasMore = try _d._advanceObjectField(&_c)
                    }
                    \(raw: requiredChecks.joined(separator: "\n        "))
                    return \(raw: constructExpr)
                }
            }
            """
        )
    }

    private static func buildEncodeNewCodable(
        properties: [LexiconProperty],
        config: LexiconObjectConfig,
        access: String
    ) -> DeclSyntax {
        let typeTagParam = config.isRecord ? "withTypeTag _: String?" : "withTypeTag typeTag: String?"
        var lines: [String] = []
        var emittedGuaranteedField = false
        var hadPrecedingOptional = false

        let reserveEstimate = estimateCompactEncodeCapacity(
            wireNames: properties.map(\.wireName),
            includesDollarType: config.isRecord || config.keepsTag,
            typeIdentifierLength: config.typeIdentifier.utf8.count
        )
        let hasAnyOutput = config.isRecord || !properties.isEmpty || config.preserveExtraFields || config.keepsTag || !config.isRecord
        if config.isRecord || !properties.isEmpty {
            lines.append("d._reserveCompactCapacity(\(reserveEstimate))")
        }

        if config.isRecord {
            lines.append("try d._encodePreformatted(\"\\\"$type\\\":\", value: Self.typeIdentifier)")
            emittedGuaranteedField = true
        }

        for prop in properties {
            let wireSafe = isJSONSafeWireKey(prop.wireName)
            let preformatScalar = isPreformattedScalarType(prop.typeInfo.unwrappedType)
            let escapedWire = escapeSwiftString(prop.wireName)
            let canPreformatFirst = wireSafe && preformatScalar && !emittedGuaranteedField && !hadPrecedingOptional && !prop.typeInfo.isOptional
            let canPreformatSubsequent = wireSafe && preformatScalar && emittedGuaranteedField

            if prop.typeInfo.isData {
                if prop.typeInfo.isOptional {
                    if canPreformatSubsequent {
                        lines.append(
                            """
                            if let value = \(prop.readExpr()) {
                                try d._encodePreformatted(",\\"\(escapedWire)\\":", value: value.base64EncodedString())
                            }
                            """
                        )
                    } else {
                        lines.append(
                            """
                            if let value = \(prop.readExpr()) {
                                try d.encode(field: _NewCodableFields.\(prop.caseName), value: value.base64EncodedString())
                            }
                            """
                        )
                    }
                    hadPrecedingOptional = true
                } else {
                    if canPreformatFirst {
                        lines.append("try d._encodePreformatted(\"\\\"\(escapedWire)\\\":\", value: \(prop.readExpr()).base64EncodedString())")
                    } else if canPreformatSubsequent {
                        lines.append("try d._encodePreformatted(\",\\\"\(escapedWire)\\\":\", value: \(prop.readExpr()).base64EncodedString())")
                    } else {
                        lines.append("try d.encode(field: _NewCodableFields.\(prop.caseName), value: \(prop.readExpr()).base64EncodedString())")
                    }
                    emittedGuaranteedField = true
                }
            } else if prop.typeInfo.isOptional {
                if canPreformatSubsequent {
                    lines.append(
                        """
                        if let value = \(prop.readExpr()) {
                            try d._encodePreformatted(",\\"\(escapedWire)\\":", value: value)
                        }
                        """
                    )
                } else {
                    lines.append(
                        """
                        if let value = \(prop.readExpr()) {
                            try d.encode(field: _NewCodableFields.\(prop.caseName), value: value)
                        }
                        """
                    )
                }
                hadPrecedingOptional = true
            } else {
                if canPreformatFirst {
                    lines.append("try d._encodePreformatted(\"\\\"\(escapedWire)\\\":\", value: \(prop.readExpr()))")
                } else if canPreformatSubsequent {
                    lines.append("try d._encodePreformatted(\",\\\"\(escapedWire)\\\":\", value: \(prop.readExpr()))")
                } else {
                    lines.append("try d.encode(field: _NewCodableFields.\(prop.caseName), value: \(prop.readExpr()))")
                }
                emittedGuaranteedField = true
            }
        }

        if config.preserveExtraFields {
            lines.append(
                """
                if !self.extraFields.isEmpty {
                    for (key, value) in self.extraFields {
                        if hasValue(forField: key) { continue }
                        try d.encode(key: key, value: value)
                    }
                }
                """
            )
        }

        let dollarTypeEncode = emittedGuaranteedField
            ? "try d._encodePreformatted(\",\\\"$type\\\":\", value: %TAG%)"
            : "try d.encode(field: _NewCodableFields._petrelDollarType, value: %TAG%)"

        if config.keepsTag {
            lines.append(
                """
                if let tag = typeTag ?? self.wireTypeTag {
                    \(dollarTypeEncode.replacingOccurrences(of: "%TAG%", with: "tag"))
                }
                """
            )
        } else if !config.isRecord {
            lines.append(
                """
                if let typeTag {
                    \(dollarTypeEncode.replacingOccurrences(of: "%TAG%", with: "typeTag"))
                }
                """
            )
        }

        _ = hasAnyOutput
        let dictParam = lines.isEmpty ? "_" : "d"
        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            \(raw: access)func _encodeNewCodable(
                to encoder: inout JSONDirectEncoder,
                \(raw: typeTagParam)
            ) throws(CodingError.Encoding) {
                try encoder.encodeDictionary { \(raw: dictParam) throws(CodingError.Encoding) in
                    \(raw: lines.joined(separator: "\n        "))
                }
            }
            """
        )
    }

    private enum CBORFieldEntry {
        case dollarType
        case property(index: Int, prop: LexiconProperty)

        var wireName: String {
            switch self {
            case .dollarType: return "$type"
            case let .property(_, prop): return prop.wireName
            }
        }
    }

    private static func sortedCBOREntries(properties: [LexiconProperty]) -> [CBORFieldEntry] {
        var entries: [CBORFieldEntry] = properties.enumerated().map { .property(index: $0.offset, prop: $0.element) }
        if !properties.contains(where: { $0.wireName == "$type" }) {
            entries.append(.dollarType)
        }
        return entries.sorted { cborCanonicalLessThan($0.wireName, $1.wireName) }
    }

    private static func buildDecodeDAGCBOR(
        properties: [LexiconProperty],
        config: LexiconObjectConfig,
        access: String,
        usesStrictFlag: Bool
    ) -> DeclSyntax {
        let keepsTag = config.keepsTag
        let hasBoxed = properties.contains { $0.isBoxed }
        let hidingParam = keepsTag ? "hidingTypeTag: Bool" : "hidingTypeTag _: Bool"
        let totalSeenBits = properties.count + (keepsTag ? 1 : 0)

        var setupLines: [String] = []
        for prop in properties {
            if prop.isBoxed {
                setupLines.append("var _nc_\(prop.identBare): IndirectBox<\(prop.typeInfo.unwrappedType)>?")
            } else {
                setupLines.append("var _nc_\(prop.identBare): \(prop.typeInfo.unwrappedType)?")
            }
        }
        if config.preserveExtraFields {
            setupLines.append("var _ncExtraFields: [String: ATProtoData] = [:]")
        }
        if keepsTag {
            setupLines.append("var _ncWireTypeTag: String?")
        }
        if totalSeenBits > 64 {
            let wordCount = (totalSeenBits + 63) / 64
            for w in 0 ..< wordCount {
                setupLines.append("var _ncSeen\(w): UInt64 = 0")
            }
        } else if totalSeenBits > 32 {
            setupLines.append("var _ncSeen: UInt64 = 0")
        } else if totalSeenBits > 0 {
            setupLines.append("var _ncSeen: UInt32 = 0")
        }

        var switchCases: [String] = []
        for (idx, prop) in properties.enumerated() {
            let escapedWire = escapeSwiftString(prop.wireName)
            let boxMap = prop.isBoxed ? ".map(IndirectBox.init)" : ""
            let sVar = seenVarName(bitIndex: idx, totalBits: totalSeenBits)
            let sBit = idx % 64
            let decodeBody: String

            if prop.typeInfo.isData {
                if prop.typeInfo.isOptional {
                    if config.preserveExtraFields {
                        decodeBody = "_nc_\(prop.identBare) = try _LexiconCBORHelpers.decodeOptionalData(name: \"\(escapedWire)\", from: &valueDecoder, strict: strict, extraFields: &_ncExtraFields)\(boxMap)"
                    } else {
                        decodeBody = "_nc_\(prop.identBare) = try _LexiconCBORHelpers.decodeOptionalDataNoExtra(name: \"\(escapedWire)\", from: &valueDecoder, strict: strict)\(boxMap)"
                    }
                } else {
                    decodeBody = "_nc_\(prop.identBare) = \(prop.isBoxed ? "IndirectBox(" : "")try _LexiconCBORHelpers.decodeRequiredData(name: \"\(escapedWire)\", from: &valueDecoder)\(prop.isBoxed ? ")" : "")"
                }
            } else if prop.typeInfo.isTriState {
                if prop.typeInfo.isOptional {
                    if config.preserveExtraFields {
                        decodeBody = "_nc_\(prop.identBare) = try _LexiconCBORHelpers.decodeOptionalTriState(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &valueDecoder, strict: strict, extraFields: &_ncExtraFields)\(boxMap)"
                    } else {
                        decodeBody = "_nc_\(prop.identBare) = try _LexiconCBORHelpers.decodeOptionalTriStateNoExtra(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &valueDecoder, strict: strict)\(boxMap)"
                    }
                } else {
                    decodeBody = "_nc_\(prop.identBare) = \(prop.isBoxed ? "IndirectBox(" : "")try valueDecoder.decode(\(prop.typeInfo.unwrappedType).self)\(prop.isBoxed ? ")" : "")"
                }
            } else if prop.typeInfo.isOptional {
                if config.preserveExtraFields {
                    let helper = prop.typeInfo.isNullAware ? "decodeOptionalNullAware" : "decodeOptionalLenient"
                    decodeBody = "_nc_\(prop.identBare) = try _LexiconCBORHelpers.\(helper)(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &valueDecoder, strict: strict, rejectingNull: true, extraFields: &_ncExtraFields)\(boxMap)"
                } else {
                    let helper = prop.typeInfo.isNullAware ? "decodeOptionalNullAwareNoExtra" : "decodeOptionalLenientNoExtra"
                    decodeBody = "_nc_\(prop.identBare) = try _LexiconCBORHelpers.\(helper)(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &valueDecoder, strict: strict, rejectingNull: true)\(boxMap)"
                }
            } else {
                decodeBody = "_nc_\(prop.identBare) = \(prop.isBoxed ? "IndirectBox(" : "")try valueDecoder.decode(\(prop.typeInfo.unwrappedType).self)\(prop.isBoxed ? ")" : "")"
            }

            switchCases.append(
                """
                case .\(prop.caseName):
                    if (\(sVar) & (1 << \(sBit))) != 0 { return }
                    \(sVar) |= 1 << \(sBit)
                    \(decodeBody)
                """
            )
        }

        if keepsTag {
            let dtVar = seenVarName(bitIndex: properties.count, totalBits: totalSeenBits)
            let dtBit = properties.count % 64
            switchCases.append(
                """
                case ._petrelDollarType:
                    if !hidingTypeTag {
                        if (\(dtVar) & (1 << \(dtBit))) != 0 { return }
                        \(dtVar) |= 1 << \(dtBit)
                        _ncWireTypeTag = _LexiconCBORHelpers.decodeWireTypeTag(from: &valueDecoder)
                    }
                """
            )
        } else {
            switchCases.append(
                """
                case ._petrelDollarType:
                    break
                """
            )
        }

        if config.preserveExtraFields {
            switchCases.append(
                """
                case ._petrelUnknown:
                    guard let _ncKey = _ncUnknownKey else {
                        throw CodingError.dataCorrupted(at: valueDecoder.codingPath, debugDescription: "Unknown field value arrived without its key")
                    }
                    if _ncExtraFields.index(forKey: _ncKey) == nil {
                        _ncExtraFields[_ncKey] = try ATProtoData._decodeExtraFieldValue(from: &valueDecoder)
                    }
                """
            )
        } else {
            switchCases.append(
                """
                case ._petrelUnknown:
                    break
                """
            )
        }

        var requiredChecks: [String] = []
        for prop in properties where !prop.typeInfo.isOptional {
            let escapedWire = escapeSwiftString(prop.wireName)
            requiredChecks.append(
                """
                guard let _nc_\(prop.identBare) else {
                    try _LexiconCBORHelpers.throwMissingRequiredField("\(escapedWire)", at: structDecoder.codingPath)
                }
                """
            )
        }

        var initArgs: [String] = properties.map { "\($0.identBare): _nc_\($0.identBare)" }
        if config.preserveExtraFields {
            initArgs.append("extraFields: _ncExtraFields")
        }
        if keepsTag {
            initArgs.append("_wireTypeTag: _ncWireTypeTag")
        } else if hasBoxed {
            initArgs.append("_petrelDirectStorage: ()")
        }

        let strictLine = usesStrictFlag ? "let strict = _PetrelNewCodableStrictScope.isStrict\n    " : ""
        let constructExpr = initArgs.isEmpty ? "Self()" : "Self(\(initArgs.joined(separator: ", ")))"

        let fieldBindings = """
        var _field: _NewCodableFields = ._petrelUnknown
        \(config.preserveExtraFields ? "var _ncUnknownKey: String? = nil\n            " : "")try structDecoder._decodeEachFieldCompact { fieldDecoder throws(CodingError.Decoding) in
            _field = try fieldDecoder.decode(_NewCodableFields.self)
            \(config.preserveExtraFields ? "if _field == ._petrelUnknown { _ncUnknownKey = try fieldDecoder.decode(_PetrelRawKeyField.self).key }\n            " : "")} andValue: { valueDecoder throws(CodingError.Decoding) in
            switch _field {
            \(switchCases.joined(separator: "\n            "))
            }
        }
        """

        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            @_optimize(size)
            \(raw: access)static func _decodeDAGCBOR<D: CBORDecoderProtocol & ~Escapable>(
                from decoder: inout D,
                \(raw: hidingParam)
            ) throws(CodingError.Decoding) -> Self {
                \(raw: strictLine)return try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
                    \(raw: setupLines.joined(separator: "\n        "))
                    \(raw: fieldBindings)
                    \(raw: requiredChecks.joined(separator: "\n        "))
                    return \(raw: constructExpr)
                }
            }
            """
        )
    }

    private static func fastDecodeCBORExprForProperty(
        _ prop: LexiconProperty,
        preserveExtraFields: Bool
    ) -> String {
        let escapedWire = escapeSwiftString(prop.wireName)
        let boxMap = prop.isBoxed ? ".map(IndirectBox.init)" : ""
        if prop.typeInfo.isData {
            if prop.typeInfo.isOptional {
                if preserveExtraFields {
                    return "_nc_\(prop.identBare) = try _LexiconCBORHelpers.decodeOptionalDataFast(name: \"\(escapedWire)\", from: &_d, cursor: &_c, strict: strict, extraFields: &_ncExtraFields)\(boxMap)"
                }
                return "_nc_\(prop.identBare) = try _LexiconCBORHelpers.decodeOptionalDataNoExtraFast(name: \"\(escapedWire)\", from: &_d, cursor: &_c, strict: strict)\(boxMap)"
            }
            return "_nc_\(prop.identBare) = \(prop.isBoxed ? "IndirectBox(" : "")try _LexiconCBORHelpers.decodeRequiredDataFast(name: \"\(escapedWire)\", from: &_d)\(prop.isBoxed ? ")" : "")"
        }
        if prop.typeInfo.isTriState {
            if prop.typeInfo.isOptional {
                if preserveExtraFields {
                    return "_nc_\(prop.identBare) = try _LexiconCBORHelpers.decodeOptionalTriStateFast(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &_d, cursor: &_c, strict: strict, extraFields: &_ncExtraFields)\(boxMap)"
                }
                return "_nc_\(prop.identBare) = try _LexiconCBORHelpers.decodeOptionalTriStateNoExtraFast(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &_d, cursor: &_c, strict: strict)\(boxMap)"
            }
            return "_nc_\(prop.identBare) = \(prop.isBoxed ? "IndirectBox(" : "")try _d.decode(\(prop.typeInfo.unwrappedType).self)\(prop.isBoxed ? ")" : "")"
        }
        if prop.typeInfo.isOptional {
            if preserveExtraFields {
                let helper = prop.typeInfo.isNullAware ? "decodeOptionalNullAwareFast" : "decodeOptionalLenientFast"
                return "_nc_\(prop.identBare) = try _LexiconCBORHelpers.\(helper)(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &_d, cursor: &_c, strict: strict, rejectingNull: true, extraFields: &_ncExtraFields)\(boxMap)"
            }
            let helper = prop.typeInfo.isNullAware ? "decodeOptionalNullAwareNoExtraFast" : "decodeOptionalLenientNoExtraFast"
            return "_nc_\(prop.identBare) = try _LexiconCBORHelpers.\(helper)(\(prop.typeInfo.unwrappedType).self, name: \"\(escapedWire)\", from: &_d, cursor: &_c, strict: strict, rejectingNull: true)\(boxMap)"
        }
        if !prop.isBoxed && isCBORTrySpecPrimitiveType(prop.typeInfo.unwrappedType) {
            return "try _d._decodeField(into: &_nc_\(prop.identBare))"
        }
        return "_nc_\(prop.identBare) = \(prop.isBoxed ? "IndirectBox(" : "")try _d.decode(\(prop.typeInfo.unwrappedType).self)\(prop.isBoxed ? ")" : "")"
    }

    private static func buildDecodeDAGCBORConcrete(
        properties: [LexiconProperty],
        config: LexiconObjectConfig,
        access: String,
        usesStrictFlag: Bool
    ) -> DeclSyntax {
        let keepsTag = config.keepsTag
        let hasBoxed = properties.contains { $0.isBoxed }
        let hidingParam = keepsTag ? "hidingTypeTag: Bool" : "hidingTypeTag _: Bool"
        let totalSeenBits = properties.count + (keepsTag ? 1 : 0)

        var setupLines: [String] = []
        for prop in properties {
            if prop.isBoxed {
                setupLines.append("var _nc_\(prop.identBare): IndirectBox<\(prop.typeInfo.unwrappedType)>?")
            } else {
                setupLines.append("var _nc_\(prop.identBare): \(prop.typeInfo.unwrappedType)?")
            }
        }
        if config.preserveExtraFields {
            setupLines.append("var _ncExtraFields: [String: ATProtoData] = [:]")
        }
        if keepsTag {
            setupLines.append("var _ncWireTypeTag: String?")
        }
        if totalSeenBits > 64 {
            let wordCount = (totalSeenBits + 63) / 64
            for w in 0 ..< wordCount {
                setupLines.append("var _ncSeen\(w): UInt64 = 0")
            }
        } else if totalSeenBits > 32 {
            setupLines.append("var _ncSeen: UInt64 = 0")
        } else if totalSeenBits > 0 {
            setupLines.append("var _ncSeen: UInt32 = 0")
        }

        let sortedEntries = sortedCBOREntries(properties: properties)
        var specLines: [String] = []
        if !properties.isEmpty && properties.count <= 18 {
            for entry in sortedEntries {
                guard let keyLit = cborPreframedKeyLiteral(entry.wireName) else {
                    specLines.append("break spec")
                    break
                }
                switch entry {
                case .dollarType:
                    if keepsTag {
                        let dtVar = seenVarName(bitIndex: properties.count, totalBits: totalSeenBits)
                        let dtBit = properties.count % 64
                        specLines.append(
                            """
                            if _d._tryMatchCanonicalCBORKey(\(keyLit), cursor: &_c) {
                                if !hidingTypeTag {
                                    \(dtVar) |= 1 << \(dtBit)
                                    _ncWireTypeTag = try _LexiconCBORHelpers.decodeWireTypeTagFast(from: &_d, cursor: &_c)
                                } else {
                                    try _d._skipUnknownValue(&_c)
                                }
                                _c.hasMore = try _d._advanceObjectField(&_c)
                                if !_c.hasMore { break spec }
                            }
                            """
                        )
                    } else {
                        specLines.append(
                            """
                            if _d._tryMatchCanonicalCBORKey(\(keyLit), cursor: &_c) {
                                try _d._skipUnknownValue(&_c)
                                _c.hasMore = try _d._advanceObjectField(&_c)
                                if !_c.hasMore { break spec }
                            }
                            """
                        )
                    }
                case let .property(idx, prop):
                    let sVar = seenVarName(bitIndex: idx, totalBits: totalSeenBits)
                    let sBit = idx % 64
                    if !prop.typeInfo.isOptional {
                        if !prop.isBoxed && !prop.typeInfo.isData && !prop.typeInfo.isTriState && isCBORTrySpecPrimitiveType(prop.typeInfo.unwrappedType) {
                            specLines.append(
                                """
                                if try _d._trySpecField(\(keyLit), into: &_nc_\(prop.identBare), cursor: &_c) {
                                    \(sVar) |= 1 << \(sBit)
                                    if !_c.hasMore { break spec }
                                } else {
                                    break spec
                                }
                                """
                            )
                        } else {
                            let decodeExpr = fastDecodeCBORExprForProperty(prop, preserveExtraFields: config.preserveExtraFields)
                            specLines.append(
                                """
                                if _d._tryMatchCanonicalCBORKey(\(keyLit), cursor: &_c) {
                                    \(sVar) |= 1 << \(sBit)
                                    \(decodeExpr)
                                    _c.hasMore = try _d._advanceObjectField(&_c)
                                    if !_c.hasMore { break spec }
                                } else {
                                    break spec
                                }
                                """
                            )
                        }
                    } else {
                        let decodeExpr = fastDecodeCBORExprForProperty(prop, preserveExtraFields: config.preserveExtraFields)
                        specLines.append(
                            """
                            if _d._tryMatchCanonicalCBORKey(\(keyLit), cursor: &_c) {
                                \(sVar) |= 1 << \(sBit)
                                \(decodeExpr)
                                _c.hasMore = try _d._advanceObjectField(&_c)
                                if !_c.hasMore { break spec }
                            }
                            """
                        )
                    }
                }
            }
        }

        var switchCases: [String] = []
        for (idx, prop) in properties.enumerated() {
            let sVar = seenVarName(bitIndex: idx, totalBits: totalSeenBits)
            let sBit = idx % 64
            let decodeExpr = fastDecodeCBORExprForProperty(prop, preserveExtraFields: config.preserveExtraFields)
            switchCases.append(
                """
                case .\(prop.caseName):
                    if (\(sVar) & (1 << \(sBit))) != 0 {
                        try _d._skipUnknownValue(&_c)
                    } else {
                        \(sVar) |= 1 << \(sBit)
                        \(decodeExpr)
                    }
                """
            )
        }

        if keepsTag {
            let dtVar = seenVarName(bitIndex: properties.count, totalBits: totalSeenBits)
            let dtBit = properties.count % 64
            switchCases.append(
                """
                case ._petrelDollarType:
                    if !hidingTypeTag && (\(dtVar) & (1 << \(dtBit))) == 0 {
                        \(dtVar) |= 1 << \(dtBit)
                        _ncWireTypeTag = try _LexiconCBORHelpers.decodeWireTypeTagFast(from: &_d, cursor: &_c)
                    } else {
                        try _d._skipUnknownValue(&_c)
                    }
                """
            )
        } else {
            switchCases.append(
                """
                case ._petrelDollarType:
                    try _d._skipUnknownValue(&_c)
                """
            )
        }

        if config.preserveExtraFields {
            switchCases.append(
                """
                case ._petrelUnknown:
                    try _LexiconCBORHelpers.decodeUnknownExtraFieldFast(from: &_d, cursor: &_c, extraFields: &_ncExtraFields)
                """
            )
        } else {
            switchCases.append(
                """
                case ._petrelUnknown:
                    try _d._skipUnknownValue(&_c)
                """
            )
        }

        let requiredIndexed = properties.enumerated().filter { !$0.element.typeInfo.isOptional }
        let useBitmaskCheck = totalSeenBits <= 64
            && requiredIndexed.count >= 2
            && requiredIndexed.allSatisfy { !$0.element.wireName.contains("\0") }

        var requiredChecks: [String] = []
        if useBitmaskCheck {
            var mask: UInt64 = 0
            for (idx, _) in requiredIndexed {
                mask |= UInt64(1) << UInt64(idx)
            }
            let maxIdx = requiredIndexed.last!.offset
            var tableSlots: [String] = []
            for i in 0 ... maxIdx {
                if !properties[i].typeInfo.isOptional {
                    tableSlots.append(escapeSwiftString(properties[i].wireName))
                } else {
                    tableSlots.append("")
                }
            }
            let maskHex = "0x" + String(mask, radix: 16, uppercase: true)
            let nulTable = tableSlots.joined(separator: "\\0")
            requiredChecks.append(
                """
                if _slowPath((_ncSeen & \(maskHex)) != \(maskHex)) {
                    try _LexiconCBORHelpers.throwMissingRequiredField(
                        missingBit: (\(maskHex) & ~_ncSeen).trailingZeroBitCount,
                        nulSeparatedNames: "\(nulTable)",
                        at: _d.codingPath
                    )
                }
                """
            )
        } else {
            for (_, prop) in requiredIndexed {
                let escapedWire = escapeSwiftString(prop.wireName)
                requiredChecks.append(
                    """
                    guard let _nc_\(prop.identBare) else {
                        try _LexiconCBORHelpers.throwMissingRequiredField("\(escapedWire)", at: _d.codingPath)
                    }
                    """
                )
            }
        }

        var initArgs: [String] = properties.map { prop in
            if useBitmaskCheck && !prop.typeInfo.isOptional {
                return "\(prop.identBare): _nc_\(prop.identBare).unsafelyUnwrapped"
            }
            return "\(prop.identBare): _nc_\(prop.identBare)"
        }
        if config.preserveExtraFields {
            initArgs.append("extraFields: _ncExtraFields")
        }
        if keepsTag {
            initArgs.append("_wireTypeTag: _ncWireTypeTag")
        } else if hasBoxed {
            initArgs.append("_petrelDirectStorage: ()")
        }

        let strictLine = usesStrictFlag ? "let strict = _PetrelNewCodableStrictScope.isStrict\n    " : ""
        let constructExpr = initArgs.isEmpty ? "Self()" : "Self(\(initArgs.joined(separator: ", ")))"

        let specBlock = specLines.isEmpty
            ? ""
            : """
            if _c.hasMore {
                spec: do {
                    \(specLines.joined(separator: "\n            "))
                }
            }
            """

        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            \(raw: access)static func _decodeDAGCBOR(
                from decoder: inout CBORParserDecoder,
                \(raw: hidingParam)
            ) throws(CodingError.Decoding) -> Self {
                \(raw: strictLine)return try decoder._decodeStructFast { _d, _c throws(CodingError.Decoding) in
                    \(raw: setupLines.joined(separator: "\n        "))
                    \(raw: specBlock)
                    while _c.hasMore {
                        switch try _d._readFieldKey(_NewCodableFields.self, cursor: &_c) {
                        \(raw: switchCases.joined(separator: "\n            "))
                        }
                        _c.hasMore = try _d._advanceObjectField(&_c)
                    }
                    \(raw: requiredChecks.joined(separator: "\n        "))
                    return \(raw: constructExpr)
                }
            }
            """
        )
    }

    private static func buildEncodeDAGCBORWithExtraFields(
        properties: [LexiconProperty],
        config: LexiconObjectConfig
    ) -> DeclSyntax {
        let typeTagParam = config.isRecord ? "withTypeTag _: String?" : "withTypeTag typeTag: String?"
        let sortedEntries = sortedCBOREntries(properties: properties)
        var lines: [String] = []

        for entry in sortedEntries {
            switch entry {
            case .dollarType:
                if config.isRecord {
                    lines.append("try d.encode(field: _NewCodableFields._petrelDollarType, value: Self.typeIdentifier)")
                } else if config.keepsTag {
                    lines.append(
                        """
                        if let tag = typeTag ?? self.wireTypeTag {
                            try d.encode(field: _NewCodableFields._petrelDollarType, value: tag)
                        }
                        """
                    )
                } else {
                    lines.append(
                        """
                        if let typeTag {
                            try d.encode(field: _NewCodableFields._petrelDollarType, value: typeTag)
                        }
                        """
                    )
                }
            case let .property(_, prop):
                if prop.typeInfo.isData {
                    if prop.typeInfo.isOptional {
                        lines.append(
                            """
                            if let value = \(prop.readExpr()) {
                                try d.encode(field: _NewCodableFields.\(prop.caseName)) { valEncoder throws(CodingError.Encoding) in
                                    try _LexiconCBORHelpers.encodeData(value, to: &valEncoder)
                                }
                            }
                            """
                        )
                    } else {
                        lines.append(
                            """
                            try d.encode(field: _NewCodableFields.\(prop.caseName)) { valEncoder throws(CodingError.Encoding) in
                                try _LexiconCBORHelpers.encodeData(\(prop.readExpr()), to: &valEncoder)
                            }
                            """
                        )
                    }
                } else if prop.typeInfo.isOptional {
                    lines.append(
                        """
                        if let value = \(prop.readExpr()) {
                            try d.encode(field: _NewCodableFields.\(prop.caseName), value: value)
                        }
                        """
                    )
                } else {
                    lines.append("try d.encode(field: _NewCodableFields.\(prop.caseName), value: \(prop.readExpr()))")
                }
            }
        }

        lines.append(
            """
            for (key, value) in self.extraFields {
                if hasValue(forField: key) { continue }
                try d.encode(key: key, value: value)
            }
            """
        )

        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            @inline(never)
            @_optimize(size)
            internal func _encodeDAGCBORWithExtraFields(
                to encoder: inout CBORDirectEncoder,
                \(raw: typeTagParam)
            ) throws(CodingError.Encoding) {
                try encoder.encodeStructFields(count: nil) { d throws(CodingError.Encoding) in
                    \(raw: lines.joined(separator: "\n        "))
                }
            }
            """
        )
    }

    private static func buildEncodeDAGCBOR(
        properties: [LexiconProperty],
        config: LexiconObjectConfig,
        access: String
    ) -> DeclSyntax {
        let typeTagParam = config.isRecord ? "withTypeTag _: String?" : "withTypeTag typeTag: String?"
        let sortedEntries = sortedCBOREntries(properties: properties)
        let reqCount = (config.isRecord ? 1 : 0) + properties.filter { !$0.typeInfo.isOptional }.count
        let capHint = estimateCBORCompactCapacity(
            wireNames: properties.map(\.wireName),
            includesDollarType: config.isRecord || config.keepsTag,
            typeIdentifierLength: config.typeIdentifier.utf8.count
        )

        var lines: [String] = []
        if config.preserveExtraFields {
            let forwardedTag = config.isRecord ? "nil" : "typeTag"
            lines.append(
                """
                if _slowPath(!self.extraFields.isEmpty) {
                    try _encodeDAGCBORWithExtraFields(to: &encoder, withTypeTag: \(forwardedTag))
                    return
                }
                """
            )
        }
        if config.keepsTag {
            lines.append("let _cborTag = typeTag ?? self.wireTypeTag")
        }
        let hasOptionalCount = config.keepsTag || !config.isRecord || properties.contains { $0.typeInfo.isOptional }
        if hasOptionalCount {
            lines.append("var _mapCount = \(reqCount)")
            if config.keepsTag {
                lines.append("_mapCount &+= (_cborTag != nil ? 1 : 0)")
            } else if !config.isRecord {
                lines.append("_mapCount &+= (typeTag != nil ? 1 : 0)")
            }
            for prop in properties where prop.typeInfo.isOptional {
                lines.append("_mapCount &+= (\(prop.readExpr()) != nil ? 1 : 0)")
            }
            lines.append("try encoder._beginCanonicalMap(count: _mapCount, estimatedCapacity: \(capHint))")
        } else {
            lines.append("try encoder._beginCanonicalMap(count: \(reqCount), estimatedCapacity: \(capHint))")
        }

        let dollarKeyLit = cborPreframedKeyLiteral("$type")
        let staticTypeKVLit = config.isRecord
            ? cborPreframedKeyAndValueLiteral("$type", value: config.typeIdentifier)
            : nil

        for entry in sortedEntries {
            switch entry {
            case .dollarType:
                if config.isRecord {
                    if let staticTypeKVLit {
                        lines.append("encoder._appendPreformattedCBOR(\(staticTypeKVLit))")
                    } else {
                        if let dollarKeyLit {
                            lines.append("encoder._appendPreformattedCBOR(\(dollarKeyLit))")
                        } else {
                            lines.append("try encoder.encodeString(\"$type\")")
                        }
                        lines.append("try encoder.encodeString(Self.typeIdentifier)")
                    }
                } else if config.keepsTag {
                    let keyEmit = dollarKeyLit.map { "encoder._appendPreformattedCBOR(\($0))" } ?? "try encoder.encodeString(\"$type\")"
                    lines.append(
                        """
                        if let _cborTag {
                            \(keyEmit)
                            try encoder.encodeString(_cborTag)
                        }
                        """
                    )
                } else {
                    let keyEmit = dollarKeyLit.map { "encoder._appendPreformattedCBOR(\($0))" } ?? "try encoder.encodeString(\"$type\")"
                    lines.append(
                        """
                        if let typeTag {
                            \(keyEmit)
                            try encoder.encodeString(typeTag)
                        }
                        """
                    )
                }
            case let .property(_, prop):
                let keyEmit = cborPreframedKeyLiteral(prop.wireName)
                    .map { "encoder._appendPreformattedCBOR(\($0))" }
                    ?? "try encoder.encodeString(\"\(escapeSwiftString(prop.wireName))\")"
                if prop.typeInfo.isData {
                    if prop.typeInfo.isOptional {
                        lines.append(
                            """
                            if let value = \(prop.readExpr()) {
                                \(keyEmit)
                                try _LexiconCBORHelpers.encodeData(value, to: &encoder)
                            }
                            """
                        )
                    } else {
                        lines.append(keyEmit)
                        lines.append("try _LexiconCBORHelpers.encodeData(\(prop.readExpr()), to: &encoder)")
                    }
                } else if prop.typeInfo.isOptional {
                    lines.append(
                        """
                        if let value = \(prop.readExpr()) {
                            \(keyEmit)
                            try encoder.encode(value)
                        }
                        """
                    )
                } else {
                    lines.append(keyEmit)
                    lines.append("try encoder.encode(\(prop.readExpr()))")
                }
            }
        }
        lines.append("encoder._endCanonicalMap()")

        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            \(raw: access)func _encodeDAGCBOR(
                to encoder: inout CBORDirectEncoder,
                \(raw: typeTagParam)
            ) throws(CodingError.Encoding) {
                \(raw: lines.joined(separator: "\n    "))
            }
            """
        )
    }

    private static func buildHashInto(
        properties: [LexiconProperty],
        config: LexiconObjectConfig,
        access: String
    ) -> DeclSyntax {
        var lines: [String] = []
        for prop in properties {
            if prop.typeInfo.isOptional {
                lines.append(
                    """
                    if let value = \(prop.readExpr()) {
                        hasher.combine(value)
                    } else {
                        hasher.combine(nil as Int?)
                    }
                    """
                )
            } else {
                lines.append("hasher.combine(\(prop.readExpr()))")
            }
        }
        if config.preserveExtraFields {
            lines.append("hasher.combine(self.extraFields)")
        }
        let hasherParam = lines.isEmpty ? "hasher: inout Hasher" : "hasher: inout Hasher"
        return DeclSyntax(
            """
            \(raw: access)func hash(into \(raw: hasherParam)) {
                \(raw: lines.joined(separator: "\n    "))
            }
            """
        )
    }

    private static func buildIsEqual(
        properties: [LexiconProperty],
        config: LexiconObjectConfig,
        access: String
    ) -> DeclSyntax {
        if properties.isEmpty && !config.preserveExtraFields {
            return DeclSyntax(
                """
                \(raw: access)func isEqual(to other: any ATProtocolValue) -> Bool {
                    other is Self
                }
                """
            )
        }
        return DeclSyntax(
            """
            \(raw: access)func isEqual(to other: any ATProtocolValue) -> Bool {
                guard let other = other as? Self else { return false }
                return self == other
            }
            """
        )
    }

    private static func buildEqualityOperator(
        properties: [LexiconProperty],
        config: LexiconObjectConfig,
        access: String
    ) -> DeclSyntax {
        if properties.isEmpty && !config.preserveExtraFields {
            return DeclSyntax(
                """
                \(raw: access)static func == (_: Self, _: Self) -> Bool {
                    true
                }
                """
            )
        }
        var lines: [String] = []
        for prop in properties {
            lines.append(
                """
                if \(prop.readExpr(receiver: "lhs")) != \(prop.readExpr(receiver: "rhs")) {
                    return false
                }
                """
            )
        }
        if config.preserveExtraFields {
            lines.append("return lhs.extraFields == rhs.extraFields")
        } else {
            lines.append("return true")
        }
        return DeclSyntax(
            """
            \(raw: access)static func == (lhs: Self, rhs: Self) -> Bool {
                \(raw: lines.joined(separator: "\n    "))
            }
            """
        )
    }

    private static func buildToCBORValue(
        properties: [LexiconProperty],
        config: LexiconObjectConfig,
        access: String
    ) -> DeclSyntax {
        let capacity = properties.count + (config.isRecord ? 1 : 0)
        var lines: [String] = []
        if capacity > 0 {
            lines.append("var map = OrderedCBORMap(minimumCapacity: \(capacity))")
        } else {
            lines.append("let map = OrderedCBORMap()")
        }

        if config.isRecord {
            lines.append("map.append(key: \"$type\", value: Self.typeIdentifier)")
        }

        for prop in properties {
            let escapedWire = escapeSwiftString(prop.wireName)
            if prop.typeInfo.isOptional {
                lines.append(
                    """
                    if let value = \(prop.readExpr()) {
                        let _cbor_\(prop.identBare) = try value.toCBORValue()
                        map.append(key: "\(escapedWire)", value: _cbor_\(prop.identBare))
                    }
                    """
                )
            } else {
                lines.append(
                    """
                    let _cbor_\(prop.identBare) = try \(prop.readExpr()).toCBORValue()
                    map.append(key: "\(escapedWire)", value: _cbor_\(prop.identBare))
                    """
                )
            }
        }

        if config.preserveExtraFields {
            if config.keepsTag {
                lines.append(
                    """
                    if self.extraFields.isEmpty, self.wireTypeTag == nil {
                        return map
                    }
                    return try ATProtoData.addingTypeTag(
                        self.wireTypeTag,
                        to: ATProtoData.addingExtraFields(self.extraFields, to: map, unlessSet: hasValue(forField:))
                    )
                    """
                )
            } else {
                lines.append(
                    """
                    if self.extraFields.isEmpty {
                        return map
                    }
                    return try ATProtoData.addingExtraFields(self.extraFields, to: map, unlessSet: hasValue(forField:))
                    """
                )
            }
        } else {
            lines.append("return map")
        }

        return DeclSyntax(
            """
            @_optimize(size)
            \(raw: access)func toCBORValue() throws -> Any {
                \(raw: lines.joined(separator: "\n    "))
            }
            """
        )
    }

    private static func buildHasValueHelper(
        properties: [LexiconProperty],
        config: LexiconObjectConfig
    ) -> DeclSyntax {
        var cases: [String] = []
        if config.isRecord {
            cases.append("case \"$type\": return true")
        }
        for prop in properties {
            let escapedWire = escapeSwiftString(prop.wireName)
            if prop.typeInfo.isOptional {
                cases.append("case \"\(escapedWire)\": return \(prop.readExpr()) != nil")
            } else {
                cases.append("case \"\(escapedWire)\": return true")
            }
        }
        cases.append("default: return false")
        return DeclSyntax(
            """
            @_optimize(size)
            private func hasValue(forField name: String) -> Bool {
                switch name {
                \(raw: cases.joined(separator: "\n    "))
                }
            }
            """
        )
    }

    private static func buildCodingKeysEnum(
        properties: [LexiconProperty],
        config: LexiconObjectConfig
    ) -> DeclSyntax {
        var cases: [String] = ["case _petrelDollarType = \"$type\""]
        for prop in properties {
            if prop.keyNeedsRawValue {
                cases.append("case \(prop.caseName) = \"\(escapeSwiftString(prop.wireName))\"")
            } else {
                cases.append("case \(prop.caseName)")
            }
        }
        return DeclSyntax(
            """
            private enum CodingKeys: String, CodingKey {
                \(raw: cases.joined(separator: "\n    "))
            }
            """
        )
    }
}

// MARK: - @ATProtoRecord

public struct ATProtoRecordMacro: MemberMacro, ExtensionMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo _: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let structDecl = declaration.as(StructDeclSyntax.self) else {
            emitMacroError(
                "atprotoRecordRequiresStruct",
                "@ATProtoRecord can only be applied to a struct",
                at: node,
                in: context
            )
            return []
        }
        guard let config = LexiconObjectGenerator.parseRecordConfig(from: node, in: context) else {
            return []
        }
        return LexiconObjectGenerator.expandMembers(structDecl: structDecl, config: config, in: context)
    }

    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo _: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        guard let structDecl = declaration.as(StructDeclSyntax.self) else {
            return []
        }
        guard let config = LexiconObjectGenerator.parseRecordConfig(from: node, in: context, diagnose: false),
              LexiconObjectGenerator.extractProperties(from: structDecl, config: config, in: context, diagnose: false) != nil
        else {
            return []
        }
        return LexiconObjectGenerator.expandExtensions(of: type, structDecl: structDecl, in: context)
    }
}

// MARK: - @ATProtoObject

public struct ATProtoObjectMacro: MemberMacro, ExtensionMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo _: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let structDecl = declaration.as(StructDeclSyntax.self) else {
            emitMacroError(
                "atprotoObjectRequiresStruct",
                "@ATProtoObject can only be applied to a struct",
                at: node,
                in: context
            )
            return []
        }
        guard let config = LexiconObjectGenerator.parseObjectConfig(from: node, in: context) else {
            return []
        }
        return LexiconObjectGenerator.expandMembers(structDecl: structDecl, config: config, in: context)
    }

    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo _: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        guard let structDecl = declaration.as(StructDeclSyntax.self) else {
            return []
        }
        guard let config = LexiconObjectGenerator.parseObjectConfig(from: node, in: context, diagnose: false),
              LexiconObjectGenerator.extractProperties(from: structDecl, config: config, in: context, diagnose: false) != nil
        else {
            return []
        }
        return LexiconObjectGenerator.expandExtensions(of: type, structDecl: structDecl, in: context)
    }
}
