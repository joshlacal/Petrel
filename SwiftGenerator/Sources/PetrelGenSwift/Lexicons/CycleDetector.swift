import PetrelGenModel

/// Port of `generator/cycle_detector.py`: finds the properties to box and the unions to make
/// `indirect` so that recursive generated value types have a finite size. Every walk keeps the
/// Python generator's order (registration order, or sorted where Python sorts), because the
/// order decides which edge of a cycle is broken.
final class CycleDetector {
    struct Member: Hashable {
        let type: String
        let property: String
    }

    /// Canonical schemas by fully-qualified reference (`nsid` or `nsid#frag`).
    private(set) var schemasByRef: [String: JSONObject] = [:]
    /// Swift type name to its properties' dependency types, in property order.
    private(set) var typeProperties: [String: [(name: String, type: String)]] = [:]
    private(set) var refToType: [String: String] = [:]
    private(set) var circularProperties: Set<Member> = []
    private(set) var sizeBoxedProperties: Set<Member> = []
    private(set) var indirectEnums: Set<String> = []
    private(set) var sizeIndirectEnums: Set<String> = []
    private(set) var unionVariants: [String: Set<String>] = [:]
    private var propSchemas: [String: [(name: String, schema: JSONValue)]] = [:]
    private var propOptionalNonTristate: [String: Set<String>] = [:]

    init() {}

    func schema(forRef key: String) -> JSONObject? { schemasByRef[key] }

    private func variants(_ refs: [JSONValue], _ lexiconID: String) -> Set<String> {
        Set(refs.compactMap(\.stringValue).map { ref in
            SwiftTemplateFilters.convertRef(ref.hasPrefix("#") ? lexiconID + ref : ref)
        })
    }

    func addType(_ lexiconID: String, _ defName: String, _ value: JSONValue) throws {
        let refKey = defName == "main" ? lexiconID : "\(lexiconID)#\(defName)"
        guard let schema = value.objectValue else {
            throw LexiconModelError.invalidDocument(path: lexiconID, reason: "definition '\(defName)' is not an object")
        }
        if let existing = schemasByRef[refKey], !Python.equal(.object(existing), value) {
            throw LexiconModelError.invalidDocument(path: lexiconID, reason: "conflicting schema registration for '\(refKey)'")
        }
        schemasByRef[refKey] = schema
        let schemaType = schema.type
        guard schemaType == "object" || schemaType == "record" || schemaType == "array" else { return }

        let swiftBase = Naming.camelCase(lexiconID)
        if schemaType == "array" {
            if let items = schema.object("items"), items.type == "union" {
                unionVariants["\(swiftBase).\(Naming.camelCase(defName))"] = variants(items["refs"]?.arrayValue ?? [], lexiconID)
            }
            return
        }

        let swiftType = defName == "main" ? swiftBase : "\(swiftBase).\(Naming.camelCase(defName))"
        refToType[refKey] = swiftType

        let body = schemaType == "record" ? schema.object("record") : schema
        let properties = body?.object("properties") ?? JSONObject()
        let required = Set(body?.strings("required") ?? [])
        let nullable = Set(body?.strings("nullable") ?? [])
        var propTypes: [(name: String, type: String)] = []
        var optionalNonTristate: Set<String> = []
        for (name, propValue) in properties.entries {
            let wireOptional = !required.contains(name)
            let isNullable = nullable.contains(name)
            if (wireOptional || isNullable) && !(wireOptional && isNullable) { optionalNonTristate.insert(name) }
            let prop = propValue.objectValue ?? JSONObject()
            let propType = propertyType(prop, lexiconID)
            if prop.type == "union" {
                let unionName = "\(swiftType)\(Naming.camelCase(name))Union"
                unionVariants[unionName] = variants(prop["refs"]?.arrayValue ?? [], lexiconID)
                propTypes.append((name, unionName))
            } else if prop.type == "array", let items = prop.object("items"), items.type == "union" {
                let unionName = "\(swiftType)\(Naming.camelCase(name))Union"
                unionVariants[unionName] = variants(items["refs"]?.arrayValue ?? [], lexiconID)
                propTypes.append((name, "[\(unionName)]"))
            } else if let propType, !propType.isEmpty {
                propTypes.append((name, propType))
            }
        }
        typeProperties[swiftType] = propTypes
        propSchemas[swiftType] = properties.entries.map { ($0.key, $0.value) }
        propOptionalNonTristate[swiftType] = optionalNonTristate
    }

    func addOutputType(_ lexiconID: String, _ outputSchema: JSONObject) {
        let swiftBase = Naming.camelCase(lexiconID)
        guard let properties = outputSchema.object("properties") else { return }
        for (name, value) in properties.entries {
            guard let prop = value.objectValue, prop.type == "union" else { continue }
            unionVariants["\(swiftBase).Output\(Naming.camelCase(name))Union"] = variants(prop["refs"]?.arrayValue ?? [], lexiconID)
        }
    }

    private func propertyType(_ schema: JSONObject, _ lexiconID: String) -> String? {
        switch schema.type {
        case "ref":
            guard let ref = schema.string("ref"), !ref.isEmpty else { return nil }
            if ref.hasPrefix("#") {
                return "\(Naming.camelCase(lexiconID)).\(Naming.camelCase(String(ref.dropFirst())))"
            }
            return SwiftTemplateFilters.convertRef(ref)
        case "array":
            guard let item = propertyType(schema.object("items") ?? JSONObject(), lexiconID), !item.isEmpty else { return nil }
            return "[\(item)]"
        default:
            return nil
        }
    }

    private func base(_ type: String) -> String { Python.strip(type, characters: Python.brackets) }

    func detectCycles() {
        var graph: [String: Set<String>] = [:]
        for typeName in Python.sorted(typeProperties.keys) {
            var deps: Set<String> = []
            for (_, propType) in typeProperties[typeName]! {
                let baseType = base(propType)
                if typeProperties[baseType] != nil || unionVariants[baseType] != nil { deps.insert(baseType) }
            }
            graph[typeName] = deps
        }
        for unionName in Python.sorted(unionVariants.keys) {
            var deps: Set<String> = []
            for variant in unionVariants[unionName]! where typeProperties[variant] != nil || unionVariants[variant] != nil {
                deps.insert(variant)
            }
            graph[unionName] = deps
        }

        enum Color { case white, gray, black }
        var colors: [String: Color] = graph.mapValues { _ in .white }
        var cycles: [[Member]] = []

        func dfs(_ node: String, _ path: [Member]) {
            if colors[node] == .gray {
                if let start = path.firstIndex(where: { $0.type == node }) {
                    cycles.append(Array(path[start...]))
                    return
                }
            }
            if colors[node] == .black { return }
            colors[node] = .gray
            for neighbor in Python.sorted(graph[node] ?? []) {
                if let property = propertyToType(node, neighbor), !property.isEmpty {
                    dfs(neighbor, path + [Member(type: node, property: property)])
                }
            }
            colors[node] = .black
        }
        for node in Python.sorted(graph.keys) where colors[node] == .white {
            dfs(node, [])
        }

        for cycle in cycles where !cycle.isEmpty {
            let enums = cycle.map(\.type).filter { unionVariants[$0] != nil }
            if !enums.isEmpty {
                indirectEnums.formUnion(enums)
                continue
            }
            var best: Member?
            var bestScore = -1
            for member in cycle {
                var score = 0
                let propType = typeProperties[member.type]?.first(where: { $0.name == member.property })?.type ?? ""
                if propType.hasPrefix("[") { score += 10 }
                score += cycle.firstIndex(of: member)!
                if score > bestScore {
                    bestScore = score
                    best = member
                }
            }
            if let best { circularProperties.insert(best) }
        }

        // The Python loop shares one `changed` flag across every union of a pass, and stops
        // looking at a union's variants once the flag is set; kept as is.
        var changed = true
        while changed {
            changed = false
            for unionName in Python.sorted(unionVariants.keys) where !indirectEnums.contains(unionName) {
                for variant in Python.sorted(unionVariants[unionName]!) {
                    if indirectEnums.contains(variant) {
                        indirectEnums.insert(unionName)
                        changed = true
                        break
                    }
                    if let properties = typeProperties[variant] {
                        for (_, propType) in properties where indirectEnums.contains(base(propType)) {
                            indirectEnums.insert(unionName)
                            changed = true
                            break
                        }
                        if changed { break }
                    }
                }
            }
        }

        computeSizeOptimizations()
    }

    private func computeSizeOptimizations(unionInlineThreshold: Int = 128, optionalStructThreshold: Int = 160) {
        let leafSizes: [String: Int] = [
            "string": 16, "integer": 16, "boolean": 2, "bytes": 16, "cid-link": 16, "blob": 64, "unknown": 24, "array": 8,
        ]
        let formatSizes: [String: Int] = [
            "at-uri": 40, "did": 24, "handle": 32, "uri": 24, "datetime": 24, "cid": 16, "nsid": 16, "tid": 16,
            "record-key": 16, "language": 16, "at-identifier": 32,
        ]
        sizeBoxedProperties.removeAll()
        sizeIndirectEnums.removeAll()
        var memo: [String: Int] = [:]
        var visiting: Set<String> = []

        func estimate(_ typeName: String) -> Int {
            if let known = memo[typeName] { return known }
            if visiting.contains(typeName) { return 8 }
            visiting.insert(typeName)
            let result: Int
            if let variants = unionVariants[typeName] {
                if indirectEnums.contains(typeName) || sizeIndirectEnums.contains(typeName) {
                    result = 8
                } else {
                    var maxVariant = 24
                    for variant in Python.sorted(variants) { maxVariant = max(maxVariant, estimate(variant)) }
                    if maxVariant > unionInlineThreshold {
                        sizeIndirectEnums.insert(typeName)
                        result = 8
                    } else {
                        result = maxVariant + 8
                    }
                }
            } else if let propTypes = typeProperties[typeName] {
                var total = 24
                let schemas = propSchemas[typeName] ?? []
                let optionalNonTristate = propOptionalNonTristate[typeName] ?? []
                var schemaByName: [String: JSONValue] = [:]
                for (name, schema) in schemas { schemaByName[name] = schema }
                for propName in Python.sorted(schemaByName.keys) {
                    let member = Member(type: typeName, property: propName)
                    if circularProperties.contains(member) || sizeBoxedProperties.contains(member) {
                        total += 8
                        continue
                    }
                    let propType = propTypes.first(where: { $0.name == propName })?.type
                    if let propType, propType.hasPrefix("[") {
                        total += 8
                    } else if let propType, typeProperties[propType] != nil || unionVariants[propType] != nil {
                        let child = estimate(propType)
                        if optionalNonTristate.contains(propName), typeProperties[propType] != nil, child >= optionalStructThreshold {
                            sizeBoxedProperties.insert(member)
                            total += 8
                        } else {
                            total += child
                        }
                    } else {
                        let schema = schemaByName[propName]?.objectValue
                        let schemaType: String? = schema.map { $0.has("type") ? $0["type"]?.stringValue : "string" } ?? "string"
                        let format = schema?.string("format")
                        if schemaType == "string", let format, let size = formatSizes[format] {
                            total += size
                        } else {
                            total += schemaType.flatMap { leafSizes[$0] } ?? 16
                        }
                    }
                }
                result = total
            } else {
                result = 16
            }
            visiting.remove(typeName)
            memo[typeName] = result
            return result
        }

        for name in Python.sorted(Set(typeProperties.keys).union(unionVariants.keys)) { _ = estimate(name) }
    }

    private func propertyToType(_ source: String, _ target: String) -> String? {
        for (name, type) in typeProperties[source] ?? [] where base(type) == target { return name }
        if unionVariants[source]?.contains(target) == true { return "variant" }
        return nil
    }

    func shouldBoxProperty(_ swiftType: String, _ property: String) -> Bool {
        let member = Member(type: swiftType, property: property)
        return circularProperties.contains(member) || sizeBoxedProperties.contains(member)
    }

    func shouldBeIndirect(_ unionName: String) -> Bool {
        indirectEnums.contains(unionName) || sizeIndirectEnums.contains(unionName)
    }
}
