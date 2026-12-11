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
    /// The manifest's `swift`, `kotlin` and `rust` sections, kept as JSON: each emitter reads
    /// its own options.
    public var swift: JSONObject?
    public var kotlin: JSONObject?
    public var rust: JSONObject?

    public init(json: JSONValue) throws(LexiconModelError) {
        guard let root = json.objectValue else { throw .invalidManifest("top level must be an object") }
        let package = root["package"]?.objectValue ?? JSONObject()
        let kindText = package["kind"]?.stringValue ?? "core"
        guard let kind = Kind(rawValue: kindText) else {
            throw .invalidManifest("unknown package.kind '\(kindText)' (app-intents manifests stay on the Python generator)")
        }
        self.kind = kind
        packageName = package["name"]?.stringValue ?? "Petrel"
        declaredCoreNamespaceRoots = try Self.strings(package["core_namespace_roots"], "package.core_namespace_roots")
        let lexicons = root["lexicons"]?.objectValue ?? JSONObject()
        emit = try Self.strings(lexicons["emit"], "lexicons.emit")
        reference = try Self.strings(lexicons["reference"], "lexicons.reference")
        excludeNamespaces = try Self.strings(lexicons["exclude_namespaces"], "lexicons.exclude_namespaces")
        swift = root["swift"]?.objectValue
        kotlin = root["kotlin"]?.objectValue
        rust = root["rust"]?.objectValue
        if kind == .overlay, reference.isEmpty {
            throw .invalidManifest("an overlay manifest must declare lexicons.reference dirs")
        }
    }

    static func strings(_ value: JSONValue?, _ field: String) throws(LexiconModelError) -> [String] {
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
