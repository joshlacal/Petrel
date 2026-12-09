import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

// MARK: - @PetrelFastJSON

public struct PetrelFastJSONMacro: ExtensionMacro {
    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo _: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        var decodableOnly = false
        if let args = attributeArguments(of: node) {
            for arg in args {
                if arg.label?.text == "decodableOnly",
                   let flag = extractBoolLiteral(arg.expression)
                {
                    decodableOnly = flag
                } else {
                    emitMacroError(
                        "petrelFastJSONInvalidArg",
                        "@PetrelFastJSON only accepts an optional static Bool literal 'decodableOnly:' argument",
                        at: arg,
                        in: context
                    )
                    return []
                }
            }
        }

        let access = MacroAccessLevel.of(declaration.modifiers).prefix
        let existing = existingConformanceNames(of: declaration)

        if decodableOnly {
            let conformance = existing.contains("_PetrelFastJSONDecodable") ? "" : ": _PetrelFastJSONDecodable"
            let ext: DeclSyntax = """
            extension \(type.trimmed)\(raw: conformance) {
                \(raw: access)static func _petrelFastDecodeJSON(from data: _PetrelMacroData) throws -> Self? {
                    if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                        return try PetrelJSON.decodeNewCodable(Self.self, from: data)
                    }
                    return nil
                }
            }
            """
            return ext.as(ExtensionDeclSyntax.self).map { [$0] } ?? []
        }

        let conformance = existing.contains("_PetrelFastJSONCodable") ? "" : ": _PetrelFastJSONCodable"
        let ext: DeclSyntax = """
        extension \(type.trimmed)\(raw: conformance) {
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
        }
        """
        return ext.as(ExtensionDeclSyntax.self).map { [$0] } ?? []
    }
}

// MARK: - @PetrelWireCodable

private enum WireKeyStrategy {
    case useDefaultKeys
    case snakeCase
}

private struct WireCodableConfig {
    let keyStrategy: WireKeyStrategy
    let decodableOnly: Bool
}

private struct WireProperty {
    let ident: String
    let identBare: String
    let caseName: String
    let wireName: String
    let typeInfo: ParsedTypeInfo

    var keyNeedsRawValue: Bool {
        stripBackticks(caseName) != wireName
    }
}

public struct PetrelWireCodableMacro: MemberMacro, ExtensionMacro {
    private static func parseConfig(
        from node: AttributeSyntax,
        in context: some MacroExpansionContext,
        diagnose: Bool
    ) -> WireCodableConfig? {
        func fail(_ id: String, _ message: String, at errNode: some SyntaxProtocol) {
            if diagnose { emitMacroError(id, message, at: errNode, in: context) }
        }

        var keyStrategy: WireKeyStrategy = .useDefaultKeys
        var decodableOnly = false

        if let args = attributeArguments(of: node) {
            for arg in args {
                let label = arg.label?.text
                switch label {
                case "keyStrategy", nil:
                    guard let member = arg.expression.as(MemberAccessExprSyntax.self) else {
                        fail(
                            "wireCodableInvalidKeyStrategy",
                            "@PetrelWireCodable 'keyStrategy' must be .useDefaultKeys or .snakeCase",
                            at: arg.expression
                        )
                        return nil
                    }
                    switch member.declName.baseName.text {
                    case "useDefaultKeys": keyStrategy = .useDefaultKeys
                    case "snakeCase": keyStrategy = .snakeCase
                    default:
                        fail(
                            "wireCodableInvalidKeyStrategy",
                            "Unknown keyStrategy '.\(member.declName.baseName.text)'; expected .useDefaultKeys or .snakeCase",
                            at: arg.expression
                        )
                        return nil
                    }

                case "decodableOnly":
                    guard let flag = extractBoolLiteral(arg.expression) else {
                        fail(
                            "wireCodableInvalidDecodableOnly",
                            "@PetrelWireCodable 'decodableOnly' must be a static Bool literal (true or false)",
                            at: arg.expression
                        )
                        return nil
                    }
                    decodableOnly = flag

                default:
                    fail(
                        "wireCodableUnknownArg",
                        "Unknown argument '\(label ?? "")' in @PetrelWireCodable",
                        at: arg
                    )
                    return nil
                }
            }
        }

        return WireCodableConfig(keyStrategy: keyStrategy, decodableOnly: decodableOnly)
    }

    private static func extractProperties(
        from structDecl: StructDeclSyntax,
        config: WireCodableConfig,
        in context: some MacroExpansionContext,
        diagnose: Bool
    ) -> (properties: [WireProperty], hasExistingCodingKeys: Bool)? {
        func fail(_ id: String, _ message: String, at errNode: some SyntaxProtocol) {
            if diagnose { emitMacroError(id, message, at: errNode, in: context) }
        }

        let codingKeyMap = existingCodingKeyMap(in: structDecl.memberBlock)
        let hasExistingCodingKeys = structDecl.memberBlock.members.contains { member in
            guard let enumDecl = member.decl.as(EnumDeclSyntax.self) else { return false }
            return stripBackticks(enumDecl.name.text) == "CodingKeys"
        }

        var properties: [WireProperty] = []
        var seenWireNames: Set<String> = []
        var hadError = false

        for member in structDecl.memberBlock.members {
            guard let varDecl = member.decl.as(VariableDeclSyntax.self) else { continue }
            if isStaticOrClass(varDecl) { continue }

            let lexiconKeyAttr = findAttribute(named: "LexiconKey", in: varDecl.attributes)
            var explicitWireKey: String?
            if let lexiconKeyAttr {
                if let args = attributeArguments(of: lexiconKeyAttr),
                   let first = args.first,
                   let name = extractStaticStringLiteral(first.expression),
                   !name.isEmpty
                {
                    explicitWireKey = name
                } else {
                    hadError = true
                    continue
                }
            }

            for binding in varDecl.bindings {
                guard isStoredBinding(binding) else { continue }
                guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self) else {
                    fail(
                        "wireCodableUnsupportedPattern",
                        "Stored properties in @PetrelWireCodable must use simple identifier bindings",
                        at: binding.pattern
                    )
                    hadError = true
                    continue
                }
                guard let typeAnnotation = binding.typeAnnotation else {
                    fail(
                        "wireCodableMissingType",
                        "Property '\(pattern.identifier.text)' in @PetrelWireCodable must have an explicit type annotation",
                        at: binding
                    )
                    hadError = true
                    continue
                }

                let ident = pattern.identifier.trimmedDescription
                let identBare = stripBackticks(ident)

                let wireName: String
                if let explicitWireKey {
                    wireName = explicitWireKey
                } else if let fromCodingKeys = codingKeyMap[identBare] {
                    wireName = fromCodingKeys
                } else if config.keyStrategy == .snakeCase {
                    wireName = camelToSnakeCase(identBare)
                } else {
                    wireName = identBare
                }

                if !seenWireNames.insert(wireName).inserted {
                    fail(
                        "wireCodableDuplicateWireKey",
                        "Duplicate wire key \"\(wireName)\" in \(structDecl.name.text)",
                        at: lexiconKeyAttr.map(Syntax.init) ?? Syntax(binding)
                    )
                    hadError = true
                    continue
                }

                let caseName = identBare == "_petrelUnknown" ? "_field_petrelUnknown" : safeIdentifier(identBare)
                properties.append(
                    WireProperty(
                        ident: ident,
                        identBare: identBare,
                        caseName: caseName,
                        wireName: wireName,
                        typeInfo: ParsedTypeInfo(typeAnnotation.type)
                    )
                )
            }
        }

        return hadError ? nil : (properties, hasExistingCodingKeys)
    }

    public static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo _: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let structDecl = declaration.as(StructDeclSyntax.self) else {
            emitMacroError(
                "wireCodableRequiresStruct",
                "@PetrelWireCodable can only be applied to a struct",
                at: node,
                in: context
            )
            return []
        }
        guard let config = parseConfig(from: node, in: context, diagnose: true),
              let (properties, hasExistingCodingKeys) = extractProperties(
                  from: structDecl,
                  config: config,
                  in: context,
                  diagnose: true
              )
        else {
            return []
        }

        let access = MacroAccessLevel.of(structDecl).prefix
        var decls: [DeclSyntax] = []

        // Synthesize CodingKeys for Foundation parity when the struct has none and keys differ from property names.
        let needsSynthesizedCodingKeys = !hasExistingCodingKeys && properties.contains(where: \.keyNeedsRawValue)
        if needsSynthesizedCodingKeys {
            let ckCases = properties.map { prop in
                if prop.keyNeedsRawValue {
                    return "case \(prop.caseName) = \"\(escapeSwiftString(prop.wireName))\""
                }
                return "case \(prop.caseName)"
            }
            decls.append(
                DeclSyntax(
                    """
                    private enum CodingKeys: String, CodingKey {
                        \(raw: ckCases.joined(separator: "\n    "))
                    }
                    """
                )
            )
        }

        // 1. _NewCodableFields with packed-UInt64 _JSONRawKeyDecodingField dispatch
        var setupLines: [String] = properties.map { prop in
            "var _nc_\(prop.identBare): \(prop.typeInfo.unwrappedType)?"
        }
        let totalBits = properties.count
        if totalBits > 64 {
            let wordCount = (totalBits + 63) / 64
            for w in 0 ..< wordCount {
                setupLines.append("var _ncSeen\(w): UInt64 = 0")
            }
        } else if totalBits > 32 {
            setupLines.append("var _ncSeen: UInt64 = 0")
        } else if totalBits > 0 {
            setupLines.append("var _ncSeen: UInt32 = 0")
        }

        let fieldCases = properties.map { "case \($0.caseName)" } + ["case _petrelUnknown"]
        let staticStringCases = properties.map {
            "case .\($0.caseName): \"\(escapeSwiftString($0.wireName))\""
        } + ["case ._petrelUnknown: \"$petrelUnknownField\""]
        let allKeysJSONSafe = properties.allSatisfy { isJSONSafeWireKey($0.wireName) }
        let fieldConformance = fieldEnumConformance(allKeysJSONSafe: allKeysJSONSafe)
        let lookupEntries = properties.map { (wireName: $0.wireName, caseName: $0.caseName) }
        let fieldRawBytesMethod = renderPackedFieldRawBytesMethod(
            entries: lookupEntries,
            fieldTypeName: "_NewCodableFields",
            unknownCase: "_petrelUnknown"
        )

        decls.append(
            DeclSyntax(
                """
                @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
                private enum _NewCodableFields: \(raw: fieldConformance) {
                    \(raw: fieldCases.joined(separator: "\n    "))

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
        )

        // 2a. Cold generic decode(from:) using _decodeEachFieldCompact + @_optimize(size)
        var decodeCases: [String] = []
        for (idx, prop) in properties.enumerated() {
            let sVar = totalBits > 64 ? "_ncSeen\(idx / 64)" : "_ncSeen"
            let sBit = idx % 64
            let decodeType = prop.typeInfo.isOptional
                ? "\(prop.typeInfo.unwrappedType)?"
                : prop.typeInfo.unwrappedType
            decodeCases.append(
                """
                case .\(prop.caseName):
                    if (\(sVar) & (1 << \(sBit))) != 0 { return }
                    \(sVar) |= 1 << \(sBit)
                    _nc_\(prop.identBare) = try _PetrelWireValueCoding.decode(\(decodeType).self, from: &valueDecoder)
                """
            )
        }
        decodeCases.append(
            """
            case ._petrelUnknown:
                break
            """
        )

        var requiredGuards: [String] = []
        for prop in properties where !prop.typeInfo.isOptional {
            let escapedWire = escapeSwiftString(prop.wireName)
            requiredGuards.append(
                """
                guard let _nc_\(prop.identBare) else {
                    try _LexiconNewCodableHelpers.throwMissingRequiredField("\(escapedWire)", at: structDecoder.codingPath)
                }
                """
            )
        }

        let coldInitArgs = properties.map { prop in
            "\(prop.identBare): _nc_\(prop.identBare)"
        }.joined(separator: ", ")
        let constructExpr = properties.isEmpty ? "Self()" : "Self(\(coldInitArgs))"
        let valParam = properties.isEmpty ? "_" : "valueDecoder"

        decls.append(
            DeclSyntax(
                """
                @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
                @inline(never)
                @_optimize(size)
                \(raw: access)static func decode(
                    from decoder: inout some JSONDecoderProtocol & ~Escapable
                ) throws(CodingError.Decoding) -> Self {
                    try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in
                        \(raw: setupLines.joined(separator: "\n        "))
                        var _field: _NewCodableFields = ._petrelUnknown
                        try structDecoder._decodeEachFieldCompact { fieldDecoder throws(CodingError.Decoding) in
                            _field = try fieldDecoder.decode(_NewCodableFields.self)
                        } andValue: { \(raw: valParam) throws(CodingError.Decoding) in
                            switch _field {
                            \(raw: decodeCases.joined(separator: "\n            "))
                            }
                        }
                        \(raw: requiredGuards.joined(separator: "\n        "))
                        return \(raw: constructExpr)
                    }
                }
                """
            )
        )

        // 2b. Hot concrete JSONParserDecoder decode(from:) with _decodeStructFast + speculative wire-order
        var specLines: [String] = []
        if !properties.isEmpty && properties.count <= 24 {
            for (idx, prop) in properties.enumerated() {
                if !isJSONSafeWireKey(prop.wireName) {
                    specLines.append("break spec")
                    break
                }
                let escapedWire = escapeSwiftString(prop.wireName)
                let sVar = totalBits > 64 ? "_ncSeen\(idx / 64)" : "_ncSeen"
                let sBit = idx % 64
                if !prop.typeInfo.isOptional {
                    if isTrySpecPrimitiveType(prop.typeInfo.unwrappedType) {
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
                        specLines.append(
                            """
                            if _d._tryMatchSpecKey("\\"\(escapedWire)\\":", cursor: _c) {
                                \(sVar) |= 1 << \(sBit)
                                _nc_\(prop.identBare) = try _PetrelWireValueCoding.decode(\(prop.typeInfo.unwrappedType).self, from: &_d)
                                _c.hasMore = try _d._advanceObjectField(&_c)
                                if !_c.hasMore { break spec }
                            } else {
                                break spec
                            }
                            """
                        )
                    }
                } else if isTrySpecStringType(prop.typeInfo.unwrappedType) {
                    specLines.append(
                        """
                        if try _d._trySpecOptionalField("\\"\(escapedWire)\\":", into: &_nc_\(prop.identBare), cursor: &_c) {
                            \(sVar) |= 1 << \(sBit)
                            if !_c.hasMore { break spec }
                        }
                        """
                    )
                } else {
                    specLines.append(
                        """
                        if _d._tryMatchSpecKey("\\"\(escapedWire)\\":", cursor: _c) {
                            \(sVar) |= 1 << \(sBit)
                            _nc_\(prop.identBare) = try _PetrelWireValueCoding.decode(\(prop.typeInfo.unwrappedType)?.self, from: &_d)
                            _c.hasMore = try _d._advanceObjectField(&_c)
                            if !_c.hasMore { break spec }
                        }
                        """
                    )
                }
            }
        }

        var fastSwitchCases: [String] = []
        for (idx, prop) in properties.enumerated() {
            let sVar = totalBits > 64 ? "_ncSeen\(idx / 64)" : "_ncSeen"
            let sBit = idx % 64
            let fastDecodeStmt: String
            if !prop.typeInfo.isOptional && isTrySpecPrimitiveType(prop.typeInfo.unwrappedType) {
                fastDecodeStmt = "try _d._decodeField(into: &_nc_\(prop.identBare))"
            } else if prop.typeInfo.isOptional && isTrySpecStringType(prop.typeInfo.unwrappedType) {
                fastDecodeStmt = "try _d._decodeOptionalField(into: &_nc_\(prop.identBare))"
            } else {
                let decodeType = prop.typeInfo.isOptional
                    ? "\(prop.typeInfo.unwrappedType)?"
                    : prop.typeInfo.unwrappedType
                fastDecodeStmt = "_nc_\(prop.identBare) = try _PetrelWireValueCoding.decode(\(decodeType).self, from: &_d)"
            }
            fastSwitchCases.append(
                """
                case .\(prop.caseName):
                    if (\(sVar) & (1 << \(sBit))) != 0 {
                        try _d._skipUnknownValue(&_c)
                    } else {
                        \(sVar) |= 1 << \(sBit)
                        \(fastDecodeStmt)
                    }
                """
            )
        }
        fastSwitchCases.append(
            """
            case ._petrelUnknown:
                try _d._skipUnknownValue(&_c)
            """
        )

        let requiredIndexed = properties.enumerated().filter { !$0.element.typeInfo.isOptional }
        let useBitmaskCheck = totalBits <= 64
            && requiredIndexed.count >= 2
            && requiredIndexed.allSatisfy { !$0.element.wireName.contains("\0") }

        var fastRequiredChecks: [String] = []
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
            fastRequiredChecks.append(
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
                fastRequiredChecks.append(
                    """
                    guard let _nc_\(prop.identBare) else {
                        try _LexiconNewCodableHelpers.throwMissingRequiredField("\(escapedWire)", at: _d.codingPath)
                    }
                    """
                )
            }
        }

        let fastInitArgs = properties.map { prop in
            if useBitmaskCheck && !prop.typeInfo.isOptional {
                return "\(prop.identBare): _nc_\(prop.identBare).unsafelyUnwrapped"
            }
            return "\(prop.identBare): _nc_\(prop.identBare)"
        }.joined(separator: ", ")
        let fastConstructExpr = properties.isEmpty ? "Self()" : "Self(\(fastInitArgs))"
        let specBlock = specLines.isEmpty
            ? ""
            : """
            if _c.hasMore {
                spec: do {
                    \(specLines.joined(separator: "\n            "))
                }
            }
            """

        decls.append(
            DeclSyntax(
                """
                @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
                \(raw: access)static func decode(
                    from decoder: inout JSONParserDecoder
                ) throws(CodingError.Decoding) -> Self {
                    try decoder._decodeStructFast { _d, _c throws(CodingError.Decoding) in
                        \(raw: setupLines.joined(separator: "\n        "))
                        \(raw: specBlock)
                        while _c.hasMore {
                            switch try _d._readFieldKey(_NewCodableFields.self) {
                            \(raw: fastSwitchCases.joined(separator: "\n            "))
                            }
                            _c.hasMore = try _d._advanceObjectField(&_c)
                        }
                        \(raw: fastRequiredChecks.joined(separator: "\n        "))
                        return \(raw: fastConstructExpr)
                    }
                }
                """
            )
        )

        // 3. encode(to:) when !decodableOnly with _reserveCompactCapacity + _encodePreformatted
        if !config.decodableOnly {
            var encodeLines: [String] = []
            if !properties.isEmpty {
                let reserveEstimate = estimateCompactEncodeCapacity(
                    wireNames: properties.map(\.wireName),
                    includesDollarType: false,
                    typeIdentifierLength: 0
                )
                encodeLines.append("d._reserveCompactCapacity(\(reserveEstimate))")
            }
            var emittedGuaranteed = false
            var hadPrecedingOptional = false
            for prop in properties {
                let wireSafe = isJSONSafeWireKey(prop.wireName)
                let preformatScalar = isPreformattedScalarType(prop.typeInfo.unwrappedType)
                    || prop.typeInfo.unwrappedType == "URL"
                    || prop.typeInfo.unwrappedType == "Foundation.URL"
                    || prop.typeInfo.unwrappedType == "[URL]"
                    || prop.typeInfo.unwrappedType == "[Foundation.URL]"
                let escapedWire = escapeSwiftString(prop.wireName)
                let canPreformatFirst = wireSafe && preformatScalar && !emittedGuaranteed && !hadPrecedingOptional && !prop.typeInfo.isOptional
                let canPreformatSubsequent = wireSafe && preformatScalar && emittedGuaranteed
                if prop.typeInfo.isOptional {
                    if canPreformatSubsequent {
                        encodeLines.append(
                            """
                            if let value = self.\(prop.ident) {
                                try d._encodePreformatted(",\\"\(escapedWire)\\":", value: _PetrelWireValueCoding.encodableValue(value))
                            }
                            """
                        )
                    } else {
                        encodeLines.append(
                            """
                            if let value = self.\(prop.ident) {
                                try d.encode(field: _NewCodableFields.\(prop.caseName), value: _PetrelWireValueCoding.encodableValue(value))
                            }
                            """
                        )
                    }
                    hadPrecedingOptional = true
                } else {
                    if canPreformatFirst {
                        encodeLines.append(
                            "try d._encodePreformatted(\"\\\"\(escapedWire)\\\":\", value: _PetrelWireValueCoding.encodableValue(self.\(prop.ident)))"
                        )
                    } else if canPreformatSubsequent {
                        encodeLines.append(
                            "try d._encodePreformatted(\",\\\"\(escapedWire)\\\":\", value: _PetrelWireValueCoding.encodableValue(self.\(prop.ident)))"
                        )
                    } else {
                        encodeLines.append(
                            "try d.encode(field: _NewCodableFields.\(prop.caseName), value: _PetrelWireValueCoding.encodableValue(self.\(prop.ident)))"
                        )
                    }
                    emittedGuaranteed = true
                }
            }
            let dictParam = encodeLines.isEmpty ? "_" : "d"
            decls.append(
                DeclSyntax(
                    """
                    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
                    \(raw: access)func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
                        try encoder.encodeDictionary { \(raw: dictParam) throws(CodingError.Encoding) in
                            \(raw: encodeLines.joined(separator: "\n        "))
                        }
                    }
                    """
                )
            )
        }

        return decls
    }

    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo _: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        guard let structDecl = declaration.as(StructDeclSyntax.self),
              let config = parseConfig(from: node, in: context, diagnose: false),
              extractProperties(from: structDecl, config: config, in: context, diagnose: false) != nil
        else {
            return []
        }

        let access = MacroAccessLevel.of(structDecl).prefix
        let existing = existingConformanceNames(of: structDecl)
        var extensions: [ExtensionDeclSyntax] = []

        if config.decodableOnly {
            if !existing.contains("PetrelJSONDecodable") {
                let ncExt: DeclSyntax = """
                @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
                extension \(type.trimmed): PetrelJSONDecodable {}
                """
                if let ext = ncExt.as(ExtensionDeclSyntax.self) {
                    extensions.append(ext)
                }
            }
            let fastConformance = existing.contains("_PetrelFastJSONDecodable") ? "" : ": _PetrelFastJSONDecodable"
            let fastExt: DeclSyntax = """
            extension \(type.trimmed)\(raw: fastConformance) {
                \(raw: access)static func _petrelFastDecodeJSON(from data: _PetrelMacroData) throws -> Self? {
                    if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
                        return try PetrelJSON.decodeNewCodable(Self.self, from: data)
                    }
                    return nil
                }
            }
            """
            if let ext = fastExt.as(ExtensionDeclSyntax.self) {
                extensions.append(ext)
            }
        } else {
            if !existing.contains("PetrelJSONCodable") {
                let ncExt: DeclSyntax = """
                @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
                extension \(type.trimmed): PetrelJSONCodable {}
                """
                if let ext = ncExt.as(ExtensionDeclSyntax.self) {
                    extensions.append(ext)
                }
            }
            let fastConformance = existing.contains("_PetrelFastJSONCodable") ? "" : ": _PetrelFastJSONCodable"
            let fastExt: DeclSyntax = """
            extension \(type.trimmed)\(raw: fastConformance) {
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
            }
            """
            if let ext = fastExt.as(ExtensionDeclSyntax.self) {
                extensions.append(ext)
            }
        }

        return extensions
    }
}
