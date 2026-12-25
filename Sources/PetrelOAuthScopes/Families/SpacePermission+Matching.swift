public extension SpacePermission {
    /// A target space paired with the operation requested on it.
    struct Target: Sendable, Hashable {
        /// The target space.
        public let space: SpaceTarget
        /// The operation attempted.
        public let operation: SpaceOperation

        /// Creates a space permission target.
        public init(space: SpaceTarget, operation: SpaceOperation) {
            self.space = space
            self.operation = operation
        }

        /// Creates a space permission target from raw space coordinates.
        public init(spaceType: String, authority: String, skey: String, operation: SpaceOperation) {
            space = SpaceTarget(spaceType: spaceType, authority: authority, skey: skey)
            self.operation = operation
        }
    }

    /// Whether this grant's space selector covers `target`.
    internal func matchesTarget(_ target: SpaceTarget) -> Bool {
        guard target.isValid else { return false }
        let typeMatch = spaceType == .any || spaceType.stringValue.isByteEqual(to: target.spaceType)
        let authorityMatch = authority == .any || authority.stringValue.isByteEqual(to: target.authority)
        let skeyMatch = skey == .any || skey.stringValue.isByteEqual(to: target.skey)
        return typeMatch && authorityMatch && skeyMatch
    }

    /// Whether this grant satisfies `target`.
    ///
    /// An unresolved `authority=self` grant never matches concrete DID targets.
    /// `read` implies `read_self`; `read`, `read_self`, and `manage` ignore `collection`;
    /// write actions (`create`, `update`, `delete`) require an explicit matching
    /// `collection` (or `collection=*`) and fail closed when `collection` is empty.
    func matches(_ target: Target) -> Bool {
        matches(target.space, operation: target.operation)
    }

    /// Whether this grant satisfies `operation` on `target`.
    func matches(_ target: SpaceTarget, operation: SpaceOperation) -> Bool {
        guard matchesTarget(target) else { return false }
        switch operation {
        case let .manage(op):
            return manage.contains(op)
        case .read:
            return action.contains(.read)
        case .readSelf:
            return action.contains(.read) || action.contains(.readSelf)
        case let .create(collection):
            return matchesWrite(.create, collection: collection)
        case let .update(collection):
            return matchesWrite(.update, collection: collection)
        case let .delete(collection):
            return matchesWrite(.delete, collection: collection)
        }
    }

    private func matchesWrite(_ op: SpaceAction, collection targetCollection: String) -> Bool {
        guard Self.isSpaceCollectionParam(targetCollection),
              action.contains(op)
        else {
            return false
        }
        return collection.contains(.any) || collection.contains(.nsid(targetCollection))
    }

    /// The narrowest `space:` scope string that satisfies `target`.
    static func scopeNeeded(for target: Target) throws(ScopeParseError) -> String {
        try scopeNeeded(for: target.space, operation: target.operation)
    }

    /// The narrowest `space:` scope string that satisfies `(target, operation)`.
    static func scopeNeeded(
        for target: SpaceTarget,
        operation: SpaceOperation
    ) throws(ScopeParseError) -> String {
        var values = try validatedTargetParameters(target)
        try applyOperation(operation, to: &values)
        return try schema.formatParseable(values)
    }

    /// Returns a scope string that grants `(target, operation)` after round-trip verification.
    static func grantingScope(
        for target: SpaceTarget,
        operation: SpaceOperation
    ) throws(ScopeParseError) -> String {
        try grantingScope(for: Target(space: target, operation: operation))
    }

    private static func validatedTargetParameters(
        _ target: SpaceTarget
    ) throws(ScopeParseError) -> ScopeParameterValues {
        guard isSpaceTypeParam(target.spaceType) else {
            throw .invalidParameterValue(prefix: schema.prefix, key: "spaceType", value: target.spaceType)
        }
        guard isSpaceAuthorityParam(target.authority) else {
            throw .invalidParameterValue(prefix: schema.prefix, key: "authority", value: target.authority)
        }
        guard isSpaceKeyParam(target.skey) else {
            throw .invalidParameterValue(prefix: schema.prefix, key: "skey", value: target.skey)
        }
        var values = ScopeParameterValues()
        values.set("spaceType", [target.spaceType])
        values.set("authority", [target.authority])
        values.set("skey", [target.skey])
        return values
    }

    private static func applyOperation(
        _ operation: SpaceOperation,
        to values: inout ScopeParameterValues
    ) throws(ScopeParseError) {
        switch operation {
        case .read:
            values.set("action", [SpaceAction.read.rawValue])
        case .readSelf:
            values.set("action", [SpaceAction.readSelf.rawValue])
        case let .create(collection):
            try applyWrite(.create, collection: collection, to: &values)
        case let .update(collection):
            try applyWrite(.update, collection: collection, to: &values)
        case let .delete(collection):
            try applyWrite(.delete, collection: collection, to: &values)
        case let .manage(op):
            // Use the narrowest action (`read_self`) because omitting `action`
            // defaults to full read + write record permissions.
            values.set("action", [SpaceAction.readSelf.rawValue])
            values.set("manage", [op.rawValue])
        }
    }

    private static func applyWrite(
        _ action: SpaceAction,
        collection: String,
        to values: inout ScopeParameterValues
    ) throws(ScopeParseError) {
        guard isSpaceCollectionParam(collection) else {
            throw .invalidParameterValue(prefix: schema.prefix, key: "collection", value: collection)
        }
        values.set("collection", [collection])
        values.set("action", [action.rawValue])
    }
}
