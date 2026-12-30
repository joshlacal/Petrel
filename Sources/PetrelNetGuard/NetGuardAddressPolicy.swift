import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Controls how IPv6 special-purpose and transition prefixes are classified.
public enum NetGuardIPv6Policy: Equatable, Hashable, Sendable {
    /// Strict global-unicast server policy (`2000::/3` allowlist, unwrapping only `::ffff:0:0/96`
    /// IPv4-mapped addresses, and denying `2001::/23`, `2001:db8::/32`, `2002::/16`, `3fff::/20`,
    /// `64:ff9b::/96`, `64:ff9b:1::/48`, `100::/64`, and SIIT `::ffff:0:0:0/96`).
    case strictGlobalUnicast

    /// Client transition policy that unwraps IPv4-mapped (`::ffff:0:0/96`), NAT64 well-known
    /// (`64:ff9b::/96`), and 6to4 (`2002::/16`) addresses to judge their embedded IPv4 address,
    /// while blocking all other IANA special-purpose ranges (`::/96`, SIIT `::ffff:0:0:0/96`,
    /// `64:ff9b:1::/48`, `100::/64`, `2001::/32`, `2001:db8::/32`, `3fff::/20`, `fc00::/7`,
    /// `fe80::/10`, `fec0::/10`, `ff00::/8`).
    case allowEmbeddedIPv4Transitions
}

/// Explicit, exact-address allowlist escape hatch for controlled lab or private deployments.
public struct NetGuardAddressAllowlist: Equatable, Hashable, Sendable {
    public let addresses: Set<NetGuardResolvedAddress>

    public init(addresses: Set<NetGuardResolvedAddress> = []) {
        self.addresses = addresses
    }

    public func contains(_ address: NetGuardResolvedAddress) -> Bool {
        addresses.contains(address)
    }
}

/// Configures whether canonical loopback destinations (`localhost`, `127.0.0.1`, `::1`) are allowed.
public struct NetGuardLoopbackPolicy: Equatable, Hashable, Sendable {
    public let allowsLoopback: Bool

    public static let disabled = NetGuardLoopbackPolicy(allowsLoopback: false)
    public static let enabled = NetGuardLoopbackPolicy(allowsLoopback: true)

    public init(allowsLoopback: Bool) {
        self.allowsLoopback = allowsLoopback
    }

    public func isDisallowedLoopbackHost(_ host: String) -> Bool {
        NetGuardAddressPolicy.isDisallowedLoopbackHost(host, allowLoopback: allowsLoopback)
    }
}

/// Canonical IANA special-purpose IPv4/IPv6 classifier and local hostname blocklist.
public enum NetGuardAddressPolicy {
    public static let blockedLocalHosts: Set<String> = [
        "localhost", "local", "internal", "intranet", "lan", "home", "corp", "localdomain", "home.arpa",
    ]
    public static let blockedLocalSuffixes: [String] = [
        ".localhost", ".local", ".internal", ".intranet", ".lan", ".home", ".corp", ".home.arpa", ".localdomain",
    ]

    /// Parses an IPv4 or IPv6 literal (stripping optional `[...]` brackets and `%zone` suffixes).
    public static func parseResolvedAddress(_ address: String) -> NetGuardResolvedAddress? {
        var literal = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if literal.hasPrefix("["), literal.hasSuffix("]"), literal.count >= 2 {
            literal = String(literal.dropFirst().dropLast())
        }
        if let zoneIndex = literal.firstIndex(of: "%") {
            literal = String(literal[..<zoneIndex])
        }
        guard !literal.isEmpty else {
            return nil
        }
        if let ipv6 = NetGuardIPv6Address(literal) {
            return .v6(ipv6)
        }
        if let ipv4 = NetGuardIPv4Address(literal) {
            return .v4(ipv4)
        }
        return nil
    }

    /// Parses an IPv4 (4 bytes) or IPv6 (16 bytes) address literal (optionally bracketed or with `%zone`).
    public static func parseAddress(_ address: String) -> [UInt8]? {
        parseResolvedAddress(address)?.bytes
    }

    /// Extracts an embedded IPv4 address from IPv4-mapped (`::ffff:0:0/96`), and optionally
    /// NAT64 (`64:ff9b::/96`) and 6to4 (`2002::/16`).
    public static func embeddedIPv4(
        in bytes: [UInt8],
        includeTransitions: Bool = true
    ) -> NetGuardIPv4Address? {
        guard bytes.count == 16 else {
            return nil
        }
        // IPv4-mapped (::ffff:0:0/96)
        if bytes[0 ..< 10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
            return NetGuardIPv4Address(bytes: Array(bytes[12 ..< 16]))
        }
        guard includeTransitions else {
            return nil
        }
        // NAT64 well-known prefix (64:ff9b::/96)
        if hasPrefix(bytes, prefix: [0x00, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0], bitCount: 96) {
            return NetGuardIPv4Address(bytes: Array(bytes[12 ..< 16]))
        }
        // 6to4 (2002::/16) embeds IPv4 in bytes 2..<6
        if bytes[0] == 0x20, bytes[1] == 0x02 {
            return NetGuardIPv4Address(bytes: Array(bytes[2 ..< 6]))
        }
        return nil
    }

    /// Replaces an IPv6 address that embeds an IPv4 address with that dotted-quad IPv4 string,
    /// e.g. `::ffff:7f00:1` -> `127.0.0.1`. Other strings are returned unchanged.
    public static func normalizeIPv4MappedIPv6(
        _ ip: String,
        includeTransitions: Bool = true
    ) -> String {
        guard let ipv6 = NetGuardIPv6Address(ip),
              let embedded = embeddedIPv4(in: ipv6.bytes, includeTransitions: includeTransitions)
        else {
            return ip
        }
        return embedded.description
    }

    /// Extracts the bare IP literal from a `URLSessionTaskTransactionMetrics.remoteAddress` value.
    /// Strips `[...]` and `:port` from `[::1]:443` and `127.0.0.1:443` while keeping unbracketed
    /// IPv6 literals intact.
    public static func extractRemoteIPAddress(from remoteAddress: String) -> String {
        let trimmed = remoteAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), let closeBracket = trimmed.firstIndex(of: "]") {
            return String(trimmed[trimmed.index(after: trimmed.startIndex) ..< closeBracket])
        }
        if let firstColon = trimmed.firstIndex(of: ":"), firstColon == trimmed.lastIndex(of: ":") {
            return String(trimmed[..<firstColon])
        }
        return trimmed
    }

    /// True when `address` parses as a public unicast IPv4 or IPv6 literal under `ipv6Policy`.
    /// Defaults to `.strictGlobalUnicast`. Anything unparseable is treated as non-public.
    public static func isPublicAddressString(
        _ address: String,
        ipv6Policy: NetGuardIPv6Policy = .strictGlobalUnicast
    ) -> Bool {
        guard let bytes = parseAddress(address) else {
            return false
        }
        return isPublicAddress(bytes, ipv6Policy: ipv6Policy)
    }

    /// True for a public unicast resolved address under `ipv6Policy` (defaults to `.strictGlobalUnicast`).
    public static func isPublicAddress(
        _ address: NetGuardResolvedAddress,
        ipv6Policy: NetGuardIPv6Policy = .strictGlobalUnicast
    ) -> Bool {
        switch address {
        case let .v4(ipv4):
            isPublicIPv4(ipv4.bytes)
        case let .v6(ipv6):
            isPublicIPv6(ipv6.bytes, policy: ipv6Policy)
        }
    }

    /// True for a public unicast 4-byte IPv4 or 16-byte IPv6 address under `ipv6Policy`.
    public static func isPublicAddress(
        _ bytes: [UInt8],
        ipv6Policy: NetGuardIPv6Policy = .strictGlobalUnicast
    ) -> Bool {
        switch bytes.count {
        case 4:
            isPublicIPv4(bytes)
        case 16:
            isPublicIPv6(bytes, policy: ipv6Policy)
        default:
            false
        }
    }

    /// True for a public unicast IPv4 address in host byte order.
    public static func isPublicIPv4(_ hostOrder: UInt32) -> Bool {
        isPublicIPv4(NetGuardIPv4Address(hostOrderValue: hostOrder).bytes)
    }

    /// True for a public unicast IPv4 address (4 network-order bytes).
    /// Denies all IANA IPv4 Special-Purpose Address Registry non-global ranges, including
    /// `0.0.0.0/8`, `10.0.0.0/8`, `100.64.0.0/10`, `127.0.0.0/8`, `169.254.0.0/16`, `172.16.0.0/12`,
    /// `192.0.0.0/24`, `192.0.2.0/24`, `192.88.99.0/24`, `192.168.0.0/16`, `198.18.0.0/15`,
    /// `198.51.100.0/24`, `203.0.113.0/24`, `224.0.0.0/4`, and `240.0.0.0/4`.
    public static func isPublicIPv4(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else {
            return false
        }
        let first = bytes[0]
        let second = bytes[1]
        let third = bytes[2]
        if isPrivateOrScopedIPv4(first: first, second: second) {
            return false
        }
        return !isSpecialPurposeIPv4(first: first, second: second, third: third)
    }

    private static func isPrivateOrScopedIPv4(first: UInt8, second: UInt8) -> Bool {
        if first == 0 || first == 10 || first == 127 || first >= 224 {
            return true
        }
        if first == 100, (64 ... 127).contains(second) {
            return true
        }
        if first == 169, second == 254 {
            return true
        }
        if first == 172, (16 ... 31).contains(second) {
            return true
        }
        return first == 192 && second == 168
    }

    private static func isSpecialPurposeIPv4(first: UInt8, second: UInt8, third: UInt8) -> Bool {
        if first == 192, second == 0, third == 0 || third == 2 {
            return true
        }
        if first == 192, second == 88, third == 99 {
            return true
        }
        if first == 198, second == 18 || second == 19 {
            return true
        }
        if first == 198, second == 51, third == 100 {
            return true
        }
        return first == 203 && second == 0 && third == 113
    }

    /// True for a public unicast IPv6 address (16 network-order bytes) under `policy`
    /// (defaults to `.strictGlobalUnicast`).
    public static func isPublicIPv6(
        _ bytes: [UInt8],
        policy: NetGuardIPv6Policy = .strictGlobalUnicast
    ) -> Bool {
        guard bytes.count == 16 else {
            return false
        }
        switch policy {
        case .strictGlobalUnicast:
            if let mapped = embeddedIPv4(in: bytes, includeTransitions: false) {
                return isPublicIPv4(mapped.bytes)
            }
            // Global unicast is 2000::/3. Everything outside it is unspecified, loopback,
            // SIIT, NAT64, discard, ULA, link-local, multicast, or reserved.
            guard bytes[0] & 0xE0 == 0x20 else {
                return false
            }
            let deniedGlobalPrefixes: [([UInt8], Int)] = [
                ([0x20, 0x01, 0x00], 23), // IETF protocol assignments (includes 2001::/32 Teredo)
                ([0x20, 0x01, 0x0D, 0xB8], 32), // Documentation (RFC 3849)
                ([0x20, 0x02], 16), // 6to4
                ([0x3F, 0xFF, 0x00], 20), // Documentation (RFC 9637)
            ]
            return !deniedGlobalPrefixes.contains { hasPrefix(bytes, prefix: $0.0, bitCount: $0.1) }

        case .allowEmbeddedIPv4Transitions:
            if let embedded = embeddedIPv4(in: bytes, includeTransitions: true) {
                return isPublicIPv4(embedded.bytes)
            }
            return !isBlockedSpecialIPv6(bytes) && !isBlockedScopedIPv6(bytes)
        }
    }

    // MARK: - Private IPv6 Helpers

    private static func isBlockedSpecialIPv6(_ bytes: [UInt8]) -> Bool {
        // Unspecified (::), loopback (::1), and deprecated IPv4-compatible (::/96)
        if bytes[0 ..< 12].allSatisfy({ $0 == 0 }) {
            return true
        }
        // SIIT IPv4-translated (::ffff:0:0:0/96)
        if bytes[0 ..< 8].allSatisfy({ $0 == 0 }), bytes[8] == 0xFF, bytes[9] == 0xFF, bytes[10] == 0, bytes[11] == 0 {
            return true
        }
        // NAT64 local-use translation (64:ff9b:1::/48)
        if hasPrefix(bytes, prefix: [0x00, 0x64, 0xFF, 0x9B, 0x00, 0x01], bitCount: 48) {
            return true
        }
        // Discard-only prefix (100::/64)
        if bytes[0] == 0x01, bytes[1] == 0x00, bytes[2 ..< 8].allSatisfy({ $0 == 0 }) {
            return true
        }
        // Teredo (2001::/32)
        if bytes[0] == 0x20, bytes[1] == 0x01, bytes[2] == 0x00, bytes[3] == 0x00 {
            return true
        }
        // Documentation (2001:db8::/32 and 3fff::/20)
        if bytes[0] == 0x20, bytes[1] == 0x01, bytes[2] == 0x0D, bytes[3] == 0xB8 {
            return true
        }
        return hasPrefix(bytes, prefix: [0x3F, 0xFF, 0x00], bitCount: 20)
    }

    private static func isBlockedScopedIPv6(_ bytes: [UInt8]) -> Bool {
        // Unique local (fc00::/7)
        if (bytes[0] & 0xFE) == 0xFC {
            return true
        }
        // Link-local (fe80::/10) and deprecated site-local (fec0::/10)
        if bytes[0] == 0xFE, (bytes[1] & 0xC0) == 0x80 || (bytes[1] & 0xC0) == 0xC0 {
            return true
        }
        // Multicast (ff00::/8)
        return bytes[0] == 0xFF
    }

    private static func hasPrefix(
        _ address: [UInt8],
        prefix: [UInt8],
        bitCount: Int
    ) -> Bool {
        guard address.count == 16, bitCount >= 0, bitCount <= prefix.count * 8 else {
            return false
        }
        let wholeBytes = bitCount / 8
        for idx in 0 ..< wholeBytes where address[idx] != prefix[idx] {
            return false
        }
        let remainingBits = bitCount % 8
        guard remainingBits > 0 else {
            return true
        }
        let mask = UInt8.max << (8 - remainingBits)
        return (address[wholeBytes] & mask) == (prefix[wholeBytes] & mask)
    }
}
