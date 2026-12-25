/// A record-level operation within an ATProto Space (`space:<type>?action=...`).
///
/// Order matches the canonical serialization order across Petrel Swift, Rust,
/// Kotlin, and the reference specification.
public enum SpaceAction: String, Sendable, Hashable, CaseIterable {
    /// Read only the caller's own records in the space.
    case readSelf = "read_self"
    /// Read any record in the space (implies `read_self`).
    case read
    /// Create records in the space.
    case create
    /// Update records in the space.
    case update
    /// Delete records in the space.
    case delete
}

/// All valid `action` verbs on a `space:` OAuth scope, in canonical order.
public let SPACE_ACTIONS: [SpaceAction] = [.readSelf, .read, .create, .update, .delete]

/// Default `action` verbs when `action` is omitted on a `space:` OAuth scope.
///
/// `read_self` is omitted because `read` already implies it.
public let SPACE_DEFAULT_ACTIONS: [SpaceAction] = [.read, .create, .update, .delete]

/// A space-level administrative verb (`space:<type>?manage=...`).
public enum SpaceManageOp: String, Sendable, Hashable, CaseIterable {
    /// Create spaces of this type.
    case create
    /// Update space policy/metadata.
    case update
    /// Delete spaces of this type.
    case delete
}

/// All valid `manage` verbs on a `space:` OAuth scope, in canonical order.
public let SPACE_MANAGE_OPS: [SpaceManageOp] = [.create, .update, .delete]

/// The space type parameter of a `space:` permission (`*` or an NSID).
public enum SpaceTypeParam: Sendable, Hashable, Comparable {
    /// `*`: any space type.
    case any
    /// A specific space type NSID.
    case nsid(String)

    /// The value as written in a scope.
    public var stringValue: String {
        switch self {
        case .any: "*"
        case let .nsid(value): value
        }
    }

    public static func == (lhs: SpaceTypeParam, rhs: SpaceTypeParam) -> Bool {
        switch (lhs, rhs) {
        case (.any, .any): true
        case let (.nsid(a), .nsid(b)): a.isByteEqual(to: b)
        default: false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .any:
            hasher.combine(0 as UInt8)
        case let .nsid(value):
            hasher.combine(1 as UInt8)
            hasher.combine(value.scopeBytes)
        }
    }

    public static func < (lhs: SpaceTypeParam, rhs: SpaceTypeParam) -> Bool {
        lhs.stringValue < rhs.stringValue
    }
}

/// The authority parameter of a `space:` permission (`*`, `self`, or a DID).
public enum SpaceAuthorityParam: Sendable, Hashable, Comparable {
    /// `*`: any authority.
    case any
    /// `self`: the granting account's own DID (default when omitted).
    case selfAuthority
    /// A concrete authority DID.
    case did(String)

    /// The value as written in a scope.
    public var stringValue: String {
        switch self {
        case .any: "*"
        case .selfAuthority: "self"
        case let .did(value): value
        }
    }

    public static func == (lhs: SpaceAuthorityParam, rhs: SpaceAuthorityParam) -> Bool {
        switch (lhs, rhs) {
        case (.any, .any): true
        case (.selfAuthority, .selfAuthority): true
        case let (.did(a), .did(b)): a.isByteEqual(to: b)
        default: false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .any:
            hasher.combine(0 as UInt8)
        case .selfAuthority:
            hasher.combine(1 as UInt8)
        case let .did(value):
            hasher.combine(2 as UInt8)
            hasher.combine(value.scopeBytes)
        }
    }

    public static func < (lhs: SpaceAuthorityParam, rhs: SpaceAuthorityParam) -> Bool {
        lhs.stringValue < rhs.stringValue
    }
}

/// The space key (`skey`) parameter of a `space:` permission (`*` or a record key).
public enum SpaceKeyParam: Sendable, Hashable, Comparable {
    /// `*`: any space key (default when omitted).
    case any
    /// A specific record key.
    case recordKey(String)

    /// The value as written in a scope.
    public var stringValue: String {
        switch self {
        case .any: "*"
        case let .recordKey(value): value
        }
    }

    public static func == (lhs: SpaceKeyParam, rhs: SpaceKeyParam) -> Bool {
        switch (lhs, rhs) {
        case (.any, .any): true
        case let (.recordKey(a), .recordKey(b)): a.isByteEqual(to: b)
        default: false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .any:
            hasher.combine(0 as UInt8)
        case let .recordKey(value):
            hasher.combine(1 as UInt8)
            hasher.combine(value.scopeBytes)
        }
    }

    public static func < (lhs: SpaceKeyParam, rhs: SpaceKeyParam) -> Bool {
        lhs.stringValue < rhs.stringValue
    }
}

/// The target space of a permission check.
///
/// Wildcards (`"*"`) may be used for checks spanning multiple spaces (for example,
/// listing spaces).
public struct SpaceTarget: Sendable, Hashable {
    /// The space type NSID, or `"*"`.
    public let spaceType: String
    /// The authority DID, `"self"`, or `"*"`.
    public let authority: String
    /// The space key, or `"*"`.
    public let skey: String

    /// Creates a space target.
    public init(spaceType: String, authority: String, skey: String) {
        self.spaceType = spaceType
        self.authority = authority
        self.skey = skey
    }

    /// Parses a canonical 3-segment `at:space/{authority}/{spaceType}/{skey}` space
    /// reference. Record URIs (6 segments) and malformed refs return `nil`.
    public static func parseSpaceRef(_ uri: String) -> SpaceTarget? {
        guard uri.hasBytePrefix("at:space/") else { return nil }
        let rest = String(uri.dropFirst("at:space/".count))
        guard !rest.containsByteSequence("?"), !rest.containsByteSequence("#") else {
            return nil
        }
        let parts = rest.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3 else { return nil }
        let authority = parts[0]
        let spaceType = parts[1]
        let skey = parts[2]
        guard AtprotoSyntax.isValidDID(authority),
              AtprotoSyntax.isValidNSID(spaceType),
              AtprotoSyntax.isValidRecordKey(skey)
        else {
            return nil
        }
        return SpaceTarget(spaceType: spaceType, authority: authority, skey: skey)
    }

    /// Whether every component satisfies the `space:` parameter syntax.
    public var isValid: Bool {
        SpacePermission.isSpaceTypeParam(spaceType)
            && SpacePermission.isSpaceAuthorityParam(authority)
            && SpacePermission.isSpaceKeyParam(skey)
    }

    public static func == (lhs: SpaceTarget, rhs: SpaceTarget) -> Bool {
        lhs.spaceType.isByteEqual(to: rhs.spaceType)
            && lhs.authority.isByteEqual(to: rhs.authority)
            && lhs.skey.isByteEqual(to: rhs.skey)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(spaceType.scopeBytes)
        hasher.combine(authority.scopeBytes)
        hasher.combine(skey.scopeBytes)
    }
}

/// The record or management operation requested on a space.
public enum SpaceOperation: Sendable, Hashable {
    /// Read any record in the space.
    case read
    /// Read only the caller's own records in the space.
    case readSelf
    /// Create a record of `collection` in the space.
    case create(collection: String)
    /// Update a record of `collection` in the space.
    case update(collection: String)
    /// Delete a record of `collection` in the space.
    case delete(collection: String)
    /// Perform a space-level administrative operation (`manage=`).
    case manage(SpaceManageOp)

    public static func == (lhs: SpaceOperation, rhs: SpaceOperation) -> Bool {
        switch (lhs, rhs) {
        case (.read, .read), (.readSelf, .readSelf):
            return true
        case let (.create(a), .create(b)),
             let (.update(a), .update(b)),
             let (.delete(a), .delete(b)):
            return a.isByteEqual(to: b)
        case let (.manage(a), .manage(b)):
            return a == b
        default:
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .read:
            hasher.combine(0 as UInt8)
        case .readSelf:
            hasher.combine(1 as UInt8)
        case let .create(collection):
            hasher.combine(2 as UInt8)
            hasher.combine(collection.scopeBytes)
        case let .update(collection):
            hasher.combine(3 as UInt8)
            hasher.combine(collection.scopeBytes)
        case let .delete(collection):
            hasher.combine(4 as UInt8)
            hasher.combine(collection.scopeBytes)
        case let .manage(op):
            hasher.combine(5 as UInt8)
            hasher.combine(op)
        }
    }
}
