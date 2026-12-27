import Foundation
import Petrel
import PetrelOAuthScopes

/// Fluent builder for `org.atgrp.policy` space policies.
///
/// Defaults to fail-closed privacy (`publicRead = false`, `unlisted = false`).
/// Deduplicates role grants by role record key (replacing any earlier grant for
/// the same role in place) so the emitted policy obeys `org.atgrp.policy`'s
/// "at most one entry per role" invariant.
public struct OrgAtgrpPolicyBuilder: Sendable, Equatable {
    public var publicRead: Bool
    public var unlisted: Bool
    public var grants: [OrgAtgrpPolicy.Grant]

    public init(
        publicRead: Bool = false,
        unlisted: Bool = false,
        grants: [OrgAtgrpPolicy.Grant] = []
    ) {
        self.publicRead = publicRead
        self.unlisted = unlisted
        self.grants = grants
    }

    /// Sets whether anyone (including non-members) may read the space.
    public func publicRead(_ value: Bool) -> Self {
        var copy = self
        copy.publicRead = value
        return copy
    }

    /// Sets whether the host omits the space from the group's public space index.
    public func unlisted(_ value: Bool) -> Self {
        var copy = self
        copy.unlisted = value
        return copy
    }

    /// Adds or replaces the grant for `role` using raw permission strings.
    public func grant(
        role: RecordKey,
        read: Bool = false,
        write: Bool = false,
        permissions: [String]? = nil
    ) -> Self {
        var copy = self
        let entry = OrgAtgrpPolicy.Grant(
            role: role,
            read: read,
            write: write,
            permissions: permissions?.isEmpty == true ? nil : permissions
        )
        if let index = copy.grants.firstIndex(where: { $0.role == role }) {
            copy.grants[index] = entry
        } else {
            copy.grants.append(entry)
        }
        return copy
    }

    /// Adds or replaces the grant for a role record-key string.
    public func grant(
        role: String,
        read: Bool = false,
        write: Bool = false,
        permissions: [String]? = nil
    ) throws -> Self {
        let key = try RecordKey(keyString: role)
        return grant(role: key, read: read, write: write, permissions: permissions)
    }

    /// Adds or replaces the grant for `role` using typed ``ATProtoScope`` permissions.
    public func grant(
        role: String,
        read: Bool = false,
        write: Bool = false,
        scopes: [ATProtoScope]
    ) throws -> Self {
        let key = try RecordKey(keyString: role)
        let rendered = try scopes.map { scope in
            guard let string = scope.scopeString else {
                throw GroupHostError.invalidScope("scope cannot be serialized round-trip")
            }
            return string
        }
        return grant(role: key, read: read, write: write, permissions: rendered)
    }

    /// Adds or replaces the grant for `role` using typed ``SpacePermission`` entries.
    public func grant(
        role: String,
        read: Bool = false,
        write: Bool = false,
        spacePermissions: [SpacePermission]
    ) throws -> Self {
        let key = try RecordKey(keyString: role)
        let rendered = try spacePermissions.map { permission in
            guard let string = ATProtoScope.space(permission).scopeString else {
                throw GroupHostError.invalidScope("space permission cannot be serialized round-trip")
            }
            return string
        }
        return grant(role: key, read: read, write: write, permissions: rendered)
    }

    /// Builds the `OrgAtgrpPolicy` value.
    public func build() -> OrgAtgrpPolicy {
        OrgAtgrpPolicy(
            publicRead: publicRead,
            unlisted: unlisted,
            grants: grants
        )
    }
}

public extension OrgAtgrpPolicy {
    /// Starts a fluent ``OrgAtgrpPolicyBuilder`` (defaulting to `publicRead = false`).
    static func builder() -> OrgAtgrpPolicyBuilder {
        OrgAtgrpPolicyBuilder()
    }

    /// Encodes this policy with `"$type": "org.atgrp.policy"` as an `ATProtocolUnknown`,
    /// ready to pass to `com.atproto.space.createSpace` or `com.atproto.space.updateSpace`.
    func asTypedUnknown() throws -> ATProtocolUnknown {
        let data = try PetrelJSON.encode(self)
        var raw = try PetrelJSON.decode(ATProtoData.self, from: data)
        guard case var .object(dict) = raw else {
            throw GroupHostError.invalidProvisionResponse("org.atgrp.policy did not encode as a JSON object")
        }
        dict["$type"] = .string(Self.typeIdentifier)
        raw = .object(dict)
        return ATProtocolUnknown.data(raw)
    }

    /// Wraps this policy into `ComAtprotoSpaceCreateSpace.InputPolicyUnion`
    /// (open union member with `$type = "org.atgrp.policy"`).
    func toCreateSpacePolicyUnion() throws -> ComAtprotoSpaceCreateSpace.InputPolicyUnion {
        try .unexpected(asTypedUnknown())
    }

    /// Wraps this policy into `ComAtprotoSpaceUpdateSpace.InputPolicyUnion`
    /// (open union member with `$type = "org.atgrp.policy"`).
    func toUpdateSpacePolicyUnion() throws -> ComAtprotoSpaceUpdateSpace.InputPolicyUnion {
        try .unexpected(asTypedUnknown())
    }

    /// Decodes an `OrgAtgrpPolicy` from an untyped `ATProtocolUnknown` returned by
    /// space policy queries, verifying `$type == "org.atgrp.policy"` when present.
    static func decode(from unknown: ATProtocolUnknown) throws -> OrgAtgrpPolicy {
        if let typed = unknown.decoded(OrgAtgrpPolicy.self) {
            return typed
        }
        let raw = try unknown.toData()
        if let typeTag = raw.typeIdentifier, typeTag != Self.typeIdentifier {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: [],
                    debugDescription: "Expected $type '\(Self.typeIdentifier)', got '\(typeTag)'"
                )
            )
        }
        return try raw.decode(as: OrgAtgrpPolicy.self)
    }
}
