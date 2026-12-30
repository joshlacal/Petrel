import PetrelGenModel
import PetrelGenTemplate

/// Generates one lexicon's Swift file. Port of `SwiftCodeGenerator`, `TypeConverter` and
/// `EnumGenerator` (`generator/swift_code_generator.py`, `type_converter.py`,
/// `enum_generator.py`): it builds the same template contexts, in the same order, and renders
/// them with the same templates, so its output is the Python generator's byte for byte.
final class LexiconFileGenerator {
    struct Options {
        var emitServerContracts = false
        var emitXRPCErrorParsing = false
        var propertyTypeOverrides: [String: String] = [:]
        var inlinableNewCodable = false
        var concreteNewCodableDecode = true
    }

    typealias Recorder = (_ template: String, _ context: TemplateDict, _ output: String) -> Void

    static let petrelPrimitiveTypes: Set<String> = [
        "ATProtocolDate", "URI", "ATProtocolURI", "SpaceRef", "ATIdentifier",
        "CIDString", "CID", "DID", "Handle", "NSID", "TID", "RecordKey",
        "LanguageCodeContainer", "ATProtoLink", "Bytes", "Blob",
        "ATProtocolUnknown", "ATProtoData",
    ]
    static let queryEncodableSwiftTypes: Set<String> = [
        "String", "Int", "Bool",
        "CID", "CIDString", "ATProtocolDate", "URI", "ATProtocolURI", "SpaceRef", "ATIdentifier",
        "DID", "Handle", "NSID", "TID", "RecordKey", "LanguageCodeContainer",
    ]
    static let reservedContainerMembers: Set<String> = [
        "typeIdentifier", "typeNSID", "recordKeyType", "permissionSet", "spaceDeclaration",
        "endpointDescriptor", "knownMessageTypes",
    ]
    static let extraFieldsNames = ["extraFields", "undeclaredFields", "_extraFields"]
    static let primaryTypes: Set<String> = ["record", "query", "procedure", "subscription", "permission-set"]
    static let namedMainTypes: Set<String> = [
        "object", "record", "query", "procedure", "subscription", "permission-set", "token", "space",
    ]
    static let fixedContainerTypeNames: Set<String> = ["Parameters", "Input", "Output", "Message", "Error"]
    static let objectConformance = ": ATProtocolCodable, ATProtocolValue, _LexiconObjectCodable"

    let templates: SwiftTemplates
    let cycles: CycleDetector
    let hotDagCborDefs: Set<String>
    let cborReachableDefs: Set<String>?
    let hotJsonSpecDefs: Set<String>
    let options: Options
    var recorder: Recorder?

    let lexicon: JSONObject
    let defs: JSONObject
    let lexiconID: String
    let lexiconVersion: JSONValue
    let description: String
    let mainDef: JSONObject
    let structName: String
    let nestedDefNames: Set<String>
    let hotSpecDecode: Bool

    private var currentHotDagCbor = false
    private var currentCborEnabled = true
    private var currentHotJsonSpec = false
    private var inlineObjects: [String: String] = [:]
    private var inlineObjectNames: [String: String] = [:]
    private var parameterProperties: [TemplateDict] = []
    private var enums = ""
    private var generatedUnions: Set<String> = []
    private var generatedTokens: Set<String> = []
    private var closedEnumsByIdentity: [String: (name: String, vocabulary: [String])] = [:]
    private var closedEnumIdentityByName: [String: String] = [:]
    private var inputProperties: [TemplateDict] = []
    private var newCodableConformances: [TemplateValue] = []
    private var newCodableSeen: Set<String> = []
    private var usedPropertyTypeOverrides: Set<String> = []
    private var directSubscriptionPayloads: Set<String> = []
    private var serverInputDefinitions: Set<String> = []

    init(
        lexicon: JSONObject,
        templates: SwiftTemplates,
        cycles: CycleDetector,
        hotDagCborDefs: Set<String>,
        cborReachableDefs: Set<String>? = nil,
        hotJsonSpecDefs: Set<String>? = nil,
        options: Options
    ) {
        self.lexicon = lexicon
        self.templates = templates
        self.cycles = cycles
        self.hotDagCborDefs = hotDagCborDefs
        self.cborReachableDefs = cborReachableDefs
        self.options = options
        defs = lexicon.object("defs") ?? JSONObject()
        lexiconID = lexicon.string("id") ?? ""
        lexiconVersion = lexicon["lexicon"] ?? .number("1")
        let top = lexicon.string("description") ?? ""
        let nested = defs.object("main")?.string("description") ?? ""
        description = SwiftTemplateFilters.pythonStrip("\(top) \(nested)")
        mainDef = defs.object("main") ?? JSONObject()
        structName = Naming.camelCase(lexiconID)
        nestedDefNames = Set(defs.entries.compactMap { name, value in
            guard name != "main", value.objectValue != nil else { return nil }
            return Naming.camelCase(name)
        })
        let identifier = lexiconID
        if let hotJsonSpecDefs {
            self.hotJsonSpecDefs = hotJsonSpecDefs
        } else {
            var computed = computeHotJsonSpecDefs([lexicon])
            if computed.isEmpty && standaloneHotSpecPrefixes.contains(where: { identifier.hasPrefix($0) }) {
                computed = Set(defs.entries.map { $0.key == "main" ? identifier : "\(identifier)#\($0.key)" })
            }
            self.hotJsonSpecDefs = computed
        }
        hotSpecDecode = self.hotJsonSpecDefs.contains(identifier)
        currentHotJsonSpec = hotSpecDecode

        if mainDef.type == "subscription" {
            let schema = mainDef.object("message")?.object("schema") ?? JSONObject()
            let localObjects = Set(defs.entries.compactMap { entry in
                entry.value.objectValue?.type == "object" ? lexiconID + "#" + entry.key : nil
            })
            let variantIDs = Set(schema.strings("refs").map { normalizeRef($0, lexiconID) })
            if schema.type == "union", variantIDs.isSubset(of: localObjects) {
                directSubscriptionPayloads = variantIDs
            }
        }
        if options.emitServerContracts { serverInputDefinitions = findServerInputDefinitions() }
    }

    // MARK: - Rendering

    private func render(_ template: String, _ pairs: KeyValuePairs<String, TemplateValue>) throws -> String {
        try render(template, TemplateDict(pairs))
    }

    private func render(_ template: String, _ context: TemplateDict) throws -> String {
        let output = try templates.render(template, context: context)
        recorder?(template, context, output)
        return output
    }

    private func failure(_ reason: String) -> LexiconModelError {
        .invalidDocument(path: lexiconID, reason: reason)
    }

    private func isHotDagCbor(_ defName: String = "main") -> Bool {
        hotDagCborDefs.contains(defName == "main" ? lexiconID : "\(lexiconID)#\(defName)")
    }

    private func isHotJsonSpec(_ defName: String = "main") -> Bool {
        hotJsonSpecDefs.contains(defName == "main" ? lexiconID : "\(lexiconID)#\(defName)")
    }

    private func isCborEnabled(_ defName: String = "main") -> Bool {
        guard let cborReachableDefs else { return true }
        return cborReachableDefs.contains(defName == "main" ? lexiconID : "\(lexiconID)#\(defName)")
    }

    private func registerNewCodable(_ typeName: String, _ proto: String, cbor: String? = nil, cborEnabled: Bool = true) {
        guard newCodableSeen.insert(typeName).inserted else { return }
        let resolvedCbor: TemplateValue
        if !cborEnabled {
            resolvedCbor = .none
        } else {
            let cborProtocol = cbor ?? (proto == "_LexiconObjectNewCodable" ? "_LexiconObjectCBORCodable" : "PetrelCBORCodable")
            resolvedCbor = .string(cborProtocol)
        }
        newCodableConformances.append(.tuple([.string(typeName), .string(proto), resolvedCbor]))
    }

    private var codableFlags: (inlinable: TemplateValue, concrete: TemplateValue) {
        (.bool(options.inlinableNewCodable), .bool(options.concreteNewCodableDecode))
    }

    // MARK: - Server input definitions

    private func findServerInputDefinitions() -> Set<String> {
        guard let input = mainDef["input"]?.objectValue, let schema = input["schema"]?.objectValue else { return [] }
        var reachable: Set<String> = []
        var visiting: Set<String> = []

        func localDefinitionName(_ value: JSONValue?) -> String? {
            guard let ref = value?.stringValue else { return nil }
            let name: String
            if ref.hasPrefix("#") {
                name = String(ref.dropFirst())
            } else {
                let (nsid, separator, fragment) = ref.splitFirst(on: "#")
                if nsid != lexiconID { return nil }
                name = separator ? fragment : "main"
            }
            return defs.has(name) ? name : nil
        }

        func visit(_ value: JSONValue?) {
            guard let node = value?.objectValue else { return }
            if node.type == "ref", let name = localDefinitionName(node["ref"]), !visiting.contains(name) {
                reachable.insert(name)
                visiting.insert(name)
                visit(defs[name])
                visiting.remove(name)
            }
            if let refs = node["refs"]?.arrayValue {
                for ref in refs {
                    var wrapper = JSONObject()
                    wrapper.set("type", .string("ref"))
                    wrapper.set("ref", ref)
                    visit(.object(wrapper))
                }
            }
            if let properties = node.object("properties") {
                for entry in properties.entries { visit(entry.value) }
            }
            visit(node["items"])
            visit(node["record"])
        }

        visit(.object(schema))
        return reachable
    }

    // MARK: - Types (TypeConverter)

    private func qualifyPrimitive(_ swiftType: String) -> String {
        if Self.petrelPrimitiveTypes.contains(swiftType), nestedDefNames.contains(swiftType) {
            return "Petrel.\(swiftType)"
        }
        return swiftType
    }

    func convertRef(_ ref: String) -> String {
        let (nsid, _, rawFragment) = ref.splitFirst(on: "#")
        let fragment = rawFragment.isEmpty ? "main" : rawFragment
        let isLocal = nsid.isEmpty || nsid == lexiconID
        let target: JSONObject?
        let container: String
        if isLocal {
            target = defs[fragment]?.objectValue
            container = ""
        } else {
            target = cycles.schema(forRef: fragment == "main" ? nsid : "\(nsid)#\(fragment)")
            container = Naming.camelCase(nsid) + "."
        }
        if let target {
            let targetType = target.type
            if targetType == "string", target.has("enum") { return "\(container)Defs\(Naming.camelCase(fragment))" }
            if targetType == "blob" { return qualifyPrimitive("Blob") }
            if targetType == "bytes" { return qualifyPrimitive("Bytes") }
            if targetType == "cid-link" { return qualifyPrimitive("ATProtoLink") }
            if fragment == "main", !(targetType.map(Self.namedMainTypes.contains) ?? false) {
                return "\(Naming.camelCase(nsid.isEmpty ? lexiconID : nsid)).Main"
            }
        }
        if isLocal, fragment == "main" { return Naming.camelCase(lexiconID) }
        return SwiftTemplateFilters.convertRef(ref)
    }

    func determineSwiftType(_ name: String, _ prop: JSONObject, _ structName: String, contextIdentity: TemplateValue? = nil) throws -> String {
        switch prop.type {
        case "string":
            if prop.has("enum") {
                let swiftType = Naming.camelCase(structName) + Naming.camelCase(name)
                let identity = TemplateValue.tuple([
                    .string("inline"), .string(lexiconID),
                    contextIdentity ?? .tuple([.string("rendered"), .string(structName)]),
                    .string(name),
                ])
                _ = try generateClosedStringEnum(swiftType, prop["enum"], identity)
                return swiftType
            }
            switch prop.string("format") {
            case "datetime": return qualifyPrimitive("ATProtocolDate")
            case "uri": return qualifyPrimitive("URI")
            case "at-uri": return qualifyPrimitive("ATProtocolURI")
            case "space-ref": return qualifyPrimitive("SpaceRef")
            case "at-identifier": return qualifyPrimitive("ATIdentifier")
            case "cid": return qualifyPrimitive("CIDString")
            case "did": return qualifyPrimitive("DID")
            case "handle": return qualifyPrimitive("Handle")
            case "nsid": return qualifyPrimitive("NSID")
            case "tid": return qualifyPrimitive("TID")
            case "record-key": return qualifyPrimitive("RecordKey")
            case "language": return qualifyPrimitive("LanguageCodeContainer")
            default: return "String"
            }
        case "ref":
            return convertRef(prop.string("ref") ?? "")
        case "integer": return "Int"
        case "boolean": return "Bool"
        case "cid-link": return qualifyPrimitive("ATProtoLink")
        case "bytes": return qualifyPrimitive("Bytes")
        case "blob": return qualifyPrimitive("Blob")
        case "object":
            if let properties = prop.object("properties"), properties.count > 0 {
                return try generateInlineObject(structName, name, prop, contextIdentity: contextIdentity)
            }
            return "[String: \(qualifyPrimitive("ATProtoData"))]"
        case "unknown": return qualifyPrimitive("ATProtocolUnknown")
        case "union":
            try generateEnumForUnion(structName, name, prop["refs"]?.arrayValue ?? [], closed: prop["closed"]?.truthyJSON ?? false)
            return Naming.camelCase(structName) + Naming.camelCase(name) + "Union"
        case "array":
            let items = prop.object("items") ?? JSONObject()
            let itemType: String
            if items.type == "union" {
                try generateEnumForUnion(structName, name, items["refs"]?.arrayValue ?? [], closed: items["closed"]?.truthyJSON ?? false)
                itemType = Naming.camelCase(structName) + Naming.camelCase(name) + "Union"
            } else {
                itemType = try determineSwiftType(name, items, structName, contextIdentity: contextIdentity)
            }
            return "[\(itemType)]"
        default:
            throw failure("property '\(name)' has type \(prop["type"].map { TemplateValue.pythonReprOf($0) } ?? "None"), which is not a Lexicon field type")
        }
    }

    // MARK: - Enums (EnumGenerator)

    private func unionVariants(_ name: String, _ refs: [JSONValue], closed: Bool) throws -> [String] {
        if closed, refs.isEmpty { throw failure("closed union '\(name)' has no refs") }
        return refs.map { normalizeRef($0.stringValue ?? "", lexiconID) }
    }

    private func generateEnumForUnion(_ contextStruct: String, _ union: String, _ refs: [JSONValue], closed: Bool) throws {
        let name = Naming.camelCase(contextStruct) + Naming.camelCase(union) + "Union"
        guard generatedUnions.insert(name).inserted else { return }
        let variants = try unionVariants(name, refs, closed: closed)
        let swiftBase = Naming.camelCase(lexiconID)
        let qualified: String
        if contextStruct == swiftBase {
            qualified = name
        } else if !contextStruct.hasPrefix(swiftBase) {
            qualified = "\(swiftBase).\(name)"
        } else {
            qualified = name
        }
        let flags = codableFlags
        let cborEnabled = currentCborEnabled
        let hotSpec = currentHotJsonSpec
        enums += try render("unionEnum.jinja", [
            "name": .string(name),
            "variants": .list(variants.map(TemplateValue.string)),
            "lexicon_id": .string(lexiconID),
            "is_recursive": .bool(cycles.shouldBeIndirect(qualified)),
            "closed": .bool(closed),
            "inlinable_new_codable": flags.inlinable,
            "concrete_new_codable_decode": flags.concrete,
            "hot_spec_decode": .bool(hotSpec),
            "hot_dag_cbor": .bool(currentHotDagCbor),
            "cbor_enabled": .bool(cborEnabled),
        ]) + "\n\n"
        registerNewCodable("\(structName).\(name)", "PetrelJSONCodable", cborEnabled: cborEnabled)
    }

    private func generateEnumForUnionDef(
        _ defName: String,
        _ refs: [JSONValue],
        closed: Bool,
        cborEnabled: Bool? = nil,
        hotSpecDecode: Bool? = nil
    ) throws {
        let name = Naming.camelCase(defName)
        guard generatedUnions.insert(name).inserted else { return }
        let variants = try unionVariants(name, refs, closed: closed)
        let flags = codableFlags
        let resolvedCbor = cborEnabled ?? isCborEnabled(defName)
        let resolvedHotSpec = hotSpecDecode ?? isHotJsonSpec(defName)
        enums += try render("unionEnum.jinja", [
            "name": .string(name),
            "variants": .list(variants.map(TemplateValue.string)),
            "lexicon_id": .string(lexiconID),
            "is_recursive": .bool(cycles.shouldBeIndirect("\(Naming.camelCase(lexiconID)).\(name)")),
            "closed": .bool(closed),
            "inlinable_new_codable": flags.inlinable,
            "concrete_new_codable_decode": flags.concrete,
            "hot_spec_decode": .bool(resolvedHotSpec),
            "hot_dag_cbor": .bool(isHotDagCbor(defName)),
            "cbor_enabled": .bool(resolvedCbor),
        ]) + "\n\n"
        registerNewCodable("\(structName).\(name)", "PetrelJSONCodable", cborEnabled: resolvedCbor)
    }

    private func generateEnumForUnionArray(
        _ name: String,
        _ refs: [JSONValue],
        closed: Bool,
        cborEnabled: Bool? = nil,
        hotSpecDecode: Bool? = nil
    ) throws {
        let unionName = Naming.camelCase(name)
        guard generatedUnions.insert(unionName).inserted else { return }
        let variants = try unionVariants(unionName, refs, closed: closed)
        let refsInfo: [TemplateValue] = zip(refs, variants).map { ref, typeID in
            let swiftRef = convertRef(ref.stringValue ?? "")
            return .dict(TemplateDict([
                "ref": .string(typeID),
                "swift_ref": .string(swiftRef),
                "camel_case_label": .string(lowercaseFirstLetter(swiftRef)),
            ]))
        }
        let flags = codableFlags
        let resolvedCbor = cborEnabled ?? isCborEnabled(name)
        let resolvedHotSpec = hotSpecDecode ?? isHotJsonSpec(name)
        enums += try render("unionArray.jinja", [
            "array_name": .string(name),
            "union_name": .string(unionName),
            "refs": .list(refsInfo),
            "lexicon_id": .string(lexiconID),
            "closed": .bool(closed),
            "inlinable_new_codable": flags.inlinable,
            "concrete_new_codable_decode": flags.concrete,
            "hot_spec_decode": .bool(resolvedHotSpec),
            "hot_dag_cbor": .bool(isHotDagCbor(name)),
            "cbor_enabled": .bool(resolvedCbor),
        ]) + "\n\n"
        let swiftUnionName = SwiftTemplateFilters.convertRef(unionName)
        registerNewCodable("\(structName).\(swiftUnionName)", "PetrelJSONCodable", cborEnabled: resolvedCbor)
        registerNewCodable("\(structName).\(swiftUnionName)ForUnionArray", "PetrelJSONCodable", cborEnabled: resolvedCbor)
    }

    private func generateEnumFromKnownValues(
        _ enumName: String,
        _ knownValues: JSONValue?,
        cborEnabled: Bool? = nil,
        hotSpecDecode: Bool? = nil
    ) throws {
        guard !generatedTokens.contains(enumName) else { return }
        let values = try (knownValues?.arrayValue ?? []).map { TemplateValue.tuple([try TemplateValue(json: $0), .string("")]) }
        let flags = codableFlags
        let resolvedCbor = cborEnabled ?? currentCborEnabled
        let resolvedHotSpec = hotSpecDecode ?? currentHotJsonSpec
        enums += try render("knownValuesEnum.jinja", [
            "enum_name": .string(enumName),
            "values": .list(values),
            "inlinable_new_codable": flags.inlinable,
            "concrete_new_codable_decode": flags.concrete,
            "hot_spec_decode": .bool(resolvedHotSpec),
            "cbor_enabled": .bool(resolvedCbor),
        ]) + "\n\n"
        generatedTokens.insert(enumName)
        registerNewCodable("\(structName).\(enumName)", "PetrelJSONCodable", cborEnabled: resolvedCbor)
    }

    static func caseIdentifier(_ value: String) -> String {
        var encoded = "value_"
        for scalar in value.unicodeScalars {
            if scalar.isASCII, scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) {
                encoded.unicodeScalars.append(scalar)
            } else {
                encoded += "_u\(String(scalar.value, radix: 16))_"
            }
        }
        return encoded
    }

    static func swiftStringLiteral(_ value: String) -> String {
        "\"" + SwiftSource.escapeStringLiteral(value) + "\""
    }

    private func generateClosedStringEnum(
        _ enumName: String,
        _ rawValues: JSONValue?,
        _ identity: TemplateValue,
        cborEnabled: Bool? = nil,
        hotSpecDecode: Bool? = nil
    ) throws -> String {
        guard let list = rawValues?.arrayValue, list.allSatisfy({ $0.stringValue != nil }) else {
            throw failure("closed enum '\(enumName)' values must be a list of strings")
        }
        let values = list.compactMap(\.stringValue)
        if Set(values).count != values.count { throw failure("closed enum '\(enumName)' contains duplicate wire values") }
        let key = identity.pythonRepr
        if let existing = closedEnumsByIdentity[key] {
            if existing.name != enumName || existing.vocabulary != values {
                throw failure("closed enum identity \(key) was reused with a different schema")
            }
            return existing.name
        }
        if let owner = closedEnumIdentityByName[enumName], owner != key {
            throw failure("closed enum type name collision for '\(enumName)': \(owner) vs \(key)")
        }
        let cases: [TemplateValue] = values.map { value in
            .dict(TemplateDict([
                "identifier": .string(Self.caseIdentifier(value)),
                "wire_literal": .string(Self.swiftStringLiteral(value)),
                "raw_value": .string(value),
            ]))
        }
        let flags = codableFlags
        let resolvedCbor = cborEnabled ?? currentCborEnabled
        let resolvedHotSpec = hotSpecDecode ?? currentHotJsonSpec
        enums += try render("closedStringEnum.jinja", [
            "enum_name": .string(enumName),
            "cases": .list(cases),
            "inlinable_new_codable": flags.inlinable,
            "concrete_new_codable_decode": flags.concrete,
            "hot_spec_decode": .bool(resolvedHotSpec),
            "cbor_enabled": .bool(resolvedCbor),
        ]) + "\n\n"
        closedEnumsByIdentity[key] = (enumName, values)
        closedEnumIdentityByName[enumName] = key
        registerNewCodable("\(structName).\(enumName)", "PetrelJSONCodable", cborEnabled: resolvedCbor)
        return enumName
    }

    // MARK: - Properties

    private func generateProperties(
        _ properties: JSONObject,
        required: [String],
        structName current: String,
        contextIdentity: TemplateValue? = nil,
        nullable: [String] = [],
        serverInput: Bool = false,
        triStateNullable: Bool = true,
        hot: Bool? = nil,
        cborEnabled: Bool? = nil,
        hotJsonSpec: Bool? = nil
    ) throws -> [TemplateDict] {
        let previousHot = currentHotDagCbor
        let previousCbor = currentCborEnabled
        let previousHotJson = currentHotJsonSpec
        if let hot { currentHotDagCbor = hot }
        if let cborEnabled { currentCborEnabled = cborEnabled }
        if let hotJsonSpec { currentHotJsonSpec = hotJsonSpec }
        defer {
            currentHotDagCbor = previousHot
            currentCborEnabled = previousCbor
            currentHotJsonSpec = previousHotJson
        }

        var result: [TemplateDict] = []
        var usedIdentifiers: Set<String> = []
        for (name, value) in properties.entries {
            let prop = value.objectValue ?? JSONObject()
            var swiftType = try determineSwiftType(name, prop, current, contextIdentity: contextIdentity)
            let overrideKey = "\(current).\(name)"
            if let override = options.propertyTypeOverrides[overrideKey] {
                swiftType = override
                usedPropertyTypeOverrides.insert(overrideKey)
            }
            let description = try prop["description"].map(TemplateValue.init(json:)) ?? .string("")
            let wireOptional = !required.contains(name)
            let isNullable = nullable.contains(name)
            let triState = triStateNullable && wireOptional && isNullable
            let wrappedType = swiftType
            if triState { swiftType = "ATProtoNullable<\(swiftType)>" }

            var identBare = Naming.memberName(name)
            while usedIdentifiers.contains(identBare) { identBare += "_" }
            usedIdentifiers.insert(identBare)
            let ident = SwiftTemplateFilters.sanitizeKeyword(identBare)

            let strictDecode = try prop["x-security-strict-decode"].map(TemplateValue.init(json:)) ?? .bool(false)
            if strictDecode.truthy, prop.type != "ref" {
                throw failure("x-security-strict-decode is supported only on ref properties: '\(name)'")
            }
            var allowedKeysLiteral = TemplateValue.none
            var typeIdentifierLiteral = TemplateValue.none
            if strictDecode.truthy {
                let (keys, qualified) = try resolveStrictRefContract(prop.string("ref") ?? "")
                allowedKeysLiteral = .string(keys.map { $0.jsonEscaped() }.joined(separator: ", "))
                typeIdentifierLiteral = .string(qualified.jsonEscaped())
            }

            let base = Naming.camelCase(lexiconID)
            let fullType = current != base ? "\(base).\(current)" : base
            let boxed = cycles.shouldBoxProperty(fullType, name)

            result.append(TemplateDict([
                "name": .string(name),
                "ident": .string(ident),
                "ident_bare": .string(identBare),
                "argument_label": .string(identBare == "inout" ? ident : identBare),
                "key": .string(ident),
                "key_needs_raw_value": .bool(identBare != name),
                "var": .string(identBare),
                "tri_state": .bool(triState),
                "wrapped_type": .string(wrappedType),
                "type": .string(swiftType),
                "optional": .bool(wireOptional || isNullable),
                "wire_optional": .bool(wireOptional),
                "required_nullable": .bool(!wireOptional && isNullable),
                "nullable": .bool(isNullable),
                "server_input": .bool(serverInput),
                "description": description,
                "boxed": .bool(boxed),
                "strict_decode": strictDecode,
                "strict_optional_decode": strictDecode,
                "strict_allowed_keys_literal": allowedKeysLiteral,
                "strict_type_identifier_literal": typeIdentifierLiteral,
            ]))
        }
        return result
    }

    private static func simpleProperty(_ name: String, _ swiftType: String) -> TemplateDict {
        TemplateDict([
            "name": .string(name), "ident": .string(name), "ident_bare": .string(name), "argument_label": .string(name),
            "key": .string(name), "key_needs_raw_value": .bool(false), "var": .string(name), "tri_state": .bool(false),
            "wrapped_type": .string(swiftType), "type": .string(swiftType), "optional": .bool(false),
            "wire_optional": .bool(false), "required_nullable": .bool(false), "nullable": .bool(false),
            "server_input": .bool(false), "description": .string(""), "boxed": .bool(false),
            "strict_decode": .bool(false), "strict_optional_decode": .bool(false),
            "strict_allowed_keys_literal": .none, "strict_type_identifier_literal": .none,
        ])
    }

    private func objectContext(
        _ properties: [TemplateDict],
        encodesType: Bool,
        valueSemantics: Bool,
        lenient: Bool,
        extraFields: Bool,
        serverInput: Bool = false,
        hotSpecDecode: Bool,
        hot: Bool,
        cborEnabled: Bool = true,
        subscriptionPayload: Bool = false,
        typeIdentifier: String? = nil
    ) -> TemplateValue {
        let taken = Set(properties.map { $0.text("ident_bare") })
        let extraName = Self.extraFieldsNames.first { !taken.contains($0) }!
        let typeTagKey = ["typeIdentifier", "_wireTypeTag", "__wireTypeTag"].first { !taken.contains($0) }!
        let usesStrictFlag = properties.contains { prop in
            prop.flag("wire_optional") && !prop.flag("strict_decode")
                && (lenient || (!prop.flag("nullable") && !serverInput))
        }
        let keepsMalformed = lenient && extraFields && properties.contains { $0.flag("wire_optional") && !$0.flag("strict_decode") }
        var typeLiteral = TemplateValue.none
        if encodesType, let typeIdentifier, !typeIdentifier.isEmpty,
           let literal = SwiftTemplateFilters.cborPreframedKeyAndValueLiteral("$type", typeIdentifier) {
            typeLiteral = .string(literal)
        }
        return .dict(TemplateDict([
            "uses_strict_flag": .bool(usesStrictFlag),
            "keeps_malformed": .bool(keepsMalformed),
            "encodes_type": .bool(encodesType),
            "value_semantics": .bool(valueSemantics),
            "lenient": .bool(lenient),
            "extra_fields": .bool(extraFields),
            "extra_name": .string(extraName),
            "server_input": .bool(serverInput),
            "inlinable_new_codable": .bool(options.inlinableNewCodable),
            "concrete_new_codable_decode": .bool(options.concreteNewCodableDecode),
            "hot_spec_decode": .bool(hotSpecDecode),
            "hot_dag_cbor": .bool(hot),
            "cbor_enabled": .bool(cborEnabled),
            "cbor_type_kv_literal": typeLiteral,
            "type_tag_key": .string(typeTagKey),
            "subscription_payload": .bool(subscriptionPayload),
            "cbor_capacity": .int(properties.count + (encodesType ? 1 : 0)),
        ]))
    }

    private static func list(_ properties: [TemplateDict]) -> TemplateValue {
        .list(properties.map(TemplateValue.dict))
    }

    private func generateInlineObject(_ current: String, _ name: String, _ schema: JSONObject, contextIdentity: TemplateValue?) throws -> String {
        let identity = TemplateValue.tuple([contextIdentity ?? .none, .string(current), .string(name)])
        let identityKey = identity.pythonRepr
        if let existing = inlineObjectNames[identityKey] { return existing }
        let base = Naming.camelCase(current) + Naming.camelCase(name)
        let typeName = unclaimedInlineTypeName(base)
        if let owner = inlineObjects[typeName] {
            throw failure("inline object type name '\(typeName)' is produced by two different properties (\(owner) and \(identityKey))")
        }
        inlineObjects[typeName] = identityKey
        inlineObjectNames[identityKey] = typeName
        let properties = try generateProperties(
            schema.object("properties") ?? JSONObject(),
            required: schema.strings("required"),
            structName: typeName,
            contextIdentity: .tuple([.string("inline-object"), identity]),
            nullable: schema.strings("nullable")
        )
        enums += try render("inlineObject.jinja", [
            "name": .string(typeName),
            "description": try schema["description"].map(TemplateValue.init(json:)) ?? .string(""),
            "properties": Self.list(properties),
            "ctx": objectContext(
                properties,
                encodesType: false,
                valueSemantics: true,
                lenient: true,
                extraFields: true,
                hotSpecDecode: currentHotJsonSpec,
                hot: currentHotDagCbor,
                cborEnabled: currentCborEnabled
            ),
        ]) + "\n\n"
        registerNewCodable("\(structName).\(typeName)", "_LexiconObjectNewCodable", cborEnabled: currentCborEnabled)
        return typeName
    }

    private func unclaimedInlineTypeName(_ base: String) -> String {
        var taken = Self.fixedContainerTypeNames
        for (name, value) in defs.entries {
            if name != "main" { taken.insert(Naming.camelCase(name)) }
            if let schema = value.objectValue, schema.type == "string", schema.has("enum") {
                taken.insert("Defs\(Naming.camelCase(name))")
            }
        }
        taken.formUnion(closedEnumIdentityByName.keys)
        if !taken.contains(base) { return base }
        var candidate = "\(base)Object"
        var suffix = 2
        while taken.contains(candidate) || inlineObjects[candidate] != nil {
            candidate = "\(base)Object\(suffix)"
            suffix += 1
        }
        return candidate
    }

    private func resolveStrictRefContract(_ ref: String) throws -> ([String], String) {
        let (nsid, separator, fragment) = ref.splitFirst(on: "#")
        let schema: JSONObject?
        let qualified: String
        if nsid.isEmpty || nsid == lexiconID {
            let targetName = separator ? fragment : "main"
            schema = defs[targetName]?.objectValue
            qualified = targetName == "main" ? lexiconID : "\(lexiconID)#\(targetName)"
        } else {
            qualified = !separator || fragment == "main" ? nsid : ref
            schema = cycles.schema(forRef: qualified)
        }
        guard let schema else { throw failure("strict reference '\(ref)' cannot be resolved to a canonical schema") }
        let objectSchema: JSONObject?
        switch schema.type {
        case "record": objectSchema = schema.object("record")
        case "object": objectSchema = schema
        default: throw failure("strict reference '\(qualified)' must target an object or record schema")
        }
        guard let properties = objectSchema?.object("properties") else {
            throw failure("strict reference '\(qualified)' has no canonical object properties")
        }
        return (properties.entries.map(\.key).sortedUTF8(), qualified)
    }

    // MARK: - XRPC structs

    private func generateQueryParameters(_ value: JSONValue?) throws -> String {
        guard let parameters = value?.objectValue, parameters.count > 0 else { return "" }
        let schemas = parameters.object("properties") ?? JSONObject()
        let properties = try generateProperties(
            schemas,
            required: parameters.strings("required"),
            structName: "Parameters",
            nullable: parameters.strings("nullable"),
            triStateNullable: false,
            hot: false,
            cborEnabled: false,
            hotJsonSpec: false
        )
        for prop in properties {
            let schema = schemas.object(prop.text("name")) ?? JSONObject()
            try checkQueryParameterEncodable(prop, schema)
            prop["default_literal"] = try parameterDefaultLiteral(prop, schema).map(TemplateValue.string) ?? TemplateValue.none
        }
        parameterProperties = properties
        let taken = Set(properties.map { $0.text("ident_bare") })
        return try render("parameters.jinja", [
            "properties": Self.list(properties),
            "query_items_var": .string(taken.contains("queryItems") ? "_queryItems" : "queryItems"),
            "required_count": .int(properties.filter { !$0.flag("optional") }.count),
        ])
    }

    private func parameterDefaultLiteral(_ prop: TemplateDict, _ schema: JSONObject) throws -> String? {
        guard let value = schema["default"] else { return nil }
        let place = "query parameter '\(prop.text("name"))'"
        switch schema.type {
        case "integer":
            guard case let .number(text) = value, let integer = Int(text) else {
                throw failure("\(place) has a default that is not an integer")
            }
            return String(integer)
        case "boolean":
            guard case let .bool(flag) = value else { throw failure("\(place) has a default that is not a boolean") }
            return flag ? "true" : "false"
        case "string":
            guard case let .string(text) = value else { throw failure("\(place) has a default that is not a string") }
            if schema.has("enum") {
                guard schema.strings("enum").contains(text) else { throw failure("\(place) has default '\(text)', which is not in its enum") }
                return "." + Self.caseIdentifier(text)
            }
            if prop.text("type") == "String" { return Self.swiftStringLiteral(text) }
            return nil
        default:
            throw failure("\(place) has a default, which the Lexicon allows only on boolean, integer and string")
        }
    }

    private func checkQueryParameterEncodable(_ prop: TemplateDict, _ schema: JSONObject) throws {
        let leaf = schema.type == "array" ? (schema.object("items") ?? JSONObject()) : schema
        if leaf.type == "string", leaf.has("enum") { return }
        let leafType = prop.text("type").trimming(scalars: ["[", "]", "?"])
        guard Self.queryEncodableSwiftTypes.contains(leafType) else {
            throw failure("query parameter '\(prop.text("name"))' is a \(prop.text("type")), which Parametrizable.asQueryItems() cannot encode")
        }
    }

    private func generateInputStruct(_ value: JSONValue?) throws -> String {
        guard let input = value?.objectValue, input.count > 0 else { return "" }
        let encoding = input.string("encoding") ?? ""
        let isBinary = encoding != "" && encoding != "application/json"
        let properties: [TemplateDict]
        if isBinary {
            properties = [Self.simpleProperty("data", "Data")]
        } else if let schema = input.object("schema") {
            if schema.type == "ref" {
                return "\n    public typealias Input = \(convertRef(schema.string("ref") ?? ""))\n"
            } else if schema.type == "union" {
                try generateEnumForUnionDef(
                    "InputUnion",
                    schema["refs"]?.arrayValue ?? [],
                    closed: schema["closed"]?.truthyJSON ?? false,
                    cborEnabled: false,
                    hotSpecDecode: false
                )
                return "\n    public typealias Input = InputUnion\n"
            }
            properties = try generateProperties(
                schema.object("properties") ?? JSONObject(),
                required: schema.strings("required"),
                structName: "Input",
                nullable: schema.strings("nullable"),
                serverInput: options.emitServerContracts,
                hot: false,
                cborEnabled: false,
                hotJsonSpec: false
            )
            inputProperties = properties
        } else {
            return ""
        }
        registerNewCodable("\(structName).Input", "_LexiconObjectNewCodable", cborEnabled: false)
        return try render("input.jinja", [
            "properties": Self.list(properties),
            "ctx": objectContext(properties, encodesType: false, valueSemantics: false, lenient: false, extraFields: false,
                                 serverInput: options.emitServerContracts && !isBinary, hotSpecDecode: false, hot: false, cborEnabled: false),
        ])
    }

    private func generateOutputStruct(_ value: JSONValue?) throws -> String {
        guard let output = value?.objectValue, output.count > 0 else { return "" }
        let encoding = output.string("encoding") ?? ""
        let schema = output.object("schema") ?? JSONObject()
        var outputProperties = JSONObject()
        for (name, property) in schema.object("properties")?.entries ?? [] where property.objectValue != nil {
            outputProperties.set(name, property)
        }

        let hotOutputJson = (mainDef.type == "query") && isHotJsonSpec("main")
        var isTypeAlias = false
        var typeAliasTarget = TemplateValue.none
        var isBinary = false
        var properties: [TemplateDict] = []
        if schema.type == "ref" {
            isTypeAlias = true
            typeAliasTarget = .string(convertRef(schema.string("ref") ?? ""))
        } else if schema.type == "union" {
            try generateEnumForUnionDef(
                "OutputUnion",
                schema["refs"]?.arrayValue ?? [],
                closed: schema["closed"]?.truthyJSON ?? false,
                cborEnabled: false,
                hotSpecDecode: hotOutputJson
            )
            isTypeAlias = true
            typeAliasTarget = .string("OutputUnion")
        } else if encoding == "*/*" {
            isBinary = true
        } else if outputProperties.count == 0, schema.type != "object" {
            isBinary = !encoding.isEmpty && encoding != "application/json"
        } else {
            properties = try generateProperties(
                outputProperties,
                required: schema.strings("required"),
                structName: "Output",
                nullable: schema.strings("nullable"),
                hot: false,
                cborEnabled: false,
                hotJsonSpec: hotOutputJson
            )
        }
        if !isTypeAlias {
            registerNewCodable("\(structName).Output", isBinary ? "PetrelJSONCodable" : "_LexiconObjectNewCodable", cborEnabled: false)
        }
        return try render("output.jinja", [
            "conformance": .string(encoding == "application/json" ? ": ATProtocolCodable" : ""),
            "is_type_alias": .bool(isTypeAlias),
            "properties": Self.list(properties),
            "type_alias_target": typeAliasTarget,
            "is_binary": .bool(isBinary),
            "inlinable_new_codable": .bool(options.inlinableNewCodable),
            "concrete_new_codable_decode": .bool(options.concreteNewCodableDecode),
            "ctx": objectContext(properties, encodesType: false, valueSemantics: false, lenient: true, extraFields: false,
                                 hotSpecDecode: hotOutputJson, hot: false, cborEnabled: false),
        ])
    }

    private func validateOutputLocalRefs() throws {
        guard let schema = mainDef.object("output")?.object("schema") else { return }
        func validate(_ value: JSONValue?, _ path: String) throws {
            guard let node = value?.objectValue else { return }
            if node.type == "ref", let ref = node.string("ref"), ref.hasPrefix("#"), !defs.has(String(ref.dropFirst())) {
                throw failure("output \(path) references missing local definition '\(ref)'")
            }
            for (name, property) in node.object("properties")?.entries ?? [] {
                try validate(property, "property '\(name)'")
            }
            try validate(node["items"], "\(path) array item")
        }
        try validate(.object(schema), "schema")
    }

    private func generateErrorsEnum(_ value: JSONValue?) throws -> String {
        guard let errors = value, errors.truthyJSON else { return "" }
        return try render("errorsEnum.jinja", ["errors": try TemplateValue(json: errors)])
    }

    private func generateMessageUnion(_ value: JSONValue?) throws -> String {
        guard let message = value?.objectValue, message.count > 0 else { return "" }
        let schema = message.object("schema") ?? JSONObject()
        if schema.type == "ref" {
            return "\n    public typealias Message = \(convertRef(schema.string("ref") ?? ""))\n"
        }
        guard schema.type == "union" else { return "" }
        let variants: [TemplateValue] = schema.strings("refs").map { ref in
            let typeName = convertRef(ref)
            let last = typeName.split(separator: ".", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            return .dict(TemplateDict([
                "case_name": .string(pythonLowerFirst(last)),
                "type": .string(typeName),
                "type_id": .string(normalizeRef(ref, lexiconID)),
            ]))
        }
        let direct = !directSubscriptionPayloads.isEmpty
        registerNewCodable("\(structName).Message", "PetrelJSONCodable",
                           cbor: direct ? "PetrelCBORCodable, _PetrelCBOREventStreamMessage" : "PetrelCBORCodable")
        return try render("messageUnion.jinja", [
            "variants": .list(variants),
            "direct_subscription": .bool(direct),
            "inlinable_new_codable": .bool(options.inlinableNewCodable),
            "concrete_new_codable_decode": .bool(options.concreteNewCodableDecode),
        ])
    }

    // MARK: - Named definitions

    private func generateLexDefinitions() throws -> String {
        let lexDefinitions = TemplateDict()
        for (name, value) in defs.entries {
            let schema = value.objectValue ?? JSONObject()
            let current = Naming.camelCase(name)
            let defType = schema.type ?? ""

            if defType == "array", let items = schema.object("items"), items.has("refs") {
                try generateEnumForUnionArray(
                    name,
                    items["refs"]?.arrayValue ?? [],
                    closed: items["closed"]?.truthyJSON ?? false,
                    cborEnabled: isCborEnabled(name),
                    hotSpecDecode: isHotJsonSpec(name)
                )
                continue
            }
            if name == "main", Self.primaryTypes.contains(defType) || defType == "object" || defType == "space" { continue }
            switch defType {
            case "object":
                let hot = isHotDagCbor(name)
                let cbor = isCborEnabled(name)
                let hotJson = isHotJsonSpec(name)
                let properties = try generateProperties(
                    schema.object("properties") ?? JSONObject(),
                    required: schema.strings("required"),
                    structName: current,
                    contextIdentity: .tuple([.string("definition"), .string(name)]),
                    nullable: schema.strings("nullable"),
                    hot: hot,
                    cborEnabled: cbor,
                    hotJsonSpec: hotJson
                )
                let serverInput = serverInputDefinitions.contains(name)
                lexDefinitions[current] = .dict(TemplateDict([
                    "wire_fragment": .string(name),
                    "description": try schema["description"].map(TemplateValue.init(json:)) ?? .string(""),
                    "properties": Self.list(properties),
                    "conformance": .string(Self.objectConformance),
                    "ctx": objectContext(
                        properties, encodesType: false, valueSemantics: true, lenient: !serverInput, extraFields: true,
                        serverInput: serverInput, hotSpecDecode: hotJson, hot: hot, cborEnabled: cbor,
                        subscriptionPayload: directSubscriptionPayloads.contains("\(lexiconID)#\(name)")
                    ),
                ]))
                registerNewCodable("\(structName).\(current)", "_LexiconObjectNewCodable", cborEnabled: cbor)
            case "token":
                generateTokenConstant(name, schema)
            case "string" where schema.has("enum"):
                _ = try generateClosedStringEnum(
                    "Defs\(current)",
                    schema["enum"],
                    .tuple([.string("definition"), .string(lexiconID), .string(name)]),
                    cborEnabled: isCborEnabled(name),
                    hotSpecDecode: isHotJsonSpec(name)
                )
            case "string" where schema.has("knownValues"):
                if !generatedTokens.contains(current) {
                    try generateEnumFromKnownValues(
                        current,
                        schema["knownValues"],
                        cborEnabled: isCborEnabled(name),
                        hotSpecDecode: isHotJsonSpec(name)
                    )
                }
            case "union":
                try generateEnumForUnionDef(
                    name,
                    schema["refs"]?.arrayValue ?? [],
                    closed: schema["closed"]?.truthyJSON ?? false,
                    cborEnabled: isCborEnabled(name),
                    hotSpecDecode: isHotJsonSpec(name)
                )
            case "string", "bytes", "integer", "boolean", "blob", "cid-link", "unknown", "array":
                let prevCbor = currentCborEnabled
                let prevHotJson = currentHotJsonSpec
                currentCborEnabled = isCborEnabled(name)
                currentHotJsonSpec = isHotJsonSpec(name)
                defer {
                    currentCborEnabled = prevCbor
                    currentHotJsonSpec = prevHotJson
                }
                let swiftType = try determineSwiftType(name, schema, current)
                enums += "public typealias \(current) = \(swiftType)\n\n"
            default:
                break
            }
        }
        return try render("lexiconDefinitions.jinja", [
            "lex_definitions": .dict(lexDefinitions),
            "lexicon_id": .string(lexiconID),
        ])
    }

    private func generateTokenConstant(_ name: String, _ schema: JSONObject) {
        var member = Naming.memberName(name)
        if Self.reservedContainerMembers.contains(member) || name == "main" { member += "Token" }
        member = SwiftTemplateFilters.sanitizeKeyword(member)
        let value = normalizeRef("#\(name)", lexiconID)
        let doc = SwiftTemplateFilters.escapeComment(schema.string("description") ?? "")
        enums += doc.isEmpty ? "/// The `\(value)` token.\n" : "/// \(doc)\n"
        enums += "public static let \(member) = \"\(SwiftSource.escapeStringLiteral(value))\"\n\n"
    }

    private func generateRecordStruct() throws -> String {
        guard let record = mainDef["record"] else { return "" }
        let schema = record.objectValue ?? JSONObject()
        let hot = isHotDagCbor("main")
        let cbor = isCborEnabled("main")
        let hotJson = isHotJsonSpec("main")
        let properties = try generateProperties(
            schema.object("properties") ?? JSONObject(),
            required: schema.strings("required"),
            structName: structName,
            nullable: schema.strings("nullable"),
            hot: hot,
            cborEnabled: cbor,
            hotJsonSpec: hotJson
        )
        return try render("record.jinja", [
            "struct_name": .string(structName),
            "properties": Self.list(properties),
            "record_key_literal": .string((mainDef["key"] ?? .string("any")).jsonEncoded()),
            "ctx": objectContext(properties, encodesType: true, valueSemantics: true, lenient: true, extraFields: true,
                                 hotSpecDecode: hotJson, hot: hot, cborEnabled: cbor, typeIdentifier: lexiconID),
        ])
    }

    private func generatePermissionSet() -> String {
        func literal(_ value: JSONValue?) -> String {
            guard let value, value != .null else { return "nil" }
            return value.jsonEncoded(asciiOnly: false)
        }
        func lexiconValueLiteral(_ value: JSONValue) -> String {
            switch value {
            case let .string(text):
                return ".string(\(text.jsonEscaped(asciiOnly: false)))"
            case let .bool(flag):
                return ".bool(\(flag ? "true" : "false"))"
            case let .number(text):
                return ".number(\(text))"
            case let .array(items):
                return ".list([" + items.map(lexiconValueLiteral).joined(separator: ", ") + "])"
            case .null, .object:
                return ".unsupported"
            }
        }
        func localized(_ prefix: String) -> String {
            var map: [String: String] = [:]
            if let langObject = mainDef.object(prefix + ":lang") {
                for entry in langObject.entries {
                    if let text = entry.value.stringValue {
                        map[entry.key] = text
                    }
                }
            }
            for entry in mainDef.entries where entry.key.hasPrefix(prefix + ":") && entry.key != prefix + ":lang" {
                if let text = entry.value.stringValue {
                    let lang = String(entry.key.dropFirst(prefix.count + 1))
                    if map[lang] == nil {
                        map[lang] = text
                    }
                }
            }
            if map.isEmpty { return "[:]" }
            let sorted = map.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
            return "[" + sorted.map { key, value in
                "\(literal(.string(key))): \(literal(.string(value)))"
            }.joined(separator: ", ") + "]"
        }
        var permissions: [String] = []
        for permission in mainDef["permissions"]?.arrayValue ?? [] {
            guard let object = permission.objectValue, let resource = object.string("resource") else { continue }
            var fields: [(String, String)] = []
            for (key, value) in object.entries where !["type", "resource"].contains(key) {
                fields.append((key, lexiconValueLiteral(value)))
            }
            let fieldsLiteral = fields.isEmpty ? "[:]" : "[" + fields.map { key, valueLiteral in
                "\(literal(.string(key))): \(valueLiteral)"
            }.joined(separator: ", ") + "]"
            permissions.append("            LexiconPermission(resource: \(literal(.string(resource))), fields: \(fieldsLiteral)),")
        }
        let permissionsLiteral = permissions.isEmpty ? "[]" : "[\n" + permissions.joined(separator: "\n") + "\n        ]"
        return [
            "",
            "    /// The permission set this lexicon declares. Request it as an OAuth scope with",
            "    /// `permissionSet.includeScope(audience:)`.",
            "    public static let permissionSet = LexiconPermissionSet(",
            "        nsid: \(literal(.string(lexiconID))),",
            "        permissions: \(permissionsLiteral),",
            "        title: \(literal(mainDef["title"])),",
            "        detail: \(literal(mainDef["detail"])),",
            "        titleLang: \(localized("title")),",
            "        detailLang: \(localized("detail"))",
            "    )",
            "",
        ].joined(separator: "\n")
    }

    private func generateSpaceDeclaration() -> String {
        let keyType = (mainDef["key"] ?? .string("tid")).jsonEncoded()
        let title = mainDef.string("title").map { $0.jsonEscaped(asciiOnly: false) } ?? "nil"
        let titleLang = (mainDef.object("title:lang")?.entries ?? [])
            .sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
            .compactMap { entry in
                entry.value.stringValue.map { "\(entry.key.jsonEscaped(asciiOnly: false)): \($0.jsonEscaped(asciiOnly: false))" }
            }
            .joined(separator: ", ")
        let collections = (mainDef["collections"]?.arrayValue ?? []).map { $0.jsonEncoded() }.joined(separator: ", ")
        return [
            "",
            "    public struct SpaceDeclarationDescriptor: Sendable, Equatable {",
            "        public let nsid: String",
            "        public let keyType: String",
            "        public let title: String?",
            "        public let titleLang: [String: String]",
            "        public let collections: [String]",
            "    }",
            "",
            "    public static let spaceDeclaration = SpaceDeclarationDescriptor(",
            "        nsid: \"\(lexiconID)\", keyType: \(keyType),",
            "        title: \(title), titleLang: \(titleLang.isEmpty ? "[:]" : "[\(titleLang)]"),",
            "        collections: [\(collections)]",
            "    )",
            "",
        ].joined(separator: "\n")
    }

    private func generateServerContracts(_ kind: String) -> String {
        let parametersType = mainDef.has("parameters") ? "Parameters" : "Void"
        let inputType = kind == "procedure" && mainDef.has("input") ? "Input" : "Void"
        let outputType = kind == "subscription" ? "Message" : (mainDef.has("output") ? "Output" : "Void")
        let inputEncoding = mainDef.object("input")?["encoding"].map { $0.jsonEncoded() } ?? "nil"
        let outputEncoding = mainDef.object("output")?["encoding"].map { $0.jsonEncoded() } ?? "nil"
        let errors = (mainDef["errors"]?.arrayValue ?? []).map { ($0.objectValue?["name"] ?? .string("")).jsonEncoded() }
        return [
            "",
            "    public struct XRPCMethodDescriptor: Sendable, Equatable {",
            "        public let nsid: String",
            "        public let kind: String",
            "        public let inputEncoding: String?",
            "        public let outputEncoding: String?",
            "        public let declaredErrors: [String]",
            "    }",
            "",
            "    public static let endpointDescriptor = XRPCMethodDescriptor(",
            "        nsid: \"\(lexiconID)\", kind: \"\(kind)\",",
            "        inputEncoding: \(inputEncoding), outputEncoding: \(outputEncoding),",
            "        declaredErrors: [\(errors.joined(separator: ", "))]",
            "    )",
            "",
            "    public protocol ServerHandler: Sendable {",
            "        associatedtype Context: Sendable",
            "        func handle(",
            "            parameters: \(parametersType), input: \(inputType), context: Context",
            "        ) async throws -> \(outputType)",
            "    }",
            "",
        ].joined(separator: "\n")
    }

    // MARK: - Client methods

    private var namespaceTypePath: String {
        Naming.namespaceSegments(lexiconID).map(Naming.namespaceTypeName).joined(separator: ".")
    }

    private var lastSegment: String {
        String(lexiconID.split(separator: ".", omittingEmptySubsequences: false).last ?? "")
    }

    private func optionalString(_ value: String?) -> TemplateValue { value.map(TemplateValue.string) ?? .none }

    private func generateQueryFunction() throws -> String {
        let outputEncoding = mainDef.object("output")?["encoding"].map { (try? TemplateValue(json: $0)) ?? .none }
            ?? .string("application/json")
        return try render("query.jinja", [
            "pagination": .string(paginationConformances(outputEncoding)),
            "template_namespace_name": .string(namespaceTypePath),
            "query_name": .string(Naming.camelCase(lastSegment)),
            "input_parameters": .string(""),
            "input_struct_name": optionalString(mainDef.has("parameters") ? structName + ".Parameters" : nil),
            "input_values": .string(""),
            "output_type": optionalString(mainDef.has("output") ? structName + ".Output" : nil),
            "endpoint": .string(lexiconID),
            "description": .string(description),
            "output_encoding": outputEncoding,
            "has_errors": .bool(mainDef["errors"]?.truthyJSON ?? false),
            "struct_name": .string(structName),
            "emit_xrpc_error_parsing": .bool(options.emitXRPCErrorParsing),
        ])
    }

    private func paginationConformances(_ outputEncoding: TemplateValue) -> String {
        guard case .string("application/json") = outputEncoding else { return "" }
        guard let cursor = parameterProperties.first(where: { $0.text("name") == "cursor" }),
              cursor.text("type") == "String", cursor.flag("wire_optional") else { return "" }
        let schema = mainDef.object("output")?.object("schema") ?? JSONObject()
        guard schema.type == "object" else { return "" }
        guard let cursorSchema = schema.object("properties")?["cursor"]?.objectValue,
              cursorSchema.type == "string", !cursorSchema.has("format"), !cursorSchema.has("enum"),
              !cursorSchema.has("knownValues"), !schema.strings("required").contains("cursor"),
              !schema.strings("nullable").contains("cursor") else { return "" }
        let arguments = parameterProperties.map { prop in
            "\(prop.text("ident")): \(prop.text("name") == "cursor" ? "cursor" : prop.text("ident"))"
        }.joined(separator: ", ")
        return "extension \(structName).Parameters: XRPCCursorPaginatedParameters {\n"
            + "    public func withCursor(_ cursor: String?) -> Self {\n"
            + "        Self(\(arguments))\n"
            + "    }\n"
            + "}\n\n"
            + "extension \(structName).Output: XRPCCursorPaginatedOutput {}\n"
    }

    private func encodingValue(_ key: String, default fallback: String) -> TemplateValue {
        guard mainDef.has(key) else { return .none }
        let object = mainDef.object(key) ?? JSONObject()
        return object["encoding"].map { (try? TemplateValue(json: $0)) ?? .none } ?? .string(fallback)
    }

    private func generateProcedureFunction() throws -> String {
        let hasInput = mainDef.has("input")
        let firstEncoding = mainDef.object("input")?.string("encoding") ?? ""
        let isBlobUpload = hasInput && firstEncoding == "*/*"
        let isBinaryData = hasInput && firstEncoding != "" && firstEncoding != "application/json" && firstEncoding != "*/*"

        var inputParameters = ""
        var inputValues = ""
        var inputStructName: String?
        if let input = mainDef.object("input"), input.has("schema") {
            let parameters = input.object("schema")?.object("properties") ?? JSONObject()
            var generatedTypes: [String: String] = [:]
            for prop in inputProperties { generatedTypes[prop.text("name")] = prop.text("type") }
            inputParameters = try parameters.entries.map { entry in
                guard let type = generatedTypes[entry.key] else { throw failure("input property '\(entry.key)' has no generated type") }
                return "\(entry.key): \(type)"
            }.joined(separator: ", ")
            inputValues = parameters.entries.map { "\($0.key): \($0.key)" }.joined(separator: ", ")
            inputStructName = structName + ".Input"
        }
        let hasParameters = mainDef.has("parameters")
        return try render("procedure.jinja", [
            "template_namespace_name": .string(namespaceTypePath),
            "procedure_name": .string(Naming.camelCase(lastSegment)),
            "input_parameters": .string(inputParameters),
            "input_struct_name": optionalString(inputStructName),
            "input_values": .string(inputValues),
            "output_type": optionalString(mainDef.has("output") ? structName + ".Output" : nil),
            "endpoint": .string(lexiconID),
            "description": .string(description),
            "is_blob_upload": .bool(isBlobUpload),
            "is_binary_data": .bool(isBinaryData),
            "input_encoding": encodingValue("input", default: "application/json"),
            "output_encoding": encodingValue("output", default: "application/json"),
            "has_parameters": .bool(hasParameters),
            "parameters_struct_name": optionalString(hasParameters ? structName + ".Parameters" : nil),
            "has_errors": .bool(mainDef["errors"]?.truthyJSON ?? false),
            "struct_name": .string(structName),
            "emit_xrpc_error_parsing": .bool(options.emitXRPCErrorParsing),
        ])
    }

    private func generateSubscriptionFunction() throws -> String {
        let hasParameters = mainDef.has("parameters")
        let messageType = structName + (mainDef.has("output") ? ".Output" : ".Message")
        var parameters: [String] = []
        var values: [String] = []
        if hasParameters {
            for prop in parameterProperties {
                var swiftType = prop.text("type")
                let leaf = swiftType.trimming(scalars: String.bracketScalars)
                if closedEnumIdentityByName[leaf] != nil {
                    swiftType = swiftType.replacingOccurrences(of: leaf, with: "\(structName).\(leaf)")
                }
                let defaultLiteral = prop["default_literal"].flatMap { value -> String? in
                    if case let .string(text) = value, !text.isEmpty { return text }
                    return nil
                }
                let ident = prop.text("ident")
                if prop.flag("optional") {
                    parameters.append("\(ident): \(swiftType)? = \(defaultLiteral ?? "nil")")
                } else if let defaultLiteral {
                    parameters.append("\(ident): \(swiftType) = \(defaultLiteral)")
                } else {
                    parameters.append("\(ident): \(swiftType)")
                }
                values.append("\(ident): \(ident)")
            }
        }
        return try render("subscription.jinja", [
            "template_namespace_name": .string(namespaceTypePath),
            "subscription_name": .string(pythonLowerFirst(Naming.camelCase(lastSegment))),
            "has_parameters": .bool(hasParameters),
            "input_parameters": .string(parameters.joined(separator: ", ")),
            "input_struct_name": optionalString(hasParameters ? structName + ".Parameters" : nil),
            "input_values": .string(values.joined(separator: ", ")),
            "message_type": .string(messageType),
            "endpoint": .string(lexiconID),
            "description": .string(description),
        ])
    }

    // MARK: - File

    func convert() throws -> String {
        try validateOutputLocalRefs()

        var queryParameters = "", inputStruct = "", outputStruct = "", errorsEnum = ""
        var recordStruct = "", mainProperties = "", procedure = "", query = "", subscription = ""
        var messageUnion = "", spaceDeclaration = "", permissionSet = "", serverContracts = "", conformance = ""

        let mainType = defs.has("main") ? mainDef.type : nil
        switch mainType {
        case "object":
            let hot = isHotDagCbor("main")
            let cbor = isCborEnabled("main")
            let hotJson = isHotJsonSpec("main")
            let properties = try generateProperties(
                mainDef.object("properties") ?? JSONObject(),
                required: mainDef.strings("required"),
                structName: structName,
                nullable: mainDef.strings("nullable"),
                hot: hot,
                cborEnabled: cbor,
                hotJsonSpec: hotJson
            )
            mainProperties = try render("properties.jinja", [
                "properties": Self.list(properties),
                "ctx": objectContext(properties, encodesType: false, valueSemantics: true, lenient: false, extraFields: true,
                                     hotSpecDecode: hotJson, hot: hot, cborEnabled: cbor),
            ])
            conformance = Self.objectConformance
            registerNewCodable(structName, "_LexiconObjectNewCodable", cborEnabled: cbor)
        case "record":
            recordStruct = try generateRecordStruct()
            conformance = Self.objectConformance
            registerNewCodable(structName, "_LexiconObjectNewCodable", cborEnabled: isCborEnabled("main"))
        case "space":
            spaceDeclaration = generateSpaceDeclaration()
        case "permission-set":
            permissionSet = generatePermissionSet()
        case "query":
            queryParameters = try generateQueryParameters(mainDef["parameters"])
            outputStruct = try generateOutputStruct(mainDef["output"])
            errorsEnum = try generateErrorsEnum(mainDef["errors"])
            query = try generateQueryFunction()
        case "procedure":
            queryParameters = try generateQueryParameters(mainDef["parameters"])
            inputStruct = try generateInputStruct(mainDef["input"])
            outputStruct = try generateOutputStruct(mainDef["output"])
            errorsEnum = try generateErrorsEnum(mainDef["errors"])
            procedure = try generateProcedureFunction()
        case "subscription":
            queryParameters = try generateQueryParameters(mainDef["parameters"])
            messageUnion = try generateMessageUnion(mainDef["message"])
            errorsEnum = try generateErrorsEnum(mainDef["errors"])
            subscription = try generateSubscriptionFunction()
        default:
            break
        }
        if options.emitServerContracts, let mainType, ["query", "procedure", "subscription"].contains(mainType) {
            serverContracts = generateServerContracts(mainType)
        }

        let lexDefinitions = try generateLexDefinitions()

        let unused = Set(options.propertyTypeOverrides.keys).subtracting(usedPropertyTypeOverrides)
        if !unused.isEmpty {
            throw failure("property_type_overrides entries match no generated property: \(unused.sortedUTF8())")
        }

        let nsid = Self.splitValidNSID(lexiconID)
        let swiftCode = try render("mainTemplate.jinja", [
            "enums": .string(enums),
            "lexicon_version": try TemplateValue(json: lexiconVersion),
            "lexicon_id": .string(lexiconID),
            "lexicon_nsid_authority": optionalString(nsid?.authority),
            "lexicon_nsid_name": optionalString(nsid?.name),
            "description": .string(description),
            "struct_name": .string(structName),
            "query_parameters": .string(queryParameters),
            "input_struct": .string(inputStruct),
            "output_struct": .string(outputStruct),
            "errors_enum": .string(errorsEnum),
            "lex_definitions": .string(lexDefinitions),
            "record_struct": .string(recordStruct),
            "main_properties": .string(mainProperties),
            "procedure": .string(procedure),
            "query": .string(query),
            "subscription": .string(subscription),
            "message_union": .string(messageUnion),
            "space_declaration": .string(spaceDeclaration),
            "permission_set": .string(permissionSet),
            "server_contracts": .string(serverContracts),
            "conformance": .string(conformance),
            "new_codable_conformances": .list(newCodableConformances),
            "inlinable_new_codable": .bool(options.inlinableNewCodable),
        ])
        return Self.postProcess(swiftCode)
    }

    /// `_split_valid_nsid`: `(authority, name)` for a valid NSID.
    static func splitValidNSID(_ value: String) -> (authority: String, name: String)? {
        guard value.utf8.count <= 317, value.allSatisfy(\.isASCII) else { return nil }
        let segments = value.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 3 else { return nil }
        func isLetter(_ c: Character) -> Bool { c.isASCII && c.isLetter }
        func isAlnum(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }
        for (index, segment) in segments.dropLast().enumerated() {
            guard let first = segment.first, let last = segment.last, segment.count <= 63,
                  index == 0 ? isLetter(first) : isAlnum(first), isAlnum(last),
                  segment.allSatisfy({ isAlnum($0) || $0 == "-" }) else { return nil }
        }
        let name = segments.last!
        guard let first = name.first, isLetter(first), name.count <= 63, name.allSatisfy(isAlnum) else { return nil }
        return (segments.dropLast().joined(separator: "."), String(name))
    }

    /// `post_process_swift_code`: a `public struct` / `public enum` declaration glued to the
    /// token before it moves to a line of its own.
    static func postProcess(_ code: String) -> String {
        code.trimmingLeadingWhitespace().split(separator: "\n", omittingEmptySubsequences: false).map { line in
            let text = String(line)
            if text.trimmingLeadingWhitespace().hasPrefix("//") { return text }
            return splitGluedDeclarations(text)
        }.joined(separator: "\n")
    }

    private static func splitGluedDeclarations(_ line: String) -> String {
        let scalars = Array(line.unicodeScalars)
        let keywords: [[Unicode.Scalar]] = ["public struct ", "public enum ", "public indirect struct ", "public indirect enum "]
            .map { Array($0.unicodeScalars) }
        var out = String.UnicodeScalarView()
        var position = 0
        var copied = 0
        while position < scalars.count {
            if position > 0, !scalars[position - 1].isGeneratorWhitespace, scalars[position - 1] != "/" {
                var start = position
                while start < scalars.count, scalars[start] == " " || scalars[start] == "\t" { start += 1 }
                if let keyword = keywords.first(where: { start + $0.count <= scalars.count && Array(scalars[start..<start + $0.count]) == $0 }) {
                    out.append(contentsOf: scalars[copied..<position])
                    out.append("\n")
                    out.append(contentsOf: keyword)
                    position = start + keyword.count
                    copied = position
                    continue
                }
            }
            position += 1
        }
        out.append(contentsOf: scalars[copied...])
        return String(out)
    }
}

// MARK: - Helpers

private func lowercaseFirstLetter(_ text: String) -> String { pythonLowerFirst(text) }

/// `s[0].lower() + s[1:]`.
func pythonLowerFirst(_ text: String) -> String {
    guard let first = text.unicodeScalars.first else { return text }
    return String(first).lowercased() + String(text.unicodeScalars.dropFirst())
}

extension TemplateDict {
    func flag(_ key: String) -> Bool { self[key]?.truthy ?? false }
    func text(_ key: String) -> String {
        if case let .string(text)? = self[key] { return text }
        return ""
    }
}

extension TemplateValue {
    static func pythonReprOf(_ value: JSONValue) -> String {
        (try? TemplateValue(json: value))?.pythonRepr ?? "\(value)"
    }
}

extension JSONValue {
    /// Python truthiness of a value parsed from JSON.
    var truthyJSON: Bool {
        switch self {
        case .null: false
        case let .bool(flag): flag
        case let .number(text): Double(text) != 0
        case let .string(text): !text.isEmpty
        case let .array(items): !items.isEmpty
        case let .object(object): object.count > 0
        }
    }
}
