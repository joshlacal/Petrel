import PetrelSyntaxCore
import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxMacros

// MARK: - Diagnostics

struct AttachedMacroDiagnostic: DiagnosticMessage, Error, Sendable {
    let message: String
    let diagnosticID: MessageID
    let severity: DiagnosticSeverity

    init(_ id: String, message: String, severity: DiagnosticSeverity = .error) {
        self.message = message
        diagnosticID = MessageID(domain: "PetrelMacros", id: id)
        self.severity = severity
    }
}

func emitMacroError(
    _ id: String,
    _ message: String,
    at node: some SyntaxProtocol,
    in context: some MacroExpansionContext
) {
    context.diagnose(
        Diagnostic(
            node: Syntax(node),
            message: AttachedMacroDiagnostic(id, message: message)
        )
    )
}

// MARK: - Exact Petrel NSID & Type Identifier Validation

/// Delegates bare NSID validation directly to `PetrelSyntaxCore.ATProtoSyntax`
/// (single source of truth shared with `Petrel` runtime and literal macros).
enum NSIDValidation {
    private static let hash: UInt8 = 0x23

    /// Validates a bare NSID (e.g. `app.bsky.feed.post`), returning `nil` on success
    /// or Petrel's exact failure reason on error.
    static func validateNSID(_ value: String) -> String? {
        ATProtoSyntax.nsidFailure(value)
    }

    /// Validates a Lexicon `$type` identifier: either a bare NSID (`app.bsky.embed.images`)
    /// or `<nsid>#<fragment>` (`app.bsky.richtext.facet#link`).
    static func validateTypeIdentifier(_ value: String) -> String? {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty else { return "is empty" }

        if let hashIndex = bytes.firstIndex(of: hash) {
            let nsidPrefix = String(decoding: bytes[..<hashIndex], as: UTF8.self)
            if let nsidError = validateNSID(nsidPrefix) {
                return "invalid NSID before '#': \(nsidError)"
            }
            let fragmentStart = hashIndex + 1
            guard fragmentStart < bytes.count else {
                return "fragment after '#' is empty"
            }
            let fragment = bytes[fragmentStart...]
            guard fragment.count <= 63 else {
                return "fragment after '#' is longer than 63 characters"
            }
            guard SyntaxByte.isAlpha(bytes[fragmentStart]) else {
                return "fragment after '#' must start with a letter"
            }
            for byte in fragment {
                if byte == hash {
                    return "contains multiple '#' separators"
                }
                guard SyntaxByte.isAlphanumeric(byte) else {
                    return "fragment after '#' must contain only letters and digits"
                }
            }
            return nil
        }

        return validateNSID(value)
    }
}

// MARK: - Access Control & Naming

enum MacroAccessLevel {
    case `public`
    case `package`
    case internalOrLower

    var prefix: String {
        switch self {
        case .public: "public "
        case .package: "package "
        case .internalOrLower: ""
        }
    }

    static func of(_ modifiers: DeclModifierListSyntax) -> MacroAccessLevel {
        for modifier in modifiers {
            switch modifier.name.tokenKind {
            case .keyword(.public), .keyword(.open):
                return .public
            case .keyword(.package):
                return .package
            default:
                continue
            }
        }
        return .internalOrLower
    }

    static func of(_ decl: some WithModifiersSyntax) -> MacroAccessLevel {
        of(decl.modifiers)
    }
}

func stripBackticks(_ name: String) -> String {
    if name.hasPrefix("`"), name.hasSuffix("`"), name.count >= 2 {
        return String(name.dropFirst().dropLast())
    }
    return name
}

private let swiftReservedCaseKeywords: Set<String> = [
    "associatedtype", "class", "deinit", "enum", "extension", "fileprivate",
    "func", "import", "init", "inout", "internal", "let", "open", "operator",
    "private", "precedencegroup", "protocol", "public", "rethrows", "static",
    "struct", "subscript", "typealias", "var", "break", "case", "catch",
    "continue", "default", "defer", "do", "else", "fallthrough", "for",
    "guard", "if", "in", "repeat", "return", "throw", "switch", "where",
    "while", "as", "false", "is", "nil", "self", "Self", "super", "throws",
    "true", "try", "Any", "Type",
]

func safeIdentifier(_ bare: String) -> String {
    if swiftReservedCaseKeywords.contains(bare) {
        return "`\(bare)`"
    }
    return bare
}

func escapeSwiftString(_ value: String) -> String {
    var result = ""
    result.reserveCapacity(value.utf8.count)
    for scalar in value.unicodeScalars {
        switch scalar {
        case "\\": result += "\\\\"
        case "\"": result += "\\\""
        case "\n": result += "\\n"
        case "\r": result += "\\r"
        case "\t": result += "\\t"
        case "\0": result += "\\0"
        default:
            if scalar.value < 0x20 || scalar.value == 0x7F {
                result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
    }
    return result
}

/// Acronym-aware camelCase to snake_case conversion matching Petrel OAuth/wire models:
/// `requestURI` -> `request_uri`, `jwksUri` -> `jwks_uri`,
/// `clientIdMetadataDocumentSupported` -> `client_id_metadata_document_supported`.
func camelToSnakeCase(_ input: String) -> String {
    let chars = Array(input)
    guard !chars.isEmpty else { return input }
    var out = ""
    out.reserveCapacity(chars.count + 4)
    for i in chars.indices {
        let c = chars[i]
        if c.isASCII, c.isUppercase {
            if i > 0 {
                let prev = chars[i - 1]
                let nextIsLower = (i + 1 < chars.count) && chars[i + 1].isASCII && chars[i + 1].isLowercase
                if prev.isASCII && (prev.isLowercase || prev.isNumber) {
                    out.append("_")
                } else if prev.isASCII && prev.isUppercase && nextIsLower {
                    out.append("_")
                }
            }
            out.append(c.lowercased())
        } else {
            out.append(c)
        }
    }
    return out
}

// MARK: - Syntax Parsing Helpers

func extractStaticStringLiteral(_ expr: ExprSyntax) -> String? {
    guard let stringLiteral = expr.as(StringLiteralExprSyntax.self) else {
        return nil
    }
    for segment in stringLiteral.segments {
        if case .expressionSegment = segment {
            return nil
        }
    }
    return stringLiteral.representedLiteralValue
}

func extractBoolLiteral(_ expr: ExprSyntax) -> Bool? {
    guard let boolLiteral = expr.as(BooleanLiteralExprSyntax.self) else {
        return nil
    }
    switch boolLiteral.literal.tokenKind {
    case .keyword(.true): return true
    case .keyword(.false): return false
    default: return nil
    }
}

func attributeBaseName(_ attr: AttributeSyntax) -> String {
    let trimmed = attr.attributeName.trimmedDescription
    if let dotIdx = trimmed.lastIndex(of: ".") {
        return String(trimmed[trimmed.index(after: dotIdx)...])
    }
    return trimmed
}

func findAttribute(named target: String, in attributes: AttributeListSyntax) -> AttributeSyntax? {
    for element in attributes {
        guard case let .attribute(attr) = element else { continue }
        if attributeBaseName(attr) == target {
            return attr
        }
    }
    return nil
}

func attributeArguments(of attr: AttributeSyntax) -> LabeledExprListSyntax? {
    guard case let .argumentList(list) = attr.arguments else {
        return nil
    }
    return list
}

func isStaticOrClass(_ decl: VariableDeclSyntax) -> Bool {
    decl.modifiers.contains { modifier in
        switch modifier.name.tokenKind {
        case .keyword(.static), .keyword(.class):
            return true
        default:
            return false
        }
    }
}

func isStoredBinding(_ binding: PatternBindingSyntax) -> Bool {
    guard let accessorBlock = binding.accessorBlock else {
        return true
    }
    switch accessorBlock.accessors {
    case .getter:
        return false
    case let .accessors(list):
        for accessor in list {
            switch accessor.accessorSpecifier.tokenKind {
            case .keyword(.willSet), .keyword(.didSet):
                continue
            default:
                return false
            }
        }
        return true
    }
}

func existingConformanceNames(of decl: some DeclGroupSyntax) -> Set<String> {
    guard let inheritance = decl.inheritanceClause else { return [] }
    var names: Set<String> = []
    for inherited in inheritance.inheritedTypes {
        let raw = inherited.type.trimmedDescription
        if let dotIdx = raw.lastIndex(of: ".") {
            names.insert(String(raw[raw.index(after: dotIdx)...]))
        } else {
            names.insert(raw)
        }
    }
    return names
}

func existingCodingKeyMap(in memberBlock: MemberBlockSyntax) -> [String: String] {
    var result: [String: String] = [:]
    for member in memberBlock.members {
        guard let enumDecl = member.decl.as(EnumDeclSyntax.self),
              stripBackticks(enumDecl.name.text) == "CodingKeys"
        else {
            continue
        }
        for caseMember in enumDecl.memberBlock.members {
            guard let caseDecl = caseMember.decl.as(EnumCaseDeclSyntax.self) else { continue }
            for element in caseDecl.elements {
                let caseName = stripBackticks(element.name.text)
                if let rawValue = element.rawValue?.value,
                   let literal = extractStaticStringLiteral(rawValue)
                {
                    result[caseName] = literal
                } else {
                    result[caseName] = caseName
                }
            }
        }
    }
    return result
}

// MARK: - Type Analysis

struct ParsedTypeInfo {
    let originalType: String
    let unwrappedType: String
    let isOptional: Bool
    let isTriState: Bool
    let triStateWrappedType: String?
    let isNullAware: Bool
    let isData: Bool
    let isStringArray: Bool
    let isIntArray: Bool

    init(_ syntax: TypeSyntax) {
        let trimmed = syntax.trimmed
        originalType = trimmed.description

        let baseSyntax: TypeSyntax
        if let opt = trimmed.as(OptionalTypeSyntax.self) {
            isOptional = true
            baseSyntax = opt.wrappedType.trimmed
        } else if let iuo = trimmed.as(ImplicitlyUnwrappedOptionalTypeSyntax.self) {
            isOptional = true
            baseSyntax = iuo.wrappedType.trimmed
        } else if let ident = trimmed.as(IdentifierTypeSyntax.self),
                  ident.name.text == "Optional",
                  let args = ident.genericArgumentClause?.arguments,
                  args.count == 1,
                  let argType = args.first?.argument.as(TypeSyntax.self)
        {
            isOptional = true
            baseSyntax = argType.trimmed
        } else if let member = trimmed.as(MemberTypeSyntax.self),
                  member.name.text == "Optional",
                  let args = member.genericArgumentClause?.arguments,
                  args.count == 1,
                  let argType = args.first?.argument.as(TypeSyntax.self)
        {
            isOptional = true
            baseSyntax = argType.trimmed
        } else {
            isOptional = false
            baseSyntax = trimmed
        }

        let unwrappedStr = baseSyntax.description
        unwrappedType = unwrappedStr

        // Check ATProtoNullable<Wrapped>
        if let ident = baseSyntax.as(IdentifierTypeSyntax.self),
           ident.name.text == "ATProtoNullable",
           let args = ident.genericArgumentClause?.arguments,
           args.count == 1,
           let argType = args.first?.argument.as(TypeSyntax.self)
        {
            isTriState = true
            triStateWrappedType = argType.trimmedDescription
        } else if let member = baseSyntax.as(MemberTypeSyntax.self),
                  member.name.text == "ATProtoNullable",
                  let args = member.genericArgumentClause?.arguments,
                  args.count == 1,
                  let argType = args.first?.argument.as(TypeSyntax.self)
        {
            isTriState = true
            triStateWrappedType = argType.trimmedDescription
        } else {
            isTriState = false
            triStateWrappedType = nil
        }

        let simpleName: String
        if let ident = baseSyntax.as(IdentifierTypeSyntax.self) {
            simpleName = ident.name.text
        } else if let member = baseSyntax.as(MemberTypeSyntax.self) {
            simpleName = member.name.text
        } else {
            simpleName = unwrappedStr
        }

        isNullAware = simpleName == "ATProtocolUnknown" || simpleName == "ATProtoData"
        isData = simpleName == "Data"

        if let arr = baseSyntax.as(ArrayTypeSyntax.self) {
            let elem = arr.element.trimmedDescription
            isStringArray = elem == "String" || elem == "Swift.String"
            isIntArray = elem == "Int" || elem == "Swift.Int"
        } else {
            isStringArray = false
            isIntArray = false
        }
    }
}

// MARK: - UTF-8 Length Bucketing for Fast Key Dispatch

struct UTF8LengthBucket {
    let byteLength: Int
    let entries: [(wireName: String, caseName: String)]
}

func bucketByUTF8Length(_ entries: [(wireName: String, caseName: String)]) -> [UTF8LengthBucket] {
    var grouped: [Int: [(wireName: String, caseName: String)]] = [:]
    for entry in entries {
        grouped[entry.wireName.utf8.count, default: []].append(entry)
    }
    return grouped.keys.sorted().map { len in
        UTF8LengthBucket(byteLength: len, entries: grouped[len]!)
    }
}

/// Generates a length-switched `UTF8SpanComparator` `field(for key: UTF8Span)` body.
func renderLengthSwitchedFieldLookup(
    entries: [(wireName: String, caseName: String)],
    unknownCase: String
) -> String {
    guard !entries.isEmpty else {
        return "return .\(unknownCase)"
    }
    let buckets = bucketByUTF8Length(entries)
    var lines: [String] = []
    lines.append("let cmp = UTF8SpanComparator(key)")
    lines.append("switch key.count {")
    for bucket in buckets {
        lines.append("case \(bucket.byteLength):")
        lines.append("    switch cmp {")
        for (wireName, caseName) in bucket.entries {
            lines.append("    case \"\(escapeSwiftString(wireName))\": return .\(caseName)")
        }
        lines.append("    default: return .\(unknownCase)")
        lines.append("    }")
    }
    lines.append("default:")
    lines.append("    return .\(unknownCase)")
    lines.append("}")
    return lines.joined(separator: "\n")
}
