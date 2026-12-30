import PetrelGenModel

/// Port of `generate_swift_namespace_classes` and `render_atproto_client`.
public enum ClientEmitter {
    /// The static part of `ATProtoClientGeneratedMain.jinja` (everything above
    /// `{{ generated_classes }}`), embedded at build time.
    static var clientPrologue: String {
        String(decoding: PackageResources.ATProtoClientGeneratedMain_swift_txt, as: UTF8.self)
    }

    /// The nested `public struct App: Sendable` values of `ATProtoClient`.
    public static func namespaceClasses(_ tree: NamespaceTree, depth: Int = 0) -> String {
        var code = ""
        let indent = String(repeating: "    ", count: depth)
        for (namespace, children) in tree.children {
            let typeName = Naming.namespaceTypeName(namespace)
            let property = Naming.lowerCamel(namespace)
            code += "\(indent)public var \(property): \(typeName) { \(typeName)(networkService: networkService) }\n\n"
            if let alias = Naming.legacyLowercaseAlias(namespace: namespace, propertyName: property) {
                code += "\(indent)@available(*, deprecated, renamed: \"\(property)\")\n"
                code += "\(indent)public var \(alias): \(typeName) { \(property) }\n\n"
            }
            code += "\(indent)public struct \(typeName): Sendable {\n"
            code += "\(indent)    public let networkService: NetworkService\n"
            code += "\(indent)    public init(networkService: NetworkService) {\n"
            code += "\(indent)        self.networkService = networkService\n\(indent)    }\n\n"
            if !children.children.isEmpty {
                code += namespaceClasses(children, depth: depth + 1)
            }
            code += "\(indent)}\n\n"
        }
        return code
    }

    /// `Client/ATProtoClient+Generated.swift` before the header is added.
    public static func renderClient(_ tree: NamespaceTree) -> String {
        clientPrologue + "  \n    " + namespaceClasses(tree) + "\n}"
    }
}
