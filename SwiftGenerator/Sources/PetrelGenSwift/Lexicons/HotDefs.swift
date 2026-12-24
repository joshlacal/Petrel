import PetrelGenModel

/// Explicit hot Lexicon definitions whose concrete `JSONParserDecoder` methods emit the
/// unrolled speculative wire-order `spec:` fast path (`HOT_JSON_SPEC_SEED_DEFS` in
/// `generator/swift_code_generator.py`).
let hotJsonSpecSeedDefs = [
    // Core timeline, post, thread, and feed views/queries
    "app.bsky.feed.getTimeline",
    "app.bsky.feed.getAuthorFeed",
    "app.bsky.feed.getPostThread",
    "app.bsky.feed.getPosts",
    "app.bsky.feed.getFeed",
    "app.bsky.feed.getActorLikes",
    "app.bsky.feed.getLikes",
    "app.bsky.feed.getQuotes",
    "app.bsky.feed.searchPosts",
    "app.bsky.feed.post",
    "app.bsky.feed.like",
    "app.bsky.feed.repost",
    "app.bsky.feed.threadgate",
    "app.bsky.feed.postgate",
    "app.bsky.feed.defs#feedViewPost",
    "app.bsky.feed.defs#postView",
    "app.bsky.feed.defs#replyRef",
    "app.bsky.feed.defs#viewerState",
    "app.bsky.feed.defs#threadViewPost",
    "app.bsky.feed.defs#reasonRepost",
    "app.bsky.feed.defs#reasonPin",
    // Actor & profile views/queries
    "app.bsky.actor.getProfile",
    "app.bsky.actor.getProfiles",
    "app.bsky.actor.searchActors",
    "app.bsky.actor.searchActorsTypeahead",
    "app.bsky.actor.profile",
    "app.bsky.actor.defs#profileViewBasic",
    "app.bsky.actor.defs#profileView",
    "app.bsky.actor.defs#profileViewDetailed",
    "app.bsky.actor.defs#viewerState",
    // Embeds, richtext facets, repo strongRef, labels
    "app.bsky.embed.images",
    "app.bsky.embed.images#view",
    "app.bsky.embed.external",
    "app.bsky.embed.external#view",
    "app.bsky.embed.video",
    "app.bsky.embed.video#view",
    "app.bsky.embed.record",
    "app.bsky.embed.record#view",
    "app.bsky.embed.recordWithMedia",
    "app.bsky.embed.recordWithMedia#view",
    "app.bsky.richtext.facet",
    "com.atproto.repo.strongRef",
    "com.atproto.label.defs#label",
    // Notifications & DMs / MLS hot message list views
    "app.bsky.notification.listNotifications",
    "app.bsky.notification.listNotifications#notification",
    "chat.bsky.convo.getMessages",
    "chat.bsky.convo.listConvos",
    "chat.bsky.convo.defs#messageView",
    "chat.bsky.convo.defs#convoView",
    "blue.catbird.mlsChat.getMessages",
    "blue.catbird.mlsChat.getConvos",
    "blue.catbird.mlsChat.defs#messageView",
    "blue.catbird.mlsChat.defs#convoView",
]

/// Standalone single-lexicon fallback prefixes (`_STANDALONE_HOT_SPEC_PREFIXES`).
let standaloneHotSpecPrefixes = [
    "app.bsky.feed.",
    "app.bsky.actor.",
    "app.bsky.embed.",
    "app.bsky.richtext.",
]

/// Canonical def IDs (`nsid` or `nsid#frag`) transitively reachable from `seeds` (including
/// `output.schema` for hot `query` endpoints, excluding `parameters` and `input`).
/// Port of `compute_hot_json_spec_defs`.
func computeHotJsonSpecDefs(_ lexicons: [JSONObject], seeds: [String] = hotJsonSpecSeedDefs) -> Set<String> {
    var defsByID: [String: (String, JSONObject)] = [:]
    for lexicon in lexicons {
        let lexiconID = lexicon.string("id") ?? ""
        guard let defs = lexicon.object("defs") else { continue }
        for (name, value) in defs.entries {
            guard let schema = value.objectValue else { continue }
            let defID = name == "main" ? lexiconID : "\(lexiconID)#\(name)"
            defsByID[defID] = (lexiconID, schema)
        }
    }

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
        if object.type == "query", let output = object["output"], output.objectValue != nil {
            visit(output, nsid)
        }
    }
    for seed in seeds where defsByID[seed] != nil { reach(seed) }
    return hot
}

/// Canonical def IDs (`nsid` or `nsid#frag`) requiring direct DAG-CBOR coding and per-type
/// `toCBORValue()`. Port of `compute_cbor_reachable_defs`.
func computeCborReachableDefs(_ lexicons: [JSONObject], seeds: [String] = []) -> Set<String> {
    var defsByID: [String: (String, JSONObject)] = [:]
    var roots: [String] = []
    for lexicon in lexicons {
        let lexiconID = lexicon.string("id") ?? ""
        guard let defs = lexicon.object("defs") else { continue }
        for (name, value) in defs.entries {
            guard let schema = value.objectValue else { continue }
            let defID = name == "main" ? lexiconID : "\(lexiconID)#\(name)"
            defsByID[defID] = (lexiconID, schema)
            let defType = schema.type
            if defType == "record" || defType == "subscription" || (name == "main" && defType == "object") {
                roots.append(defID)
            }
        }
    }
    for seed in seeds where defsByID[seed] != nil { roots.append(seed) }

    var reachable: Set<String> = []
    func reach(_ refID: String) {
        guard !reachable.contains(refID) else { return }
        reachable.insert(refID)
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
    return reachable
}

/// Port of `_prune_cross_module_non_cbor_overlay_defs` in `generator/main.py`.
func pruneCrossModuleNonCborOverlayDefs(
    emit: [JSONObject],
    reference: [JSONObject],
    cborReachable: Set<String>,
    seeds: [String] = []
) -> Set<String> {
    guard !reference.isEmpty else { return cborReachable }
    let refCborDefs = computeCborReachableDefs(reference, seeds: seeds)
    var refSchemas: [String: JSONObject] = [:]
    for lex in reference {
        let lid = lex.string("id") ?? ""
        for (dname, value) in lex.object("defs")?.entries ?? [] {
            guard let schema = value.objectValue else { continue }
            let key = dname == "main" ? lid : "\(lid)#\(dname)"
            refSchemas[key] = schema
        }
    }

    func refRequiresGeneratedCbor(_ refID: String) -> Bool {
        guard let schema = refSchemas[refID] else { return false }
        let stype = schema.type
        if stype == "object" || stype == "record" || stype == "union" || stype == "subscription" {
            return true
        }
        if stype == "string", schema.has("enum") || schema.has("knownValues") {
            return true
        }
        if stype == "array", let items = schema.object("items"), items.has("refs") {
            return true
        }
        return false
    }

    var emitDefs: [String: (String, JSONObject)] = [:]
    for lex in emit {
        let lid = lex.string("id") ?? ""
        for (dname, value) in lex.object("defs")?.entries ?? [] {
            guard let schema = value.objectValue else { continue }
            let key = dname == "main" ? lid : "\(lid)#\(dname)"
            emitDefs[key] = (lid, schema)
        }
    }

    func directRefs(_ node: JSONValue, _ currentNSID: String) -> Set<String> {
        var out: Set<String> = []
        switch node {
        case let .object(object):
            if object.type == "ref", let ref = object.string("ref") {
                out.insert(normalizeRef(ref, currentNSID))
            }
            if let refs = object["refs"]?.arrayValue {
                for r in refs {
                    if let text = r.stringValue { out.insert(normalizeRef(text, currentNSID)) }
                }
            }
            for (_, v) in object.entries {
                switch v {
                case .object, .array:
                    out.formUnion(directRefs(v, currentNSID))
                default:
                    break
                }
            }
        case let .array(items):
            for item in items { out.formUnion(directRefs(item, currentNSID)) }
        default:
            break
        }
        return out
    }

    var allowed = cborReachable
    var changed = true
    while changed {
        changed = false
        for defID in Array(allowed) {
            guard let (lid, schema) = emitDefs[defID] else { continue }
            for targetID in directRefs(.object(schema), lid) {
                if refSchemas[targetID] != nil {
                    if refRequiresGeneratedCbor(targetID) && !refCborDefs.contains(targetID) {
                        allowed.remove(defID)
                        changed = true
                        break
                    }
                } else if emitDefs[targetID] != nil && !allowed.contains(targetID) {
                    allowed.remove(defID)
                    changed = true
                    break
                }
            }
        }
    }
    return allowed
}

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
