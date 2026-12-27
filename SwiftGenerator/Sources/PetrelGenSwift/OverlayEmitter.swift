import PetrelGenModel

/// Port of `generate_swift_overlay_namespaces` and `generate_overlay_registration`: the two
/// whole-tree files an overlay package (`package.kind: "overlay"`) writes in place of the core
/// client, registry and compatibility files.
public enum OverlayEmitter {
    /// `Client/ATProtoClient+<Package>.swift` before the header is added.
    public static func renderClient(
        packageName: String,
        emit: NamespaceTree,
        reference: NamespaceTree,
        coreNamespaceRoots: [String],
        extraImports: [String] = []
    ) -> String {
        let imports = (["import Foundation", "import Petrel"] + extraImports.map { "import \($0)" }).joined(separator: "\n")
        return imports + "\n\n"
            + "// Generated namespace extensions for the \(packageName) overlay package.\n\n"
            + namespaces(emit: emit, reference: reference, coreNamespaceRoots: coreNamespaceRoots)
    }

    /// Extensions on the core client. A node the core (reference) tree already has is extended;
    /// the first node it lacks becomes a nested value declared inside an extension of its parent.
    public static func namespaces(emit: NamespaceTree, reference: NamespaceTree, coreNamespaceRoots: [String]) -> String {
        var owned = reference
        for root in coreNamespaceRoots where owned[root] == nil {
            owned.insert([root])
        }
        var sections = ""
        func walk(_ emitNode: NamespaceTree, _ referenceNode: NamespaceTree?, _ parts: [String]) {
            for (name, sub) in emitNode.children {
                if let referenceNode, let next = referenceNode[name] {
                    walk(sub, next, parts + [name])
                } else {
                    sections += renderExtension(parent: parts, name: name, sub: sub)
                }
            }
        }
        walk(emit, owned, [])
        return sections
    }

    static func classPath(_ parts: [String]) -> String {
        "ATProtoClient" + parts.map { "." + Naming.namespaceTypeName($0) }.joined()
    }

    static func renderExtension(parent: [String], name: String, sub: NamespaceTree) -> String {
        let typeName = Naming.namespaceTypeName(name)
        var code = "public extension \(classPath(parent)) {\n"
        code += "    var \(Naming.lowerCamel(name)): \(typeName) { \(typeName)(networkService: networkService) }\n\n"
        code += renderValueTree(name: name, sub: sub, depth: 1)
        code += "}\n\n"
        return code
    }

    static func renderValueTree(name: String, sub: NamespaceTree, depth: Int) -> String {
        let indent = String(repeating: "    ", count: depth)
        let typeName = Naming.namespaceTypeName(name)
        // A direct member inherits the public extension's visibility. Nested values do not.
        let visibility = depth == 1 ? "" : "public "
        var code = "\(indent)\(visibility)struct \(typeName): Sendable {\n"
        code += "\(indent)    public let networkService: NetworkService\n"
        code += "\(indent)    public init(networkService: NetworkService) {\n"
        code += "\(indent)        self.networkService = networkService\n"
        code += "\(indent)    }\n\n"
        for (childName, childSub) in sub.children {
            let childType = Naming.namespaceTypeName(childName)
            code += "\(indent)    public var \(Naming.lowerCamel(childName)): \(childType) { \(childType)(networkService: networkService) }\n\n"
            code += renderValueTree(name: childName, sub: childSub, depth: depth + 1)
        }
        code += "\(indent)}\n\n"
        return code
    }

    /// `Client/<Package>Lexicons.swift` before the header is added: registers every emitted
    /// object and record type with the core decoder registry.
    public static func renderRegistration(
        packageName: String,
        registry: [(typeKey: String, swiftType: String)],
        extraImports: [String] = []
    ) -> String {
        var lines = [
            "import Foundation",
            "import Petrel",
        ] + extraImports.map { "import \($0)" } + [
            "",
            "/// Registers all \(packageName) lexicon types with Petrel's ATProtocolUnknown",
            "/// decoder registry so they decode eagerly into typed boxes when embedded in core responses.",
            "/// Call once at app startup, before decoding any responses containing these types.",
            "public enum \(packageName)Lexicons {",
            "    @_optimize(size)",
            "    public static func register() {",
        ]
        for (typeKey, swiftType) in registry {
            lines.append("        ATProtocolUnknown.registerDecoder(forType: \"\(typeKey)\", as: \(swiftType).self)")
        }
        lines += ["    }", "}", ""]
        return lines.joined(separator: "\n")
    }
}
