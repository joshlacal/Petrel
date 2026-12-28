import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// How `NetGuardBoundedSession` handles responses exceeding `maximumBytes`.
public enum NetGuardOversizeBehavior: Equatable, Sendable {
    /// Abort the transfer and throw `NetGuardHTTPFetchError.tooLarge(limit:)`.
    case fail
    /// Stop reading at the cap and return the prefix, marked as truncated.
    case truncate
}

/// How `NetGuardBoundedSession` handles HTTP `3xx` redirect responses.
public enum NetGuardRedirectPolicy: Sendable {
    /// Refuse all redirects and return the `3xx` `HTTPURLResponse` to the caller.
    case stopAndReturnResponse
    /// Follow up to `maxRedirects` hops, validating each hop asynchronously and stripping
    /// `Authorization` and `Cookie` headers before following.
    case follow(maxRedirects: Int, validateHop: @Sendable (URL) async throws -> URL)
}

/// Per-request enforcement policy for `NetGuardBoundedSession`.
public struct NetGuardHTTPRequestPolicy: Sendable {
    public var maximumBytes: Int
    public var oversizeBehavior: NetGuardOversizeBehavior
    public var redirectPolicy: NetGuardRedirectPolicy
    public var requireSuccessStatus: Bool
    public var acceptedMIMETypes: Set<String>
    public var acceptedMIMEPrefixes: [String]
    public var assumedMIMEType: String
    /// Optional wall-clock limit covering DNS resolution, redirects, and body transfer.
    public var totalTimeout: TimeInterval?
    /// App-configured first-party `https`/`wss` hosts exempt from resolved-DNS and peer checks.
    public var exemptHosts: Set<String>

    public init(
        maximumBytes: Int,
        oversizeBehavior: NetGuardOversizeBehavior = .fail,
        redirectPolicy: NetGuardRedirectPolicy = .stopAndReturnResponse,
        requireSuccessStatus: Bool = false,
        acceptedMIMETypes: Set<String> = [],
        acceptedMIMEPrefixes: [String] = [],
        assumedMIMEType: String = "application/octet-stream",
        totalTimeout: TimeInterval? = nil,
        exemptHosts: Set<String> = []
    ) {
        self.maximumBytes = maximumBytes
        self.oversizeBehavior = oversizeBehavior
        self.redirectPolicy = redirectPolicy
        self.requireSuccessStatus = requireSuccessStatus
        self.acceptedMIMETypes = acceptedMIMETypes
        self.acceptedMIMEPrefixes = acceptedMIMEPrefixes
        self.assumedMIMEType = assumedMIMEType
        self.totalTimeout = totalTimeout
        self.exemptHosts = exemptHosts
    }

    public func accepts(mimeType: String) -> Bool {
        if acceptedMIMETypes.isEmpty, acceptedMIMEPrefixes.isEmpty {
            return true
        }
        return acceptedMIMETypes.contains(mimeType) || acceptedMIMEPrefixes.contains { mimeType.hasPrefix($0) }
    }
}

/// Result returned by `NetGuardBoundedSession`.
public struct NetGuardHTTPResponse: Sendable {
    public let data: Data
    public let response: HTTPURLResponse
    public let finalURL: URL
    public let mimeType: String
    public let wasTruncated: Bool

    public init(
        data: Data,
        response: HTTPURLResponse,
        finalURL: URL,
        mimeType: String,
        wasTruncated: Bool
    ) {
        self.data = data
        self.response = response
        self.finalURL = finalURL
        self.mimeType = mimeType
        self.wasTruncated = wasTruncated
    }
}

/// Errors produced by `NetGuardBoundedSession`.
public enum NetGuardHTTPFetchError: Error, Sendable {
    case blockedHost(String)
    case unresolvableHost
    case missingHost
    case invalidURL
    case httpStatus(Int)
    case unsupportedContent(String)
    case tooManyRedirects
    case tooLarge(limit: Int)
    case nonHTTPResponse
    case timedOut(seconds: TimeInterval)
    case underlying(any Error)
}

/// Pre-connect DNS and connected-peer verification guards for a `NetGuardBoundedSession`.
public struct NetGuardSessionGuards: Sendable {
    public enum ResolverKind: Sendable {
        case sync(NetGuardSyncResolver)
        case async(NetGuardAsyncResolver)
    }

    public var resolver: ResolverKind
    public var peerObserver: NetGuardPeerObserver
    /// How long to wait for task metrics after completion before treating the peer as unknown.
    public var metricsTimeout: TimeInterval
    /// IPv6 classification policy used for pre-connect DNS and peer checks.
    public var ipv6Policy: NetGuardIPv6Policy

    public static let system = NetGuardSessionGuards(
        resolver: .sync(NetGuardDNSResolver.systemResolveSync),
        peerObserver: NetGuardPeerObservation.observations(from:),
        metricsTimeout: 2,
        ipv6Policy: .strictGlobalUnicast
    )

    public static let cachedSystem = NetGuardSessionGuards(
        resolver: .async {
            try await NetGuardDNSResolutionCache.shared.resolve($0, using: NetGuardDNSResolver.systemResolve)
        },
        peerObserver: NetGuardPeerObservation.observations(from:),
        metricsTimeout: 2,
        ipv6Policy: .strictGlobalUnicast
    )

    public init(
        resolver: ResolverKind = .sync(NetGuardDNSResolver.systemResolveSync),
        peerObserver: @escaping NetGuardPeerObserver = NetGuardPeerObservation.observations(from:),
        metricsTimeout: TimeInterval = 2,
        ipv6Policy: NetGuardIPv6Policy = .strictGlobalUnicast
    ) {
        self.resolver = resolver
        self.peerObserver = peerObserver
        self.metricsTimeout = metricsTimeout
        self.ipv6Policy = ipv6Policy
    }

    public func validateHostSync(of request: URLRequest) throws {
        guard let host = request.url?.host, !host.isEmpty else {
            throw NetGuardError.missingHost
        }
        switch resolver {
        case let .sync(syncResolver):
            try NetGuardDNSResolver.validateResolvedHostSync(host, ipv6Policy: ipv6Policy, resolver: syncResolver)
        case .async:
            preconditionFailure("NetGuardSessionGuards.validateHostSync requires a synchronous resolver")
        }
    }

    public func validateHostSync(
        of request: URLRequest,
        within timeout: TimeInterval,
        timeoutError: any Error
    ) throws {
        try NetGuardDeadlineRace.runSync(timeout: timeout, timeoutError: timeoutError) {
            try self.validateHostSync(of: request)
        }
    }

    public func validateHost(
        of request: URLRequest,
        within timeout: TimeInterval,
        timeoutError: any Error
    ) async throws {
        guard let host = request.url?.host, !host.isEmpty else {
            throw NetGuardError.missingHost
        }
        switch resolver {
        case let .sync(syncResolver):
            try await NetGuardDeadlineRace.runAsync(timeout: timeout, timeoutError: timeoutError) {
                try NetGuardDNSResolver.validateResolvedHostSync(
                    host,
                    ipv6Policy: self.ipv6Policy,
                    resolver: syncResolver
                )
            }
        case let .async(asyncResolver):
            try await NetGuardDeadlineRace.runAsync(timeout: timeout, timeoutError: timeoutError) {
                try await NetGuardDNSResolver.validateResolvedHost(
                    host,
                    ipv6Policy: self.ipv6Policy,
                    resolver: asyncResolver
                )
            }
        }
    }
}
