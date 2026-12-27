import Foundation

/// One Lexicon document as loaded: where it came from and its JSON, in document order.
public struct LexiconDocument: Sendable {
    /// The file the document was read from, joined the way the Python generator joins it
    /// (`<directory as given>/<relative path>`).
    public let path: String
    public let json: JSONObject
    public let id: String

    public var definitions: JSONObject { json["defs"]?.objectValue ?? JSONObject() }
}

/// Every document found in one lexicon directory, in `os.walk` order with sorted names.
public struct LexiconDirectory: Sendable {
    /// The directory as the manifest names it, after bundled tokens are expanded.
    public let directory: String
    /// The same directory as an absolute, symlink-resolved path: the key the Python generators
    /// look it up by.
    public let resolvedDirectory: String
    public let documents: [LexiconDocument]
}

/// The shared model: the lexicon set a manifest describes, loaded and validated once and read
/// by every language emitter.
public struct LexiconSet: Sendable {
    public let manifest: Manifest
    public let coreNamespaceRoots: [String]
    /// Every directory read, emit directories first, with all of their documents (before the
    /// namespace exclusion, which is recorded separately so the Python hand-off can apply it).
    public let directories: [LexiconDirectory]
    /// The documents this package generates code for, in load order.
    public let emit: [LexiconDocument]
    /// The documents read only to resolve references, in load order. An emitted id shadows a
    /// reference document of the same id.
    public let reference: [LexiconDocument]

    /// Tokens that name the lexicons bundled in `generator/lexicons` (`main.BUNDLED_LEXICONS_ALIASES`
    /// and `CORE_REFERENCE_TOKEN`).
    public static let bundledTokens: Set<String> = ["@petrel/core-lexicons", "petrel:core-lexicons", "@bundled", "petrel:core"]

    /// Loads a manifest's lexicon set. `generatorDirectory` is the Python generator's directory
    /// (`generator/`), which holds the bundled lexicons and the core manifest.
    public static func load(manifestPath: String, generatorDirectory: String) throws -> LexiconSet {
        let manifest = try Manifest(json: JSONValue.parse(readBytes(manifestPath)))
        var roots = manifest.declaredCoreNamespaceRoots
        if manifest.kind == .overlay {
            // An overlay inherits the core package's owned roots (`resolve_owned_namespace_roots`).
            let core = try Manifest(json: JSONValue.parse(readBytes(generatorDirectory + "/manifests/petrel-core.json")))
            roots += core.declaredCoreNamespaceRoots
        }
        let coreRoots = try Manifest.normalizeCoreNamespaceRoots(roots, source: "package.core_namespace_roots")

        let bundled = generatorDirectory + "/lexicons"
        func expand(_ entries: [String]) -> [String] {
            entries.map { bundledTokens.contains($0) ? bundled : $0 }
        }
        var referenceExclude = manifest.excludeNamespaces
        if manifest.reference.contains(where: bundledTokens.contains) {
            let core = try Manifest(json: JSONValue.parse(readBytes(generatorDirectory + "/manifests/petrel-core.json")))
            for namespace in core.excludeNamespaces where !referenceExclude.contains(namespace) {
                referenceExclude.append(namespace)
            }
        }

        var directories: [LexiconDirectory] = []
        var loaded: [String: LexiconDirectory] = [:]
        func directory(_ path: String) throws -> LexiconDirectory {
            if let cached = loaded[path] { return cached }
            let read = try readDirectory(path)
            loaded[path] = read
            directories.append(read)
            return read
        }

        let includeIDs = Set(manifest.includeIDs)
        let excludeEmitIDs = Set(manifest.excludeEmitIDs)

        var emit: [LexiconDocument] = []
        for path in expand(manifest.emit) {
            for document in try directory(path).documents
                where (!isExcluded(document.id, manifest.excludeNamespaces) || includeIDs.contains(document.id))
                    && !excludeEmitIDs.contains(document.id) {
                emit.append(document)
            }
        }
        let emitIDs = Set(emit.map(\.id))
        var reference: [LexiconDocument] = []
        for path in expand(manifest.reference) {
            for document in try directory(path).documents
                where (!isExcluded(document.id, referenceExclude) || includeIDs.contains(document.id))
                    && !emitIDs.contains(document.id) {
                reference.append(document)
            }
        }
        return LexiconSet(manifest: manifest, coreNamespaceRoots: coreRoots, directories: directories,
                          emit: emit, reference: reference)
    }

    public static func isExcluded(_ id: String, _ namespaces: [String]) -> Bool {
        namespaces.contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    /// Reads every `*.json` file under `path`: files of a directory in sorted order, then its
    /// subdirectories in sorted order, exactly as `load_lexicons` walks it.
    static func readDirectory(_ path: String) throws -> LexiconDirectory {
        var documents: [LexiconDocument] = []
        func walk(_ directory: String) throws {
            let names = try FileManager.default.contentsOfDirectory(atPath: directory)
                .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            var subdirectories: [String] = []
            for name in names {
                let full = directory + "/" + name
                var isDirectory: ObjCBool = false
                _ = FileManager.default.fileExists(atPath: full, isDirectory: &isDirectory)
                if isDirectory.boolValue {
                    // os.walk lists a symlinked directory but does not descend into it.
                    let attributes = try FileManager.default.attributesOfItem(atPath: full)
                    if attributes[.type] as? FileAttributeType != .typeSymbolicLink {
                        subdirectories.append(full)
                    }
                    continue
                }
                guard name.hasSuffix(".json") else { continue }
                let value: JSONValue
                do {
                    value = try JSONValue.parse(readBytes(full))
                } catch {
                    throw LexiconModelError.invalidDocument(path: full, reason: "\(error)")
                }
                guard let object = value.objectValue else {
                    throw LexiconModelError.invalidDocument(path: full, reason: "a Lexicon document must be a JSON object")
                }
                documents.append(LexiconDocument(path: full, json: object, id: object["id"]?.stringValue ?? ""))
            }
            for subdirectory in subdirectories { try walk(subdirectory) }
        }
        try walk(path)
        let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        return LexiconDirectory(directory: path, resolvedDirectory: resolved, documents: documents)
    }

    static func readBytes(_ path: String) throws -> [UInt8] {
        guard let data = FileManager.default.contents(atPath: path) else {
            throw LexiconModelError.invalidDocument(path: path, reason: "cannot read file")
        }
        return Array(data)
    }

    /// Validates every emitted document (`validate_lexicon_schema`). Reference documents are
    /// only read for type resolution and, as in the Python generator, are not validated.
    public func validate() throws {
        for document in emit {
            do {
                try LexiconValidation.validate(document.json)
            } catch {
                throw LexiconModelError.invalidDocument(path: document.path, reason: error.description)
            }
        }
    }
}
