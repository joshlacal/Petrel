import Foundation
import PetrelNetGuard

/// Decides whether an authorization server may open an outbound connection
/// to an IP address.
///
/// Delegates to `PetrelNetGuard.NetGuardAddressPolicy` under `.strictGlobalUnicast`.
public enum OAuthPublicAddressPolicy {
    /// Network-order IPv4. Denies all IANA special-purpose non-global ranges.
    public static func isPublicInternetAddress(ipv4 value: UInt32) -> Bool {
        NetGuardAddressPolicy.isPublicIPv4(value)
    }

    /// Sixteen network-order IPv6 bytes. Enforces strict `2000::/3` global-unicast allowlist.
    public static func isPublicInternetAddress(ipv6 bytes: Data) -> Bool {
        NetGuardAddressPolicy.isPublicIPv6([UInt8](bytes), policy: .strictGlobalUnicast)
    }

    /// True when the whole 16-byte address is loopback (`::1`).
    public static func isLoopback(ipv6 bytes: Data) -> Bool {
        NetGuardAddressPolicy.isLoopbackIPv6([UInt8](bytes))
    }

    /// True when the network-order IPv4 value is in 127.0.0.0/8.
    public static func isLoopback(ipv4 value: UInt32) -> Bool {
        NetGuardAddressPolicy.isLoopbackIPv4(value)
    }
}
