import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Parsed IPv4 address in network byte order (4 bytes).
public struct NetGuardIPv4Address: Equatable, Hashable, Sendable, CustomStringConvertible {
    public let bytes: [UInt8]

    /// Network-order 32-bit value in host byte order (`(b0 << 24) | (b1 << 16) | (b2 << 8) | b3`).
    public var hostOrderValue: UInt32 {
        guard bytes.count == 4 else {
            return 0
        }
        return (UInt32(bytes[0]) << 24)
            | (UInt32(bytes[1]) << 16)
            | (UInt32(bytes[2]) << 8)
            | UInt32(bytes[3])
    }

    public var description: String {
        guard bytes.count == 4 else {
            return "[invalid IPv4]"
        }
        return "\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])"
    }

    /// Parses dotted-quad, shorthand (1/2/3-part), octal (`0177.0.0.1`), and hexadecimal
    /// (`0x7f.1`, `0x7f000001`) IPv4 spellings consistently across Apple and Linux platforms
    /// without relying on platform-specific `inet_aton`.
    public init?(_ string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parsed = Self.parseBSDIPv4(trimmed)
        else {
            return nil
        }
        bytes = [
            UInt8((parsed >> 24) & 0xFF),
            UInt8((parsed >> 16) & 0xFF),
            UInt8((parsed >> 8) & 0xFF),
            UInt8(parsed & 0xFF),
        ]
    }

    /// Parses only canonical 4-octet decimal IPv4 literals (no octal/hex/shorthand).
    public static func parseStrictDottedQuad(_ string: String) -> NetGuardIPv4Address? {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else {
            return nil
        }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty,
                  part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  part.count == 1 || !part.hasPrefix("0"),
                  let value = UInt8(part)
            else {
                return nil
            }
            octets.append(value)
        }
        return NetGuardIPv4Address(bytes: octets)
    }

    public init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    public init(hostOrderValue: UInt32) {
        bytes = [
            UInt8((hostOrderValue >> 24) & 0xFF),
            UInt8((hostOrderValue >> 16) & 0xFF),
            UInt8((hostOrderValue >> 8) & 0xFF),
            UInt8(hostOrderValue & 0xFF),
        ]
    }

    private static func parseBSDIPv4(_ input: String) -> UInt32? {
        guard input.allSatisfy({
            ($0 >= "0" && $0 <= "9")
                || ($0 >= "a" && $0 <= "f")
                || ($0 >= "A" && $0 <= "F")
                || $0 == "." || $0 == "x" || $0 == "X"
        }) else {
            return nil
        }

        let parts = input.split(separator: ".", omittingEmptySubsequences: false)
        guard (1 ... 4).contains(parts.count) else {
            return nil
        }

        var values: [UInt64] = []
        values.reserveCapacity(parts.count)
        for part in parts {
            guard let parsed = parseBSDPart(part) else {
                return nil
            }
            values.append(parsed)
        }

        switch values.count {
        case 1:
            guard values[0] <= 0xFFFF_FFFF else {
                return nil
            }
            return UInt32(values[0])
        case 2:
            guard values[0] <= 0xFF, values[1] <= 0x00FF_FFFF else {
                return nil
            }
            return UInt32((values[0] << 24) | values[1])
        case 3:
            guard values[0] <= 0xFF, values[1] <= 0xFF, values[2] <= 0xFFFF else {
                return nil
            }
            return UInt32((values[0] << 24) | (values[1] << 16) | values[2])
        case 4:
            guard values[0] <= 0xFF, values[1] <= 0xFF, values[2] <= 0xFF, values[3] <= 0xFF else {
                return nil
            }
            return UInt32((values[0] << 24) | (values[1] << 16) | (values[2] << 8) | values[3])
        default:
            return nil
        }
    }

    private static func parseBSDPart(_ part: Substring) -> UInt64? {
        guard !part.isEmpty else {
            return nil
        }
        if part.hasPrefix("0x") || part.hasPrefix("0X") {
            let digits = part.dropFirst(2)
            guard !digits.isEmpty,
                  digits.allSatisfy({
                      ($0 >= "0" && $0 <= "9")
                          || ($0 >= "a" && $0 <= "f")
                          || ($0 >= "A" && $0 <= "F")
                  })
            else {
                return nil
            }
            return UInt64(digits, radix: 16)
        }
        if part.hasPrefix("0"), part.count > 1 {
            guard part.allSatisfy({ $0 >= "0" && $0 <= "7" }) else {
                return nil
            }
            return UInt64(part, radix: 8)
        }
        guard part.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
            return nil
        }
        return UInt64(part, radix: 10)
    }
}

/// Parsed IPv6 address in network byte order (16 bytes).
public struct NetGuardIPv6Address: Equatable, Hashable, Sendable, CustomStringConvertible {
    public let bytes: [UInt8]

    public var data: Data {
        Data(bytes)
    }

    public var description: String {
        guard bytes.count == 16 else {
            return "[invalid IPv6]"
        }
        var raw = in6_addr()
        bytes.withUnsafeBytes { source in
            withUnsafeMutableBytes(of: &raw) { destination in
                destination.copyBytes(from: source)
            }
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &raw, &buffer, socklen_t(buffer.count)) != nil else {
            return "[invalid IPv6]"
        }
        return String(
            decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
    }

    /// Parses an IPv6 literal, stripping optional `[...]` brackets and `%zone` suffixes.
    public init?(_ string: String) {
        var host = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("["), host.hasSuffix("]"), host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        if let zoneIndex = host.firstIndex(of: "%") {
            host = String(host[..<zoneIndex])
        }
        guard host.contains(":") else {
            return nil
        }
        var address = in6_addr()
        guard host.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else {
            return nil
        }
        bytes = withUnsafeBytes(of: &address) { Array($0) }
    }

    public init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    public init?(data: Data) {
        guard data.count == 16 else {
            return nil
        }
        bytes = [UInt8](data)
    }
}

/// A resolved IPv4 or IPv6 address returned by DNS or parsed from a literal.
public enum NetGuardResolvedAddress: Equatable, Hashable, Sendable, CustomStringConvertible {
    // swiftlint:disable:next identifier_name
    case v4(NetGuardIPv4Address)
    // swiftlint:disable:next identifier_name
    case v6(NetGuardIPv6Address)

    /// Parses a textual IPv4 or IPv6 literal (stripping optional `[...]` brackets and `%zone` suffixes).
    public init?(literal: String) {
        guard let parsed = NetGuardAddressPolicy.parseResolvedAddress(literal) else {
            return nil
        }
        self = parsed
    }

    public var bytes: [UInt8] {
        switch self {
        case let .v4(address):
            address.bytes
        case let .v6(address):
            address.bytes
        }
    }

    public var description: String {
        switch self {
        case let .v4(address):
            address.description
        case let .v6(address):
            address.description
        }
    }

    /// True for `127.0.0.0/8` and `::1`.
    public var isLoopback: Bool {
        switch self {
        case let .v4(address):
            NetGuardAddressPolicy.isLoopbackIPv4(address.bytes)
        case let .v6(address):
            NetGuardAddressPolicy.isLoopbackIPv6(address.bytes)
        }
    }

    /// True when the address is globally routable under the default strict policy.
    public var isPublic: Bool {
        NetGuardAddressPolicy.isPublicAddress(self)
    }

    /// True when the address is globally routable under `ipv6Policy`.
    public func isPublic(ipv6Policy: NetGuardIPv6Policy) -> Bool {
        NetGuardAddressPolicy.isPublicAddress(self, ipv6Policy: ipv6Policy)
    }
}
