import Foundation
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif
import Petrel
import PetrelRepo

/// Local tracked state for one synchronized repository (`path -> record CID`).
public struct TrackedRepository: Sendable, Equatable {
  public let did: String
  public let rev: String
  public let commitCID: CID
  public let dataCID: CID
  public let records: [String: CID]

  public init(
    did: String,
    rev: String,
    commitCID: CID,
    dataCID: CID,
    records: [String: CID]
  ) {
    self.did = did
    self.rev = rev
    self.commitCID = commitCID
    self.dataCID = dataCID
    self.records = records
  }
}

/// Result of processing one firehose event through ``RepositoryResynchronizer``.
public enum RepositoryResyncOutcome: Sendable, Equatable {
  /// A `#commit` matched local state and was verified and applied directly.
  case applied(TrackedRepository)
  /// Desynchronization was detected, the full repository was fetched and verified, and
  /// `replayedCommits` buffered `#commit`s were applied on top.
  case resynchronized(repository: TrackedRepository, replayedCommits: Int)
  /// A resynchronization fetch is already in flight for this DID; the event was buffered.
  case buffered
  /// The event was a rollback or stale revision (`rev <= tracked.rev`) and was ignored.
  case ignored
}

/// Errors produced during repository re-synchronization (`draft-holmgren-at-repository-04` §8.6).
public enum RepositoryResyncError: Error, Sendable, Equatable {
  /// Initial URL or a redirect target violated SSRF or transport security policy.
  case securityViolation(String)
  /// Fetching `com.atproto.sync.getRepo` failed.
  case fetchFailed(String)
  /// CAR, commit signature, MST, or revision verification failed.
  case verificationFailed(String)
  /// Too many `#commit` events arrived for `did` while a fetch was in flight.
  case bufferOverflow(did: String, limit: Int)
  /// Re-synchronization could not converge to a consistent repository state.
  case resynchronizationRequired(String)
}

/// Response from one single-hop HTTP exchange performed by ``RepositoryResyncHTTPTransport``.
public struct RepositoryResyncHTTPResponse: Sendable, Equatable {
  public let statusCode: Int
  public let headers: [String: String]
  public let body: Data

  public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
    self.statusCode = statusCode
    self.headers = headers
    self.body = body
  }

  func headerValue(named name: String) -> String? {
    let target = name.lowercased()
    for (key, value) in headers where key.lowercased() == target {
      return value
    }
    return nil
  }
}

/// Performs one HTTP GET exchange without following redirects.
///
/// Redirects are followed by ``HTTPRepositoryResyncFetcher`` so SSRF validation runs on every hop.
public protocol RepositoryResyncHTTPTransport: Sendable {
  func send(
    url: URL,
    headers: [String: String],
    timeout: TimeInterval,
    maximumResponseBytes: Int
  ) async throws -> RepositoryResyncHTTPResponse
}

/// Default single-hop HTTP transport backed by an ephemeral `URLSession` and Petrel's
/// `HardenedURLSessionDelegate` (DNS SSRF validation, no cookies/cache, bounded wire bytes).
public final class URLSessionRepositoryResyncHTTPTransport: RepositoryResyncHTTPTransport, @unchecked Sendable {
  private let session: URLSession
  private let delegate: HardenedURLSessionDelegate
  private let allowLoopback: Bool

  public init(allowLoopback: Bool = false) {
    self.allowLoopback = allowLoopback
    let configuration = URLSessionConfiguration.ephemeral
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    let delegate = HardenedURLSessionDelegate(
      allowsRedirects: false,
      limits: .default,
      allowsLoopback: allowLoopback
    )
    self.delegate = delegate
    self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
  }

  deinit {
    session.finishTasksAndInvalidate()
  }

  public func send(
    url: URL,
    headers: [String: String],
    timeout: TimeInterval,
    maximumResponseBytes: Int
  ) async throws -> RepositoryResyncHTTPResponse {
    try await resolveAndCheckHost(for: url)
    let request = makeRequest(url: url, headers: headers, timeout: timeout)
    let limits = NetworkResponseLimits(
      maximumWireBytes: maximumResponseBytes,
      maximumDecodedBytes: maximumResponseBytes
    )
    do {
      let (data, response) = try await NetworkService.executeDataTask(
        request,
        using: session,
        delegate: delegate,
        limits: limits,
        unsuccessfulBodyIsBestEffort: true
      )
      guard let http = response as? HTTPURLResponse else {
        throw RepositoryResyncError.fetchFailed("Non-HTTP response")
      }
      return RepositoryResyncHTTPResponse(
        statusCode: http.statusCode,
        headers: Self.stringHeaders(http.allHeaderFields),
        body: data
      )
    } catch NetworkError.securityViolation {
      throw RepositoryResyncError.securityViolation("Peer address blocked by SSRF policy")
    } catch NetworkError.responseLimitExceeded {
      throw RepositoryResyncError.fetchFailed(
        "Repository CAR exceeded maximum size of \(maximumResponseBytes) bytes"
      )
    } catch let error as RepositoryResyncError {
      throw error
    } catch {
      throw RepositoryResyncError.fetchFailed(String(describing: error))
    }
  }

  private func resolveAndCheckHost(for url: URL) async throws {
    guard let host = url.host?.lowercased(), !host.isEmpty else {
      throw RepositoryResyncError.securityViolation("URL has no host")
    }
    let isLocal = RepositoryResyncURLPolicy.isLoopbackHost(host)
    if isLocal && !allowLoopback {
      throw RepositoryResyncError.securityViolation("Loopback target is not permitted: \(host)")
    }
    do {
      _ = try await NetworkService.resolveApprovedAddresses(
        host: host,
        isLocal: isLocal,
        allowLoopback: allowLoopback
      )
    } catch NetworkError.securityViolation {
      throw RepositoryResyncError.securityViolation("Resolved address blocked by SSRF policy: \(host)")
    } catch {
      throw RepositoryResyncError.fetchFailed("DNS resolution failed for \(host): \(error)")
    }
  }

  private func makeRequest(url: URL, headers: [String: String], timeout: TimeInterval) -> URLRequest {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    request.httpMethod = "GET"
    request.timeoutInterval = timeout
    request.httpShouldHandleCookies = false
    for (name, value) in headers {
      request.setValue(value, forHTTPHeaderField: name)
    }
    return request
  }

  private static func stringHeaders(_ raw: [AnyHashable: Any]) -> [String: String] {
    var result: [String: String] = [:]
    for (headerKey, headerValue) in raw {
      if let name = headerKey as? String, let value = headerValue as? String {
        result[name] = value
      }
    }
    return result
  }
}

/// Resolves the canonical repository host (PDS) URL for a DID when the direct upstream fails.
public protocol CanonicalHostResolver: Sendable {
  func resolveCanonicalHost(for did: String) async throws -> URL?
}

/// Injectable fetcher for full-repository CAR exports (`com.atproto.sync.getRepo`).
public protocol RepositoryResyncFetcher: Sendable {
  func fetchRepository(did: String, upstream: URL?) async throws -> Data
}

/// Pure URL and redirect SSRF validation shared by ``HTTPRepositoryResyncFetcher``.
enum RepositoryResyncURLPolicy {
  static func isLoopbackHost(_ rawHost: String) -> Bool {
    let host = stripBrackets(rawHost.lowercased())
    return host == "localhost" || host == "127.0.0.1" || host == "::1"
  }

  static func httpOrigin(from url: URL) throws -> URL {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
      throw RepositoryResyncError.securityViolation("Malformed URL: \(url.absoluteString)")
    }
    let scheme = components.scheme?.lowercased() ?? ""
    switch scheme {
    case "wss":
      components.scheme = "https"
    case "ws":
      components.scheme = "http"
    case "https", "http":
      components.scheme = scheme
    default:
      throw RepositoryResyncError.securityViolation("Unsupported URL scheme '\(scheme)'")
    }
    if let range = components.path.range(of: "/xrpc/") {
      components.path = String(components.path[..<range.lowerBound])
    } else {
      while components.path.hasSuffix("/") {
        components.path.removeLast()
      }
    }
    components.query = nil
    components.fragment = nil
    guard let result = components.url else {
      throw RepositoryResyncError.securityViolation("Failed to construct HTTP origin from \(url.absoluteString)")
    }
    return result
  }

  static func getRepoURL(base: URL, did: String) throws -> URL {
    let origin = try httpOrigin(from: base)
    guard var components = URLComponents(url: origin, resolvingAgainstBaseURL: true) else {
      throw RepositoryResyncError.securityViolation("Malformed base URL")
    }
    let trimmed = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    components.path = trimmed.isEmpty
      ? "/xrpc/com.atproto.sync.getRepo"
      : "/\(trimmed)/xrpc/com.atproto.sync.getRepo"
    components.queryItems = [URLQueryItem(name: "did", value: did)]
    components.fragment = nil
    guard let url = components.url else {
      throw RepositoryResyncError.securityViolation("Failed to construct getRepo URL")
    }
    return url
  }

  static func validateURL(_ url: URL, allowLoopback: Bool) throws {
    guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
      throw RepositoryResyncError.securityViolation("Unsupported URL scheme: \(url.scheme ?? "<none>")")
    }
    guard url.user == nil, url.password == nil else {
      throw RepositoryResyncError.securityViolation("URL must not contain credentials")
    }
    guard let rawHost = url.host, !rawHost.isEmpty else {
      throw RepositoryResyncError.securityViolation("URL has no host")
    }
    let host = stripBrackets(rawHost.lowercased())
    if isNonCanonicalLocalhost(host) || host.hasSuffix(".local") || host.hasSuffix(".internal") {
      throw RepositoryResyncError.securityViolation("Blocked local/internal host: \(host)")
    }
    let isLocal = isLoopbackHost(host)
    if isLocal && !allowLoopback {
      throw RepositoryResyncError.securityViolation("Loopback target is not permitted: \(host)")
    }
    if scheme == "http" && !isLocal {
      throw RepositoryResyncError.securityViolation("Cleartext HTTP is only permitted for loopback targets")
    }
    try validateLiteralIP(host, isLocal: isLocal)
  }

  static func validateRedirect(from previousURL: URL, to targetURL: URL, allowLoopback: Bool) throws {
    let prevIsLoopback = previousURL.host.map(isLoopbackHost) ?? false
    let nextIsLoopback = targetURL.host.map(isLoopbackHost) ?? false
    if !prevIsLoopback && nextIsLoopback {
      throw RepositoryResyncError.securityViolation("Remote request cannot redirect to loopback host")
    }
    try validateURL(targetURL, allowLoopback: allowLoopback && prevIsLoopback)
  }

  private static func validateLiteralIP(_ host: String, isLocal: Bool) throws {
    guard host.contains(":") || IPAddress(host) != nil else { return }
    let normalized = IPAddress.normalizeIPv4MappedIPv6(host)
    if isLocal {
      guard normalized == "127.0.0.1" || normalized == "::1" else {
        throw RepositoryResyncError.securityViolation("Disallowed loopback address: \(host)")
      }
    } else if IPAddress.isPrivateOrReservedAddress(normalized) {
      throw RepositoryResyncError.securityViolation("Private or reserved IP address blocked: \(host)")
    }
  }

  private static func stripBrackets(_ host: String) -> String {
    if host.hasPrefix("["), host.hasSuffix("]") {
      return String(host.dropFirst().dropLast())
    }
    return host
  }

  private static func isNonCanonicalLocalhost(_ host: String) -> Bool {
    let trimmed = host.hasSuffix(".") ? String(host.dropLast()) : host
    if trimmed == "localhost" && host != "localhost" {
      return true
    }
    return trimmed.hasSuffix(".localhost")
  }
}

/// HTTP ``RepositoryResyncFetcher`` that prefers the direct upstream, follows up to
/// `maxRedirects` redirects while enforcing SSRF validation on every hop, and optionally falls
/// back to a ``CanonicalHostResolver`` on non-security fetch failures.
public struct HTTPRepositoryResyncFetcher: RepositoryResyncFetcher {
  public static let defaultMaxRedirects = 5

  public let transport: any RepositoryResyncHTTPTransport
  public let timeout: TimeInterval
  public let maximumResponseBytes: Int
  public let allowLoopback: Bool
  public let maxRedirects: Int
  public let canonicalHostResolver: (any CanonicalHostResolver)?

  public init(
    transport: (any RepositoryResyncHTTPTransport)? = nil,
    timeout: TimeInterval = 30,
    maximumResponseBytes: Int = PublicRepositoryLimits.standard.maximumCARBytes,
    allowLoopback: Bool = false,
    maxRedirects: Int = HTTPRepositoryResyncFetcher.defaultMaxRedirects,
    canonicalHostResolver: (any CanonicalHostResolver)? = nil
  ) {
    self.transport = transport ?? URLSessionRepositoryResyncHTTPTransport(allowLoopback: allowLoopback)
    self.timeout = timeout
    self.maximumResponseBytes = maximumResponseBytes
    self.allowLoopback = allowLoopback
    self.maxRedirects = max(0, maxRedirects)
    self.canonicalHostResolver = canonicalHostResolver
  }

  public static func getRepoURL(base: URL, did: String) throws -> URL {
    try RepositoryResyncURLPolicy.getRepoURL(base: base, did: did)
  }

  public func fetchRepository(did: String, upstream: URL?) async throws -> Data {
    var lastError: Error?

    if let upstream {
      do {
        return try await fetchFromOrigin(upstream, did: did)
      } catch let error as RepositoryResyncError {
        if case .securityViolation = error {
          throw error
        }
        lastError = error
      } catch {
        lastError = error
      }
    }

    if let resolver = canonicalHostResolver,
       let canonicalHost = try await resolver.resolveCanonicalHost(for: did) {
      let sameOrigin = upstream.flatMap { try? RepositoryResyncURLPolicy.httpOrigin(from: $0) }
        == (try? RepositoryResyncURLPolicy.httpOrigin(from: canonicalHost))
      if !sameOrigin {
        return try await fetchFromOrigin(canonicalHost, did: did)
      }
    }

    if let lastError {
      throw lastError
    }
    throw RepositoryResyncError.fetchFailed("No upstream or canonical host available for \(did)")
  }

  private func fetchFromOrigin(_ base: URL, did: String) async throws -> Data {
    var currentURL = try RepositoryResyncURLPolicy.getRepoURL(base: base, did: did)
    try RepositoryResyncURLPolicy.validateURL(currentURL, allowLoopback: allowLoopback)
    let headers = ["Accept": "application/vnd.ipld.car"]

    for hop in 0 ... maxRedirects {
      let response = try await transport.send(
        url: currentURL,
        headers: headers,
        timeout: timeout,
        maximumResponseBytes: maximumResponseBytes
      )

      if Self.isRedirect(statusCode: response.statusCode),
         let location = response.headerValue(named: "Location") {
        guard hop < maxRedirects else {
          throw RepositoryResyncError.securityViolation("Redirect limit exceeded (\(maxRedirects))")
        }
        currentURL = try Self.resolveRedirect(from: currentURL, location: location, allowLoopback: allowLoopback)
        continue
      }

      guard response.statusCode == 200 else {
        throw RepositoryResyncError.fetchFailed("getRepo returned HTTP \(response.statusCode)")
      }
      guard response.body.count <= maximumResponseBytes else {
        throw RepositoryResyncError.fetchFailed("getRepo response exceeded \(maximumResponseBytes) bytes")
      }
      return response.body
    }

    throw RepositoryResyncError.securityViolation("Redirect limit exceeded (\(maxRedirects))")
  }

  private static func resolveRedirect(from currentURL: URL, location: String, allowLoopback: Bool) throws -> URL {
    guard var resolved = URL(string: location, relativeTo: currentURL)?.absoluteURL else {
      throw RepositoryResyncError.securityViolation("Invalid redirect location: \(location)")
    }
    if var comps = URLComponents(url: resolved, resolvingAgainstBaseURL: true) {
      comps.fragment = nil
      if let clean = comps.url {
        resolved = clean
      }
    }
    try RepositoryResyncURLPolicy.validateRedirect(
      from: currentURL,
      to: resolved,
      allowLoopback: allowLoopback
    )
    return resolved
  }

  private static func isRedirect(statusCode: Int) -> Bool {
    statusCode == 301 || statusCode == 302 || statusCode == 303 || statusCode == 307 || statusCode == 308
  }
}
