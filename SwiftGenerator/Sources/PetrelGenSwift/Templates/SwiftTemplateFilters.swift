import PetrelGenModel
import PetrelGenTemplate

/// Ports of the custom Jinja filters that `generator/templates.py` registers for the Swift
/// templates. Each keeps the Python function's exact output, including its quirks, because the
/// committed generated sources were produced by it.
public enum SwiftTemplateFilters {
    // MARK: Registration

    public static func install(into environment: TemplateEnvironment) {
        let filters: [String: TemplateFilter] = [
            "lowerCamelCase": { value, _, _ in .string(lowerCamelCase(value.pythonString)) },
            "convertRefToSwift": { value, _, _ in .string(convertRef(value.pythonString)) },
            "enum_case": { value, _, _ in .string(enumCase(value.pythonString)) },
            "knownValueCase": { value, _, _ in .string(knownValueCase(value.pythonString)) },
            "sanitizeKeyword": { value, _, _ in .string(sanitizeKeyword(value.pythonString)) },
            "escapeComment": { value, _, _ in .string(escapeComment(value.pythonString)) },
            "escapeStringLiteral": { value, _, _ in .string(SwiftSource.escapeStringLiteral(value.pythonString)) },
            "groupByUTF8Length": { value, args, kwargs in
                try groupByUTF8Length(value, keyAttribute: argument(args, kwargs, 0, "key_attr"))
            },
            "newCodableFieldBuckets": { value, _, _ in try newCodableFieldBuckets(value) },
            "isJSONSafeKey": { value, _, _ in .bool(isJSONSafeKey(value.pythonString)) },
            "allKeysJSONSafe": { value, _, _ in .bool(try value.iterated().allSatisfy { isJSONSafeKey(try name(of: $0)) }) },
            "isTrySpecPrimitive": { value, _, _ in .bool(trySpecPrimitives.contains(value.pythonString)) },
            "isCBORTrySpecPrimitive": { value, _, _ in .bool(trySpecPrimitives.contains(value.pythonString)) },
            "isPreformattedScalarType": { value, _, _ in
                let raw = value.pythonString
                let unqualified = raw.hasPrefix("Petrel.") ? String(raw.dropFirst("Petrel.".count)) : raw
                return .bool(preformattedScalarTypes.contains(unqualified))
            },
            "packedFieldRawBytes": { value, args, kwargs in try packedFieldRawBytes(value, args, kwargs) },
            "packedRawByteVisitor": { value, args, kwargs in try packedRawByteVisitor(value, args, kwargs) },
            "estimateCompactCapacity": { value, args, kwargs in
                try estimateCapacity(value, args, kwargs, typeOverhead: 40, perField: 16)
            },
            "estimateCBORCompactCapacity": { value, args, kwargs in
                try estimateCapacity(value, args, kwargs, typeOverhead: 36, perField: 12)
            },
            "requiredMaskInfo": { value, args, kwargs in
                try requiredMaskInfo(value, seenBitCount: argument(args, kwargs, 0, "seen_bit_count")?.intValue ?? 0)
            },
            "cborSortedFields": { value, args, kwargs in
                try cborSortedFields(value, includeDollarType: argument(args, kwargs, 0, "include_dollar_type")?.truthy ?? true)
            },
            "cborPreframedKeyLiteral": { value, _, _ in cborPreframedKeyLiteral(value.pythonString).map(TemplateValue.string) ?? .none },
            "cborPreframedKeyAndValueLiteral": { value, args, kwargs in
                let other = try argument(args, kwargs, 0, "value")?.pythonString ?? ""
                return cborPreframedKeyAndValueLiteral(value.pythonString, other).map(TemplateValue.string) ?? .none
            },
        ]
        for (name, filter) in filters { environment.filters[name] = filter }
    }

    /// A filter argument by position or keyword, as a Python call binds it.
    static func argument(_ args: [TemplateValue], _ kwargs: [(String, TemplateValue)], _ position: Int, _ name: String) throws -> TemplateValue? {
        if let keyword = kwargs.first(where: { $0.0 == name }) { return keyword.1 }
        return position < args.count ? args[position] : nil
    }

    /// `prop['name']` of a property dictionary.
    static func name(of property: TemplateValue) throws -> String {
        guard case let .dict(dict) = property, let name = dict["name"] else { throw TemplateError.runtime("property has no name") }
        return name.pythonString
    }

    static func key(of property: TemplateValue) throws -> String {
        guard case let .dict(dict) = property, let key = dict["key"] else { throw TemplateError.runtime("property has no key") }
        return key.pythonString
    }

    // MARK: Identifiers

    static let swiftKeywords: Set<String> = [
        "associatedtype", "class", "deinit", "enum", "extension", "fileprivate",
        "func", "import", "init", "inout", "internal", "let", "open", "operator",
        "private", "precedencegroup", "protocol", "public", "rethrows", "static",
        "struct", "subscript", "typealias", "var",
        "break", "case", "catch", "continue", "default", "defer", "do", "else",
        "fallthrough", "for", "guard", "if", "in", "repeat", "return", "switch",
        "where", "while", "throw",
        "Any", "as", "false", "is", "nil", "self", "Self", "super", "true",
        "throws", "try",
    ]

    /// `sanitize_swift_keyword`.
    public static func sanitizeKeyword(_ text: String) -> String {
        let name = Naming.memberName(text)
        return swiftKeywords.contains(name) ? "`\(name)`" : name
    }

    /// Python `str.title()`: a letter after a non-letter is uppercased, every other letter lowercased.
    static func pythonTitle(_ text: Substring) -> String {
        var result = ""
        var previousCased = false
        for character in text {
            if character.isLetter {
                result += previousCased ? character.lowercased() : character.uppercased()
                previousCased = true
            } else {
                result.append(character)
                previousCased = false
            }
        }
        return result
    }

    /// Python `str.capitalize()`.
    static func pythonCapitalize(_ text: Substring) -> String {
        guard let first = text.first else { return "" }
        return first.uppercased() + text.dropFirst().lowercased()
    }

    /// `TemplateManager.lowerCamelCase`.
    public static func lowerCamelCase(_ text: String) -> String {
        let joined = text.split(separator: ".", omittingEmptySubsequences: false).map { part -> String in
            let pieces = part.split(separator: "_", omittingEmptySubsequences: false)
            return String(pieces[0]) + pieces.dropFirst().map(pythonTitle).joined()
        }.joined()
        guard let first = joined.first else { return joined }
        return first.lowercased() + joined.dropFirst()
    }

    /// `TemplateManager.to_lower_camel_case`.
    static func toLowerCamelCase(_ text: String) -> String {
        let parts = text.split(separator: "_", omittingEmptySubsequences: false)
        return parts[0].lowercased() + parts.dropFirst().map(pythonCapitalize).joined()
    }

    /// `TemplateManager.enum_case_filter`.
    public static func enumCase(_ text: String) -> String {
        var value = text.replacingOccurrences(of: "!", with: "exclamation").replacingOccurrences(of: "-", with: "Dash")
        value = String(value.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") })
        if let first = value.first, first.isNumber { value = "Number" + value }
        return toLowerCamelCase(value)
    }

    /// `TemplateManager.known_value_case`.
    public static func knownValueCase(_ value: String) -> String {
        func joinWords(_ name: Substring) -> String {
            name.split(separator: ".").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        }
        let swiftName: String
        if let hash = value.firstIndex(of: "#") {
            let nsid = value[..<hash]
            let fragment = value[value.index(after: hash)...]
            swiftName = nsid.isEmpty ? joinWords(fragment) : joinWords(nsid) + "." + joinWords(fragment)
        } else {
            swiftName = joinWords(Substring(value))
        }
        return enumCase(lowerCamelCase(swiftName))
    }

    /// `utils.convert_ref`.
    public static func convertRef(_ ref: String) -> String {
        guard ref.contains("#") else { return Naming.camelCase(ref) }
        let parts = ref.split(separator: "#", omittingEmptySubsequences: false)
        let fragment = String(parts[1])
        if parts[0].isEmpty { return fragment == "main" ? "Main" : Naming.camelCase(fragment) }
        let base = Naming.camelCase(String(parts[0]))
        return fragment == "main" ? base : base + "." + Naming.camelCase(fragment)
    }

    /// `escape_swift_comment`.
    public static func escapeComment(_ text: String) -> String {
        if text.isEmpty { return "" }
        let escaped = text.replacingOccurrences(of: "*/", with: "* /").replacingOccurrences(of: "/*", with: "/ *")
            .replacingOccurrences(of: "\\(", with: "\\ (")
        return pythonSplitLines(escaped).map(pythonStrip).filter { !$0.isEmpty }.joined(separator: "\n/// ")
    }

    /// Python `str.splitlines()`.
    static func pythonSplitLines(_ text: String) -> [String] {
        let breaks: Set<UInt32> = [0x0A, 0x0B, 0x0C, 0x0D, 0x1C, 0x1D, 0x1E, 0x85, 0x2028, 0x2029]
        var lines: [String] = []
        var current = String.UnicodeScalarView()
        var scalars = Array(text.unicodeScalars)[...]
        while let scalar = scalars.popFirst() {
            if breaks.contains(scalar.value) {
                if scalar.value == 0x0D, scalars.first?.value == 0x0A { scalars.removeFirst() }
                lines.append(String(current))
                current = String.UnicodeScalarView()
            } else {
                current.append(scalar)
            }
        }
        if !current.isEmpty { lines.append(String(current)) }
        return lines
    }

    /// Python `str.strip()` with no arguments.
    static func pythonStrip(_ text: String) -> String {
        func isSpace(_ scalar: Unicode.Scalar) -> Bool {
            scalar.properties.isWhitespace || (0x1C...0x1F).contains(scalar.value)
        }
        let scalars = Array(text.unicodeScalars)
        guard let start = scalars.firstIndex(where: { !isSpace($0) }), let end = scalars.lastIndex(where: { !isSpace($0) }) else { return "" }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start...end])
        return String(view)
    }

    // MARK: JSON fast paths

    static func isJSONSafeKey(_ text: String) -> Bool {
        text.utf8.allSatisfy { $0 >= 0x20 && $0 <= 0x7E && $0 != 0x22 && $0 != 0x5C && $0 != 0x2F }
    }

    static let trySpecPrimitives: Set<String> = [
        "String", "Swift.String", "Int", "Swift.Int", "Int64", "Swift.Int64", "Int32", "Swift.Int32",
        "UInt64", "Swift.UInt64", "UInt32", "Swift.UInt32", "Bool", "Swift.Bool", "Double", "Swift.Double",
    ]

    static let preformattedScalarTypes: Set<String> = [
        "String", "Swift.String", "Bool", "Swift.Bool",
        "Int", "Swift.Int", "Int8", "Int16", "Int32", "Int64",
        "UInt", "Swift.UInt", "UInt8", "UInt16", "UInt32", "UInt64",
        "Double", "Swift.Double", "Float", "Swift.Float", "Data",
        "DID", "Handle", "ATProtocolURI", "CIDString", "NSID",
        "RecordKey", "TID", "ATIdentifier", "SpaceRef", "URI", "LanguageCodeContainer",
        "[String]", "[Int]", "[Int64]", "[Int32]", "[UInt64]", "[UInt32]",
        "[UInt8]", "[Double]", "[Float]", "[String: String]",
    ]

    /// Ordered `(utf8_length, [items])` tuples, sorted by length.
    static func lengthBuckets(_ items: [(Int, TemplateValue)]) -> TemplateValue {
        let grouped = PackedDispatch.grouped(items)
        return .list(grouped.sorted { $0.0 < $1.0 }.map { .tuple([.int($0.0), .list($0.1)]) })
    }

    static func groupByUTF8Length(_ value: TemplateValue, keyAttribute: TemplateValue?) throws -> TemplateValue {
        let items = try value.iterated().map { item -> (Int, TemplateValue) in
            var key = item
            if let attribute = keyAttribute, attribute.truthy, case let .dict(dict) = item {
                key = dict[attribute.pythonString] ?? .undefined(attribute.pythonString)
            }
            return (key.pythonString.utf8.count, item)
        }
        return lengthBuckets(items)
    }

    static func fieldEntries(_ value: TemplateValue, includeDollarType: Bool) throws -> [PackedDispatch.Entry] {
        var entries = try value.iterated().map { (wireName: try name(of: $0), caseName: try key(of: $0)) }
        if includeDollarType, !entries.contains(where: { $0.wireName == "$type" }) {
            entries.append((wireName: "$type", caseName: "_petrelDollarType"))
        }
        return entries
    }

    static func newCodableFieldBuckets(_ value: TemplateValue) throws -> TemplateValue {
        let entries = try fieldEntries(value, includeDollarType: true)
        return lengthBuckets(entries.map { ($0.wireName.utf8.count, .tuple([.string($0.wireName), .string($0.caseName)])) })
    }

    static func packedFieldRawBytes(_ value: TemplateValue, _ args: [TemplateValue], _ kwargs: [(String, TemplateValue)]) throws -> TemplateValue {
        let fieldType = try argument(args, kwargs, 0, "field_type_name")?.pythonString ?? "_NewCodableFields"
        let unknownCase = try argument(args, kwargs, 1, "unknown_case")?.pythonString ?? "_petrelUnknown"
        let includeDollarType = try argument(args, kwargs, 2, "include_dollar_type")?.truthy ?? true
        let usableFromInline = try argument(args, kwargs, 3, "usable_from_inline")?.truthy ?? false
        let entries = try fieldEntries(value, includeDollarType: includeDollarType)
        let returnCase = { (name: String) in "return Self.\(name)" }
        let onMiss = "return Self.\(unknownCase)"
        let packed = PackedDispatch.packedBody(entries, returnCase: returnCase, onMiss: onMiss)
        let fallback = PackedDispatch.fallbackBody(entries, returnCase: returnCase, onMiss: onMiss)
        let ufi = usableFromInline ? "@usableFromInline\n            " : ""
        return .string(
            "@inline(never)\n"
                + "            \(ufi)static func _fieldRawBytes(_ _base: UnsafePointer<UInt8>, count _count: Int) throws(CodingError.Decoding) -> \(fieldType) {\n"
                + "                #if _endian(little)\n"
                + "                \(packed)\n"
                + "                #else\n"
                + "                \(fallback)\n"
                + "                #endif\n"
                + "            }"
        )
    }

    static func packedRawByteVisitor(_ value: TemplateValue, _ args: [TemplateValue], _ kwargs: [(String, TemplateValue)]) throws -> TemplateValue {
        let entries = try value.iterated().map { pair -> PackedDispatch.Entry in
            let parts = try pair.iterated()
            return (wireName: parts[0].pythonString, caseName: parts[1].pythonString)
        }
        let returnType = try argument(args, kwargs, 0, "return_type")?.pythonString ?? ""
        let onMiss = try argument(args, kwargs, 1, "on_miss_expr")?.pythonString ?? ""
        let buffer = try argument(args, kwargs, 2, "buffer_name")?.pythonString ?? "buffer"
        return .string(PackedDispatch.rawByteVisitor(entries, returnType: returnType, onMissExpression: onMiss, buffer: buffer))
    }

    static func estimateCapacity(_ value: TemplateValue, _ args: [TemplateValue], _ kwargs: [(String, TemplateValue)], typeOverhead: Int, perField: Int) throws -> TemplateValue {
        var total = 4
        let encodesType = try argument(args, kwargs, 0, "encodes_type")?.truthy ?? false
        let keepsTag = try argument(args, kwargs, 1, "keeps_tag")?.truthy ?? false
        if encodesType || keepsTag { total += typeOverhead }
        for property in try value.iterated() { total += try name(of: property).utf8.count + perField }
        return .int(min(total, 1024))
    }

    static func requiredMaskInfo(_ value: TemplateValue, seenBitCount: Int) throws -> TemplateValue {
        guard seenBitCount > 0, seenBitCount <= 64 else { return .none }
        let properties = try value.iterated()
        var required: [Int] = []
        for (index, property) in properties.enumerated() {
            guard case let .dict(dict) = property else { throw TemplateError.runtime("property is not a dict") }
            let isRequired = !(dict["optional"]?.truthy ?? false) || (dict["required_nullable"]?.truthy ?? false)
            if isRequired {
                if try name(of: property).contains("\0") { return .none }
                required.append(index)
            }
        }
        guard required.count >= 2 else { return .none }
        var mask: UInt64 = 0
        for index in required { mask |= 1 << UInt64(index) }
        let requiredSet = Set(required)
        let slots = try (0...required.last!).map { index in
            requiredSet.contains(index) ? SwiftSource.escapeStringLiteral(try name(of: properties[index])) : ""
        }
        let info = TemplateDict()
        info["mask_hex"] = .string("0x" + String(mask, radix: 16, uppercase: true))
        info["nul_table"] = .string(slots.joined(separator: "\\0"))
        return .dict(info)
    }

    // MARK: DAG-CBOR

    static func cborTextHeader(_ length: Int) -> [UInt8] {
        if length <= 23 { return [0x60 | UInt8(length)] }
        if length <= 0xFF { return [0x78, UInt8(length)] }
        if length <= 0xFFFF { return [0x79, UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)] }
        return [0x7A, UInt8((length >> 24) & 0xFF), UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)]
    }

    static func escapedHeader(_ length: Int) -> String {
        cborTextHeader(length).map { byte in
            let digits = String(byte, radix: 16)
            return "\\u{" + (digits.count < 2 ? "0" + digits : digits) + "}"
        }.joined()
    }

    static func cborPreframedKeyLiteral(_ wireName: String) -> String? {
        let length = wireName.utf8.count
        guard length > 0, length <= 127 else { return nil }
        return "\"" + escapedHeader(length) + SwiftSource.escapeStringLiteral(wireName) + "\""
    }

    static func cborPreframedKeyAndValueLiteral(_ wireName: String, _ value: String) -> String? {
        let keyLength = wireName.utf8.count, valueLength = value.utf8.count
        guard keyLength <= 127, valueLength <= 127 else { return nil }
        return "\"" + escapedHeader(keyLength) + SwiftSource.escapeStringLiteral(wireName)
            + escapedHeader(valueLength) + SwiftSource.escapeStringLiteral(value) + "\""
    }

    static func cborSortedFields(_ value: TemplateValue, includeDollarType: Bool) throws -> TemplateValue {
        func entry(kind: String, wireName: String, property: TemplateValue, index: Int) -> TemplateDict {
            let dict = TemplateDict()
            dict["kind"] = .string(kind)
            dict["wire_name"] = .string(wireName)
            dict["prop"] = property
            dict["orig_index"] = .int(index)
            dict["preframed_key_literal"] = cborPreframedKeyLiteral(wireName).map(TemplateValue.string) ?? TemplateValue.none
            return dict
        }
        let properties = try value.iterated()
        var entries = try properties.enumerated().map { entry(kind: "prop", wireName: try name(of: $0.element), property: $0.element, index: $0.offset) }
        if includeDollarType, !entries.contains(where: { $0["wire_name"]?.pythonString == "$type" }) {
            entries.append(entry(kind: "dollar_type", wireName: "$type", property: .none, index: properties.count))
        }
        let keyed = entries.enumerated().map { (offset, dict) in (offset, Array(dict["wire_name"]!.pythonString.utf8), dict) }
        let sorted = keyed.sorted { a, b in
            if a.1.count != b.1.count { return a.1.count < b.1.count }
            if a.1 != b.1 { return a.1.lexicographicallyPrecedes(b.1) }
            return a.0 < b.0
        }
        return .list(sorted.map { .dict($0.2) })
    }
}
