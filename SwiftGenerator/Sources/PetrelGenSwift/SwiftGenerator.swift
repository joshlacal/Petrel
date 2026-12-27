import PetrelGenModel
import PetrelGenTemplate

/// Builds the Swift projection from the shared lexicon model: relative path to file content,
/// each file already carrying the generated header and accepted by swift-syntax.
public struct SwiftGenerator {
    public let lexicons: LexiconSet

    public init(lexicons: LexiconSet) {
        self.lexicons = lexicons
    }

    var swiftOptions: JSONObject { lexicons.manifest.swift ?? JSONObject() }

    /// Default `swift.output` path declared in the manifest, if present.
    public var swiftOutputDirectory: String? { swiftOptions["output"]?.stringValue }

    /// `concrete_new_codable_decode` (default true).
    var concreteDecode: Bool { swiftOptions["concrete_new_codable_decode"]?.boolValue ?? true }

    /// `swift.extra_imports` (parent overlay modules imported by generated overlay files).
    func extraImports() throws -> [String] {
        try Manifest.strings(swiftOptions["extra_imports"], "swift.extra_imports")
    }

    private func computeCborReachable() -> Set<String> {
        let emitJSON = lexicons.emit.map(\.json)
        let refJSON = lexicons.reference.map(\.json)
        let allJSON = emitJSON + refJSON
        var cborReachable = computeCborReachableDefs(allJSON, seeds: RegistryEmitter.hotCoreUnknownTypes)
        if lexicons.manifest.kind == .overlay && !refJSON.isEmpty {
            cborReachable = pruneCrossModuleNonCborOverlayDefs(
                emit: emitJSON,
                reference: refJSON,
                cborReachable: cborReachable,
                seeds: RegistryEmitter.hotCoreUnknownTypes
            )
        }
        return cborReachable
    }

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
    /// An overlay package writes its namespace extensions and its registration function
    /// instead (`Client/ATProtoClient+<Package>.swift`, `Client/<Package>Lexicons.swift`).
    public func wholeTreeFiles() throws -> [(path: String, content: String)] {
        let registry = lexicons.swiftTypeRegistry
        let cborReachable = computeCborReachable()
        let files: [(String, String)]
        switch lexicons.manifest.kind {
        case .core:
            files = [
                ("Core/Types/ATProtocolUnknownRegistry.swift",
                 RegistryEmitter.render(registry: registry, inlinable: try inlinableRegistry(registry), concrete: concreteDecode, cborReachableDefs: cborReachable)),
                ("Client/ATProtoClient+Generated.swift", ClientEmitter.renderClient(lexicons.emitNamespaceTree)),
                ("Compatibility/Petrel020Compatibility.swift", ClientEmitter.renderCompatibility()),
            ]
        case .overlay:
            let package = lexicons.manifest.packageName
            let imports = try extraImports()
            files = [
                ("Client/ATProtoClient+\(package).swift",
                 OverlayEmitter.renderClient(packageName: package, emit: lexicons.emitNamespaceTree,
                                             reference: lexicons.referenceNamespaceTree,
                                             coreNamespaceRoots: lexicons.coreNamespaceRoots,
                                             extraImports: imports)),
                ("Client/\(package)Lexicons.swift",
                 OverlayEmitter.renderRegistration(packageName: package, registry: registry, extraImports: imports)),
            ]
        }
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

    /// The per-lexicon files (`Lexicons/<Namespace>/<Type>.swift`), without the generated header
    /// and not yet formatted. Every emitted and referenced definition is registered with the
    /// cycle detector first, then each emitted lexicon is converted in order.
    public func lexiconBodies(templatesDirectory: String? = nil) throws -> [(id: String, path: String, body: String)] {
        let cycles = CycleDetector()
        for document in lexicons.emit + lexicons.reference {
            for (name, schema) in document.definitions.entries {
                try cycles.addType(document.id, name, schema)
            }
            let main = document.definitions.object("main") ?? JSONObject()
            if let kind = main.type, kind == "query" || kind == "procedure",
               let schema = main.object("output")?.object("schema"), schema.type == "object" {
                cycles.addOutputType(document.id, schema)
            }
        }
        cycles.detectCycles()
        let allJSON = (lexicons.emit + lexicons.reference).map(\.json)
        let hot = computeDagCborHotDefs(allJSON, seeds: RegistryEmitter.hotCoreUnknownTypes)
        let cborReachable = computeCborReachable()
        let extraHotSeeds = try Manifest.strings(swiftOptions["hot_json_spec_seed_defs"], "swift.hot_json_spec_seed_defs")
        let hotJsonSpec = computeHotJsonSpecDefs(allJSON, seeds: hotJsonSpecSeedDefs + extraHotSeeds)
        let overlayExtraImports = try extraImports()

        let swift = swiftOptions
        var overrides: [String: [String: String]] = [:]
        for (nsid, value) in swift.object("property_type_overrides")?.entries ?? [] {
            var map: [String: String] = [:]
            for (key, type) in value.objectValue?.entries ?? [] {
                guard let type = type.stringValue else {
                    throw LexiconModelError.invalidManifest("swift.property_type_overrides.\(nsid).\(key) must be a string")
                }
                map[key] = type
            }
            overrides[nsid] = map
        }
        let inlinable: Bool
        switch swift["inlinable_new_codable"] {
        case nil, .string("none")?, .bool(false)?: inlinable = false
        case .string("all")?, .bool(true)?: inlinable = true
        default:
            throw LexiconModelError.invalidManifest("swift.inlinable_new_codable: only \"none\" and \"all\" are supported by the Swift generator so far")
        }

        let templates = templatesDirectory.map(SwiftTemplates.init(templatesDirectory:)) ?? SwiftTemplates()
        var bodies: [(id: String, path: String, body: String)] = []
        var paths: Set<String> = []
        for document in lexicons.emit {
            let id = document.id
            var options = LexiconFileGenerator.Options()
            options.emitServerContracts = try Self.namespaceOption(swift["emit_server_contracts"], id, "emit_server_contracts")
            options.emitXRPCErrorParsing = try Self.namespaceOption(swift["emit_xrpc_error_parsing"], id, "emit_xrpc_error_parsing")
            options.propertyTypeOverrides = overrides.removeValue(forKey: id) ?? [:]
            options.inlinableNewCodable = inlinable
            options.concreteNewCodableDecode = concreteDecode
            let generator = LexiconFileGenerator(
                lexicon: document.json,
                templates: templates,
                cycles: cycles,
                hotDagCborDefs: hot,
                cborReachableDefs: cborReachable,
                hotJsonSpecDefs: hotJsonSpec,
                options: options
            )
            var body = try generator.convert()
            if lexicons.manifest.kind == .overlay, let range = body.range(of: "import Foundation") {
                // Overlay files compile in a separate module and need the core import
                // (plus any parent overlay modules declared via `swift.extra_imports`).
                let imports = (["import Foundation", "import Petrel"] + overlayExtraImports.map { "import \($0)" })
                    .joined(separator: "\n")
                body.replaceSubrange(range, with: imports)
            }
            let path = "Lexicons/\(Naming.namespacePath(id))/\(Naming.camelCase(id)).swift"
            guard paths.insert(path).inserted else {
                throw LexiconModelError.invalidManifest("duplicate generated Swift target: \(path)")
            }
            bodies.append((id, path, body))
        }
        if !overrides.isEmpty {
            throw LexiconModelError.invalidManifest("swift.property_type_overrides names lexicons this manifest does not emit: \(overrides.keys.sortedUTF8())")
        }
        return bodies
    }

    /// The per-lexicon files with the generated header, each accepted by swift-syntax.
    public func lexiconFiles(templatesDirectory: String? = nil) throws -> [(path: String, content: String)] {
        try lexiconBodies(templatesDirectory: templatesDirectory).map { _, path, body in
            let content = SwiftSource.withHeader(body)
            try SwiftSource.parse(content, path: path)
            return (path, content)
        }
    }

    /// `emit_server_contracts` / `emit_xrpc_error_parsing`: a bool, or a list of namespaces
    /// matched as `id == ns or id.startswith(ns + ".")`.
    static func namespaceOption(_ value: JSONValue?, _ lexiconID: String, _ name: String) throws -> Bool {
        switch value {
        case nil: return false
        case let .bool(flag)?: return flag
        case let .array(items)?:
            return items.contains { item in
                guard let ns = item.stringValue else { return false }
                return lexiconID == ns || lexiconID.hasPrefix(ns + ".")
            }
        default:
            throw LexiconModelError.invalidManifest("swift.\(name) must be a bool or a list of namespaces")
        }
    }
}
