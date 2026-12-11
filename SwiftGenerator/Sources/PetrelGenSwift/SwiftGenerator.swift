import PetrelGenModel

/// Builds the Swift projection from the shared lexicon model: relative path to file content,
/// each file already carrying the generated header and accepted by swift-syntax.
public struct SwiftGenerator {
    public let lexicons: LexiconSet

    public init(lexicons: LexiconSet) {
        self.lexicons = lexicons
    }

    var swiftOptions: JSONObject { lexicons.manifest.swift ?? JSONObject() }

    /// `concrete_new_codable_decode` (default false), as `normalize_concrete_new_codable_decode`.
    var concreteDecode: Bool { swiftOptions["concrete_new_codable_decode"]?.boolValue ?? false }

    /// Whether any hot core type falls under `inlinable_new_codable`. Only "none" (the core
    /// manifest's value) and "all" are ported; a namespace list is rejected rather than guessed.
    func inlinableRegistry(_ registry: [(typeKey: String, swiftType: String)]) throws -> Bool {
        let policy = swiftOptions["inlinable_new_codable"]
        let present = Set(registry.map(\.typeKey))
        let hotPresent = RegistryEmitter.hotCoreUnknownTypes.contains { present.contains($0) }
        switch policy {
        case nil, .string("none")?, .bool(false)?: return false
        case .string("all")?, .bool(true)?: return hotPresent
        default:
            throw LexiconModelError.invalidManifest("swift.inlinable_new_codable: only \"none\" and \"all\" are supported by the Swift generator so far")
        }
    }

    /// The whole-tree files the Python generator writes next to the per-lexicon files.
    public func wholeTreeFiles() throws -> [(path: String, content: String)] {
        guard lexicons.manifest.kind == .core else {
            throw LexiconModelError.invalidManifest("overlay manifests are not ported to the Swift generator yet")
        }
        let registry = lexicons.swiftTypeRegistry
        let files: [(String, String)] = [
            ("Core/Types/ATProtocolUnknownRegistry.swift",
             RegistryEmitter.render(registry: registry, inlinable: try inlinableRegistry(registry), concrete: concreteDecode)),
            ("Client/ATProtoClient+Generated.swift", ClientEmitter.renderClient(lexicons.emitNamespaceTree)),
            ("Compatibility/Petrel020Compatibility.swift", ClientEmitter.renderCompatibility()),
        ]
        return try files.map { path, body in
            let content = SwiftSource.withHeader(body)
            try SwiftSource.parse(content, path: path)
            return (path, content)
        }
    }

    /// `swift.lexicon_documents`: output directory and the file to write there, if configured.
    public func lexiconDocumentsFile() throws -> (directory: String, path: String, content: String)? {
        guard let options = swiftOptions["lexicon_documents"]?.objectValue else { return nil }
        guard let output = options["output"]?.stringValue else {
            throw LexiconModelError.invalidManifest("swift.lexicon_documents.output is required")
        }
        let typeName = options["type"]?.stringValue ?? "BundledLexiconDocuments"
        let access = options["access"]?.stringValue ?? "internal"
        let body = try LexiconDocumentsEmitter.render(lexicons.emit, typeName: typeName, access: access)
        let content = SwiftSource.withHeader(body)
        try SwiftSource.parse(content, path: "\(typeName).swift")
        return (output, "\(typeName).swift", content)
    }
}
