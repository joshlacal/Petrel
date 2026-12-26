import Foundation
import Petrel
import PetrelCrypto
import PetrelOAuthScopes

/// Identifies an Atmosphere Groups host (`bluesky-social/group-host`), which acts
/// as both the Personal Data Server (`#atproto_pds`) and group API service (`#atgrp`)
/// for the groups hosted on it.
public struct GroupHostConfiguration: Sendable, Hashable {
    /// The canonical origin URL of the group host (e.g. `https://groups.tidder.online`,
    /// or `http://127.0.0.1:2699` / `http://localhost:2699` for local development).
    public let origin: URL

    /// The canonical origin string without trailing slash (e.g. `https://groups.tidder.online`).
    public let originString: String

    /// The host's service DID (e.g. `did:web:groups.tidder.online`).
    public let serviceDID: String

    /// The domain suffix under which new group handles are provisioned, including
    /// its leading dot (e.g. `.groups.tidder.online`).
    public let handleDomain: String

    /// The `#atgrp` service reference used as `aud` for service auth and as the
    /// `atproto-proxy` header value (e.g. `did:web:groups.tidder.online#atgrp`).
    public let serviceReference: ATProtoServiceReference

    /// The `atproto-proxy` header value (`<serviceDID>#atgrp`).
    public var proxyHeaderValue: String {
        "\(serviceDID)#atgrp"
    }

    /// Creates a validated configuration for a group host.
    ///
    /// - Parameters:
    ///   - origin: The host origin URL (`https` with no path/query/fragment/credentials,
    ///     or loopback `http` on `localhost`/`127.0.0.1`/`::1`).
    ///   - serviceDID: The host's DID. Defaults to `did:web:<host>` (percent-encoding a
    ///     non-default loopback port as `%3A<port>`).
    ///   - handleDomain: The handle domain with leading dot (e.g. `.groups.example.com`).
    ///     Defaults to `.<host>`.
    public init(
        origin: URL,
        serviceDID: String? = nil,
        handleDomain: String? = nil
    ) throws {
        guard let canonical = Self.canonicalOrigin(of: origin),
              let components = URLComponents(url: origin, resolvingAgainstBaseURL: false),
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              let host = components.host?.lowercased(), !host.isEmpty,
              let canonicalURL = URL(string: canonical)
        else {
            throw GroupHostError.invalidHostOrigin(origin.absoluteString)
        }

        let resolvedServiceDID: String
        if let serviceDID {
            guard AtprotoSyntax.isValidDID(serviceDID) else {
                throw GroupHostError.invalidHostOrigin("invalid service DID: \(serviceDID)")
            }
            resolvedServiceDID = serviceDID
        } else {
            let defaultPort = (components.scheme?.lowercased() == "https") ? 443 : 80
            if let port = components.port, port != defaultPort {
                resolvedServiceDID = "did:web:\(host)%3A\(port)"
            } else {
                resolvedServiceDID = "did:web:\(host)"
            }
        }

        let resolvedHandleDomain: String
        if let handleDomain {
            let trimmed = handleDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let withLeadingDot = trimmed.hasPrefix(".") ? trimmed : ".\(trimmed)"
            guard withLeadingDot.count >= 2 else {
                throw GroupHostError.invalidHostOrigin("invalid handle domain: \(handleDomain)")
            }
            resolvedHandleDomain = withLeadingDot
        } else {
            resolvedHandleDomain = ".\(host)"
        }

        let resolvedReference: ATProtoServiceReference
        do {
            resolvedReference = try ATProtoServiceReference(did: resolvedServiceDID, serviceID: "atgrp")
        } catch {
            throw GroupHostError.invalidHostOrigin("invalid service DID: \(resolvedServiceDID)")
        }

        self.origin = canonicalURL
        originString = canonical
        self.serviceDID = resolvedServiceDID
        self.handleDomain = resolvedHandleDomain
        serviceReference = resolvedReference
    }

    /// The `rpc:` OAuth scope required on a personal account session to call
    /// `org.atgrp.internal.provisionGroup` on this host.
    public func provisionScope() throws -> ATProtoScope {
        try ATProtoScope.rpc(
            lxm: [GroupHostMethod.provisionGroup],
            aud: proxyHeaderValue
        )
    }

    /// Whether `grantedScopes` allows a personal account to call `provisionGroup`
    /// on this host.
    public func canProvisionGroup(grantedScopes: ATProtoScopeSet) -> Bool {
        grantedScopes.allowsRPC(.init(lxm: GroupHostMethod.provisionGroup, aud: proxyHeaderValue))
    }

    /// Returns a canonical `scheme://host[:port]` origin (accepting `https` or
    /// loopback `http`), or `nil` for non-origin URLs.
    static func canonicalOrigin(of url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), !host.isEmpty
        else {
            return nil
        }
        let isLoopback = host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
        guard scheme == "https" || (scheme == "http" && isLoopback) else {
            return nil
        }
        let renderedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let defaultPort = scheme == "https" ? 443 : 80
        if let port = components.port, port != defaultPort {
            return "\(scheme)://\(renderedHost):\(port)"
        }
        return "\(scheme)://\(renderedHost)"
    }
}

/// Well-known XRPC method NSIDs implemented by `bluesky-social/group-host`.
public enum GroupHostMethod {
    public static let provisionGroup = "org.atgrp.internal.provisionGroup"
    public static let getGroup = "org.atgrp.internal.getGroup"
    public static let getActorGroups = "org.atgrp.internal.getActorGroups"
    public static let listMembers = "org.atgrp.internal.listMembers"
    public static let listSpaceRecords = "org.atgrp.internal.listSpaceRecords"
    public static let redeemAdmission = "org.atgrp.internal.redeemAdmission"
    public static let getGroupAuth = "org.atgrp.internal.getGroupAuth"
}

/// Errors thrown by ``GroupHostClient`` and ``FounderAdmission``.
public enum GroupHostError: Error, LocalizedError, Sendable, Equatable {
    case invalidHostOrigin(String)
    case missingClientID
    case invalidScope(String)
    case untrustedApp(String?)
    case handleTaken(String?)
    case invalidHandle(String?)
    case notAllowed(String?)
    case hostError(statusCode: Int, error: String?, message: String?)
    case invalidProvisionResponse(String)
    case didVerificationTimeout(did: String)
    case didHostMismatch(did: String, expectedOrigin: String, actualOrigin: String)
    case insufficientGroupScopes(requested: ATProtoScopeSet, granted: ATProtoScopeSet)
    case invalidFounderAdmission(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidHostOrigin(value):
            return "Invalid group host configuration: \(value)"
        case .missingClientID:
            return "No OAuth client ID is configured on the ATProtoClient or request."
        case let .invalidScope(detail):
            return "Invalid group OAuth scope: \(detail)"
        case let .untrustedApp(message):
            return message ?? "This OAuth client is not permitted to provision groups on this host."
        case let .handleTaken(message):
            return message ?? "The requested group handle is already taken or reserved."
        case let .invalidHandle(message):
            return message ?? "The requested group handle is invalid."
        case let .notAllowed(message):
            return message ?? "This account is not permitted to create groups on this host."
        case let .hostError(statusCode, error, message):
            let suffix = [error, message].compactMap { $0 }.joined(separator: ": ")
            return suffix.isEmpty
                ? "Group host returned HTTP \(statusCode)."
                : "Group host returned HTTP \(statusCode) (\(suffix))."
        case let .invalidProvisionResponse(detail):
            return "Group host returned an invalid provisioning response: \(detail)"
        case let .didVerificationTimeout(did):
            return "Could not verify DID document for newly provisioned group \(did) within the retry window."
        case let .didHostMismatch(did, expectedOrigin, actualOrigin):
            return "Refused to adopt session for \(did): DID document #atproto_pds (\(actualOrigin)) does not match group host (\(expectedOrigin))."
        case .insufficientGroupScopes:
            return "The granted group OAuth scopes do not cover all required scopes."
        case let .invalidFounderAdmission(detail):
            return "Invalid founder admission request: \(detail)"
        }
    }
}
