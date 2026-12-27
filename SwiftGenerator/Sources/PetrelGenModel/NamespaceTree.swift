/// The client namespace tree (`ATProtoClient.App.Bsky.Feed`), children in first-seen order as
/// the Python generator's nested dictionaries keep them.
public struct NamespaceTree: Sendable, Equatable {
    public private(set) var children: [(name: String, tree: NamespaceTree)] = []

    public init() {}

    public subscript(name: String) -> NamespaceTree? {
        children.first { $0.name == name }?.tree
    }

    /// Adds `segments` as a path, creating missing nodes at the end of their parent.
    public mutating func insert<S: Collection>(_ segments: S) where S.Element == String {
        guard let head = segments.first else { return }
        if let position = children.firstIndex(where: { $0.name == head }) {
            children[position].tree.insert(segments.dropFirst())
        } else {
            var tree = NamespaceTree()
            tree.insert(segments.dropFirst())
            children.append((head, tree))
        }
    }

    public static func == (lhs: NamespaceTree, rhs: NamespaceTree) -> Bool {
        lhs.children.count == rhs.children.count
            && zip(lhs.children, rhs.children).allSatisfy { $0.name == $1.name && $0.tree == $1.tree }
    }
}

public extension LexiconSet {
    /// The tree the core client's namespace structs are generated from: the owned roots first,
    /// then every emitted lexicon's namespace path.
    var emitNamespaceTree: NamespaceTree {
        var tree = NamespaceTree()
        for root in coreNamespaceRoots { tree.insert([root]) }
        for document in emit { tree.insert(Naming.namespaceSegments(document.id)) }
        return tree
    }

    var referenceNamespaceTree: NamespaceTree {
        var tree = NamespaceTree()
        for document in reference { tree.insert(Naming.namespaceSegments(document.id)) }
        return tree
    }

    /// Canonical def IDs (`nsid` or `nsid#frag`) named in any `refs: [...]` union list across
    /// all emitted and referenced lexicons (`collect_union_variant_defs`).
    var unionVariantDefs: Set<String> {
        var variants: Set<String> = []
        func normalize(_ ref: String, _ currentNSID: String) -> String {
            if let hash = ref.firstIndex(of: "#") {
                let nsid = String(ref[..<hash])
                let fragment = String(ref[ref.index(after: hash)...])
                let base = nsid.isEmpty ? currentNSID : nsid
                return fragment == "main" ? base : "\(base)#\(fragment)"
            }
            return ref.isEmpty ? currentNSID : ref
        }
        func walk(_ node: JSONValue, _ currentNSID: String) {
            switch node {
            case let .object(object):
                if let refs = object["refs"]?.arrayValue {
                    for ref in refs {
                        if let text = ref.stringValue {
                            variants.insert(normalize(text, currentNSID))
                        }
                    }
                }
                for (_, value) in object.entries {
                    walk(value, currentNSID)
                }
            case let .array(items):
                for item in items {
                    walk(item, currentNSID)
                }
            default:
                break
            }
        }
        for document in emit + reference {
            walk(.object(document.definitions), document.id)
        }
        return variants
    }

    /// `$type` value to Swift type, for every `$type`-polymorphic emitted object and record
    /// definition, in definition order (the `type_dict` of `generate_swift_from_lexicons_recursive`).
    var swiftTypeRegistry: [(typeKey: String, swiftType: String)] {
        let unionVariants = unionVariantDefs
        var registry: [(String, String)] = []
        var seen: [String: Int] = [:]
        for document in emit {
            let container = Naming.camelCase(document.id)
            let mainType = document.definitions["main"]?.objectValue?["type"]?.stringValue ?? ""
            for (name, schema) in document.definitions.entries {
                guard let kind = schema["type"]?.stringValue, kind == "object" || kind == "record" else { continue }
                let key = name == "main" ? document.id : "\(document.id)#\(name)"
                guard kind == "record"
                    || unionVariants.contains(key)
                    || (mainType != "query" && mainType != "procedure")
                else { continue }
                let swiftType = name == "main" ? container : "\(container).\(Naming.camelCase(name))"
                // A later lexicon with the same id overwrites the entry in place, as a Python
                // dict assignment does.
                if let position = seen[key] {
                    registry[position] = (key, swiftType)
                } else {
                    seen[key] = registry.count
                    registry.append((key, swiftType))
                }
            }
        }
        return registry.map { (typeKey: $0.0, swiftType: $0.1) }
    }
}
