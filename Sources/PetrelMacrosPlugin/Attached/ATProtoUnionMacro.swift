import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

// MARK: - Peer Marker: @UnionCase

public struct UnionCaseMacro: PeerMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingPeersOf declaration: some DeclSyntaxProtocol,
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let caseDecl = declaration.as(EnumCaseDeclSyntax.self) else {
            emitMacroError(
                "unionCaseInvalidTarget",
                "@UnionCase can only be applied to an enum case",
                at: node,
                in: context
            )
            return []
        }
        guard caseDecl.elements.count == 1, let element = caseDecl.elements.first else {
            emitMacroError(
                "unionCaseSingleElement",
                "@UnionCase must be applied to a single enum case declaration",
                at: caseDecl,
                in: context
            )
            return []
        }
        guard let params = element.parameterClause?.parameters, params.count == 1 else {
            emitMacroError(
                "unionCaseSinglePayload",
                "@UnionCase enum case '\(element.name.text)' must have exactly one associated value",
                at: element,
                in: context
            )
            return []
        }
        guard let args = attributeArguments(of: node),
              let first = args.first,
              let typeID = extractStaticStringLiteral(first.expression)
        else {
            emitMacroError(
                "unionCaseDynamicTypeID",
                "@UnionCase requires a static string literal Lexicon type identifier",
                at: node,
                in: context
            )
            return []
        }
        if let failure = NSIDValidation.validateTypeIdentifier(typeID) {
            emitMacroError(
                "unionCaseInvalidTypeID",
                "Invalid @UnionCase typeIdentifier \"\(typeID)\": \(failure)",
                at: first.expression,
                in: context
            )
            return []
        }
        return []
    }
}

// MARK: - @ATProtoUnion

private struct UnionVariant {
    let caseIdent: String      // As written (may be backticked)
    let caseBare: String       // Without backticks
    let tagCaseName: String    // Safe case name inside _NewCodableTypeTag
    let payloadType: String
    let typeIdentifier: String
}

private struct ParsedUnion {
    let closed: Bool
    let variants: [UnionVariant]
    let hasExplicitUnexpected: Bool
    let existingPropertyNames: Set<String>
}

public struct ATProtoUnionMacro: MemberMacro, ExtensionMacro {
    private static func parseUnion(
        node: AttributeSyntax,
        enumDecl: EnumDeclSyntax,
        in context: some MacroExpansionContext,
        diagnose: Bool
    ) -> ParsedUnion? {
        func fail(_ id: String, _ message: String, at errorNode: some SyntaxProtocol) {
            if diagnose { emitMacroError(id, message, at: errorNode, in: context) }
        }

        var closed = false
        if let args = attributeArguments(of: node) {
            for arg in args {
                let label = arg.label?.text
                switch label {
                case "closed", nil:
                    guard let flag = extractBoolLiteral(arg.expression) else {
                        fail(
                            "atprotoUnionInvalidClosed",
                            "@ATProtoUnion 'closed' must be a static Bool literal (true or false)",
                            at: arg.expression
                        )
                        return nil
                    }
                    closed = flag
                default:
                    fail(
                        "atprotoUnionUnknownArg",
                        "Unknown argument '\(label ?? "")' in @ATProtoUnion",
                        at: arg
                    )
                    return nil
                }
            }
        }

        var variants: [UnionVariant] = []
        var seenTypeIDs: Set<String> = []
        var hasExplicitUnexpected = false
        var existingPropertyNames: Set<String> = []
        var hadError = false

        for member in enumDecl.memberBlock.members {
            if let varDecl = member.decl.as(VariableDeclSyntax.self), !isStaticOrClass(varDecl) {
                for binding in varDecl.bindings {
                    if let pattern = binding.pattern.as(IdentifierPatternSyntax.self) {
                        existingPropertyNames.insert(stripBackticks(pattern.identifier.text))
                    }
                }
                continue
            }

            guard let caseDecl = member.decl.as(EnumCaseDeclSyntax.self) else { continue }
            let unionCaseAttr = findAttribute(named: "UnionCase", in: caseDecl.attributes)

            for element in caseDecl.elements {
                let caseIdent = element.name.trimmedDescription
                let caseBare = stripBackticks(caseIdent)

                if unionCaseAttr == nil && caseBare == "unexpected" {
                    if closed {
                        fail(
                            "atprotoUnionClosedUnexpected",
                            "Closed @ATProtoUnion cannot declare an 'unexpected' case without @UnionCase",
                            at: element
                        )
                        hadError = true
                        continue
                    }
                    guard let params = element.parameterClause?.parameters,
                          params.count == 1,
                          let paramType = params.first?.type.trimmedDescription,
                          paramType == "ATProtocolUnknown" || paramType == "Petrel.ATProtocolUnknown"
                    else {
                        fail(
                            "atprotoUnionInvalidUnexpected",
                            "'unexpected' case in @ATProtoUnion must have payload type ATProtocolUnknown",
                            at: element
                        )
                        hadError = true
                        continue
                    }
                    hasExplicitUnexpected = true
                    continue
                }

                guard let attr = unionCaseAttr else {
                    fail(
                        "atprotoUnionMissingCaseAttr",
                        "Case '\(caseBare)' in @ATProtoUnion requires a @UnionCase(\"<typeIdentifier>\") attribute",
                        at: element
                    )
                    hadError = true
                    continue
                }

                guard let args = attributeArguments(of: attr),
                      let first = args.first,
                      let typeID = extractStaticStringLiteral(first.expression),
                      NSIDValidation.validateTypeIdentifier(typeID) == nil
                else {
                    // Detailed diagnostic is emitted by UnionCaseMacro.
                    hadError = true
                    continue
                }

                guard let params = element.parameterClause?.parameters,
                      params.count == 1,
                      let payloadParam = params.first
                else {
                    // Detailed diagnostic is emitted by UnionCaseMacro.
                    hadError = true
                    continue
                }

                if !seenTypeIDs.insert(typeID).inserted {
                    fail(
                        "atprotoUnionDuplicateTypeID",
                        "Duplicate @UnionCase typeIdentifier \"\(typeID)\" in \(enumDecl.name.text)",
                        at: first.expression
                    )
                    hadError = true
                    continue
                }

                let tagCaseName = caseBare == "_petrelUnknown" ? "_case_petrelUnknown" : safeIdentifier(caseBare)
                variants.append(
                    UnionVariant(
                        caseIdent: caseIdent,
                        caseBare: caseBare,
                        tagCaseName: tagCaseName,
                        payloadType: payloadParam.type.trimmedDescription,
                        typeIdentifier: typeID
                    )
                )
            }
        }

        if variants.isEmpty && !hadError {
            fail(
                "atprotoUnionNoCases",
                "@ATProtoUnion requires at least one case annotated with @UnionCase",
                at: node
            )
            return nil
        }

        return hadError
            ? nil
            : ParsedUnion(
                closed: closed,
                variants: variants,
                hasExplicitUnexpected: hasExplicitUnexpected,
                existingPropertyNames: existingPropertyNames
            )
    }

    public static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo _: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let enumDecl = declaration.as(EnumDeclSyntax.self) else {
            emitMacroError(
                "atprotoUnionRequiresEnum",
                "@ATProtoUnion can only be applied to an enum",
                at: node,
                in: context
            )
            return []
        }
        guard let parsed = parseUnion(node: node, enumDecl: enumDecl, in: context, diagnose: true) else {
            return []
        }

        let access = MacroAccessLevel.of(enumDecl).prefix
        let enumName = enumDecl.name.trimmedDescription
        var decls: [DeclSyntax] = []

        // 1. Open union .unexpected(ATProtocolUnknown) case
        if !parsed.closed && !parsed.hasExplicitUnexpected {
            decls.append(DeclSyntax("case unexpected(ATProtocolUnknown)"))
        }

        // 2. Convenience payload initializers (for unique payload types)
        var payloadCounts: [String: Int] = [:]
        for variant in parsed.variants {
            payloadCounts[variant.payloadType, default: 0] += 1
        }
        for variant in parsed.variants where payloadCounts[variant.payloadType] == 1 {
            decls.append(
                DeclSyntax(
                    """
                    \(raw: access)init(_ value: \(raw: variant.payloadType)) {
                        self = .\(raw: variant.caseIdent)(value)
                    }
                    """
                )
            )
        }

        // 3. Optional payload accessor properties per case
        for variant in parsed.variants where !parsed.existingPropertyNames.contains(variant.caseBare) {
            decls.append(
                DeclSyntax(
                    """
                    \(raw: access)var \(raw: variant.caseIdent): \(raw: variant.payloadType)? {
                        if case let .\(raw: variant.caseIdent)(value) = self {
                            return value
                        }
                        return nil
                    }
                    """
                )
            )
        }
        if !parsed.closed && !parsed.existingPropertyNames.contains("unexpected") {
            decls.append(
                DeclSyntax(
                    """
                    \(raw: access)var unexpected: ATProtocolUnknown? {
                        if case let .unexpected(value) = self {
                            return value
                        }
                        return nil
                    }
                    """
                )
            )
        }

        // 4. Foundation Codable
        decls.append(buildFoundationDecode(parsed: parsed, access: access))
        decls.append(buildFoundationEncode(parsed: parsed, access: access))

        // 5. OS 26+ NewCodable (PetrelJSONCodable) & DAG-CBOR (PetrelCBORCodable)
        decls.append(buildNewCodableTypeTag(parsed: parsed))
        decls.append(buildNewCodableTypeTagVisitor(parsed: parsed))
        decls.append(buildNewCodableDecode(parsed: parsed, enumName: enumName, access: access))
        decls.append(buildNewCodableConcreteDecode(parsed: parsed, enumName: enumName, access: access))
        decls.append(buildNewCodableEncode(parsed: parsed, access: access))
        decls.append(buildCBORDecode(parsed: parsed, enumName: enumName, access: access))
        decls.append(buildCBORConcreteDecode(parsed: parsed, enumName: enumName, access: access))
        decls.append(buildCBOREncode(parsed: parsed, access: access))

        // 6. Hashable, Equatable, ATProtocolValue.isEqual(to:)
        decls.append(buildHashInto(parsed: parsed, access: access))
        decls.append(buildEquality(parsed: parsed, access: access))
        decls.append(
            DeclSyntax(
                """
                \(raw: access)func isEqual(to other: any ATProtocolValue) -> Bool {
                    guard let other = other as? Self else { return false }
                    return self == other
                }
                """
            )
        )

        // 7. Canonical DAG-CBOR toCBORValue()
        decls.append(buildToCBORValue(parsed: parsed, access: access))

        return decls
    }

    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo _: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        guard let enumDecl = declaration.as(EnumDeclSyntax.self),
              parseUnion(node: node, enumDecl: enumDecl, in: context, diagnose: false) != nil
        else {
            return []
        }

        let access = MacroAccessLevel.of(enumDecl).prefix
        let existing = existingConformanceNames(of: enumDecl)

        let unconditionalProtocols = [
            "ATProtocolValue",
            "ATProtocolCodable",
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

        if !existing.contains("PetrelJSONCodable") {
            let ncExt: DeclSyntax = """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            extension \(type.trimmed): PetrelJSONCodable {}
            """
            if let ext = ncExt.as(ExtensionDeclSyntax.self) {
                extensions.append(ext)
            }
        }

        if !existing.contains("PetrelCBORCodable") {
            let cborExt: DeclSyntax = """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            extension \(type.trimmed): PetrelCBORCodable {}
            """
            if let ext = cborExt.as(ExtensionDeclSyntax.self) {
                extensions.append(ext)
            }
        }

        return extensions
    }

    // MARK: - Helpers

    private static func buildFoundationDecode(parsed: ParsedUnion, access: String) -> DeclSyntax {
        var cases: [String] = []
        for variant in parsed.variants {
            let escaped = escapeSwiftString(variant.typeIdentifier)
            cases.append(
                """
                case "\(escaped)":
                    let value = try _LexiconUnionCoding.decodeMember(\(variant.payloadType).self, from: container, decoder: decoder)
                    self = .\(variant.caseIdent)(value)
                """
            )
        }
        if parsed.closed {
            cases.append(
                """
                default:
                    throw DecodingError.dataCorruptedError(
                        forKey: "$type",
                        in: container,
                        debugDescription: "'\\(typeValue)' is not a member of this closed union"
                    )
                """
            )
        } else {
            cases.append(
                """
                default:
                    let unknownValue = try ATProtocolUnknown(from: decoder)
                    self = .unexpected(unknownValue)
                """
            )
        }

        return DeclSyntax(
            """
            @_optimize(size)
            \(raw: access)init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: LexiconCodingKey.self)
                let typeValue = try container.decode(String.self, forKey: "$type")
                switch typeValue {
                \(raw: cases.joined(separator: "\n    "))
                }
            }
            """
        )
    }

    private static func buildFoundationEncode(parsed: ParsedUnion, access: String) -> DeclSyntax {
        var cases: [String] = []
        for variant in parsed.variants {
            let escaped = escapeSwiftString(variant.typeIdentifier)
            cases.append(
                """
                case let .\(variant.caseIdent)(value):
                    try _LexiconUnionCoding.encodeMember(value, typeTag: "\(escaped)", to: encoder)
                """
            )
        }
        if !parsed.closed {
            cases.append(
                """
                case let .unexpected(container):
                    try container.encode(to: encoder)
                """
            )
        }

        return DeclSyntax(
            """
            @_optimize(size)
            \(raw: access)func encode(to encoder: Encoder) throws {
                switch self {
                \(raw: cases.joined(separator: "\n    "))
                }
            }
            """
        )
    }

    private static func buildNewCodableTypeTag(parsed: ParsedUnion) -> DeclSyntax {
        var cases = parsed.variants.map { "case \($0.tagCaseName)" }
        if parsed.closed {
            cases.append("case _petrelUnknown(String)")
        } else {
            cases.append("case _petrelUnknown")
        }
        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            private enum _NewCodableTypeTag {
                \(raw: cases.joined(separator: "\n    "))
            }
            """
        )
    }

    private static func buildNewCodableTypeTagVisitor(parsed: ParsedUnion) -> DeclSyntax {
        let entries = parsed.variants.map { (wireName: $0.typeIdentifier, caseName: $0.tagCaseName) }
        let unknownExpr = parsed.closed
            ? "_NewCodableTypeTag._petrelUnknown(String(copying: buffer))"
            : "_NewCodableTypeTag._petrelUnknown"
        let body = renderPackedVisitorLookupBody(
            entries: entries,
            returnType: "_NewCodableTypeTag",
            onMissExpr: unknownExpr
        )

        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            private struct _NewCodableTypeTagVisitor: DecodingStringVisitor {
                typealias DecodedValue = _NewCodableTypeTag
                init() {}

                func visitUTF8Bytes(_ buffer: UTF8Span) throws(CodingError.Decoding) -> _NewCodableTypeTag {
                    \(raw: body)
                }
            }
            """
        )
    }

    private static func buildNewCodableDecode(
        parsed: ParsedUnion,
        enumName: String,
        access: String
    ) -> DeclSyntax {
        var knownCases: [String] = []
        for variant in parsed.variants {
            knownCases.append(
                """
                case .\(variant.tagCaseName):
                    return .\(variant.caseIdent)(
                        try _LexiconUnionNewCoding.decodeMember(\(variant.payloadType).self, from: &d)
                    )
                """
            )
        }
        knownCases.append(
            """
            case ._petrelUnknown:
                throw CodingError.dataCorrupted(at: d.codingPath, debugDescription: "\(escapeSwiftString(enumName)): unexpected unknown tag")
            """
        )

        let unknownGuard: String
        if parsed.closed {
            unknownGuard = """
            if case let ._petrelUnknown(typeValue) = tag {
                throw CodingError.dataCorrupted(
                    at: structDecoder.codingPath,
                    debugDescription: "'\\(typeValue)' is not a member of this closed union"
                )
            }
            """
        } else {
            unknownGuard = """
            if case ._petrelUnknown = tag {
                return try structDecoder.withWrappingDecoder { d throws(CodingError.Decoding) in
                    .unexpected(try ATProtocolUnknown.decode(from: &d))
                }
            }
            """
        }

        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            @_optimize(size)
            \(raw: access)static func decode(
                from decoder: inout some JSONDecoderProtocol & ~Escapable
            ) throws(CodingError.Decoding) -> Self {
                try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
                    guard let tag = try structDecoder.peekField(key: "$type", decodeValue: { d throws(CodingError.Decoding) in
                        try d.decodeString(_NewCodableTypeTagVisitor())
                    }) else {
                        throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "\(raw: escapeSwiftString(enumName)): missing '$type'")
                    }
                    \(raw: unknownGuard)
                    return try structDecoder.withWrappingDecoderSkippingPeekedField { d throws(CodingError.Decoding) in
                        switch tag {
                        \(raw: knownCases.joined(separator: "\n            "))
                        }
                    }
                }
            }
            """
        )
    }

    private static func buildNewCodableConcreteDecode(
        parsed: ParsedUnion,
        enumName: String,
        access: String
    ) -> DeclSyntax {
        var knownCases: [String] = []
        for variant in parsed.variants {
            knownCases.append(
                """
                case .\(variant.tagCaseName):
                    return .\(variant.caseIdent)(
                        try _LexiconUnionNewCoding.decodeMember(\(variant.payloadType).self, from: &d)
                    )
                """
            )
        }
        knownCases.append(
            """
            case ._petrelUnknown:
                throw CodingError.dataCorrupted(at: d.codingPath, debugDescription: "\(escapeSwiftString(enumName)): unexpected unknown tag")
            """
        )

        let unknownGuard: String
        if parsed.closed {
            unknownGuard = """
            if case let ._petrelUnknown(typeValue) = tag {
                throw CodingError.dataCorrupted(
                    at: structDecoder.codingPath,
                    debugDescription: "'\\(typeValue)' is not a member of this closed union"
                )
            }
            """
        } else {
            unknownGuard = """
            if case ._petrelUnknown = tag {
                return try structDecoder.withWrappingDecoder { d throws(CodingError.Decoding) in
                    .unexpected(try d.decode(ATProtocolUnknown.self))
                }
            }
            """
        }

        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            \(raw: access)static func decode(
                from decoder: inout JSONParserDecoder
            ) throws(CodingError.Decoding) -> Self {
                try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
                    guard let tag = try structDecoder.peekField(key: "$type", decodeValue: { d throws(CodingError.Decoding) in
                        try d.decodeString(_NewCodableTypeTagVisitor())
                    }) else {
                        throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "\(raw: escapeSwiftString(enumName)): missing '$type'")
                    }
                    \(raw: unknownGuard)
                    return try structDecoder.withWrappingDecoderSkippingPeekedField { d throws(CodingError.Decoding) in
                        switch tag {
                        \(raw: knownCases.joined(separator: "\n            "))
                        }
                    }
                }
            }
            """
        )
    }

    private static func buildNewCodableEncode(parsed: ParsedUnion, access: String) -> DeclSyntax {
        var cases: [String] = []
        for variant in parsed.variants {
            let escaped = escapeSwiftString(variant.typeIdentifier)
            cases.append(
                """
                case let .\(variant.caseIdent)(value):
                    try _LexiconUnionNewCoding.encodeMember(value, typeTag: "\(escaped)", to: &encoder)
                """
            )
        }
        if !parsed.closed {
            cases.append(
                """
                case let .unexpected(container):
                    try container.encode(to: &encoder)
                """
            )
        }

        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            \(raw: access)func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
                switch self {
                \(raw: cases.joined(separator: "\n    "))
                }
            }
            """
        )
    }

    private static func buildCBORDecode(
        parsed: ParsedUnion,
        enumName: String,
        access: String
    ) -> DeclSyntax {
        var knownCases: [String] = []
        for variant in parsed.variants {
            knownCases.append(
                """
                case .\(variant.tagCaseName):
                    return .\(variant.caseIdent)(
                        try _LexiconUnionCBORCoding.decodeMember(\(variant.payloadType).self, from: &d)
                    )
                """
            )
        }
        knownCases.append(
            """
            case ._petrelUnknown:
                throw CodingError.dataCorrupted(at: d.codingPath, debugDescription: "\(escapeSwiftString(enumName)): unexpected unknown tag")
            """
        )

        let unknownGuard: String
        if parsed.closed {
            unknownGuard = """
            if case let ._petrelUnknown(typeValue) = tag {
                throw CodingError.dataCorrupted(
                    at: structDecoder.codingPath,
                    debugDescription: "'\\(typeValue)' is not a member of this closed union"
                )
            }
            """
        } else {
            unknownGuard = """
            if case ._petrelUnknown = tag {
                return try structDecoder.withWrappingDecoder { d throws(CodingError.Decoding) in
                    .unexpected(try ATProtocolUnknown.decode(from: &d))
                }
            }
            """
        }

        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            @_optimize(size)
            \(raw: access)static func decode(
                from decoder: inout some CBORDecoderProtocol & ~Escapable
            ) throws(CodingError.Decoding) -> Self {
                try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
                    guard let tag = try structDecoder.peekField(key: "$type", decodeValue: { d throws(CodingError.Decoding) in
                        try d.decodeString(_NewCodableTypeTagVisitor())
                    }) else {
                        throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "\(raw: escapeSwiftString(enumName)): missing '$type'")
                    }
                    \(raw: unknownGuard)
                    return try structDecoder.withWrappingDecoderSkippingPeekedField { d throws(CodingError.Decoding) in
                        switch tag {
                        \(raw: knownCases.joined(separator: "\n            "))
                        }
                    }
                }
            }
            """
        )
    }

    private static func buildCBORConcreteDecode(
        parsed: ParsedUnion,
        enumName: String,
        access: String
    ) -> DeclSyntax {
        var knownCases: [String] = []
        for variant in parsed.variants {
            knownCases.append(
                """
                case .\(variant.tagCaseName):
                    return .\(variant.caseIdent)(
                        try _LexiconUnionCBORCoding.decodeMember(\(variant.payloadType).self, from: &d)
                    )
                """
            )
        }
        knownCases.append(
            """
            case ._petrelUnknown:
                throw CodingError.dataCorrupted(at: d.codingPath, debugDescription: "\(escapeSwiftString(enumName)): unexpected unknown tag")
            """
        )

        let unknownGuard: String
        if parsed.closed {
            unknownGuard = """
            if case let ._petrelUnknown(typeValue) = tag {
                throw CodingError.dataCorrupted(
                    at: structDecoder.codingPath,
                    debugDescription: "'\\(typeValue)' is not a member of this closed union"
                )
            }
            """
        } else {
            unknownGuard = """
            if case ._petrelUnknown = tag {
                return try structDecoder.withWrappingDecoder { d throws(CodingError.Decoding) in
                    .unexpected(try d.decode(ATProtocolUnknown.self))
                }
            }
            """
        }

        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            \(raw: access)static func decode(
                from decoder: inout CBORParserDecoder
            ) throws(CodingError.Decoding) -> Self {
                try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
                    guard let tag = try structDecoder.peekField(key: "$type", decodeValue: { d throws(CodingError.Decoding) in
                        try d.decodeString(_NewCodableTypeTagVisitor())
                    }) else {
                        throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "\(raw: escapeSwiftString(enumName)): missing '$type'")
                    }
                    \(raw: unknownGuard)
                    return try structDecoder.withWrappingDecoderSkippingPeekedField { d throws(CodingError.Decoding) in
                        switch tag {
                        \(raw: knownCases.joined(separator: "\n            "))
                        }
                    }
                }
            }
            """
        )
    }

    private static func buildCBOREncode(parsed: ParsedUnion, access: String) -> DeclSyntax {
        var cases: [String] = []
        for variant in parsed.variants {
            let escaped = escapeSwiftString(variant.typeIdentifier)
            cases.append(
                """
                case let .\(variant.caseIdent)(value):
                    try _LexiconUnionCBORCoding.encodeMember(value, typeTag: "\(escaped)", to: &encoder)
                """
            )
        }
        if !parsed.closed {
            cases.append(
                """
                case let .unexpected(container):
                    try encoder.encode(container)
                """
            )
        }

        return DeclSyntax(
            """
            @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
            \(raw: access)func encode(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
                switch self {
                \(raw: cases.joined(separator: "\n    "))
                }
            }
            """
        )
    }

    private static func buildHashInto(parsed: ParsedUnion, access: String) -> DeclSyntax {
        var cases: [String] = []
        for variant in parsed.variants {
            let escaped = escapeSwiftString(variant.typeIdentifier)
            cases.append(
                """
                case let .\(variant.caseIdent)(value):
                    hasher.combine("\(escaped)")
                    hasher.combine(value)
                """
            )
        }
        if !parsed.closed {
            cases.append(
                """
                case let .unexpected(container):
                    hasher.combine("unexpected")
                    hasher.combine(container)
                """
            )
        }

        return DeclSyntax(
            """
            \(raw: access)func hash(into hasher: inout Hasher) {
                switch self {
                \(raw: cases.joined(separator: "\n    "))
                }
            }
            """
        )
    }

    private static func buildEquality(parsed: ParsedUnion, access: String) -> DeclSyntax {
        var cases: [String] = []
        for variant in parsed.variants {
            cases.append(
                """
                case (.\(variant.caseIdent)(let lhsValue), .\(variant.caseIdent)(let rhsValue)):
                    return lhsValue == rhsValue
                """
            )
        }
        if !parsed.closed {
            cases.append(
                """
                case (.unexpected(let lhsValue), .unexpected(let rhsValue)):
                    return lhsValue == rhsValue
                """
            )
        }
        let totalCases = parsed.variants.count + (parsed.closed ? 0 : 1)
        if totalCases > 1 {
            cases.append(
                """
                default:
                    return false
                """
            )
        }

        return DeclSyntax(
            """
            \(raw: access)static func == (lhs: Self, rhs: Self) -> Bool {
                switch (lhs, rhs) {
                \(raw: cases.joined(separator: "\n    "))
                }
            }
            """
        )
    }

    private static func buildToCBORValue(parsed: ParsedUnion, access: String) -> DeclSyntax {
        var cases: [String] = []
        for variant in parsed.variants {
            let escaped = escapeSwiftString(variant.typeIdentifier)
            cases.append(
                """
                case let .\(variant.caseIdent)(value):
                    return try OrderedCBORMap.unionVariant(
                        typeIdentifier: "\(escaped)",
                        payload: value.toCBORValue()
                    )
                """
            )
        }
        if !parsed.closed {
            cases.append(
                """
                case let .unexpected(container):
                    return try container.toCBORValue()
                """
            )
        }

        return DeclSyntax(
            """
            \(raw: access)func toCBORValue() throws -> Any {
                switch self {
                \(raw: cases.joined(separator: "\n    "))
                }
            }
            """
        )
    }
}
