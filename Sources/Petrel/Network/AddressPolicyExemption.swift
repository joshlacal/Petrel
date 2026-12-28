import Foundation
import PetrelNetGuard

/// Which hosts are exempt from the private/reserved address policy.
///
/// Delegates to ``NetGuardFirstPartyExemption`` in `PetrelNetGuard`.
package enum AddressPolicyExemption {
    /// The exemption for an origin the app names as its own backend: the origin's hostname.
    package static func hosts(forFirstPartyOrigin origin: URL) -> Set<String> {
        NetGuardFirstPartyExemption.hosts(forFirstPartyOrigin: origin)
    }

    /// Whether `url` is an `https` or `wss` URL on one of `hosts`.
    package static func covers(_ url: URL?, hosts: Set<String>) -> Bool {
        NetGuardFirstPartyExemption.covers(url, hosts: hosts)
    }

    /// Whether `host` is one of `hosts`. Callers that hold a URL use ``covers(_:hosts:)``,
    /// which also checks the scheme.
    package static func covers(host: String?, hosts: Set<String>) -> Bool {
        NetGuardFirstPartyExemption.covers(host: host, hosts: hosts)
    }
}
