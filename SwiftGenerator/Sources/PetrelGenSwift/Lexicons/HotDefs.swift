import PetrelGenModel

/// Lexicon namespaces whose generated Swift decoders take the unrolled speculative wire-order
/// fast path (`HOT_SPEC_NAMESPACES` in `generator/swift_code_generator.py`).
let hotSpecNamespaces = [
    "app.bsky.feed.",
    "app.bsky.actor.",
    "app.bsky.embed.",
    "app.bsky.richtext.",
    "app.bsky.graph.",
    "app.bsky.notification.",
    "app.bsky.labeler.",
    "com.atproto.repo.",
    "com.atproto.label.",
    "chat.bsky.convo.",
]

/// Canonical def IDs (`nsid` or `nsid#frag`) reachable from `record` and `subscription` defs and
/// from `seeds`. Port of `compute_dag_cbor_hot_defs`.
func computeDagCborHotDefs(_ lexicons: [JSONObject], seeds: [String]) -> Set<String> {
    var defsByID: [String: (String, JSONObject)] = [:]
    var roots: [String] = []
    for lexicon in lexicons {
        let lexiconID = lexicon.string("id") ?? ""
        guard let defs = lexicon.object("defs") else { continue }
        for (name, value) in defs.entries {
            guard let schema = value.objectValue else { continue }
            let defID = name == "main" ? lexiconID : "\(lexiconID)#\(name)"
            defsByID[defID] = (lexiconID, schema)
            if schema.type == "record" || schema.type == "subscription" { roots.append(defID) }
        }
    }
    for seed in seeds where defsByID[seed] != nil { roots.append(seed) }

    var hot: Set<String> = []
    func reach(_ refID: String) {
        guard !hot.contains(refID) else { return }
        hot.insert(refID)
        if let (nsid, schema) = defsByID[refID] { visit(.object(schema), nsid) }
    }
    func visit(_ node: JSONValue, _ nsid: String) {
        guard let object = node.objectValue else { return }
        if object.type == "ref", let ref = object.string("ref") { reach(normalizeRef(ref, nsid)) }
        if let refs = object["refs"]?.arrayValue {
            for ref in refs { if let text = ref.stringValue { reach(normalizeRef(text, nsid)) } }
        }
        if let properties = object.object("properties") {
            for (_, value) in properties.entries { visit(value, nsid) }
        }
        for key in ["items", "record", "message", "schema"] {
            if let child = object[key], child.objectValue != nil { visit(child, nsid) }
        }
    }
    for root in roots { reach(root) }
    return hot
}
