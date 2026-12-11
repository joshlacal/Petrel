import PetrelGenModel

/// The few Python behaviours the per-lexicon generator relies on for its output: `sorted()` on
/// strings, `json.dumps` of a string, dict equality and the whitespace `str.strip` family.
enum Python {
    /// `sorted()` of strings: code point order, which for UTF-8 is byte order.
    static func sorted<S: Sequence>(_ values: S) -> [String] where S.Element == String {
        values.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || (0x1C...0x1F).contains(scalar.value)
    }

    /// `str.lstrip()` with no arguments.
    static func lstrip(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let start = scalars.firstIndex(where: { !isSpace($0) }) else { return "" }
        return String(scalars[start...])
    }

    /// `str.strip(chars)`.
    static func strip(_ text: String, characters: Set<Unicode.Scalar>) -> String {
        let scalars = Array(text.unicodeScalars)
        guard let start = scalars.firstIndex(where: { !characters.contains($0) }),
              let end = scalars.lastIndex(where: { !characters.contains($0) }) else { return "" }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start...end])
        return String(view)
    }

    static let brackets: Set<Unicode.Scalar> = ["[", "]"]

    /// `json.dumps(text)` (`ensure_ascii` defaults to true, as in Python).
    static func jsonDumps(_ text: String, ensureASCII: Bool = true) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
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
                    out += hexEscape(scalar.value)
                } else if ensureASCII, scalar.value > 0x7E {
                    if scalar.value > 0xFFFF {
                        let value = scalar.value - 0x10000
                        out += hexEscape(0xD800 + (value >> 10)) + hexEscape(0xDC00 + (value & 0x3FF))
                    } else {
                        out += hexEscape(scalar.value)
                    }
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    /// `json.dumps(value)` with the default separators.
    static func jsonDumpsValue(_ value: JSONValue, ensureASCII: Bool = true) -> String {
        switch value {
        case let .string(text): jsonDumps(text, ensureASCII: ensureASCII)
        case let .number(text): text
        case let .bool(flag): flag ? "true" : "false"
        case .null: "null"
        case let .array(items): "[" + items.map { jsonDumpsValue($0, ensureASCII: ensureASCII) }.joined(separator: ", ") + "]"
        case let .object(object):
            "{" + object.entries.map { jsonDumps($0.key, ensureASCII: ensureASCII) + ": " + jsonDumpsValue($0.value, ensureASCII: ensureASCII) }
                .joined(separator: ", ") + "}"
        }
    }

    /// A number's source text is a Python `int` when it has no fraction or exponent.
    static func isIntegerLiteral(_ text: String) -> Bool {
        !text.contains(".") && !text.contains("e") && !text.contains("E")
    }

    /// `str(value)` of a scalar parsed from JSON.
    static func str(_ value: JSONValue) -> String {
        switch value {
        case let .string(text): text
        case let .number(text): text
        case let .bool(flag): flag ? "True" : "False"
        case .null: "None"
        default: jsonDumpsValue(value)
        }
    }

    static func hexEscape(_ value: UInt32) -> String {
        let hex = String(value, radix: 16)
        return "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
    }

    /// Python `==` on values parsed from JSON: object member order does not matter, list order
    /// does, and numbers compare by value.
    static func equal(_ lhs: JSONValue, _ rhs: JSONValue) -> Bool {
        switch (lhs, rhs) {
        case let (.string(a), .string(b)): return a == b
        case let (.bool(a), .bool(b)): return a == b
        case (.null, .null): return true
        case let (.number(a), .number(b)): return a == b || (Double(a) != nil && Double(a) == Double(b))
        case let (.array(a), .array(b)): return a.count == b.count && zip(a, b).allSatisfy { equal($0, $1) }
        case let (.object(a), .object(b)):
            return a.count == b.count && a.entries.allSatisfy { entry in b[entry.key].map { equal(entry.value, $0) } ?? false }
        default: return false
        }
    }
}

/// Python `dict.get` shapes over a Lexicon schema object.
extension JSONObject {
    func object(_ key: String) -> JSONObject? { self[key]?.objectValue }
    func string(_ key: String) -> String? { self[key]?.stringValue }
    var type: String? { string("type") }
    func has(_ key: String) -> Bool { self[key] != nil }

    /// The string members of a list, for `name in schema.get(key, [])` tests.
    func strings(_ key: String) -> [String] {
        (self[key]?.arrayValue ?? []).compactMap(\.stringValue)
    }
}

/// `utils.normalize_ref`: the fully-qualified form of a ref, as it appears in `$type`.
func normalizeRef(_ ref: String, _ lexiconID: String) -> String {
    let (nsid, separator, fragment) = partition(ref, "#")
    let base = nsid.isEmpty ? lexiconID : nsid
    if !separator || fragment == "main" { return base }
    return "\(base)#\(fragment)"
}

/// Python `str.partition`.
func partition(_ text: String, _ separator: Character) -> (String, Bool, String) {
    guard let index = text.firstIndex(of: separator) else { return (text, false, "") }
    return (String(text[..<index]), true, String(text[text.index(after: index)...]))
}
