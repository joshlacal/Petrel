import Foundation

/// One line of the consent screen: what a group of requested scopes lets the
/// application do, in plain language.
public struct OAuthScopeSummary: Sendable, Equatable {
    /// What kind of access the line describes.
    public enum Kind: String, Sendable, Equatable {
        /// A named permission set (`include:`).
        case permissionSet
        /// Writing records to the account's repository (`repo:`).
        case repository
        /// Calling other services as the account (`rpc:`).
        case remoteProcedure
        /// Accessing ATProto Spaces (`space:`).
        case space
        /// Uploading media (`blob:`).
        case blob
        /// Account settings (`account:`).
        case account
        /// The account's network identity (`identity:`).
        case identity
        /// A broad pre-granular scope (`transition:`).
        case transition
        /// A scope this server recognises nothing about. It grants nothing.
        case unrecognized
    }

    /// The kind of access.
    public let kind: Kind
    /// A short heading.
    public let title: String
    /// One sentence per grant under the heading.
    public let details: [String]
    /// True when the line deserves emphasis: broad or account-critical access.
    public let isSensitive: Bool
    /// The scope strings this line describes, for an "advanced" disclosure.
    public let scopes: [String]

    /// Creates a summary line.
    public init(kind: Kind, title: String, details: [String], isSensitive: Bool = false, scopes: [String]) {
        self.kind = kind
        self.title = title
        self.details = details
        self.isSensitive = isSensitive
        self.scopes = scopes
    }
}

/// Turns requested scopes into consent-screen text.
///
/// The bare `atproto` scope produces no line: it is the session itself, shown
/// as "sign in" by the surrounding page. A permission set is described by its
/// own `title` / `detail` (localised when the set carries `title:lang`), and
/// the individual permissions it expands to are listed underneath so the user
/// can see what the bundle contains.
public enum OAuthScopeDescription {
    /// Describes a requested scope set.
    ///
    /// - Parameters:
    ///   - requestedScopes: the scopes as the client requested them.
    ///   - permissionSets: the resolved sets for the `include:` scopes, by NSID.
    ///   - languages: the user's preferred languages, most preferred first
    ///     (from `Accept-Language`).
    private struct DescribedItem {
        let raw: String
        let detail: String
        let isSensitive: Bool
    }

    private struct SummaryBuckets {
        var sets: [OAuthScopeSummary] = []
        var repo: [DescribedItem] = []
        var rpc: [DescribedItem] = []
        var space: [DescribedItem] = []
        var blob: [DescribedItem] = []
        var account: [DescribedItem] = []
        var identity: [DescribedItem] = []
        var transition: [DescribedItem] = []
        var unrecognized: [String] = []

        mutating func add(
            raw: String,
            scope: ATProtoScope,
            permissionSets: [String: LexiconPermissionSet],
            languages: [String]
        ) {
            if addTransitionOrBase(raw: raw, scope: scope) { return }
            switch scope {
            case let .repo(permission):
                repo.append(.init(raw: raw, detail: OAuthScopeDescription.describe(permission), isSensitive: permission.collection.contains(.any)))
            case let .rpc(permission):
                rpc.append(.init(raw: raw, detail: OAuthScopeDescription.describe(permission), isSensitive: permission.lxm.contains(.any) || permission.aud == .any))
            case let .space(permission):
                let sensitive = permission.spaceType == .any || permission.authority == .any || !permission.manage.isEmpty
                space.append(.init(raw: raw, detail: OAuthScopeDescription.describe(permission), isSensitive: sensitive))
            case let .blob(permission):
                blob.append(.init(raw: raw, detail: OAuthScopeDescription.describe(permission), isSensitive: false))
            case let .account(permission):
                account.append(.init(raw: raw, detail: OAuthScopeDescription.describe(permission), isSensitive: permission.action.contains(.manage)))
            case let .identity(permission):
                identity.append(.init(raw: raw, detail: OAuthScopeDescription.describe(permission), isSensitive: true))
            case let .include(include):
                sets.append(OAuthScopeDescription.describe(include, raw: raw, set: permissionSets[include.nsid], languages: languages))
            case .atproto, .transitionGeneric, .transitionChatBsky, .transitionEmail:
                break
            }
        }

        private mutating func addTransitionOrBase(raw: String, scope: ATProtoScope) -> Bool {
            switch scope {
            case .atproto:
                return true
            case .transitionGeneric:
                transition.append(.init(raw: raw, detail: "Full access to your repository, media uploads and most services, as apps had before granular permissions", isSensitive: true))
                return true
            case .transitionChatBsky:
                transition.append(.init(raw: raw, detail: "Read and send your Bluesky direct messages", isSensitive: true))
                return true
            case .transitionEmail:
                transition.append(.init(raw: raw, detail: "Read your account email address", isSensitive: true))
                return true
            default:
                return false
            }
        }

        func buildSummaries() -> [OAuthScopeSummary] {
            var lines = sets
            append(repo, kind: .repository, title: "Your repository", to: &lines)
            append(rpc, kind: .remoteProcedure, title: "Other services", to: &lines)
            append(space, kind: .space, title: "Spaces", to: &lines)
            append(blob, kind: .blob, title: "Media uploads", to: &lines)
            append(account, kind: .account, title: "Your account", to: &lines)
            append(identity, kind: .identity, title: "Your identity", to: &lines)
            append(transition, kind: .transition, title: "Broad access", to: &lines)
            if !unrecognized.isEmpty {
                lines.append(.init(
                    kind: .unrecognized, title: "Not recognised",
                    details: ["This server does not recognise these scopes and grants nothing for them"],
                    scopes: unrecognized
                ))
            }
            return lines
        }

        private func append(
            _ items: [DescribedItem],
            kind: OAuthScopeSummary.Kind,
            title: String,
            to lines: inout [OAuthScopeSummary]
        ) {
            guard !items.isEmpty else { return }
            lines.append(.init(
                kind: kind,
                title: title,
                details: items.map(\.detail),
                isSensitive: items.contains { $0.isSensitive },
                scopes: items.map(\.raw)
            ))
        }
    }

    public static func summarize(
        requestedScopes: Set<String>,
        permissionSets: [String: LexiconPermissionSet] = [:],
        languages: [String] = []
    ) -> [OAuthScopeSummary] {
        var buckets = SummaryBuckets()
        for raw in requestedScopes.sorted() {
            guard let scope = try? ATProtoScope.parse(raw) else {
                buckets.unrecognized.append(raw)
                continue
            }
            buckets.add(raw: raw, scope: scope, permissionSets: permissionSets, languages: languages)
        }
        return buckets.buildSummaries()
    }

    private static func describe(
        _ include: IncludeScope,
        raw: String,
        set: LexiconPermissionSet?,
        languages: [String]
    ) -> OAuthScopeSummary {
        guard let set else {
            return .init(
                kind: .permissionSet, title: include.nsid,
                details: ["A permission set this server could not describe"], scopes: [raw]
            )
        }
        var details: [String] = []
        if let detail = set.localizedDetail(for: languages) { details.append(detail) }
        let expanded = include.expand(set)
        if expanded.isEmpty {
            details.append("This permission set currently grants nothing")
        }
        for permission in expanded {
            switch permission {
            case let .repo(repo): details.append(describe(repo))
            case let .rpc(rpc): details.append(describe(rpc))
            case let .space(space): details.append(describe(space))
            }
        }
        return .init(
            kind: .permissionSet,
            title: set.localizedTitle(for: languages) ?? include.nsid,
            details: details,
            scopes: [raw]
        )
    }

    private static func describe(_ permission: RepoPermission) -> String {
        let verbs = prose(permission.action.map(\.rawValue))
        if permission.collection.contains(.any) {
            return "\(verbs.capitalizedFirst) any record in your repository"
        }
        return "\(verbs.capitalizedFirst) records of type \(prose(permission.collection.map(\.stringValue)))"
    }

    private static func describe(_ permission: RpcPermission) -> String {
        let methods = permission.lxm.contains(.any) ? "any method" : prose(permission.lxm.map(\.stringValue))
        let service = switch permission.aud {
        case .any: "any service"
        case let .service(did): did
        }
        return "Call \(methods) on \(service) as you"
    }

    private static func describe(_ permission: SpacePermission) -> String {
        let kind = permission.spaceType == .any ? "any space" : "spaces of type \(permission.spaceType.stringValue)"
        var parts: [String] = []
        if !permission.action.isEmpty {
            parts.append(prose(permission.action.map(\.rawValue)))
        }
        if !permission.manage.isEmpty {
            parts.append("manage (\(prose(permission.manage.map(\.rawValue))))")
        }
        return "\(prose(parts).capitalizedFirst) in \(kind)"
    }

    private static func describe(_ permission: BlobPermission) -> String {
        if permission.accept.contains(.any) { return "Upload files of any type" }
        return "Upload files of type \(prose(permission.accept.map(\.stringValue)))"
    }

    private static func describe(_ permission: AccountPermission) -> String {
        let verb = permission.action.contains(.manage) ? "Read and change" : "Read"
        return switch permission.attr {
        case .email: "\(verb) your account email address"
        case .repo: "\(verb) your whole repository, including importing a replacement"
        case .status: "\(verb) your account status, including deactivating it"
        }
    }

    private static func describe(_ permission: IdentityPermission) -> String {
        switch permission.attr {
        case .handle: "Change your handle"
        case .any: "Change your handle and your identity's signing keys and hosting server"
        }
    }

    private static func prose(_ items: [String]) -> String {
        switch items.count {
        case 0: ""
        case 1: items[0]
        case 2: "\(items[0]) and \(items[1])"
        default: items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
        }
    }
}

private extension String {
    var capitalizedFirst: String {
        guard let first else { return self }
        return first.uppercased() + dropFirst()
    }
}
