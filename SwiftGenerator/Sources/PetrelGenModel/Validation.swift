/// Port of `base_code_generator.validate_lexicon_schema`: the grammar checks every generator
/// runs before it reads a lexicon, so a malformed name can never reach generated source.
public enum LexiconValidation {
    nonisolated(unsafe) static let nsid = try! Regex(
        #"([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)(\.([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?))+\.[a-zA-Z][a-zA-Z0-9]{0,62}"#
    )
    nonisolated(unsafe) static let definitionName = try! Regex(#"[a-zA-Z][a-zA-Z0-9_-]{0,63}"#)
    nonisolated(unsafe) static let propertyName = try! Regex(#"[a-zA-Z0-9_$-]+"#)
    nonisolated(unsafe) static let errorName = try! Regex(#"[a-zA-Z0-9_]+"#)
    nonisolated(unsafe) static let reference = try! Regex(
        #"(?:#([a-zA-Z][a-zA-Z0-9_-]{0,63})|([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)(\.([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?))+\.[a-zA-Z][a-zA-Z0-9]{0,62}(#[a-zA-Z][a-zA-Z0-9_-]{0,63})?)"#
    )

    static let primaryTypes: Set<String> = ["record", "query", "procedure", "subscription", "permission-set"]

    static func matches(_ regex: Regex<AnyRegexOutput>, _ text: String) -> Bool {
        // ASCII only: Python's `re` patterns here are ASCII classes, and Swift's `Regex`
        // would otherwise match on grapheme clusters.
        text.allSatisfy(\.isASCII) && (try? regex.wholeMatch(in: text)) != nil
    }

    public static func isNSID(_ text: String) -> Bool { matches(nsid, text) }

    public static func validate(_ lexicon: JSONObject) throws(LexiconModelError) {
        guard let id = lexicon["id"]?.stringValue, isNSID(id) else {
            throw .invalidLexicon("Invalid lexicon NSID: \(describe(lexicon["id"]))")
        }
        guard lexicon["lexicon"] == .number("1") else {
            throw .invalidLexicon(
                "Unsupported Lexicon language version \(describe(lexicon["lexicon"])) in '\(id)' (expected 1)"
            )
        }
        let defsValue = lexicon["defs"] ?? .object(JSONObject())
        guard let defs = defsValue.objectValue else {
            throw .invalidLexicon("Lexicon defs must be a dictionary in '\(id)'")
        }
        guard !defs.isEmpty else { throw .invalidLexicon("Lexicon '\(id)' has no definitions") }
        for (name, schema) in defs.entries {
            guard matches(definitionName, name) else {
                throw .invalidLexicon("Invalid definition name '\(name)' in '\(id)'")
            }
            let type = schema["type"]?.stringValue
            if name != "main", let type, primaryTypes.contains(type) {
                throw .invalidLexicon(
                    "Definition '\(name)' in '\(id)' has primary type '\(type)', which is only allowed as 'main'"
                )
            }
            if let type, ["ref", "unknown", "params"].contains(type) {
                throw .invalidLexicon(
                    "Definition '\(name)' in '\(id)' has type '\(type)', which cannot be a named definition"
                )
            }
            if type == "record" {
                guard let record = schema["record"]?.objectValue, record["type"] == .string("object") else {
                    throw .invalidLexicon("Record '\(id)' must declare a 'record' schema of type 'object'")
                }
            }
            try validateNode(schema, in: id)
        }
    }

    static func validateNode(_ node: JSONValue, in id: String) throws(LexiconModelError) {
        guard let object = node.objectValue else { return }
        if let ref = object["ref"] {
            guard let text = ref.stringValue, matches(reference, text) else {
                throw .invalidLexicon("Invalid ref \(describe(ref)) in '\(id)'")
            }
        }
        if let refs = object["refs"] {
            guard let list = refs.arrayValue else {
                throw .invalidLexicon("Invalid refs list \(describe(refs)) in '\(id)'")
            }
            for item in list {
                guard let text = item.stringValue, matches(reference, text) else {
                    throw .invalidLexicon("Invalid ref \(describe(item)) in '\(id)'")
                }
            }
        }
        if let properties = object["properties"]?.objectValue {
            for (name, schema) in properties.entries {
                guard matches(propertyName, name) else {
                    throw .invalidLexicon("Invalid property name '\(name)' in '\(id)'")
                }
                try validateNode(schema, in: id)
            }
        }
        if let errors = object["errors"]?.arrayValue {
            for error in errors {
                guard let item = error.objectValue else { continue }
                guard let name = item["name"]?.stringValue, matches(errorName, name) else {
                    throw .invalidLexicon("Invalid error name \(describe(item["name"])) in '\(id)'")
                }
            }
        }
        for key in ["input", "output", "parameters", "message", "record", "items"] {
            if let child = object[key] { try validateNode(child, in: id) }
        }
        if let schema = object["schema"], schema.objectValue != nil {
            try validateNode(schema, in: id)
        }
    }

    static func describe(_ value: JSONValue?) -> String {
        guard let value else { return "None" }
        return JSONWriter.compact(value)
    }
}
