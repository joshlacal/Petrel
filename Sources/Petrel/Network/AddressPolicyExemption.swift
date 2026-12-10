import Foundation

/// Which hosts are exempt from the private/reserved address policy.
///
/// Petrel refuses a connection whose host resolves to, or connects through, a private or
/// reserved address. That protects requests to hosts that arrive from outside the app: a
/// handle's PDS, a DID document's service endpoint, a redirect target. A host of that kind
/// could be pointed at the device's own network to reach something it should not.
///
/// A host the app itself names as its backend is a different case. Its name is not
/// attacker-chosen, and the connection is authenticated by TLS for that name, so a forged DNS
/// answer cannot impersonate it. Applying the address policy to it only breaks networks where
/// name resolution is intercepted on purpose: proxy and VPN apps that answer every lookup with
/// a placeholder in `198.18.0.0/15`, or that route traffic through a loopback proxy.
///
/// An exemption is a set of lowercased hostnames. It is only ever built from configuration the
/// app supplies (see ``GatewayConfiguration``); nothing read from the network adds to it. It
/// applies to `https` and `wss` URLs only, and never to an IP literal or `localhost`.
package enum AddressPolicyExemption {
    /// The exemption for an origin the app names as its own backend: the origin's hostname.
    ///
    /// Empty unless the origin is `https` and names its host by DNS name. A cleartext origin
    /// has no TLS identity to rely on, and an IP literal is an address, not a name, so both
    /// stay under the address policy.
    package static func hosts(forFirstPartyOrigin origin: URL) -> Set<String> {
        guard origin.scheme?.lowercased() == "https",
              let host = origin.host?.lowercased(),
              isDNSName(host)
        else {
            return []
        }
        return [host]
    }

    /// Whether `url` is an `https` or `wss` URL on one of `hosts`.
    package static func covers(_ url: URL?, hosts: Set<String>) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "wss" else {
            return false
        }
        return covers(host: url.host, hosts: hosts)
    }

    /// Whether `host` is one of `hosts`. Callers that hold a URL use ``covers(_:hosts:)``,
    /// which also checks the scheme.
    package static func covers(host: String?, hosts: Set<String>) -> Bool {
        guard !hosts.isEmpty, let host = host?.lowercased(), isDNSName(host) else {
            return false
        }
        return hosts.contains(host)
    }

    /// Whether `host` is a DNS name, as opposed to `localhost` or any spelling of an address.
    ///
    /// The last label must start with a letter. That excludes dotted, decimal and hexadecimal
    /// address spellings (`10.0.0.1`, `2130706433`, `0x7f.1`), all of which a resolver reads
    /// as addresses; no top-level domain starts with a digit.
    private static func isDNSName(_ host: String) -> Bool {
        guard !host.isEmpty, host != "localhost", !host.contains(":"), let lastLabel = host.split(separator: ".", omittingEmptySubsequences: false).last,
              let first = lastLabel.unicodeScalars.first
        else {
            return false
        }
        return ("a" ... "z").contains(first)
    }
}
