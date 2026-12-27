/// Grants record and/or administrative access to ATProto Spaces
/// (`space:<spaceType>?authority=...&skey=...&collection=...&action=...&manage=...`).
public struct SpacePermission: ScopePermission {
    /// The space type (`*` or NSID). Positional, required, with no default.
    public let spaceType: SpaceTypeParam
    /// The space authority (`*`, `self`, or DID). Defaults to `.selfAuthority`.
    public let authority: SpaceAuthorityParam
    /// The space key (`*` or record key). Defaults to `.any`.
    public let skey: SpaceKeyParam
    /// Record collections permitted for writes. Empty when omitted.
    public let collection: [CollectionParam]
    /// Record-level actions permitted. Defaults to ``SPACE_DEFAULT_ACTIONS``.
    public let action: [SpaceAction]
    /// Space-level administrative operations permitted. Empty when omitted.
    public let manage: [SpaceManageOp]

    private let parameters: ScopeParameterValues

    /// Whether `value` is a valid `spaceType` parameter (`"*"` or NSID).
    public static func isSpaceTypeParam(_ value: String) -> Bool {
        value.isByteEqual(to: "*") || AtprotoSyntax.isValidNSID(value)
    }

    /// Whether `value` is a valid `authority` parameter (`"*"`, `"self"`, or DID).
    public static func isSpaceAuthorityParam(_ value: String) -> Bool {
        value.isByteEqual(to: "*") || value.isByteEqual(to: "self") || AtprotoSyntax.isValidDID(value)
    }

    /// Whether `value` is a valid `skey` parameter (`"*"` or record key).
    public static func isSpaceKeyParam(_ value: String) -> Bool {
        value.isByteEqual(to: "*") || AtprotoSyntax.isValidRecordKey(value)
    }

    /// Whether `value` is a valid `collection` parameter (`"*"` or NSID).
    public static func isSpaceCollectionParam(_ value: String) -> Bool {
        value.isByteEqual(to: "*") || AtprotoSyntax.isValidNSID(value)
    }

    /// Creates a space permission from typed parameters.
    public init(
        spaceType: SpaceTypeParam,
        authority: SpaceAuthorityParam = .selfAuthority,
        skey: SpaceKeyParam = .any,
        collection: [CollectionParam] = [],
        action: [SpaceAction] = SPACE_DEFAULT_ACTIONS,
        manage: [SpaceManageOp] = []
    ) {
        self.spaceType = spaceType
        self.authority = authority
        self.skey = skey
        self.collection = collection
        self.action = action
        self.manage = manage
        var values = ScopeParameterValues()
        values.set("spaceType", [spaceType.stringValue])
        values.set("authority", [authority.stringValue], authority == .selfAuthority ? .defaulted : .stated)
        values.set("skey", [skey.stringValue], skey == .any ? .defaulted : .stated)
        if !collection.isEmpty {
            values.set("collection", collection.map(\.stringValue))
        }
        values.set(
            "action",
            action.map(\.rawValue),
            action.map(\.rawValue).hasSameBytesSet(as: SPACE_DEFAULT_ACTIONS.map(\.rawValue)) ? .defaulted : .stated
        )
        if !manage.isEmpty {
            values.set("manage", manage.map(\.rawValue))
        }
        parameters = values
    }

    @_documentation(visibility: internal)
    public init(
        _petrelMacroValidatedSpaceType spaceType: SpaceTypeParam,
        authority: SpaceAuthorityParam,
        skey: SpaceKeyParam,
        collection: [CollectionParam],
        action: [SpaceAction],
        manage: [SpaceManageOp],
        parameters: ScopeParameterValues
    ) {
        self.spaceType = spaceType
        self.authority = authority
        self.skey = skey
        self.collection = collection
        self.action = action
        self.manage = manage
        self.parameters = parameters
    }

    /// Builds the permission from parameters ``schema`` has validated.
    public init(parameters: ScopeParameterValues) throws(ScopeParseError) {
        spaceType = try Self.parseSpaceType(parameters)
        authority = try Self.parseAuthority(parameters)
        skey = try Self.parseKey(parameters)
        collection = try Self.parseCollections(parameters)
        action = try Self.parseActions(parameters)
        manage = try Self.parseManage(parameters)
        self.parameters = parameters
    }

    /// The parameter values this permission was built from.
    public var scopeParameters: ScopeParameterValues {
        parameters
    }

    /// Whether this permission names at least one `collection`.
    public var hasCollections: Bool {
        !collection.isEmpty
    }

    /// Whether `authority` is the unresolved `self` placeholder.
    public var isSelfAuthority: Bool {
        authority == .selfAuthority
    }

    /// The parameters of the `space` resource, in canonical serialization order.
    public static let schema = ScopeParameterSchema(
        prefix: "space",
        positionalKey: "spaceType",
        parameters: [
            .init(key: "spaceType", arity: .single, isRequired: true, validate: isSpaceTypeParam),
            .init(key: "authority", arity: .single, defaultValue: ["self"], validate: isSpaceAuthorityParam),
            .init(key: "skey", arity: .single, defaultValue: ["*"], validate: isSpaceKeyParam),
            .init(
                key: "collection",
                arity: .multiple,
                normalize: { $0.containsBytes(of: "*") && $0.count > 1 ? ["*"] : $0.byteDistinctSorted() },
                validate: isSpaceCollectionParam
            ),
            .init(
                key: "action",
                arity: .multiple,
                defaultValue: SPACE_DEFAULT_ACTIONS.map(\.rawValue),
                normalize: { given in SPACE_ACTIONS.map(\.rawValue).filter { given.containsBytes(of: $0) } },
                validate: { SpaceAction(bytewise: $0) != nil }
            ),
            .init(
                key: "manage",
                arity: .multiple,
                normalize: { given in SPACE_MANAGE_OPS.map(\.rawValue).filter { given.containsBytes(of: $0) } },
                validate: { SpaceManageOp(bytewise: $0) != nil }
            ),
        ]
    )

    /// Materializes a space type's declared collections into a bare `space:<type>` grant.
    /// Leaves grants that already name collections unchanged, and is a no-op for an empty list.
    public func withDefaultCollections(_ collections: [String]) throws(ScopeParseError) -> SpacePermission {
        for item in collections where !Self.isSpaceCollectionParam(item) {
            throw .invalidParameterValue(prefix: Self.schema.prefix, key: "collection", value: item)
        }
        guard !hasCollections, !collections.isEmpty else {
            return self
        }
        var updated = parameters
        updated.set("collection", collections, .defaulted)
        return try SpacePermission(parameters: updated)
    }

    /// Resolves `authority=self` to `userDID`. Leaves any non-`self` authority unchanged.
    public func withResolvedAuthority(_ userDID: String) throws(ScopeParseError) -> SpacePermission {
        guard AtprotoSyntax.isValidDID(userDID) else {
            throw .invalidParameterValue(prefix: Self.schema.prefix, key: "authority", value: userDID)
        }
        guard isSelfAuthority else {
            return self
        }
        var updated = parameters
        updated.set("authority", [userDID], .stated)
        return try SpacePermission(parameters: updated)
    }

    /// Mirrors `group-host`'s `separate_management`: when a scope names both `collection`
    /// and `manage`, splits it into two permissions — one for record access (`manage` cleared)
    /// and one for space management (`collection` cleared, `action` narrowed to `read`/`read_self`).
    public func splitManagement() -> [SpacePermission] {
        guard !collection.isEmpty, !manage.isEmpty else {
            return [self]
        }
        let records = SpacePermission(
            spaceType: spaceType,
            authority: authority,
            skey: skey,
            collection: collection,
            action: action,
            manage: []
        )
        let manageAction: [SpaceAction] = action.contains(.read) ? [.read] : [.readSelf]
        let management = SpacePermission(
            spaceType: spaceType,
            authority: authority,
            skey: skey,
            collection: [],
            action: manageAction,
            manage: manage
        )
        return [records, management]
    }
}

private extension SpacePermission {
    static func parseSpaceType(_ parameters: ScopeParameterValues) throws(ScopeParseError) -> SpaceTypeParam {
        guard let raw = parameters.single("spaceType"), isSpaceTypeParam(raw) else {
            throw .missingRequiredParameter(prefix: schema.prefix, key: "spaceType")
        }
        return raw.isByteEqual(to: "*") ? .any : .nsid(raw)
    }

    static func parseAuthority(_ parameters: ScopeParameterValues) throws(ScopeParseError) -> SpaceAuthorityParam {
        let raw = parameters.single("authority") ?? "self"
        if raw.isByteEqual(to: "*") { return .any }
        if raw.isByteEqual(to: "self") { return .selfAuthority }
        if AtprotoSyntax.isValidDID(raw) { return .did(raw) }
        throw .invalidParameterValue(prefix: schema.prefix, key: "authority", value: raw)
    }

    static func parseKey(_ parameters: ScopeParameterValues) throws(ScopeParseError) -> SpaceKeyParam {
        let raw = parameters.single("skey") ?? "*"
        if raw.isByteEqual(to: "*") { return .any }
        if AtprotoSyntax.isValidRecordKey(raw) { return .recordKey(raw) }
        throw .invalidParameterValue(prefix: schema.prefix, key: "skey", value: raw)
    }

    static func parseCollections(_ parameters: ScopeParameterValues) throws(ScopeParseError) -> [CollectionParam] {
        let raw = parameters.multiple("collection")
        var parsed: [CollectionParam] = []
        parsed.reserveCapacity(raw.count)
        for item in raw {
            guard isSpaceCollectionParam(item) else {
                throw .invalidParameterValue(prefix: schema.prefix, key: "collection", value: item)
            }
            parsed.append(item.isByteEqual(to: "*") ? .any : .nsid(item))
        }
        return parsed
    }

    static func parseActions(_ parameters: ScopeParameterValues) throws(ScopeParseError) -> [SpaceAction] {
        let raw = parameters.multiple("action")
        let parsed = raw.compactMap(SpaceAction.init(bytewise:))
        guard parsed.count == raw.count, !parsed.isEmpty else {
            throw .invalidParameterValue(prefix: schema.prefix, key: "action", value: raw.joined(separator: ","))
        }
        return parsed
    }

    static func parseManage(_ parameters: ScopeParameterValues) throws(ScopeParseError) -> [SpaceManageOp] {
        let raw = parameters.multiple("manage")
        let parsed = raw.compactMap(SpaceManageOp.init(bytewise:))
        guard parsed.count == raw.count else {
            throw .invalidParameterValue(prefix: schema.prefix, key: "manage", value: raw.joined(separator: ","))
        }
        return parsed
    }
}
