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
        return "return Self.\(unknownCase)"
    }
    let buckets = bucketByUTF8Length(entries)
    var lines: [String] = []
    lines.append("let cmp = UTF8SpanComparator(key)")
    lines.append("switch key.count {")
    for bucket in buckets {
        lines.append("case \(bucket.byteLength):")
        lines.append("    switch cmp {")
        for (wireName, caseName) in bucket.entries {
            lines.append("    case \"\(escapeSwiftString(wireName))\": return Self.\(caseName)")
        }
        lines.append("    default: return Self.\(unknownCase)")
        lines.append("    }")
    }
    lines.append("default:")
    lines.append("    return Self.\(unknownCase)")
    lines.append("}")
    return lines.joined(separator: "\n")
}

// MARK: - Wave 2M–5E Packed-UInt64 Key Dispatch & Preformatted Encoding Helpers

/// Returns true iff `key` consists solely of printable ASCII bytes that never require
/// JSON escaping (`0x20...0x7E`, excluding `"`, `\`, and `/` for `withoutEscapingSlashes` parity).
func isJSONSafeWireKey(_ key: String) -> Bool {
    key.utf8.allSatisfy { b in
        b >= 0x20 && b <= 0x7E && b != 0x22 && b != 0x5C && b != 0x2F
    }
}

/// Returns the conformance list for `_NewCodableFields` on JSON structs.
func fieldEnumConformance(allKeysJSONSafe: Bool) -> String {
    if allKeysJSONSafe {
        return "JSONOptimizedCodingField, _JSONRawKeyDecodingField, Equatable"
    }
    return "StaticStringCodingField, RawByteEquivalenceDecodingField, _JSONRawKeyDecodingField, Equatable"
}

/// Returns true iff `unwrappedType` is a concrete primitive supported directly by
/// `JSONParserDecoder._trySpecField` and `_decodeField`.
func isTrySpecPrimitiveType(_ unwrappedType: String) -> Bool {
    switch unwrappedType {
    case "String", "Swift.String",
         "Int", "Swift.Int",
         "Int64", "Swift.Int64",
         "Int32", "Swift.Int32",
         "UInt64", "Swift.UInt64",
         "UInt32", "Swift.UInt32",
         "Bool", "Swift.Bool",
         "Double", "Swift.Double":
        return true
    default:
        return false
    }
}

func isTrySpecStringType(_ unwrappedType: String) -> Bool {
    unwrappedType == "String" || unwrappedType == "Swift.String"
}

/// Conservative upfront compact buffer reservation hint for `DictionaryEncoder._reserveCompactCapacity`.
func isPreformattedScalarType(_ typeName: String) -> Bool {
    switch typeName {
    case "String", "Swift.String",
         "Bool", "Swift.Bool",
         "Int", "Swift.Int", "Int8", "Int16", "Int32", "Int64",
         "Swift.Int8", "Swift.Int16", "Swift.Int32", "Swift.Int64",
         "UInt", "Swift.UInt", "UInt8", "UInt16", "UInt32", "UInt64",
         "Swift.UInt8", "Swift.UInt16", "Swift.UInt32", "Swift.UInt64",
         "Double", "Swift.Double", "Float", "Swift.Float",
         "Data", "Foundation.Data",
         "DID", "Handle", "ATProtocolURI", "CIDString", "NSID",
         "RecordKey", "TID", "ATIdentifier", "SpaceRef", "URI",
         "LanguageCodeContainer",
         "[String]", "[Int]", "[Int64]", "[Int32]", "[UInt64]", "[UInt32]",
         "[UInt8]", "[Double]", "[Float]", "[String: String]":
        return true
    default:
        return false
    }
}

func estimateCompactEncodeCapacity(
    wireNames: [String],
    includesDollarType: Bool,
    typeIdentifierLength: Int
) -> Int {
    var total = 4
    if includesDollarType {
        total += 12 + typeIdentifierLength
    }
    for name in wireNames {
        total += name.utf8.count + 16
    }
    return min(total, 1024)
}

func cborCanonicalLessThan(_ lhs: String, _ rhs: String) -> Bool {
    let lBytes = Array(lhs.utf8)
    let rBytes = Array(rhs.utf8)
    if lBytes.count != rBytes.count {
        return lBytes.count < rBytes.count
    }
    return lBytes.lexicographicallyPrecedes(rBytes)
}

func cborTextHeaderBytes(length: Int) -> [UInt8] {
    if length < 24 {
        return [0x60 + UInt8(length)]
    }
    if length <= 0xFF {
        return [0x78, UInt8(length)]
    }
    if length <= 0xFFFF {
        return [0x79, UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)]
    }
    return [
        0x7A,
        UInt8((length >> 24) & 0xFF),
        UInt8((length >> 16) & 0xFF),
        UInt8((length >> 8) & 0xFF),
        UInt8(length & 0xFF),
    ]
}

private func hexEscapeBytes(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "\\u{%02x}", $0) }.joined()
}

func cborPreframedKeyLiteral(_ wireName: String) -> String? {
    let utf8Count = wireName.utf8.count
    guard utf8Count > 0, utf8Count <= 127 else { return nil }
    let hdr = hexEscapeBytes(cborTextHeaderBytes(length: utf8Count))
    return "\"\(hdr)\(escapeSwiftString(wireName))\""
}

func cborPreframedKeyAndValueLiteral(_ wireName: String, value: String) -> String? {
    let keyLen = wireName.utf8.count
    let valLen = value.utf8.count
    guard keyLen <= 127, valLen <= 127 else { return nil }
    let kHdr = hexEscapeBytes(cborTextHeaderBytes(length: keyLen))
    let vHdr = hexEscapeBytes(cborTextHeaderBytes(length: valLen))
    return "\"\(kHdr)\(escapeSwiftString(wireName))\(vHdr)\(escapeSwiftString(value))\""
}

func isCBORTrySpecPrimitiveType(_ unwrappedType: String) -> Bool {
    switch unwrappedType {
    case "String", "Swift.String",
         "Int", "Swift.Int",
         "Int64", "Swift.Int64",
         "Int32", "Swift.Int32",
         "UInt64", "Swift.UInt64",
         "UInt32", "Swift.UInt32",
         "Bool", "Swift.Bool",
         "Double", "Swift.Double":
        return true
    default:
        return false
    }
}

func estimateCBORCompactCapacity(
    wireNames: [String],
    includesDollarType: Bool,
    typeIdentifierLength: Int
) -> Int {
    var total = 4
    if includesDollarType {
        total += 10 + typeIdentifierLength
    }
    for name in wireNames {
        total += name.utf8.count + 14
    }
    return min(total, 1024)
}

private func packLE16(_ bytes: ArraySlice<UInt8>) -> UInt16 {
    let i = bytes.startIndex
    return UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8)
}

private func packLE24(_ bytes: ArraySlice<UInt8>) -> UInt32 {
    let i = bytes.startIndex
    return UInt32(bytes[i]) | (UInt32(bytes[i + 1]) << 8) | (UInt32(bytes[i + 2]) << 16)
}

private func packLE32(_ bytes: ArraySlice<UInt8>) -> UInt32 {
    let i = bytes.startIndex
    return UInt32(bytes[i])
        | (UInt32(bytes[i + 1]) << 8)
        | (UInt32(bytes[i + 2]) << 16)
        | (UInt32(bytes[i + 3]) << 24)
}

private func packLE5to7(_ bytes: [UInt8]) -> UInt64 {
    let lo = UInt64(packLE32(bytes[0 ..< 4]))
    let hi = UInt64(packLE32(bytes[(bytes.count - 4) ..< bytes.count]))
    return lo | (hi << 32)
}

private func packLE64(_ bytes: ArraySlice<UInt8>) -> UInt64 {
    let i = bytes.startIndex
    var val: UInt64 = 0
    for shift in 0 ..< 8 {
        val |= UInt64(bytes[i + shift]) << (shift * 8)
    }
    return val
}

private func hexU8(_ v: UInt8) -> String {
    let s = String(v, radix: 16, uppercase: true)
    return "0x" + String(repeating: "0", count: max(0, 2 - s.count)) + s
}

private func hexU16(_ v: UInt16) -> String {
    let s = String(v, radix: 16, uppercase: true)
    return "0x" + String(repeating: "0", count: max(0, 4 - s.count)) + s
}

private func hexU32(_ v: UInt32) -> String {
    let s = String(v, radix: 16, uppercase: true)
    return "0x" + String(repeating: "0", count: max(0, 8 - s.count)) + s
}

private func hexU64(_ v: UInt64) -> String {
    let s = String(v, radix: 16, uppercase: true)
    return "0x" + String(repeating: "0", count: max(0, 16 - s.count)) + s
}

/// Finds a byte offset within `0..<length` that best partitions a bucket of equal-length >16B strings.
private func bestDistinguishingOffset(for entries: [(wireName: String, caseName: String)], length: Int) -> Int? {
    guard entries.count >= 2, length > 0 else { return nil }
    let byteArrays = entries.map { Array($0.wireName.utf8) }
    var bestOffset = -1
    var bestUnique = 1
    for offset in 0 ..< length {
        var seen: Set<UInt8> = []
        for arr in byteArrays {
            seen.insert(arr[offset])
        }
        if seen.count > bestUnique {
            bestUnique = seen.count
            bestOffset = offset
            if bestUnique == entries.count {
                break
            }
        }
    }
    return bestOffset >= 0 ? bestOffset : nil
}

/// Renders the little-endian packed-UInt64 switch body over `(_base: UnsafePointer<UInt8>, _count: Int)`.
func renderPackedRawByteDispatchBody(
    entries: [(wireName: String, caseName: String)],
    returnCase: (String) -> String,
    onMissStatement: String
) -> String {
    guard !entries.isEmpty else {
        return onMissStatement
    }
    let buckets = bucketByUTF8Length(entries)
    let emptyBucket = buckets.first(where: { $0.byteLength == 0 })
    let nonEmptyBuckets = buckets.filter { $0.byteLength > 0 }

    var lines: [String] = []
    if let emptyEntry = emptyBucket?.entries.first {
        lines.append("if _count == 0 { \(returnCase(emptyEntry.caseName)) }")
    }
    if nonEmptyBuckets.isEmpty {
        lines.append(onMissStatement)
        return lines.joined(separator: "\n")
    }

    lines.append("switch _count {")
    for bucket in nonEmptyBuckets {
        let length = bucket.byteLength
        let items = bucket.entries
        lines.append("case \(length):")
        switch length {
        case 1:
            if items.count == 1 {
                let b0 = Array(items[0].wireName.utf8)[0]
                lines.append("    if _base[0] == \(hexU8(b0)) { \(returnCase(items[0].caseName)) }")
            } else {
                lines.append("    switch _base[0] {")
                for e in items {
                    let b0 = Array(e.wireName.utf8)[0]
                    lines.append("    case \(hexU8(b0)): \(returnCase(e.caseName))")
                }
                lines.append("    default: break")
                lines.append("    }")
            }
        case 2:
            if items.count == 1 {
                let k = packLE16(Array(items[0].wireName.utf8)[0 ..< 2])
                lines.append("    if _NewCodableMacroSupport.loadU16(_base) == \(hexU16(k)) { \(returnCase(items[0].caseName)) }")
            } else {
                lines.append("    switch _NewCodableMacroSupport.loadU16(_base) {")
                for e in items {
                    let k = packLE16(Array(e.wireName.utf8)[0 ..< 2])
                    lines.append("    case \(hexU16(k)): \(returnCase(e.caseName))")
                }
                lines.append("    default: break")
                lines.append("    }")
            }
        case 3:
            if items.count == 1 {
                let k = packLE24(Array(items[0].wireName.utf8)[0 ..< 3])
                lines.append("    if _NewCodableMacroSupport.loadU24(_base) == \(hexU32(k)) { \(returnCase(items[0].caseName)) }")
            } else {
                lines.append("    switch _NewCodableMacroSupport.loadU24(_base) {")
                for e in items {
                    let k = packLE24(Array(e.wireName.utf8)[0 ..< 3])
                    lines.append("    case \(hexU32(k)): \(returnCase(e.caseName))")
                }
                lines.append("    default: break")
                lines.append("    }")
            }
        case 4:
            if items.count == 1 {
                let k = packLE32(Array(items[0].wireName.utf8)[0 ..< 4])
                lines.append("    if _NewCodableMacroSupport.loadU32(_base) == \(hexU32(k)) { \(returnCase(items[0].caseName)) }")
            } else {
                lines.append("    switch _NewCodableMacroSupport.loadU32(_base) {")
                for e in items {
                    let k = packLE32(Array(e.wireName.utf8)[0 ..< 4])
                    lines.append("    case \(hexU32(k)): \(returnCase(e.caseName))")
                }
                lines.append("    default: break")
                lines.append("    }")
            }
        case 5 ... 7:
            if items.count == 1 {
                let k = packLE5to7(Array(items[0].wireName.utf8))
                lines.append("    if _NewCodableMacroSupport.loadPacked5to7(_base, count: \(length)) == \(hexU64(k)) { \(returnCase(items[0].caseName)) }")
            } else {
                lines.append("    switch _NewCodableMacroSupport.loadPacked5to7(_base, count: \(length)) {")
                for e in items {
                    let k = packLE5to7(Array(e.wireName.utf8))
                    lines.append("    case \(hexU64(k)): \(returnCase(e.caseName))")
                }
                lines.append("    default: break")
                lines.append("    }")
            }
        case 8:
            if items.count == 1 {
                let k = packLE64(Array(items[0].wireName.utf8)[0 ..< 8])
                lines.append("    if _NewCodableMacroSupport.loadU64(_base) == \(hexU64(k)) { \(returnCase(items[0].caseName)) }")
            } else {
                lines.append("    switch _NewCodableMacroSupport.loadU64(_base) {")
                for e in items {
                    let k = packLE64(Array(e.wireName.utf8)[0 ..< 8])
                    lines.append("    case \(hexU64(k)): \(returnCase(e.caseName))")
                }
                lines.append("    default: break")
                lines.append("    }")
            }
        case 9 ... 16:
            let tailOffset = length - 8
            if items.count == 1 {
                let bytes = Array(items[0].wireName.utf8)
                let k0 = packLE64(bytes[0 ..< 8])
                let k1 = packLE64(bytes[tailOffset ..< length])
                lines.append("    if ((_NewCodableMacroSupport.loadU64(_base) ^ \(hexU64(k0))) | (_NewCodableMacroSupport.loadU64(_base, offset: \(tailOffset)) ^ \(hexU64(k1)))) == 0 { \(returnCase(items[0].caseName)) }")
            } else {
                var w0Order: [UInt64] = []
                var byW0: [UInt64: [(k1: UInt64, caseName: String)]] = [:]
                for e in items {
                    let bytes = Array(e.wireName.utf8)
                    let k0 = packLE64(bytes[0 ..< 8])
                    let k1 = packLE64(bytes[tailOffset ..< length])
                    if byW0[k0] == nil { w0Order.append(k0) }
                    byW0[k0, default: []].append((k1, e.caseName))
                }
                lines.append("    switch _NewCodableMacroSupport.loadU64(_base) {")
                for k0 in w0Order {
                    let group = byW0[k0]!
                    lines.append("    case \(hexU64(k0)):")
                    if group.count == 1 {
                        lines.append("        if _NewCodableMacroSupport.loadU64(_base, offset: \(tailOffset)) == \(hexU64(group[0].k1)) { \(returnCase(group[0].caseName)) }")
                    } else {
                        lines.append("        switch _NewCodableMacroSupport.loadU64(_base, offset: \(tailOffset)) {")
                        for item in group {
                            lines.append("        case \(hexU64(item.k1)): \(returnCase(item.caseName))")
                        }
                        lines.append("        default: break")
                        lines.append("        }")
                    }
                }
                lines.append("    default: break")
                lines.append("    }")
            }
        default:
            if let diffOffset = bestDistinguishingOffset(for: items, length: length) {
                var bOrder: [UInt8] = []
                var byByte: [UInt8: [(wireName: String, caseName: String)]] = [:]
                for e in items {
                    let b = Array(e.wireName.utf8)[diffOffset]
                    if byByte[b] == nil { bOrder.append(b) }
                    byByte[b, default: []].append(e)
                }
                lines.append("    switch _base[\(diffOffset)] {")
                for b in bOrder {
                    lines.append("    case \(hexU8(b)):")
                    for e in byByte[b]! {
                        lines.append("        if _NewCodableMacroSupport.rawBytesEqual(_base, \"\(escapeSwiftString(e.wireName))\", count: \(length)) { \(returnCase(e.caseName)) }")
                    }
                }
                lines.append("    default: break")
                lines.append("    }")
            } else {
                for e in items {
                    lines.append("    if _NewCodableMacroSupport.rawBytesEqual(_base, \"\(escapeSwiftString(e.wireName))\", count: \(length)) { \(returnCase(e.caseName)) }")
                }
            }
        }
    }
    lines.append("default: break")
    lines.append("}")
    lines.append(onMissStatement)
    return lines.joined(separator: "\n")
}

/// Renders the big-endian fallback raw-byte lookup body over `(_base, _count)`.
func renderRawBytesFallbackDispatchBody(
    entries: [(wireName: String, caseName: String)],
    returnCase: (String) -> String,
    onMissStatement: String
) -> String {
    guard !entries.isEmpty else {
        return onMissStatement
    }
    let buckets = bucketByUTF8Length(entries)
    let emptyBucket = buckets.first(where: { $0.byteLength == 0 })
    let nonEmptyBuckets = buckets.filter { $0.byteLength > 0 }
    var lines: [String] = []
    if let emptyEntry = emptyBucket?.entries.first {
        lines.append("if _count == 0 { \(returnCase(emptyEntry.caseName)) }")
    }
    if !nonEmptyBuckets.isEmpty {
        lines.append("switch _count {")
        for bucket in nonEmptyBuckets {
            lines.append("case \(bucket.byteLength):")
            for e in bucket.entries {
                lines.append("    if _NewCodableMacroSupport.rawBytesEqual(_base, \"\(escapeSwiftString(e.wireName))\", count: \(bucket.byteLength)) { \(returnCase(e.caseName)) }")
            }
        }
        lines.append("default: break")
        lines.append("}")
    }
    lines.append(onMissStatement)
    return lines.joined(separator: "\n")
}

/// Generates `_fieldRawBytes(_ _base:count _count:)` for `_JSONRawKeyDecodingField` enums.
func renderPackedFieldRawBytesMethod(
    entries: [(wireName: String, caseName: String)],
    fieldTypeName: String,
    unknownCase: String
) -> String {
    let returnCase: (String) -> String = { "return Self.\($0)" }
    let onMiss = "return Self.\(unknownCase)"
    let packedBody = renderPackedRawByteDispatchBody(
        entries: entries,
        returnCase: returnCase,
        onMissStatement: onMiss
    )
    let fallbackBody = renderRawBytesFallbackDispatchBody(
        entries: entries,
        returnCase: returnCase,
        onMissStatement: onMiss
    )
    return """
    @inline(never)
    static func _fieldRawBytes(_ _base: UnsafePointer<UInt8>, count _count: Int) throws(CodingError.Decoding) -> \(fieldTypeName) {
        #if _endian(little)
        \(packedBody)
        #else
        \(fallbackBody)
        #endif
    }
    """
}

/// Generates `visitUTF8Bytes(_ buffer: UTF8Span)` body using packed raw-byte dispatch.
func renderPackedVisitorLookupBody(
    entries: [(wireName: String, caseName: String)],
    returnType: String,
    onMissExpr: String
) -> String {
    guard !entries.isEmpty else {
        return "return \(onMissExpr)"
    }
    let returnCase: (String) -> String = { "return \(returnType).\($0)" }
    let onMiss = "return \(onMissExpr)"
    let packedBody = renderPackedRawByteDispatchBody(
        entries: entries,
        returnCase: returnCase,
        onMissStatement: onMiss
    )
    let fallbackBody = renderRawBytesFallbackDispatchBody(
        entries: entries,
        returnCase: returnCase,
        onMissStatement: onMiss
    )
    return """
    return buffer.span.withUnsafeBufferPointer { _buf -> \(returnType) in
        let _count = _buf.count
        let _base = _buf.baseAddress ?? _NewCodableMacroSupport._emptyPtr
        #if _endian(little)
        \(packedBody)
        #else
        \(fallbackBody)
        #endif
    }
    """
}
