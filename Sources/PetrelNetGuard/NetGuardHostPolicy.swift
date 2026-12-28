import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

public extension NetGuardAddressPolicy {
    /// True when `rawHost` names the device, a local/single-label host, or a non-public literal.
    static func isBlockedHostName(
        _ rawHost: String,
        ipv6Policy: NetGuardIPv6Policy = .strictGlobalUnicast
    ) -> Bool {
        var host = rawHost.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]"), host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else {
            return true
        }
        if let ipv6 = NetGuardIPv6Address(host) {
            return !isPublicIPv6(ipv6.bytes, policy: ipv6Policy)
        }
        if let ipv4 = NetGuardIPv4Address(host) {
            return !isPublicIPv4(ipv4.bytes)
        }
        if host.contains(":") || host.contains("%") {
            return true
        }
        guard host.contains(".") else {
            return true
        }
        return blockedLocalHosts.contains(host) || blockedLocalSuffixes.contains { host.hasSuffix($0) }
    }

    /// True when `bytes` is a 4-byte IPv4 address in `127.0.0.0/8`.
    static func isLoopbackIPv4(_ bytes: [UInt8]) -> Bool {
        bytes.count == 4 && bytes[0] == 127
    }

    /// True when `hostOrder` is an IPv4 address in `127.0.0.0/8`.
    static func isLoopbackIPv4(_ hostOrder: UInt32) -> Bool {
        (hostOrder >> 24) == 127
    }

    /// True when `bytes` is the 16-byte IPv6 loopback address `::1`.
    static func isLoopbackIPv6(_ bytes: [UInt8]) -> Bool {
        bytes.count == 16 && bytes[0 ..< 15].allSatisfy { $0 == 0 } && bytes[15] == 1
    }

    /// True for canonical loopback hostnames/literals (`localhost`, `127.0.0.1`, `::1`, `[::1]`).
    static func isCanonicalLoopbackHost(_ host: String) -> Bool {
        let normalized = host.lowercased()
        return normalized == "localhost"
            || normalized == "127.0.0.1"
            || normalized == "::1"
            || normalized == "[::1]"
    }

    /// True when `host` names any loopback target: `localhost` (including trailing-dot FQDNs and
    /// `.localhost` subdomains), `127.0.0.0/8`, `::1`, IPv4-mapped/translated loopback IPv6,
    /// or deprecated IPv4-compatible `::127.0.0.0/104`.
    static func isLoopbackHostOrAddress(_ host: String) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else {
            return false
        }
        let unbracketed = trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count >= 2
            ? String(trimmed.dropFirst().dropLast())
            : trimmed
        var bareHost = unbracketed
        while bareHost.hasSuffix(".") {
            bareHost.removeLast()
        }
        if bareHost == "localhost" || bareHost.hasSuffix(".localhost") {
            return true
        }
        let normalized = normalizeIPv4MappedIPv6(unbracketed, includeTransitions: true)
        if let ipv6 = NetGuardIPv6Address(normalized) {
            let isV6Loopback = isLoopbackIPv6(ipv6.bytes)
            let isV4CompatLoopback = ipv6.bytes[0 ..< 12].allSatisfy { $0 == 0 } && ipv6.bytes[12] == 127
            return isV6Loopback || isV4CompatLoopback
        }
        if let ipv4 = NetGuardIPv4Address(normalized) {
            return isLoopbackIPv4(ipv4.bytes)
        }
        return false
    }

    /// True when `host` is a loopback target that must be rejected under `allowLoopback`.
    static func isDisallowedLoopbackHost(_ host: String, allowLoopback: Bool) -> Bool {
        if isCanonicalLoopbackHost(host) {
            return !allowLoopback
        }
        return isLoopbackHostOrAddress(host)
    }

    /// True when `address` is a valid IPv4 address contained in `cidr` (e.g. `"10.0.0.0/8"`).
    static func isInIPv4CIDR(_ address: String, cidr: String) -> Bool {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2,
              let cidrIP = NetGuardIPv4Address(String(parts[0])),
              let prefixLength = UInt8(String(parts[1])),
              prefixLength <= 32,
              let ip = NetGuardIPv4Address(address)
        else {
            return false
        }
        let fullBytes = Int(prefixLength) / 8
        let remainingBits = Int(prefixLength) % 8
        for idx in 0 ..< fullBytes where cidrIP.bytes[idx] != ip.bytes[idx] {
            return false
        }
        if remainingBits > 0, fullBytes < 4 {
            let mask = UInt8.max << (8 - remainingBits)
            if (cidrIP.bytes[fullBytes] & mask) != (ip.bytes[fullBytes] & mask) {
                return false
            }
        }
        return true
    }
}

/// First-party host exemptions for app-configured `https`/`wss` DNS backends.
/// Never covers cleartext origins, IP literals, or `localhost`.
public enum NetGuardFirstPartyExemption {
    public static func hosts(forFirstPartyOrigin origin: URL?) -> Set<String> {
        guard let origin,
              origin.scheme?.lowercased() == "https",
              let host = origin.host?.lowercased(),
              isDNSName(host)
        else {
            return []
        }
        return [host]
    }

    public static func covers(_ url: URL?, hosts: Set<String>) -> Bool {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "wss"
        else {
            return false
        }
        return covers(host: url.host, hosts: hosts)
    }

    public static func covers(host: String?, hosts: Set<String>) -> Bool {
        guard !hosts.isEmpty,
              let host = host?.lowercased(),
              isDNSName(host)
        else {
            return false
        }
        return hosts.contains(host)
    }

    private static func isDNSName(_ host: String) -> Bool {
        guard !host.isEmpty,
              host != "localhost",
              !host.contains(":"),
              let lastLabel = host.split(separator: ".", omittingEmptySubsequences: false).last,
              let first = lastLabel.unicodeScalars.first
        else {
            return false
        }
        return ("a" ... "z").contains(first)
    }
}

/// One network transaction's connected peer, as `URLSessionTaskMetrics` reports it.
public struct NetGuardPeerObservation: Sendable, Equatable {
    public let isProxyConnection: Bool
    public let remoteAddress: String?

    public init(isProxyConnection: Bool, remoteAddress: String?) {
        self.isProxyConnection = isProxyConnection
        self.remoteAddress = remoteAddress
    }

    @Sendable public static func observations(from metrics: URLSessionTaskMetrics) -> [NetGuardPeerObservation] {
        #if canImport(Darwin)
            metrics.transactionMetrics
                .filter { $0.resourceFetchType == .networkLoad }
                .map { NetGuardPeerObservation(isProxyConnection: $0.isProxyConnection, remoteAddress: $0.remoteAddress) }
        #else
            metrics.transactionMetrics
                .filter { $0.resourceFetchType == .networkLoad }
                .map { NetGuardPeerObservation(isProxyConnection: $0.isProxyConnection, remoteAddress: nil) }
        #endif
    }

    /// True when at least one connection was made and every one reached a public address.
    public static func allPublic(
        _ peers: [NetGuardPeerObservation],
        ipv6Policy: NetGuardIPv6Policy = .strictGlobalUnicast
    ) -> Bool {
        guard !peers.isEmpty else {
            return false
        }
        return peers.allSatisfy { peer in
            if peer.isProxyConnection {
                return true
            }
            guard let address = peer.remoteAddress, !address.isEmpty else {
                return false
            }
            return NetGuardAddressPolicy.isPublicAddressString(address, ipv6Policy: ipv6Policy)
        }
    }
}

/// Extracts connected peer observations from `URLSessionTaskMetrics`.
public typealias NetGuardPeerObserver = @Sendable (URLSessionTaskMetrics) -> [NetGuardPeerObservation]
