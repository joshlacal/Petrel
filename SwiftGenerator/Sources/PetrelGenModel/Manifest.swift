/// A generation manifest (`generator/manifests/*.json`). Paths inside are relative to the
/// directory the generator runs from, as in the Python generator.
public struct Manifest: Sendable {
    public enum Kind: String, Sendable { case core, overlay }

    public var kind: Kind
    public var packageName: String
    public var declaredCoreNamespaceRoots: [String]
    public var emit: [String]
    public var reference: [String]
    public var excludeNamespaces: [String]
    public var includeIDs: [String]
    public var excludeEmitIDs: [String]
    /// The manifest's `swift`, `kotlin` and `rust` sections, kept as JSON: each emitter reads
    /// its own options.
    public var swift: JSONObject?
    public var kotlin: JSONObject?
    public var rust: JSONObject?

    private static let topLevelKeys: Set<String> = ["package", "lexicons", "swift", "kotlin", "rust"]
    private static let packageKeys: Set<String> = ["kind", "name", "core_namespace_roots"]
    private static let lexiconsKeys: Set<String> = [
        "emit", "reference", "exclude_namespaces", "include_ids", "exclude_emit_ids",
    ]
    private static let swiftKeys: Set<String> = [
        "output", "inlinable_new_codable", "concrete_new_codable_decode",
        "emit_server_contracts", "emit_xrpc_error_parsing", "property_type_overrides",
        "lexicon_documents", "extra_imports", "hot_json_spec_seed_defs",
    ]
    private static let lexiconDocumentsKeys: Set<String> = ["output", "type", "access"]

    public init(json: JSONValue) throws(LexiconModelError) {
        guard let root = json.objectValue else { throw .invalidManifest("top level must be an object") }
        try Self.validateKeys(root, allowed: Self.topLevelKeys, section: "manifest")

        let package = try Self.optionalObject(root["package"], "package") ?? JSONObject()
        try Self.validateKeys(package, allowed: Self.packageKeys, section: "package")
        let kindText = package["kind"]?.stringValue ?? "core"
        guard let kind = Kind(rawValue: kindText) else {
            throw .invalidManifest("unknown package.kind '\(kindText)' (app-intents manifests stay on the Python generator)")
        }
        self.kind = kind
        packageName = package["name"]?.stringValue ?? "Petrel"
        declaredCoreNamespaceRoots = try Self.strings(package["core_namespace_roots"], "package.core_namespace_roots")

        let lexicons = try Self.optionalObject(root["lexicons"], "lexicons") ?? JSONObject()
        try Self.validateKeys(lexicons, allowed: Self.lexiconsKeys, section: "lexicons")
        emit = try Self.strings(lexicons["emit"], "lexicons.emit")
        reference = try Self.strings(lexicons["reference"], "lexicons.reference")
        excludeNamespaces = try Self.strings(lexicons["exclude_namespaces"], "lexicons.exclude_namespaces")
        includeIDs = try Self.strings(lexicons["include_ids"], "lexicons.include_ids")
        excludeEmitIDs = try Self.strings(lexicons["exclude_emit_ids"], "lexicons.exclude_emit_ids")

        let swiftObject = try Self.optionalObject(root["swift"], "swift")
        if let swiftObject {
            try Self.validateKeys(swiftObject, allowed: Self.swiftKeys, section: "swift")
            if let docsObject = try Self.optionalObject(swiftObject["lexicon_documents"], "swift.lexicon_documents") {
                try Self.validateKeys(docsObject, allowed: Self.lexiconDocumentsKeys, section: "swift.lexicon_documents")
            }
            _ = try Self.strings(swiftObject["extra_imports"], "swift.extra_imports")
            _ = try Self.strings(swiftObject["hot_json_spec_seed_defs"], "swift.hot_json_spec_seed_defs")
        }
        swift = swiftObject
        kotlin = try Self.optionalObject(root["kotlin"], "kotlin")
        rust = try Self.optionalObject(root["rust"], "rust")
        if kind == .overlay, reference.isEmpty {
            throw .invalidManifest("an overlay manifest must declare lexicons.reference dirs")
        }
    }

    static func optionalObject(_ value: JSONValue?, _ field: String) throws(LexiconModelError) -> JSONObject? {
        guard let value else { return nil }
        guard let object = value.objectValue else {
            throw .invalidManifest("\(field) must be an object")
        }
        return object
    }

    static func validateKeys(_ object: JSONObject, allowed: Set<String>, section: String) throws(LexiconModelError) {
        for (key, _) in object.entries {
            if key.hasPrefix("$") { continue }
            guard allowed.contains(key) else {
                throw .invalidManifest("unknown key '\(key)' in \(section)")
            }
        }
    }

    public static func strings(_ value: JSONValue?, _ field: String) throws(LexiconModelError) -> [String] {
        guard let value else { return [] }
        guard let items = value.arrayValue else { throw .invalidManifest("\(field) must be a list of strings") }
        var result: [String] = []
        for item in items {
            guard let text = item.stringValue else { throw .invalidManifest("\(field) must be a list of strings") }
            result.append(text)
        }
        return result
    }

    /// `main.normalize_core_namespace_roots`: validated, deduplicated and sorted.
    public static func normalizeCoreNamespaceRoots(_ roots: [String], source: String) throws(LexiconModelError) -> [String] {
        nonisolated(unsafe) let pattern = try! Regex(#"[a-z][a-z0-9]{0,62}"#)
        var result: [String] = []
        var propertyOwners: [String: String] = [:]
        var typeOwners: [String: String] = [:]
        for (index, root) in roots.enumerated() {
            guard !root.allSatisfy(\.isWhitespace) else {
                throw .invalidManifest("\(source)[\(index)] must be a non-empty namespace-root string")
            }
            guard root.first?.isWhitespace == false, root.last?.isWhitespace == false else {
                throw .invalidManifest("\(source)[\(index)] must not contain leading or trailing whitespace")
            }
            guard root.allSatisfy(\.isASCII), (try? pattern.wholeMatch(in: root)) != nil else {
                throw .invalidManifest("\(source)[\(index)] must be one canonical lowercase, Swift-safe namespace-root segment")
            }
            guard !Naming.reservedIdentifiers.contains(root) else {
                throw .invalidManifest("\(source)[\(index)] uses reserved Swift identifier '\(root)'")
            }
            if result.contains(root) { continue }
            let property = Naming.lowerCamel(root)
            let type = Naming.camelCase(root)
            if ["logout", "storage"].contains(property) {
                throw .invalidManifest("\(source)[\(index)] collides with ATProtoClient member '\(property)'")
            }
            if ["NetworkService", "Sendable", "Type"].contains(type) {
                throw .invalidManifest("\(source)[\(index)] collides with generated type '\(type)'")
            }
            if let owner = propertyOwners[property] ?? typeOwners[type] {
                throw .invalidManifest("\(source)[\(index)] collides with namespace root '\(owner)'")
            }
            result.append(root)
            propertyOwners[property] = root
            typeOwners[type] = root
        }
        return result.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }
}
