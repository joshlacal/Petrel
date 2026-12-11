/// JSON text writers whose output matches what the Python generator produced, so documents the
/// generators embed in source (bundled Lexicon documents, literals) stay byte-identical.
public enum JSONWriter {
    /// Minified JSON with raw UTF-8, as `orjson.dumps` writes it: no whitespace, `"` and `\`
    /// escaped, `\b \t \n \f \r` in short form and every other control character as `\u00xx`.
    /// Numbers keep their source text.
    public static func compact(_ value: JSONValue) -> String {
        var output = ""
        write(value, to: &output)
        return output
    }

    static func write(_ value: JSONValue, to output: inout String) {
        switch value {
        case let .string(text): writeString(text, to: &output)
        case let .number(text): output += text
        case let .bool(flag): output += flag ? "true" : "false"
        case .null: output += "null"
        case let .array(items):
            output += "["
            for (offset, item) in items.enumerated() {
                if offset > 0 { output += "," }
                write(item, to: &output)
            }
            output += "]"
        case let .object(object):
            output += "{"
            for (offset, entry) in object.entries.enumerated() {
                if offset > 0 { output += "," }
                writeString(entry.key, to: &output)
                output += ":"
                write(entry.value, to: &output)
            }
            output += "}"
        }
    }

    static func writeString(_ text: String, to output: inout String) {
        output += "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\u{08}": output += "\\b"
            case "\t": output += "\\t"
            case "\n": output += "\\n"
            case "\u{0C}": output += "\\f"
            case "\r": output += "\\r"
            default:
                if scalar.value < 0x20 {
                    output += "\\u00" + hex2(scalar.value)
                } else {
                    output.unicodeScalars.append(scalar)
                }
            }
        }
        output += "\""
    }

    static func hex2(_ value: UInt32) -> String {
        let digits = Array("0123456789abcdef")
        return String([digits[Int(value >> 4)], digits[Int(value & 0xF)]])
    }
}
