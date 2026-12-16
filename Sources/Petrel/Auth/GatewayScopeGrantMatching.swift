import Foundation

/// Decides whether the scopes a gateway reports cover the scopes an upgrade asked for.
///
/// Scopes compare exactly, after applying the documented defaults for Spaces. A server replaces a
/// `space:` scope's own-account authority (`self`, the default when no `authority` is given)
/// with the account's DID in the token it issues, so a request for
/// `space:<type>?action=read` is granted as `space:<type>?action=read&authority=<did>`.
/// That grant is the request, for this account, and is accepted as covering it. Every
/// other difference (a reduced action set, a missing collection, another account's DID, a wildcard
/// authority the request did not name) is not a match.
public enum GatewayScopeGrantMatching {
    /// Whether `granted` covers every scope in `required` for `accountDID`.
    public static func grants(_ granted: Set<String>, coverAll required: Set<String>, accountDID: String) -> Bool {
        required.allSatisfy { grants(granted, cover: $0, accountDID: accountDID) }
    }

    /// Whether `granted` covers the single scope `required` for `accountDID`.
    public static func grants(_ granted: Set<String>, cover required: String, accountDID: String) -> Bool {
        if granted.contains(required) {
            return true
        }
        guard let wanted = canonicalSpaceScope(required, accountDID: accountDID) else {
            return false
        }
        return granted.contains { canonicalSpaceScope($0, accountDID: accountDID) == wanted }
    }

    /// Apply the same consent boundary at exchange and commit, including a recovered commit.
    /// The new scopes must have been requested explicitly. An unsolicited grant must never
    /// authorize dropping an old one. Compare the old grant using the account's canonical DID.
    static func requiredForUpgrade(
        prior: [String],
        requested: [String],
        replacements: [String: String],
        accountDID: String
    ) -> Set<String> {
        let explicit = Set(requested)
        let retired = Set(replacements.compactMap { explicit.contains($0.value) ? $0.key : nil })
        return explicit.union(prior.filter { !grants(retired, cover: $0, accountDID: accountDID) })
    }

    /// A `space:` scope as its type plus sorted parameters, with an absent or `self`
    /// authority written as `accountDID`. `nil` for any other scope, or one with a
    /// parameter that is not `name=value`.
    static func canonicalSpaceScope(_ scope: String, accountDID: String) -> String? {
        guard scope.hasPrefix("space:"), !accountDID.isEmpty else {
            return nil
        }
        let parts = scope.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let spaceType = String(parts[0])
        var parameters: [String] = []
        var hasAuthority = false
        var hasAction = false
        var hasSpaceKey = false
        if parts.count == 2 {
            for pair in parts[1].split(separator: "&", omittingEmptySubsequences: false) {
                let fields = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard fields.count == 2, !fields[0].isEmpty,
                      let value = String(fields[1]).removingPercentEncoding, !value.isEmpty,
                      !value.contains("&")
                else {
                    return nil
                }
                let name = String(fields[0])
                if name == "authority" {
                    guard !hasAuthority else { return nil }
                    hasAuthority = true
                    parameters.append("authority=\(value == "self" ? accountDID : value)")
                } else {
                    if name == "action" {
                        hasAction = true
                    }
                    if name == "skey" {
                        guard !hasSpaceKey else { return nil }
                        hasSpaceKey = true
                    }
                    parameters.append("\(name)=\(value)")
                }
            }
        }
        if !hasAuthority {
            parameters.append("authority=\(accountDID)")
        }
        // AT Protocol SpacePermission defaults. An explicit read_self action is narrower
        // than read, so never add defaults to a grant that already lists any action.
        if !hasAction {
            parameters += ["action=read", "action=create", "action=update", "action=delete"]
        }
        if !hasSpaceKey {
            parameters.append("skey=*")
        }
        return spaceType + "?" + parameters.sorted().joined(separator: "&")
    }
}
