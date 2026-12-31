//
//  IPAddress.swift
//  Petrel
//
//  Created by Josh LaCalamito on 9/16/24.
//

import Foundation
import PetrelNetGuard

package struct IPAddress: Sendable {
    package let address: String

    package init?(_ address: String) {
        let addr = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isValidIPv4(addr) || Self.isValidIPv6(addr) {
            self.address = addr
        } else {
            return nil
        }
    }

    /// The 16 bytes of an IPv6 address in any textual form, or `nil` when the string is not an
    /// IPv6 address. A zone suffix (`%en0`) is ignored.
    static func ipv6Bytes(_ string: String) -> [UInt8]? {
        NetGuardIPv6Address(string)?.bytes
    }

    /// Replaces an IPv6 address that embeds an IPv4 address (IPv4-mapped, NAT64, 6to4) with that
    /// IPv4 address, e.g. `::ffff:7f00:1` -> `127.0.0.1`. Other strings are returned unchanged.
    package static func normalizeIPv4MappedIPv6(_ ip: String) -> String {
        NetGuardAddressPolicy.normalizeIPv4MappedIPv6(ip, includeTransitions: true)
    }

    package static func isPrivateOrReservedAddress(_ ip: String) -> Bool {
        !NetGuardAddressPolicy.isPublicAddressString(ip, ipv6Policy: .allowEmbeddedIPv4Transitions)
    }

    func isInRange(_ cidr: String) -> Bool {
        NetGuardAddressPolicy.isInIPv4CIDR(address, cidr: cidr)
    }

    static func isValidIPv4(_ string: String) -> Bool {
        NetGuardIPv4Address.parseStrictDottedQuad(string) != nil
    }

    static func isValidIPv6(_ string: String) -> Bool {
        NetGuardIPv6Address(string) != nil
    }

    /// Whether a host name or IP literal (optionally bracketed) refers to any loopback target:
    /// `localhost` (including trailing-dot FQDNs and `.localhost` subdomains), any IPv4 address
    /// in `127.0.0.0/8`, IPv6 `::1` in any textual form, IPv4-mapped/translated loopback IPv6
    /// addresses (e.g. `[::ffff:127.0.0.1]`), or deprecated IPv4-compatible `::127.0.0.0/104`.
    package static func isLoopbackHostOrAddress(_ host: String) -> Bool {
        NetGuardAddressPolicy.isLoopbackHostOrAddress(host)
    }

    /// Returns `true` when `host` is a loopback host/address that must be rejected under
    /// `allowLoopback`: any loopback target when `allowLoopback` is `false`, and any
    /// non-canonical loopback variant (e.g. `127.0.0.2`, `[::ffff:127.0.0.1]`, `localhost.`)
    /// even when `allowLoopback` is `true`.
    package static func isDisallowedLoopbackHost(_ host: String, allowLoopback: Bool) -> Bool {
        NetGuardAddressPolicy.isDisallowedLoopbackHost(host, allowLoopback: allowLoopback)
    }
}
