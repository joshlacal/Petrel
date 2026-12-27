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
        guard AtprotoSyntax.isValidDID(accountDID),
              let parsed = try? SpacePermission.parse(required),
              let resolved = try? parsed.withResolvedAuthority(accountDID),
              let wanted = try? resolved.canonicalScopeString()
        else {
            return false
        }
        let grantedCanonical = Set(granted.compactMap { canonicalSpaceScope($0, accountDID: accountDID) })
        if grantedCanonical.contains(wanted) {
            return true
        }
        // Support `group-host`'s `separate_management` split: a combined `collection=` + `manage=`
        // request is covered when the grant holds both halves for the same resolved authority.
        let split = resolved.splitManagement()
        guard split.count == 2,
              let recordsCanonical = try? split[0].canonicalScopeString(),
              let manageNarrowCanonical = try? split[1].canonicalScopeString(),
              grantedCanonical.contains(recordsCanonical)
        else {
            return false
        }
        if grantedCanonical.contains(manageNarrowCanonical) {
            return true
        }
        let managePreservingAction = SpacePermission(
            spaceType: resolved.spaceType,
            authority: resolved.authority,
            skey: resolved.skey,
            collection: [],
            action: resolved.action,
            manage: resolved.manage
        )
        let manageFullCanonical = try? managePreservingAction.canonicalScopeString()
        if let manageFullCanonical, grantedCanonical.contains(manageFullCanonical) {
            return true
        }
        return false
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

    /// A `space:` scope as its canonical form with an absent or `self`
    /// authority resolved to `accountDID`. `nil` for any non-space scope,
    /// invalid syntax, or an invalid `accountDID`.
    static func canonicalSpaceScope(_ scope: String, accountDID: String) -> String? {
        guard AtprotoSyntax.isValidDID(accountDID),
              let parsed = try? SpacePermission.parse(scope),
              let resolved = try? parsed.withResolvedAuthority(accountDID)
        else {
            return nil
        }
        return try? resolved.canonicalScopeString()
    }
}
