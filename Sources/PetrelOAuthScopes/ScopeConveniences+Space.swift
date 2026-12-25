public extension ATProtoScope {
    /// `space:` — record and/or administrative access to ATProto Spaces.
    static func space(
        type spaceType: String,
        authority: String? = nil,
        skey: String? = nil,
        collections: [String] = [],
        actions: [SpaceAction]? = nil,
        manage: [SpaceManageOp] = []
    ) throws(ScopeParseError) -> ATProtoScope {
        var params: [(String, String)] = [("spaceType", spaceType)]
        if let authority { params.append(("authority", authority)) }
        if let skey { params.append(("skey", skey)) }
        params.append(contentsOf: collections.map { ("collection", $0) })
        if let actions {
            params.append(contentsOf: actions.map { ("action", $0.rawValue) })
        }
        params.append(contentsOf: manage.map { ("manage", $0.rawValue) })
        return try buildScope("space", params)
    }
}

public extension ATProtoScopeSet {
    /// Whether this set covers `needed` for `accountDID`, resolving `authority=self`
    /// on `space:` scopes to `accountDID` and supporting split-scope grants (such as
    /// `group-host`'s `separate_management`, which splits combined `collection=` and
    /// `manage=` requests into two concrete scopes).
    ///
    /// Fails closed on write actions with empty `collection` unless an exact equivalent
    /// grant is held.
    func covers(_ needed: ATProtoScope, forAccount accountDID: String) -> Bool {
        guard case let .space(neededSpace) = needed else {
            return covers(needed)
        }
        return coversSpace(neededSpace, forAccount: accountDID)
    }

    /// Whether this set covers every scope in `needed` for `accountDID` (resolving
    /// `authority=self` on `space:` scopes to `accountDID` and supporting split-scope
    /// coverage).
    func covers(_ needed: ATProtoScopeSet, forAccount accountDID: String) -> Bool {
        needed.grants.allSatisfy { covers($0, forAccount: accountDID) }
            && needed.rejected.keys.allSatisfy { rawScopes.containsBytes(of: $0) }
    }

    internal func coversSpace(_ needed: SpacePermission) -> Bool {
        let target = SpaceTarget(
            spaceType: needed.spaceType.stringValue,
            authority: needed.authority.stringValue,
            skey: needed.skey.stringValue
        )
        let manageCovered = needed.manage.allSatisfy { allowsSpace(target, operation: .manage($0)) }
        guard manageCovered else { return false }
        return needed.action.allSatisfy { action in
            coversSpaceAction(action, needed: needed, target: target)
        }
    }

    private func coversSpaceAction(
        _ action: SpaceAction,
        needed: SpacePermission,
        target: SpaceTarget
    ) -> Bool {
        switch action {
        case .read:
            return allowsSpace(target, operation: .read)
        case .readSelf:
            return allowsSpace(target, operation: .readSelf)
        case .create, .update, .delete:
            return coversSpaceWriteAction(action, needed: needed, target: target)
        }
    }

    private func coversSpaceWriteAction(
        _ action: SpaceAction,
        needed: SpacePermission,
        target: SpaceTarget
    ) -> Bool {
        if needed.collection.isEmpty {
            if !needed.manage.isEmpty, !needed.scopeParameters.wasStated("action") {
                return true
            }
            return spacePermissions.contains { grant in
                grant.matchesTarget(target)
                    && grant.action.contains(action)
                    && (
                        grant.collection.contains(.any)
                            || (!grant.hasCollections && grant.manage.isEmpty && grant.spaceType == needed.spaceType)
                    )
            }
        }
        return needed.collection.allSatisfy { col in
            allowsSpace(target, operation: Self.writeOperation(for: action, collection: col.stringValue))
        }
    }

    private func coversSpace(_ needed: SpacePermission, forAccount accountDID: String) -> Bool {
        let wanted = Self.resolveAuthority(needed, accountDID: accountDID)
        let held = spacePermissions.map { Self.resolveAuthority($0, accountDID: accountDID) }
        let wantedMeaning = ScopeMeaning(wanted)
        if held.contains(where: { ScopeMeaning($0) == wantedMeaning }) {
            return true
        }
        guard !wanted.isSelfAuthority else { return false }
        let usable = held.filter { !$0.isSelfAuthority }
        let target = SpaceTarget(
            spaceType: wanted.spaceType.stringValue,
            authority: wanted.authority.stringValue,
            skey: wanted.skey.stringValue
        )
        guard wanted.manage.allSatisfy({ op in usable.contains { $0.matches(target, operation: .manage(op)) } }) else {
            return false
        }
        return wanted.action.allSatisfy { action in
            Self.usableGrants(usable, coverAction: action, wanted: wanted, target: target)
        }
    }

    private static func resolveAuthority(_ permission: SpacePermission, accountDID: String) -> SpacePermission {
        guard AtprotoSyntax.isValidDID(accountDID) else { return permission }
        return (try? permission.withResolvedAuthority(accountDID)) ?? permission
    }

    private static func usableGrants(
        _ usable: [SpacePermission],
        coverAction action: SpaceAction,
        wanted: SpacePermission,
        target: SpaceTarget
    ) -> Bool {
        switch action {
        case .read:
            return usable.contains { $0.matches(target, operation: .read) }
        case .readSelf:
            return usable.contains { $0.matches(target, operation: .readSelf) }
        case .create, .update, .delete:
            if wanted.collection.isEmpty {
                return !wanted.manage.isEmpty && !wanted.scopeParameters.wasStated("action")
            }
            return wanted.collection.allSatisfy { col in
                let op = writeOperation(for: action, collection: col.stringValue)
                return usable.contains { $0.matches(target, operation: op) }
            }
        }
    }

    private static func writeOperation(for action: SpaceAction, collection: String) -> SpaceOperation {
        switch action {
        case .create: .create(collection: collection)
        case .update: .update(collection: collection)
        case .delete: .delete(collection: collection)
        case .read, .readSelf: .read
        }
    }
}
