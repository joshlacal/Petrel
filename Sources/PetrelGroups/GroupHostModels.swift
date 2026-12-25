import Foundation
import Petrel
import PetrelOAuthScopes

/// Input parameters for provisioning a new Atmosphere Group via
/// `org.atgrp.internal.provisionGroup`.
public struct ProvisionGroupRequest: Sendable, Equatable {
    /// Full group handle under the host's handle domain (e.g. `my-team.groups.example.com`).
    public let handle: String
    /// Group display name (at most 64 graphemes / 640 bytes).
    public let displayName: String
    /// Optional group description (at most 300 graphemes / 3000 bytes).
    public let description: String?
    /// Optional join policy (`open`, `approval`, or `invite`; host defaults to `approval`).
    public let joinPolicy: OrgAtgrpInternalDefs.JoinPolicy?
    /// Whether anyone may read the group's `org.atgrp.meta` space (host defaults to `true`;
    /// pass `false` for private groups so no `org.atgrp.declaration` is published).
    public let metaPublicRead: Bool?
    /// Optional co-steward DIDs admitted alongside the founder.
    public let stewards: [DID]?
    /// OAuth scopes requested for the app's new session on the group. Must include `atproto`
    /// and every token must appear verbatim in the client's `client-metadata.json`.
    public let scope: String
    /// Optional explicit OAuth `client_id`. When `nil`, uses the `ATProtoClient`'s configured `clientId`.
    public let clientID: String?

    public init(
        handle: String,
        displayName: String,
        description: String? = nil,
        joinPolicy: OrgAtgrpInternalDefs.JoinPolicy? = nil,
        metaPublicRead: Bool? = nil,
        stewards: [DID]? = nil,
        scope: String,
        clientID: String? = nil
    ) {
        self.handle = handle
        self.displayName = displayName
        self.description = description
        self.joinPolicy = joinPolicy
        self.metaPublicRead = metaPublicRead
        self.stewards = stewards
        self.scope = scope
        self.clientID = clientID
    }

    public init(
        handle: String,
        displayName: String,
        description: String? = nil,
        joinPolicy: OrgAtgrpInternalDefs.JoinPolicy? = nil,
        metaPublicRead: Bool? = nil,
        stewards: [DID]? = nil,
        scopes: ATProtoScopeSet,
        clientID: String? = nil
    ) {
        self.init(
            handle: handle,
            displayName: displayName,
            description: description,
            joinPolicy: joinPolicy,
            metaPublicRead: metaPublicRead,
            stewards: stewards,
            scope: scopes.scopeString,
            clientID: clientID
        )
    }
}

/// The verified result of `org.atgrp.internal.provisionGroup` after DID-document
/// `#atproto_pds` confirmation and OAuth session adoption.
public struct ProvisionedGroup: Sendable, Equatable {
    /// The newly created group's DID.
    public let did: String
    /// The group's handle.
    public let handle: String?
    /// The canonical `at:space/<did>/org.atgrp.meta/self` URI.
    public let metaSpace: String
    /// The canonical `at:space/<did>/org.atgrp.members/self` URI.
    public let membersSpace: String
    /// The concrete OAuth scopes granted by the host on the new group session.
    public let grantedScopes: ATProtoScopeSet
    /// The founder DID recorded in the token response's `member` claim, if present.
    public let approvingMemberDID: String?
}

/// The result of completing an OAuth sign-in flow as an Atmosphere Group.
public struct GroupSignInResult: Sendable, Equatable {
    /// The group's DID (`sub`).
    public let did: String
    /// The group's verified handle, if available.
    public let handle: String?
    /// The group's PDS URL (the group host origin).
    public let pdsURL: URL
    /// The concrete OAuth scopes granted by the host.
    public let grantedScopes: ATProtoScopeSet
    /// The DID of the member who approved the grant (`member` claim), if present.
    public let approvingMemberDID: String?
}

/// Output of `org.atgrp.internal.getGroup`.
public struct GroupDetailsResponse: Codable, Sendable, Equatable {
    public let group: OrgAtgrpInternalDefs.GroupViewDetailed
    public let roles: [OrgAtgrpInternalDefs.RoleView]?
    public let bindings: [OrgAtgrpInternalDefs.RoleBinding]?
    public let spaces: [OrgAtgrpInternalDefs.SpaceView]?
    public let joinRequests: [OrgAtgrpDefs.JoinRequest]?
}

/// Output of `org.atgrp.internal.getActorGroups`.
public struct ActorGroupsResponse: Codable, Sendable, Equatable {
    public let cursor: String?
    public let groups: [OrgAtgrpInternalDefs.GroupViewBasic]
}

/// Output of `org.atgrp.internal.listMembers`.
public struct GroupMembersResponse: Codable, Sendable, Equatable {
    public let cursor: String?
    public let members: [OrgAtgrpInternalDefs.MemberView]
}

/// One indexed record returned by `org.atgrp.internal.listSpaceRecords`.
public struct GroupSpaceRecord: Codable, Sendable, Equatable {
    public let uri: String
    public let cid: CIDString
    public let repo: DID
    public let value: ATProtoData
    public let createdAt: ATProtocolDate
}

/// Output of `org.atgrp.internal.listSpaceRecords`.
public struct GroupSpaceRecordsResponse: Codable, Sendable, Equatable {
    public let records: [GroupSpaceRecord]
    public let cursor: String?
}

/// Output of `org.atgrp.internal.redeemAdmission`.
public struct RedeemAdmissionResponse: Codable, Sendable, Equatable {
    /// The app DID that vouched for the founder.
    public let issuer: DID
}

/// Output of `org.atgrp.internal.getGroupAuth`, paired with the DPoP key bound
/// to `accessJwt` so callers can sign subsequent requests to `pds`.
public struct GroupAuthToken: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let did: DID
    public let accessJwt: String
    public let pds: URI
    public let collections: [OrgAtgrpInternalDefs.CollectionRef]
    public let expiresAt: ATProtocolDate
    public let scope: String?
    public let repoCollections: [OrgAtgrpInternalDefs.CollectionRef]?
    /// The ephemeral DPoP key to which `accessJwt` is bound.
    public let dpopKey: OAuthEphemeralDPoPKey
    /// Latest `DPoP-Nonce` header observed from the host, if any.
    public let dpopNonce: String?

    public var description: String {
        "GroupAuthToken(did: \(did.didString()), pds: \(pds.uriString()), expiresAt: \(expiresAt.iso8601String), collections: \(collections.count), scope: \(scope ?? "nil"), accessJwt: <redacted>, dpopKey: \(dpopKey))"
    }

    public var debugDescription: String {
        description
    }
}

/// How `#atgrp` helper calls reach the group host.
public enum GroupHostProxyMode: Sendable, Equatable {
    /// Standard ATProto routing: sends through the signed-in user's PDS with
    /// `atproto-proxy: <host.serviceDID>#atgrp`.
    case pdsProxy
    /// Direct service-auth routing: mints a service-auth JWT from the user's PDS
    /// for `aud = <host.serviceDID>#atgrp` and sends directly to `host.origin`.
    case directServiceAuth
}

// MARK: - Wire DTOs

struct ProvisionGroupWireSteward: Encodable {
    let did: String
}

struct ProvisionGroupWireInput: Encodable {
    let handle: String
    let displayName: String
    let description: String?
    let joinPolicy: String?
    let metaPublicRead: Bool?
    let stewards: [ProvisionGroupWireSteward]?
    let scope: String
    let clientId: String
    let clientAssertionType: String?
    let clientAssertion: String?
}

struct ProvisionGroupWireSession: Decodable {
    let accessToken: String
    let tokenType: String
    let expiresIn: Int?
    let refreshToken: String?
    let scope: String
    let sub: String
    let member: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
        case scope
        case sub
        case member
    }
}

struct ProvisionGroupWireOutput: Decodable {
    let did: String
    let meta: String
    let members: String
    let session: ProvisionGroupWireSession
}

struct RedeemAdmissionWireInput: Encodable {
    let token: String
}

struct GetGroupAuthWireInput: Encodable {
    let group: String
    let space: String
}

struct GetGroupAuthWireOutput: Decodable {
    let did: DID
    let accessJwt: String
    let pds: URI
    let collections: [OrgAtgrpInternalDefs.CollectionRef]
    let expiresAt: ATProtocolDate
    let scope: String?
    let repoCollections: [OrgAtgrpInternalDefs.CollectionRef]?
}

struct HostErrorBody: Decodable {
    let error: String?
    let message: String?
}
