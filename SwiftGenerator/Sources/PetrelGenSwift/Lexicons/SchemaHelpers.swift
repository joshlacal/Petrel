import PetrelGenModel

// MARK: - Deterministic Ordering & String Trimming

extension Sequence where Element == String {
    /// Sorts strings in deterministic UTF-8 code-point order.
    func sortedUTF8() -> [String] {
        sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }
}

extension Unicode.Scalar {
    /// True for Unicode whitespace scalars and ASCII control separators (0x1C...0x1F).
    var isGeneratorWhitespace: Bool {
        properties.isWhitespace || (0x1C...0x1F).contains(value)
    }
}

extension String {
    static let bracketScalars: Set<Unicode.Scalar> = ["[", "]"]

    func trimmingLeadingWhitespace() -> String {
        let scalars = unicodeScalars
        guard let start = scalars.firstIndex(where: { !$0.isGeneratorWhitespace }) else { return "" }
        return String(scalars[start...])
    }

    func trimming(scalars unwanted: Set<Unicode.Scalar>) -> String {
        let scalars = Array(unicodeScalars)
        guard let start = scalars.firstIndex(where: { !unwanted.contains($0) }),
              let end = scalars.lastIndex(where: { !unwanted.contains($0) }) else { return "" }
        return String(String.UnicodeScalarView(scalars[start...end]))
    }

    func splitFirst(on separator: Character) -> (head: String, found: Bool, tail: String) {
        guard let index = firstIndex(of: separator) else { return (self, false, "") }
        return (String(self[..<index]), true, String(self[self.index(after: index)...]))
    }

    /// True when the numeric text represents an integer literal (no fraction or exponent).
    var isIntegerLiteral: Bool {
        !contains(".") && !contains("e") && !contains("E")
    }

    /// Encodes this string as a double-quoted JSON literal.
    func jsonEscaped(asciiOnly: Bool = true) -> String {
        var out = "\""
        for scalar in unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += Self.unicodeHexEscape(scalar.value)
                } else if asciiOnly, scalar.value > 0x7E {
                    if scalar.value > 0xFFFF {
                        let value = scalar.value - 0x10000
                        out += Self.unicodeHexEscape(0xD800 + (value >> 10))
                            + Self.unicodeHexEscape(0xDC00 + (value & 0x3FF))
                    } else {
                        out += Self.unicodeHexEscape(scalar.value)
                    }
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    private static func unicodeHexEscape(_ value: UInt32) -> String {
        let hex = String(value, radix: 16)
        return "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
    }
}

// MARK: - JSON Schema Helpers

extension JSONValue {
    /// Serializes a JSON value with standard `, ` / `: ` separators.
    func jsonEncoded(asciiOnly: Bool = true) -> String {
        switch self {
        case let .string(text): text.jsonEscaped(asciiOnly: asciiOnly)
        case let .number(text): text
        case let .bool(flag): flag ? "true" : "false"
        case .null: "null"
        case let .array(items):
            "[" + items.map { $0.jsonEncoded(asciiOnly: asciiOnly) }.joined(separator: ", ") + "]"
        case let .object(object):
            "{" + object.entries.map {
                $0.key.jsonEscaped(asciiOnly: asciiOnly) + ": " + $0.value.jsonEncoded(asciiOnly: asciiOnly)
            }.joined(separator: ", ") + "}"
        }
    }

    /// Plain string representation of a scalar JSON value.
    var scalarDescription: String {
        switch self {
        case let .string(text): text
        case let .number(text): text
        case let .bool(flag): flag ? "True" : "False"
        case .null: "None"
        default: jsonEncoded()
        }
    }

    /// Order-independent structural equality on JSON values (numeric values compare numerically).
    func structurallyEquals(_ other: JSONValue) -> Bool {
        switch (self, other) {
        case let (.string(a), .string(b)): return a == b
        case let (.bool(a), .bool(b)): return a == b
        case (.null, .null): return true
        case let (.number(a), .number(b)): return a == b || (Double(a) != nil && Double(a) == Double(b))
        case let (.array(a), .array(b)): return a.count == b.count && zip(a, b).allSatisfy { $0.structurallyEquals($1) }
        case let (.object(a), .object(b)):
            return a.count == b.count && a.entries.allSatisfy { entry in
                b[entry.key].map { entry.value.structurallyEquals($0) } ?? false
            }
        default: return false
        }
    }
}

extension JSONObject {
    func object(_ key: String) -> JSONObject? { self[key]?.objectValue }
    func string(_ key: String) -> String? { self[key]?.stringValue }
    var type: String? { string("type") }
    func has(_ key: String) -> Bool { self[key] != nil }

    func strings(_ key: String) -> [String] {
        (self[key]?.arrayValue ?? []).compactMap(\.stringValue)
    }
}

// MARK: - Lexicon Reference Normalization

/// Returns the fully-qualified form of a lexicon ref as it appears in `$type`.
func normalizeRef(_ ref: String, _ lexiconID: String) -> String {
    guard let hashIndex = ref.firstIndex(of: "#") else {
        return ref.isEmpty ? lexiconID : ref
    }
    let nsid = String(ref[..<hashIndex])
    let fragment = String(ref[ref.index(after: hashIndex)...])
    let base = nsid.isEmpty ? lexiconID : nsid
    return fragment == "main" ? base : "\(base)#\(fragment)"
}
