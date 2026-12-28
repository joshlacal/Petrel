import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Synchronous DNS resolver returning all resolved addresses for a host name.
public typealias NetGuardSyncResolver = @Sendable (String) throws -> [NetGuardResolvedAddress]

/// Asynchronous DNS resolver returning all resolved addresses for a host name.
public typealias NetGuardAsyncResolver = @Sendable (String) async throws -> [NetGuardResolvedAddress]

/// Errors produced by `PetrelNetGuard` host validation and DNS resolution.
public enum NetGuardError: Error, Equatable, Sendable {
    case missingHost
    case blockedHost(String)
    case unresolvableHost
}

/// Errors produced when blocking `getaddrinfo` concurrency admission is saturated.
public enum NetGuardDNSAdmissionError: Error, Equatable, Sendable {
    case capacityExhausted
}

/// Bounds blocking `getaddrinfo` work independently of async request cancellation.
/// A timed-out caller cannot cancel the libc call, so its lease is released only when
/// that blocking operation actually returns.
public final class NetGuardBlockingDNSAdmission: @unchecked Sendable {
    public static let shared = NetGuardBlockingDNSAdmission(maximumOutstanding: 4)

    private let lock = NSLock()
    private let maximumOutstanding: Int
    private var outstanding = 0

    public init(maximumOutstanding: Int) {
        precondition(maximumOutstanding > 0)
        self.maximumOutstanding = maximumOutstanding
    }

    public func acquire() throws -> NetGuardBlockingDNSLease {
        lock.lock()
        guard outstanding < maximumOutstanding else {
            lock.unlock()
            throw NetGuardDNSAdmissionError.capacityExhausted
        }
        outstanding += 1
        lock.unlock()
        return NetGuardBlockingDNSLease(admission: self)
    }

    fileprivate func release() {
        lock.lock()
        precondition(outstanding > 0)
        outstanding -= 1
        lock.unlock()
    }

    public var outstandingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return outstanding
    }
}

public final class NetGuardBlockingDNSLease: @unchecked Sendable {
    private let lock = NSLock()
    private var admission: NetGuardBlockingDNSAdmission?

    fileprivate init(admission: NetGuardBlockingDNSAdmission) {
        self.admission = admission
    }

    public func release() {
        lock.lock()
        let held = admission
        admission = nil
        lock.unlock()
        held?.release()
    }

    deinit {
        release()
    }
}

/// Cross-platform `getaddrinfo` DNS resolver supporting both async and synchronous callers.
public enum NetGuardDNSResolver {
    private static let dnsQueue = DispatchQueue(
        label: "petrel.netguard.dns",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Blocking `getaddrinfo` lookup. Callers run it off the main thread.
    @Sendable public static func systemResolveSync(_ host: String) throws -> [NetGuardResolvedAddress] {
        try systemResolveSync(host, flags: 0)
    }

    /// Blocking `getaddrinfo` lookup with custom `ai_flags` (for example `AI_ADDRCONFIG`).
    public static func systemResolveSync(
        _ host: String,
        flags: Int32
    ) throws -> [NetGuardResolvedAddress] {
        var hints = addrinfo()
        hints.ai_flags = flags
        hints.ai_family = AF_UNSPEC
        #if os(Linux)
            hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
            hints.ai_socktype = SOCK_STREAM
        #endif
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else {
            throw NetGuardError.unresolvableHost
        }
        defer { freeaddrinfo(first) }
        return extractAddresses(from: first)
    }

    /// Non-blocking `getaddrinfo` lookup dispatched onto a background GCD queue.
    @Sendable public static func systemResolve(_ host: String) async throws -> [NetGuardResolvedAddress] {
        try await systemResolve(host, flags: 0, admission: nil)
    }

    /// Non-blocking `getaddrinfo` lookup with optional `ai_flags` and concurrency admission control.
    public static func systemResolve(
        _ host: String,
        flags: Int32 = 0,
        admission: NetGuardBlockingDNSAdmission? = nil
    ) async throws -> [NetGuardResolvedAddress] {
        let lease = try admission?.acquire()
        return try await withCheckedThrowingContinuation { continuation in
            dnsQueue.async {
                defer { lease?.release() }
                continuation.resume(with: Result { try systemResolveSync(host, flags: flags) })
            }
        }
    }

    /// Resolves `host` synchronously and throws unless every returned address is public under `ipv6Policy`.
    /// Literal addresses (including octal/hex/shorthand IPv4 spellings) are judged before calling `resolver`.
    public static func validateResolvedHostSync(
        _ host: String,
        ipv6Policy: NetGuardIPv6Policy = .strictGlobalUnicast,
        resolver: NetGuardSyncResolver = systemResolveSync
    ) throws {
        let name = stripBrackets(host)
        if let literal = NetGuardAddressPolicy.parseAddress(name) {
            guard NetGuardAddressPolicy.isPublicAddress(literal, ipv6Policy: ipv6Policy) else {
                throw NetGuardError.blockedHost(host)
            }
            return
        }
        let addresses = try resolver(name)
        guard !addresses.isEmpty else {
            throw NetGuardError.unresolvableHost
        }
        guard addresses.allSatisfy({ $0.isPublic(ipv6Policy: ipv6Policy) }) else {
            throw NetGuardError.blockedHost(host)
        }
    }

    /// Resolves `host` asynchronously and throws unless every returned address is public under `ipv6Policy`.
    /// Literal addresses (including octal/hex/shorthand IPv4 spellings) are judged before calling `resolver`.
    public static func validateResolvedHost(
        _ host: String,
        ipv6Policy: NetGuardIPv6Policy = .strictGlobalUnicast,
        resolver: NetGuardAsyncResolver = systemResolve
    ) async throws {
        let name = stripBrackets(host)
        if let literal = NetGuardAddressPolicy.parseAddress(name) {
            guard NetGuardAddressPolicy.isPublicAddress(literal, ipv6Policy: ipv6Policy) else {
                throw NetGuardError.blockedHost(host)
            }
            return
        }
        let addresses = try await resolver(name)
        guard !addresses.isEmpty else {
            throw NetGuardError.unresolvableHost
        }
        guard addresses.allSatisfy({ $0.isPublic(ipv6Policy: ipv6Policy) }) else {
            throw NetGuardError.blockedHost(host)
        }
    }

    /// `timeout` as a delay `DispatchTime` can hold: negative and NaN become 0, and anything
    /// longer than a day (including infinity) becomes a day.
    public static func boundedSeconds(_ timeout: TimeInterval) -> TimeInterval {
        guard timeout.isFinite else {
            return timeout > 0 ? 86400 : 0
        }
        return min(max(0, timeout), 86400)
    }

    /// Seconds left of `total` after `elapsedNanoseconds`, never negative.
    public static func remainingBudget(total: TimeInterval, elapsedNanoseconds: UInt64) -> TimeInterval {
        max(0, total - TimeInterval(elapsedNanoseconds) / 1_000_000_000)
    }

    private static func stripBrackets(_ host: String) -> String {
        if host.hasPrefix("["), host.hasSuffix("]"), host.count >= 2 {
            return String(host.dropFirst().dropLast())
        }
        return host
    }

    private static func extractAddresses(from first: UnsafeMutablePointer<addrinfo>) -> [NetGuardResolvedAddress] {
        var addresses: [NetGuardResolvedAddress] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let entry = cursor {
            if let sockaddr = entry.pointee.ai_addr, let parsed = parseSockaddr(sockaddr) {
                addresses.append(parsed)
            }
            cursor = entry.pointee.ai_next
        }
        return addresses
    }

    private static func parseSockaddr(_ sockaddr: UnsafeMutablePointer<sockaddr>) -> NetGuardResolvedAddress? {
        switch Int32(sockaddr.pointee.sa_family) {
        case AF_INET:
            let bytes = sockaddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) }
            }
            return .v4(NetGuardIPv4Address(bytes: bytes))
        case AF_INET6:
            let bytes = sockaddr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }
            }
            return .v6(NetGuardIPv6Address(bytes: bytes))
        default:
            return nil
        }
    }
}
