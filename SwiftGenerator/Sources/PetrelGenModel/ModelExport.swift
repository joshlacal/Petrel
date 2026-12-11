import Foundation

public extension LexiconSet {
    /// The loaded documents as one JSON file for the Python Rust and Kotlin generators
    /// (`generator/lexicon_model.py`). Each directory keeps its documents in walk order, each
    /// document its key order and number text, so Python reads exactly what it would have read
    /// from disk. The namespace exclusion and emit/reference split are applied by the Python
    /// side as before; the export carries the result too, for checking.
    func exportModel() -> String {
        var root = JSONObject()
        root.set("format", .string("petrel-lexicon-model"))
        root.set("version", .number("1"))
        root.set("directories", .array(directories.map { directory in
            var entry = JSONObject()
            entry.set("directory", .string(directory.resolvedDirectory))
            entry.set("documents", .array(directory.documents.map { document in
                var item = JSONObject()
                item.set("path", .string(document.path))
                item.set("lexicon", .object(document.json))
                return .object(item)
            }))
            return .object(entry)
        }))
        root.set("emit", .array(emit.map { .string($0.id) }))
        root.set("reference", .array(reference.map { .string($0.id) }))
        return JSONWriter.compact(.object(root))
    }
}
