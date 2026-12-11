/// Identifier spelling shared by every language emitter. Each function is a port of the
/// function of the same purpose in `generator/utils.py` and `generator/main.py`; they work on
/// ASCII only, which is all a validated NSID, definition name or property name can hold.
public enum Naming {
    /// Splits on every run of characters that cannot appear in a Swift identifier
    /// (`[^A-Za-z0-9_]+`), dropping empty parts.
    static func identifierParts(_ name: String) -> [Substring] {
        name.split(whereSeparator: { !isIdentifierCharacter($0) })
    }

    static func isIdentifierCharacter(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        return (ascii >= 0x30 && ascii <= 0x39) || (ascii >= 0x41 && ascii <= 0x5A)
            || (ascii >= 0x61 && ascii <= 0x7A) || ascii == 0x5F
    }

    static func upperFirst(_ part: Substring) -> String {
        guard let first = part.first else { return "" }
        return String(first).uppercased() + part.dropFirst()
    }

    static func lowerFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        return String(first).lowercased() + text.dropFirst()
    }

    static func startsWithDigit(_ text: String) -> Bool {
        text.first.map { $0.isASCII && $0.isNumber } ?? false
    }

    /// `utils.convert_to_camel_case`: NSID, NSID segment or definition name to an
    /// UpperCamelCase type name. `com.my-site.feed.getPost` is `ComMySiteFeedGetPost`.
    public static func camelCase(_ name: String) -> String {
        let camel = identifierParts(name).map(upperFirst).joined()
        if camel.isEmpty { return "_" }
        return startsWithDigit(camel) ? "_\(camel)" : camel
    }

    /// `utils.swift_member_name`: wire name to a lowerCamelCase Swift identifier, keeping names
    /// that are already identifiers unchanged.
    public static func memberName(_ name: String) -> String {
        let parts = identifierParts(name)
        guard let head = parts.first else { return "_" }
        let bare = String(head) + parts.dropFirst().map(upperFirst).joined()
        return startsWithDigit(bare) ? "_\(bare)" : bare
    }

    static let reservedTypeNames: Set<String> = ["Type", "Protocol", "Self", "Any"]

    /// `utils.namespace_type_name`: NSID namespace segment to its client namespace struct name.
    public static func namespaceTypeName(_ segment: String) -> String {
        let name = camelCase(segment)
        if name.hasPrefix("_") { return "N\(name.dropFirst())" }
        return reservedTypeNames.contains(name) ? "\(name)_" : name
    }

    /// `main.lower_camel`: namespace segment to the property that returns its namespace struct.
    public static func lowerCamel(_ segment: String) -> String {
        let name = lowerFirst(memberName(segment))
        return reservedIdentifiers.contains(name) ? "`\(name)`" : name
    }

    /// `main.legacy_lowercase_alias`: the all-lowercase property name earlier releases used, when
    /// it differs from the current one and is still a plain identifier.
    public static func legacyLowercaseAlias(namespace: String, propertyName: String) -> String? {
        let alias = namespace.lowercased()
        let bare = propertyName.trimmingBackticks
        if alias == bare { return nil }
        guard let first = alias.first, first == "_" || (first.isASCII && first.isLowercase),
              alias.allSatisfy({ $0 == "_" || ($0.isASCII && ($0.isLowercase || $0.isNumber)) }),
              !reservedIdentifiers.contains(alias)
        else { return nil }
        return alias
    }

    /// `main.get_namespace_path`: output directory of a lexicon's Swift and Kotlin file
    /// (`app.bsky.feed.post` is `App/Bsky`).
    public static func namespacePath(_ lexiconID: String) -> String {
        let parts = lexiconID.split(separator: ".", omittingEmptySubsequences: false)
        return parts.prefix(2).map { camelCase(pythonCapitalize($0)) }.joined(separator: "/")
    }

    /// Python's `str.capitalize()` for ASCII text.
    static func pythonCapitalize(_ text: Substring) -> String {
        guard let first = text.first else { return "" }
        return String(first).uppercased() + text.dropFirst().lowercased()
    }

    /// Every NSID segment except the final name: the namespace a lexicon's methods extend.
    public static func namespaceSegments(_ lexiconID: String) -> [String] {
        lexiconID.split(separator: ".", omittingEmptySubsequences: false).dropLast().map(String.init)
    }

    /// `main.SWIFT_RESERVED_IDENTIFIERS`.
    public static let reservedIdentifiers: Set<String> = [
        "actor", "any", "as", "associatedtype", "async", "await", "break",
        "case", "catch", "class", "consume", "consuming", "continue",
        "convenience", "copy", "default", "defer", "deinit", "distributed",
        "do", "dynamic", "else", "enum", "extension", "fallthrough", "false",
        "fileprivate", "final", "for", "func", "get", "guard", "if", "import", "in",
        "indirect", "infix", "init", "inout", "internal", "is", "isolated",
        "lazy", "let", "macro", "mutating", "nil", "nonisolated",
        "nonmutating", "open", "operator", "optional", "override", "package",
        "postfix", "precedencegroup", "prefix", "private", "protocol", "public",
        "repeat", "required", "rethrows", "return", "self", "some", "static",
        "struct", "subscript", "super", "switch", "throw", "throws", "true",
        "try", "typealias", "unowned", "var", "weak", "where", "while", "yield",
    ]
}

extension String {
    var trimmingBackticks: String {
        var text = Substring(self)
        while text.first == "`" { text = text.dropFirst() }
        while text.last == "`" { text = text.dropLast() }
        return String(text)
    }
}
