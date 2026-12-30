//
//  NetworkService.swift
//  Petrel
//
//  Created by Josh LaCalamito on 4/22/2025.
//

import Foundation
import Synchronization
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
#if canImport(Network)
    import Network
#endif
#if canImport(Compression)
    import Compression
#endif

public enum RequestSecurityPolicy: Sendable, Equatable {
    case unauthenticated
    case authenticated(recipient: ExactAuthRequestOrigin)
}

/// Caps on the size of one HTTP response, so a hostile or broken server cannot make Petrel
/// buffer unbounded data.
///
/// Every `NetworkService` reads whole responses into memory and applies these limits on the
/// wire and again after decompression. The default is 10 MiB, which fits every Bluesky and
/// atproto JSON response but not a large repository export (`com.atproto.sync.getRepo`) or a
/// video blob (`com.atproto.sync.getBlob`). For those, raise the limit for just the calls
/// that need it:
///
/// ```swift
/// let car = try await NetworkService.withResponseLimits(
///     NetworkResponseLimits(maximumWireBytes: 100 << 20, maximumDecodedBytes: 100 << 20)
/// ) {
///     try await client.com.atproto.sync.getRepo(input: .init(did: did))
/// }
/// ```
///
/// Scoped limits are clamped to 128 MiB. Petrel has no streaming download API, so a response
/// larger than that cannot be fetched through `NetworkService`; fetch it with your own
/// `URLSession` download task and read it with `PetrelRepo`.
public struct NetworkResponseLimits: Sendable, Equatable {
    /// Largest response body accepted as received, before any content decoding.
    public let maximumWireBytes: Int
    /// Largest response body accepted after gzip or deflate decoding.
    public let maximumDecodedBytes: Int
    /// Largest accepted ratio of decoded to wire size, against compression bombs.
    public let maximumExpansionRatio: Int
    /// Most bytes of an error body kept for diagnostics and logs.
    public let maximumDiagnosticBytes: Int

    /// Creates limits; every argument defaults to the value in ``default``.
    public init(
        maximumWireBytes: Int = 10 * 1024 * 1024,
        maximumDecodedBytes: Int = 10 * 1024 * 1024,
        maximumExpansionRatio: Int = 20,
        maximumDiagnosticBytes: Int = 8 * 1024
    ) {
        self.maximumWireBytes = maximumWireBytes
        self.maximumDecodedBytes = maximumDecodedBytes
        self.maximumExpansionRatio = maximumExpansionRatio
        self.maximumDiagnosticBytes = maximumDiagnosticBytes
    }

    /// 10 MiB on the wire and decoded, a 20x expansion ratio, and 8 KiB of diagnostics.
    public static let `default` = NetworkResponseLimits()
}

public protocol WebSocketTaskProtocol: Sendable {
    func resume()
    func receive() async throws -> URLSessionWebSocketTask.Message
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

extension URLSessionWebSocketTask: WebSocketTaskProtocol {}

/// Response body decoding and decompression.
/// HardenedURLSessionDelegate receives raw wire data chunks for wire-byte accounting,
/// and response decoding is handled centrally in executeDataTask via ContentDecoding.normalizeResponse.
enum ContentDecoding {
    static func headerValue(named name: String, in headerFields: [AnyHashable: Any]) -> String? {
        for (key, value) in headerFields {
            if let keyString = key as? String,
               keyString.caseInsensitiveCompare(name) == .orderedSame,
               let valueString = value as? String
            {
                return valueString
            }
        }
        return nil
    }

    /// Normalize response bytes exactly once. URLSession may already decode a body while retaining
    /// its header, so only attempt a codec when the payload is framed (or is not recognizable text).
    static func decompressIfNeeded(_ data: Data, contentEncoding: String?, limits: NetworkResponseLimits = .default) throws -> Data {
        guard data.count <= limits.maximumWireBytes else {
            throw NetworkError.responseLimitExceeded("Wire bytes exceeded limit")
        }
        let encoding = contentEncoding?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !encoding.isEmpty && encoding != "identity" else {
            guard data.count <= limits.maximumDecodedBytes else {
                throw NetworkError.responseLimitExceeded("Decoded bytes exceeded limit")
            }
            return data
        }

        let looksUnencoded = data.first == 0x7B || data.first == 0x5B || data.first == 0x22
            || data.first == 0x20 || data.first == 0x09 || data.first == 0x0A || data.first == 0x0D
        let framed = encoding == "gzip" ? data.starts(with: [0x1F, 0x8B]) : !looksUnencoded
        guard framed else {
            guard data.count <= limits.maximumDecodedBytes else {
                throw NetworkError.responseLimitExceeded("Decoded bytes exceeded limit")
            }
            return data
        }

        let decoded: Data?
        switch encoding {
        case "gzip": decoded = try decompressGzip(data, limits: limits)
        case "deflate": decoded = try decompressDeflate(data, limits: limits)
        case "br": decoded = try decompressBrotli(data, limits: limits)
        default:
            throw NetworkError.invalidResponse(description: "Unsupported Content-Encoding: \(encoding)")
        }
        guard let decoded else {
            // Brotli and raw deflate have no signature, so a body URLSession already decoded
            // cannot be told from an encoded one by its first bytes. Text that does not decode
            // was decoded already (an HTML page, a bare DID); anything else is a broken stream.
            if encoding != "gzip", String(data: data, encoding: .utf8) != nil {
                guard data.count <= limits.maximumDecodedBytes else {
                    throw NetworkError.responseLimitExceeded("Decoded bytes exceeded limit")
                }
                return data
            }
            throw NetworkError.invalidResponse(description: "Invalid \(encoding) response")
        }
        guard decoded.count <= limits.maximumDecodedBytes,
              data.isEmpty || Double(decoded.count) / Double(data.count) <= Double(limits.maximumExpansionRatio)
        else {
            throw NetworkError.responseLimitExceeded("Decoded response exceeds limits")
        }
        return decoded
    }

    static func normalizeResponse(_ data: Data, response: URLResponse, limits: NetworkResponseLimits) throws -> Data {
        let encoding = (response as? HTTPURLResponse).flatMap {
            headerValue(named: "Content-Encoding", in: $0.allHeaderFields)
        }
        return try decompressIfNeeded(data, contentEncoding: encoding, limits: limits)
    }

    #if canImport(Compression)
        private static func decompressAlgorithm(_ data: Data, algorithm: compression_algorithm, limits: NetworkResponseLimits) throws -> Data? {
            guard !data.isEmpty else { return data }
            let maxAllowedDecoded = min(limits.maximumDecodedBytes, data.count * limits.maximumExpansionRatio)
            var outputSize = min(max(data.count * 4, 65536), maxAllowedDecoded)
            var outputData = Data(count: outputSize)

            for _ in 0 ..< 6 {
                let result = data.withUnsafeBytes { sourceBuffer -> Int in
                    guard let sourcePtr = sourceBuffer.baseAddress else { return 0 }
                    return outputData.withUnsafeMutableBytes { destBuffer -> Int in
                        guard let destPtr = destBuffer.baseAddress else { return 0 }
                        return compression_decode_buffer(
                            destPtr.assumingMemoryBound(to: UInt8.self),
                            outputSize,
                            sourcePtr.assumingMemoryBound(to: UInt8.self),
                            data.count,
                            nil,
                            algorithm
                        )
                    }
                }

                if result > 0, result < outputSize {
                    outputData.count = result
                    if outputData.count > limits.maximumDecodedBytes {
                        throw NetworkError.responseLimitExceeded("Decoded bytes (\(outputData.count)) exceeded limit (\(limits.maximumDecodedBytes))")
                    }
                    if data.count > 0 && (Double(outputData.count) / Double(data.count) > Double(limits.maximumExpansionRatio)) {
                        throw NetworkError.responseLimitExceeded("Decompression expansion ratio (\(outputData.count)/\(data.count)) exceeded limit (\(limits.maximumExpansionRatio)x)")
                    }
                    return outputData
                } else if result == outputSize {
                    let nextSize = outputSize * 2
                    if nextSize > maxAllowedDecoded {
                        throw NetworkError.responseLimitExceeded("Decoded bytes exceeded limit during decompression")
                    }
                    outputSize = nextSize
                    outputData = Data(count: outputSize)
                } else {
                    break
                }
            }
            return nil
        }

        private static func decompressBrotli(_ data: Data, limits: NetworkResponseLimits) throws -> Data? {
            try decompressAlgorithm(data, algorithm: COMPRESSION_BROTLI, limits: limits)
        }

        private static func decompressZlib(_ data: Data, limits: NetworkResponseLimits) throws -> Data? {
            try decompressAlgorithm(data, algorithm: COMPRESSION_ZLIB, limits: limits)
        }

        private static func decompressDeflate(_ data: Data, limits: NetworkResponseLimits) throws -> Data? {
            if let raw = try decompressAlgorithm(data, algorithm: COMPRESSION_ZLIB, limits: limits) {
                return raw
            }
            guard data.count > 6 else { return nil }
            return try decompressAlgorithm(Data(data.dropFirst(2).dropLast(4)), algorithm: COMPRESSION_ZLIB, limits: limits)
        }

        private static func decompressGzip(_ data: Data, limits: NetworkResponseLimits) throws -> Data? {
            guard data.count >= 18, data[0] == 0x1F, data[1] == 0x8B, data[2] == 8 else { return nil }
            var index = 10
            let flags = data[3]
            if flags & 4 != 0 {
                guard index + 2 <= data.count else { return nil }
                let length = Int(data[index]) | Int(data[index + 1]) << 8
                index += 2 + length
            }
            if flags & 8 != 0 {
                while index < data.count && data[index] != 0 {
                    index += 1
                }; index += 1
            }
            if flags & 16 != 0 {
                while index < data.count && data[index] != 0 {
                    index += 1
                }; index += 1
            }
            if flags & 2 != 0 {
                index += 2
            }
            guard index < data.count - 8 else { return nil }
            return try decompressAlgorithm(Data(data[index ..< data.count - 8]), algorithm: COMPRESSION_ZLIB, limits: limits)
        }
    #else
        private static func decompressBrotli(_ data: Data, limits: NetworkResponseLimits) throws -> Data? {
            nil
        }

        private static func decompressZlib(_ data: Data, limits: NetworkResponseLimits) throws -> Data? {
            nil
        }

        private static func decompressDeflate(_ data: Data, limits: NetworkResponseLimits) throws -> Data? {
            nil
        }

        private static func decompressGzip(_ data: Data, limits: NetworkResponseLimits) throws -> Data? {
            nil
        }
    #endif
}

/// Allows client apps to control connection routing (e.g., bypassing proxy for WebSockets)
public protocol ConnectionPolicyAdapter: Sendable {
    /// Resolves the actual URL to connect to
    /// - Parameters:
    ///   - url: The original target URL
    ///   - endpoint: The API endpoint being called (e.g., "com.atproto.sync.subscribeRepos")
    /// - Returns: The URL to actually connect to (may be same, or modified to bypass proxy)
    func resolveConnectionURL(_ url: URL, endpoint: String?) async -> URL
}

/// An internal lease representing exclusive access to authentication lifecycle state while a request is in flight.
public final class AuthenticationRequestLease: Sendable {
    private let onRelease: (@Sendable () -> Void)?
    private let isReleased = Mutex(false)

    init(onRelease: @escaping @Sendable () -> Void) {
        self.onRelease = onRelease
    }

    public func release() {
        let shouldNotify: Bool = isReleased.withLock { released in
            if !released {
                released = true
                return true
            }
            return false
        }
        if shouldNotify {
            onRelease?()
        }
    }

    deinit {
        release()
    }
}

/// Protocol for authentication providers
public struct AuthContext: Sendable {
    let did: String?
    let jkt: String?
    let lease: AuthenticationRequestLease?

    init(did: String?, jkt: String?, lease: AuthenticationRequestLease? = nil) {
        self.did = did
        self.jkt = jkt
        self.lease = lease
    }

    func releaseAuthenticationLease() {
        lease?.release()
    }
}

/// An internal container carrying a prepared streaming URLRequest and its authentication lifecycle lease.
public struct PreparedStreamingRequest: Sendable {
    public let request: URLRequest
    let authContext: AuthContext?

    init(request: URLRequest, authContext: AuthContext? = nil) {
        self.request = request
        self.authContext = authContext
    }

    public func releaseAuthenticationLease() {
        authContext?.releaseAuthenticationLease()
    }
}

public protocol AuthenticationProvider: Sendable {
    /// Prepares a request with authentication headers
    /// - Parameter request: The original request
    /// - Returns: The authenticated request
    func prepareAuthenticatedRequest(_ request: URLRequest) async throws -> URLRequest

    /// Prepares a request with authentication headers and returns auth context (DID + DPoP JKT)
    /// - Parameter request: The original request
    /// - Returns: The authenticated request and its associated auth context
    func prepareAuthenticatedRequestWithContext(_ request: URLRequest) async throws -> (URLRequest, AuthContext)

    /// Prepares a request with authentication headers, optionally refreshing tokens first,
    /// and returns the associated auth context in a single pass.
    /// - Parameters:
    ///   - request: The original request
    ///   - skipTokenRefresh: Whether to skip token refresh checks during preparation
    /// - Returns: The authenticated request and its associated auth context
    func prepareAuthenticatedRequestWithContext(
        _ request: URLRequest,
        skipTokenRefresh: Bool
    ) async throws -> (URLRequest, AuthContext)

    /// Refreshes the authentication token if needed
    /// - Returns: A boolean indicating whether refresh was needed
    func refreshTokenIfNeeded() async throws -> TokenRefreshResult

    /// Handles a 401 unauthorized response
    /// - Parameters:
    ///   - response: The unauthorized response
    ///   - data: The response data
    ///   - request: The original request
    /// - Returns: A tuple with new data and response after handling
    func handleUnauthorizedResponse(_ response: HTTPURLResponse, data: Data, for request: URLRequest)
        async throws -> (Data, HTTPURLResponse)

    /// Handles a response using the immutable principal captured with its credential.
    func handleUnauthorizedResponse(
        _ response: HTTPURLResponse,
        data: Data,
        for request: URLRequest,
        context: AuthContext?
    ) async throws -> (Data, HTTPURLResponse)

    func isCurrentGatewaySessionFailure(_ context: GatewaySessionFailureContext) async -> Bool

    /// The callback is synchronous UI-only work under the gateway mutation gate.
    func withCurrentGatewaySessionFailure(
        _ context: GatewaySessionFailureContext,
        perform: @MainActor @Sendable () -> Void
    ) async -> Bool

    /// Returns the DID of the currently active authenticated account, if any.
    func currentAuthenticatedAccountDID() async -> String?

    /// Updates the DPoP nonce for a URL, optionally scoped to a specific DID and DPoP key thumbprint (JKT)
    /// - Parameters:
    ///   - url: The URL to update the nonce for
    ///   - headers: The headers containing the nonce
    ///   - did: Optional DID that was used to authenticate the request
    ///   - jkt: Optional JWK thumbprint (key id) for DPoP key used to sign the request
    func updateDPoPNonce(for url: URL, from headers: [String: String], did: String?, jkt: String?) async
}

public extension AuthenticationProvider {
    func prepareAuthenticatedRequestWithContext(
        _ request: URLRequest,
        skipTokenRefresh: Bool
    ) async throws -> (URLRequest, AuthContext) {
        if !skipTokenRefresh {
            _ = try await refreshTokenIfNeeded()
        }
        return try await prepareAuthenticatedRequestWithContext(request)
    }

    func currentAuthenticatedAccountDID() async -> String? {
        nil
    }

    func handleUnauthorizedResponse(
        _ response: HTTPURLResponse,
        data: Data,
        for request: URLRequest,
        context: AuthContext?
    ) async throws -> (Data, HTTPURLResponse) {
        try await handleUnauthorizedResponse(response, data: data, for: request)
    }

    func isCurrentGatewaySessionFailure(_ context: GatewaySessionFailureContext) async -> Bool {
        false
    }

    func withCurrentGatewaySessionFailure(
        _ context: GatewaySessionFailureContext,
        perform: @MainActor @Sendable () -> Void
    ) async -> Bool {
        false
    }
}

/// Protocol defining the interface for network services.
protocol NetworkServiceProtocol: Sendable {
    /// Performs a network request with the provided URLRequest.
    /// - Parameter request: The URLRequest to perform.
    /// - Parameter skipTokenRefresh: Whether to skip token refresh (to avoid circular dependencies).
    /// - Parameter additionalHeaders: Optional additional headers to include with this specific request.
    /// - Returns: A tuple containing the response data and URLResponse.
    func request(_ request: URLRequest, skipTokenRefresh: Bool, additionalHeaders: [String: String]?) async throws -> (Data, URLResponse)

    /// Performs a GET request to the specified endpoint.
    /// - Parameters:
    ///   - endpoint: The API endpoint path.
    ///   - queryItems: Optional query parameters.
    ///   - requiresAuth: Whether the request requires authentication.
    ///   - additionalHeaders: Optional additional headers to include with this specific request.
    /// - Returns: The decoded response data.
    func get<T: Decodable & Sendable>(
        endpoint: String,
        queryItems: [URLQueryItem]?,
        requiresAuth: Bool,
        additionalHeaders: [String: String]?
    ) async throws -> T

    /// Performs a POST request to the specified endpoint.
    /// - Parameters:
    ///   - endpoint: The API endpoint path.
    ///   - body: The request body to send.
    ///   - requiresAuth: Whether the request requires authentication.
    ///   - additionalHeaders: Optional additional headers to include with this specific request.
    /// - Returns: The decoded response data.
    func post<T: Decodable & Sendable, B: Encodable & Sendable>(
        endpoint: String,
        body: B?,
        requiresAuth: Bool,
        additionalHeaders: [String: String]?
    ) async throws -> T

    /// Sets the base URL for API requests.
    /// - Parameter url: The new base URL.
    func setBaseURL(_ url: URL) async

    /// Sets a custom header for all requests.
    /// - Parameters:
    ///   - name: The header name.
    ///   - value: The header value.
    func setHeader(name: String, value: String) async

    /// Gets the value of a custom header
    /// - Parameter name: Header name
    /// - Returns: Header value if it exists
    func getHeader(name: String) async -> String?

    /// Removes a custom header
    /// - Parameter name: Header name to remove
    func removeHeader(name: String) async

    /// Clears all custom headers
    func clearHeaders() async

    /// Sets the User-Agent header
    /// - Parameter userAgent: The user agent string
    func setUserAgent(_ userAgent: String) async

    /// Sets the atproto-proxy header for directing requests to specific services
    /// - Parameters:
    ///   - did: The DID of the target service
    ///   - service: The service identifier
    func setProxyHeader(did: String, service: String) async

    /// Sets the atproto-accept-labelers header with proper formatting
    /// - Parameter labelers: Array of tuples containing labeler DIDs and redaction flags
    func setAcceptLabelers(_ labelers: [(did: String, redact: Bool)]) async

    /// Extracts the content labelers from a response header
    /// - Parameter response: The HTTP response
    /// - Returns: Array of tuples containing labeler DIDs and redaction flags
    func extractContentLabelers(from response: HTTPURLResponse) async -> [(did: String, redact: Bool)]

    /// Sets the service DID for a given lexicon namespace prefix
    /// - Parameters:
    ///   - serviceDID: The service DID (e.g., "did:web:api.bsky.app#bsky_appview")
    ///   - namespace: The lexicon namespace prefix (e.g., "app.bsky", "chat.bsky")
    func setServiceDID(_ serviceDID: String, for namespace: String) async

    /// Gets the service DID for a given endpoint, if configured
    /// - Parameter endpoint: The full endpoint (e.g., "app.bsky.feed.getTimeline")
    /// - Returns: The service DID if one is configured for this endpoint's namespace, nil otherwise
    func getServiceDID(for endpoint: String) async -> String?

    /// Sets the authentication provider for authenticated requests
    /// - Parameter provider: The authentication provider
    func setAuthenticationProvider(_ provider: any AuthenticationProvider) async

    /// Sets the connection policy adapter for controlling connection routing
    /// - Parameter adapter: The connection policy adapter
    func setConnectionPolicyAdapter(_ adapter: any ConnectionPolicyAdapter?) async

    /// Creates a URLRequest with the specified parameters (compatibility method)
    /// - Parameters:
    ///   - endpoint: The API endpoint path.
    ///   - method: The HTTP method (GET, POST, etc.).
    ///   - headers: Additional HTTP headers.
    ///   - body: The HTTP body data.
    ///   - queryItems: Optional query parameters.
    /// - Returns: The configured URLRequest.
    func createURLRequest(
        endpoint: String,
        method: String,
        headers: [String: String],
        body: Data?,
        queryItems: [URLQueryItem]?
    ) async throws -> URLRequest

    /// Performs a network request (compatibility method)
    /// - Parameters:
    ///   - request: The URLRequest to perform.
    ///   - skipTokenRefresh: Whether to skip token refresh.
    /// - Returns: A tuple containing the response data and HTTPURLResponse.
    func performRequest(_ request: URLRequest, skipTokenRefresh: Bool) async throws -> (
        Data, HTTPURLResponse
    )

    /// Performs a network request (compatibility method)
    /// - Parameter request: The URLRequest to perform.
    /// - Returns: A tuple containing the response data and HTTPURLResponse.
    func performRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)

    /// Subscribe to a WebSocket event stream
    /// - Parameters:
    ///   - endpoint: The subscription endpoint
    ///   - parameters: Optional query parameters
    /// - Returns: An async throwing stream of decoded messages
    func subscribe<Message: Codable & Sendable>(
        endpoint: String,
        parameters: any Parametrizable?
    ) async throws -> AsyncThrowingStream<Message, Error>
}

/// Class responsible for handling network operations.
public actor NetworkService: NetworkServiceProtocol {
    // MARK: - Properties

    /// Whether loopback hosts (`localhost`, `127.0.0.1`, `::1`) are permitted by default.
    /// Enabled in Debug builds for local development stacks and disabled in Release builds.
    public static let defaultAllowsLoopback: Bool = {
        #if DEBUG
            return true
        #else
            return false
        #endif
    }()

    /// Whether a normalized host refers to a loopback address.
    package static func isLoopbackHost(_ normalizedHost: String) -> Bool {
        normalizedHost == "localhost"
            || normalizedHost == "127.0.0.1"
            || normalizedHost == "::1"
            || normalizedHost == "[::1]"
    }

    public private(set) var baseURL: URL
    public let limits: NetworkResponseLimits
    public let allowsLoopback: Bool
    private var authProvider: AuthenticationProvider?
    private var headers: [String: String] = [:]
    /// Header that carries a fresh per-request identifier, or `nil` to send none.
    private var requestIDHeaderName: String?
    package nonisolated let sessionDelegate: HardenedURLSessionDelegate
    package nonisolated let exactAuthSessionDelegate: HardenedURLSessionDelegate
    package nonisolated let session: URLSession
    private let exactAuthSession: URLSession
    /// Carries requests to third-party origins that are sent no account credentials. It adds no
    /// default headers and has no cookies, credential storage or cache; redirects stay bounded
    /// and address-checked.
    private let anonymousSession: URLSession
    private let anonymousSessionDelegate: HardenedURLSessionDelegate
    private let jsonEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .useDefaultKeys
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private let jsonDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .useDefaultKeys
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private let maxRetries = 3
    private var userAgent: String?
    private(set) var protectedResourceMetadata: ProtectedResourceMetadata?
    private(set) var authorizationServerMetadata: AuthorizationServerMetadata?
    private let requestDeduplicator = RequestDeduplicator()
    private static let dnsResolutionQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.joshlacalamito.Petrel.DNSResolution"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 6
        return queue
    }()

    /// Bounded, short-TTL, positive-only DNS cache with in-flight coalescing.
    ///
    /// Only caches non-empty resolutions where every normalized IP address passes
    /// `!IPAddress.isPrivateOrReservedAddress`. Private, reserved, loopback, empty, or failed
    /// lookups are never cached.
    package actor DNSResolutionCache {
        package static let defaultTTL: Duration = .seconds(20)
        package static let defaultMaxEntries: Int = 256

        private struct CacheEntry {
            let addresses: [String]
            let expiresAt: ContinuousClock.Instant
        }

        private final class Waiter: Sendable {
            private struct State: @unchecked Sendable {
                var continuation: CheckedContinuation<[String], Error>?
                var result: Result<[String], Error>?
            }

            private let state = Mutex(State())

            func install(_ continuation: CheckedContinuation<[String], Error>) {
                let existingResult = state.withLock { s -> Result<[String], Error>? in
                    if let result = s.result {
                        return result
                    }
                    s.continuation = continuation
                    return nil
                }
                if let existingResult {
                    continuation.resume(with: existingResult)
                }
            }

            func resume(with result: Result<[String], Error>) {
                let cont = state.withLock { s -> CheckedContinuation<[String], Error>? in
                    guard s.result == nil else { return nil }
                    s.result = result
                    let c = s.continuation
                    s.continuation = nil
                    return c
                }
                cont?.resume(with: result)
            }
        }

        private struct InFlightLookup {
            let id: UUID
            let generation: UInt64
            let task: Task<Void, Never>
            var waiters: [UUID: Waiter]
        }

        private let ttl: Duration
        private let maxEntries: Int
        private let now: @Sendable () -> ContinuousClock.Instant
        private var entries: [String: CacheEntry] = [:]
        private var accessOrder: [String] = []
        private var inFlight: [String: InFlightLookup] = [:]
        private var clearGeneration: UInt64 = 0

        package init(
            ttl: Duration = DNSResolutionCache.defaultTTL,
            maxEntries: Int = DNSResolutionCache.defaultMaxEntries,
            now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
        ) {
            self.ttl = ttl
            self.maxEntries = max(1, maxEntries)
            self.now = now
        }

        package func resolve(
            _ host: String,
            using underlying: @escaping @Sendable (String) async throws -> [String]
        ) async throws -> [String] {
            try Task.checkCancellation()
            let key = Self.normalizeHost(host)
            let currentTime = now()

            if let cached = entries[key] {
                if currentTime < cached.expiresAt {
                    touchKey(key)
                    return cached.addresses
                }
                removeEntry(forKey: key)
            }

            let waiterID = UUID()
            let waiter = Waiter()
            let lookupID: UUID

            if var existing = inFlight[key] {
                lookupID = existing.id
                existing.waiters[waiterID] = waiter
                inFlight[key] = existing
            } else {
                let id = UUID()
                let generation = clearGeneration
                lookupID = id
                let lookupTask = Self.startLookup(
                    host: key,
                    lookupID: id,
                    key: key,
                    cache: self,
                    using: underlying
                )
                inFlight[key] = InFlightLookup(
                    id: id,
                    generation: generation,
                    task: lookupTask,
                    waiters: [waiterID: waiter]
                )
            }

            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    waiter.install(continuation)
                    if Task.isCancelled {
                        waiter.resume(with: .failure(CancellationError()))
                    }
                }
            } onCancel: {
                waiter.resume(with: .failure(CancellationError()))
                Task { await self.cancelWaiter(id: waiterID, lookupID: lookupID, forKey: key) }
            }
        }

        package func clear() {
            clearGeneration &+= 1
            entries.removeAll()
            accessOrder.removeAll()
        }

        private nonisolated static func startLookup(
            host: String,
            lookupID: UUID,
            key: String,
            cache: DNSResolutionCache,
            using underlying: @escaping @Sendable (String) async throws -> [String]
        ) -> Task<Void, Never> {
            Task { [weak cache] in
                let result: Result<[String], Error>
                do {
                    let addresses = try await underlying(host)
                    result = .success(addresses)
                } catch {
                    result = .failure(error)
                }
                await cache?.finishInFlight(key: key, lookupID: lookupID, result: result)
            }
        }

        private func cancelWaiter(id waiterID: UUID, lookupID: UUID, forKey key: String) {
            guard var lookup = inFlight[key], lookup.id == lookupID else { return }
            lookup.waiters.removeValue(forKey: waiterID)
            if lookup.waiters.isEmpty {
                inFlight.removeValue(forKey: key)
                lookup.task.cancel()
            } else {
                inFlight[key] = lookup
            }
        }

        private func finishInFlight(key: String, lookupID: UUID, result: Result<[String], Error>) {
            guard let existing = inFlight[key], existing.id == lookupID else { return }
            inFlight.removeValue(forKey: key)

            let finalResult: Result<[String], Error>
            switch result {
            case let .success(rawAddresses):
                let normalized = rawAddresses.map { IPAddress.normalizeIPv4MappedIPv6($0) }
                if existing.generation == clearGeneration,
                   !normalized.isEmpty,
                   normalized.allSatisfy({ !IPAddress.isPrivateOrReservedAddress($0) })
                {
                    storeEntry(normalized, forKey: key, now: now())
                }
                finalResult = .success(normalized)
            case let .failure(error):
                finalResult = .failure(error)
            }

            for waiter in existing.waiters.values {
                waiter.resume(with: finalResult)
            }
        }

        private static func normalizeHost(_ rawHost: String) -> String {
            var host = rawHost.lowercased()
            while host.hasSuffix(".") {
                host.removeLast()
            }
            return host
        }

        private func storeEntry(_ addresses: [String], forKey key: String, now: ContinuousClock.Instant) {
            entries[key] = CacheEntry(addresses: addresses, expiresAt: now + ttl)
            touchKey(key)
            while accessOrder.count > maxEntries {
                let oldest = accessOrder.removeFirst()
                entries.removeValue(forKey: oldest)
            }
        }

        private func touchKey(_ key: String) {
            accessOrder.removeAll { $0 == key }
            accessOrder.append(key)
        }

        private func removeEntry(forKey key: String) {
            entries.removeValue(forKey: key)
            accessOrder.removeAll { $0 == key }
        }
    }

    private static let dnsResolutionCache = DNSResolutionCache()

    /// Evicts all entries from the shared positive-only DNS cache.
    /// Call on network-path transitions (such as Wi-Fi <-> cellular switches) or in tests.
    public static func clearDNSCache() async {
        await dnsResolutionCache.clear()
    }

    #if DEBUG
        package nonisolated(unsafe) static var dnsResolutionHook: (@Sendable (String, @Sendable () -> Bool) -> Void)?
        package nonisolated(unsafe) static var dnsResolverOverride: (@Sendable (String) -> [String]?)?
        /// Test-only resolver override that still routes through `dnsResolutionCache` so tests can
        /// verify cold/warm cache behavior and coalescing without hitting system DNS.
        package nonisolated(unsafe) static var dnsCachedResolverOverride: (@Sendable (String) -> [String]?)?
        /// Called with each delay, in seconds, the request loop waits before retrying an HTTP
        /// error response.
        package nonisolated(unsafe) static var retryDelayObserver: (@Sendable (Double) -> Void)?
        /// Called by `executeDataTask` after it creates and registers a task, before it starts it.
        package nonisolated(unsafe) static var dataTaskCreatedHook: (@Sendable (URLSessionTask, URLSession) -> Void)?
        package nonisolated(unsafe) static var webSocketTaskOverride: (@Sendable (URLRequest) -> any WebSocketTaskProtocol)?
    #endif
    private var authContinuityRevision: UInt64 = 0
    private var authContinuityRevisionExhausted = false
    private var authContinuityObserverProviderID: ObjectIdentifier?
    private var authContinuityObserverInstallation: (
        providerID: ObjectIdentifier,
        revision: UInt64,
        task: Task<Void, Never>
    )?
    nonisolated let exactAuthRequestScopeServiceID = UUID()
    private var activeExactAuthRequestScope: ExactAuthGeneratedRequestScope?
    /// How long an ordinary request waits for an exact-auth scope to end before it is refused.
    private var exactAuthScopeWaitLimit: Duration = .seconds(5)
    private var exactAuthDestinationGeneration = UUID()

    private struct HTTPErrorResponseRequestIdentity: Equatable {
        let networkService: ObjectIdentifier
        let method: String
        let url: String?

        init(networkService: NetworkService, request: URLRequest) {
            self.networkService = ObjectIdentifier(networkService)
            method = request.httpMethod ?? "GET"
            url = request.url?.absoluteString
        }
    }

    /// Scoped by `performRequestReturningHTTPErrorResponses` so an awaited auth
    /// retry on the same service, with the same method and URL, uses the same
    /// terminal-status policy without changing the authentication-provider
    /// contract. Other services and auth subrequests keep strict status
    /// handling. Detached work intentionally does not inherit this
    /// request-scoped behavior.
    @TaskLocal private static var terminalHTTPErrorResponseRequest:
        HTTPErrorResponseRequestIdentity? = nil

    /// Set only by `withResponseLimits(_:operation:)`, already
    /// clamped. When present it replaces the service's response limits for
    /// every request this task sends through a `NetworkService`.
    @TaskLocal static var scopedResponseLimits: NetworkResponseLimits? = nil

    /// Set only by `withCallOptions(_:operation:)` and the untyped XRPC calls: headers,
    /// proxy target, labelers and service that apply to the requests of one call.
    @TaskLocal static var scopedCallOptions: XRPCCallOptions? = nil

    /// Set only by `withResponseMetadata(_:)`: receives the status and headers of every
    /// response a request of this task gets.
    @TaskLocal static var responseMetadataCollector: XRPCResponseMetadataCollector? = nil

    #if DEBUG
        private nonisolated(unsafe) static var networkTestProtocolClasses: [AnyClass]?
        private static let networkTestProtocolClassesLock = NSLock()

        static func setNetworkTestProtocolClasses(_ classes: [AnyClass]?) {
            networkTestProtocolClassesLock.withLock {
                networkTestProtocolClasses = classes
            }
        }

        package static func getNetworkTestProtocolClasses() -> [AnyClass]? {
            networkTestProtocolClassesLock.withLock {
                networkTestProtocolClasses
            }
        }
    #endif

    /// When true, all xrpc requests require auth and go through the gateway
    /// Gateway handles OAuth/DPoP - client just sends Bearer token
    private(set) var gatewayMode: Bool = false

    /// Maps lexicon namespace prefixes to their service DIDs
    /// Example: "app.bsky" -> "did:web:api.bsky.app#bsky_appview"
    ///          "chat.bsky" -> "did:web:api.bsky.chat#bsky_chat"
    private var serviceDIDMapping: [String: String] = [:]

    /// Optional adapter for controlling connection routing (e.g., bypassing proxy for WebSockets)
    private var connectionPolicyAdapter: any ConnectionPolicyAdapter?

    /// Retrieves authentication continuity without exposing provider secrets.
    func authContinuitySnapshot() async -> AuthContinuitySnapshot? {
        while true {
            let revision = authContinuityRevision
            guard let provider = authProvider as? any AuthContinuityProviding else {
                return nil
            }

            guard await installAuthContinuityObserverIfNeeded(for: provider, at: revision) else {
                continue
            }

            let providerSnapshot = await provider.authContinuityProviderSnapshot()
            guard isCurrentAuthContinuityProvider(provider, at: revision) else {
                continue
            }

            if case let .mutationPending(mode) = providerSnapshot {
                return AuthContinuitySnapshot(did: nil, mode: mode, generation: .max)
            }
            guard case let .stable(snapshot) = providerSnapshot else {
                return nil
            }

            if authContinuityRevisionExhausted {
                return AuthContinuitySnapshot(did: nil, mode: snapshot.mode, generation: .max)
            }
            // NetworkService owns the public continuity clock so provider
            // replacement and provider-internal mutations share one monotonic,
            // collision-free generation domain.
            return AuthContinuitySnapshot(
                did: snapshot.did,
                mode: snapshot.mode,
                generation: revision
            )
        }
    }

    func performWithExactAuthContinuity<Value: Sendable>(
        matching expected: AuthContinuitySnapshot,
        _ operation: @Sendable () -> Value
    ) async -> AuthContinuityTransactionResult<Value> {
        while true {
            let revision = authContinuityRevision
            guard let provider = authProvider as? any AuthContinuityProviding else {
                return .continuityChanged
            }
            guard await installAuthContinuityObserverIfNeeded(for: provider, at: revision) else {
                continue
            }

            let providerState = await provider.authContinuityProviderSnapshot()
            guard isCurrentAuthContinuityProvider(provider, at: revision) else {
                continue
            }
            guard case let .stable(providerSnapshot) = providerState, !authContinuityRevisionExhausted else {
                return .continuityChanged
            }
            let current = AuthContinuitySnapshot(
                did: providerSnapshot.did,
                mode: providerSnapshot.mode,
                generation: revision
            )
            guard current == expected else {
                return .continuityChanged
            }

            // Deliberately synchronous: actor isolation is the continuity lease.
            return .performed(operation())
        }
    }

    func beginExactAuthGeneratedRequestScope(
        id: UUID,
        expected: AuthContinuitySnapshot,
        state: ExactAuthGeneratedRequestScopeState
    ) async -> ExactAuthGeneratedRequestScope? {
        guard activeExactAuthRequestScope == nil,
              let origin = ExactAuthRequestOrigin(baseURL)
        else {
            state.failContinuity()
            return nil
        }
        let destinationGeneration = exactAuthDestinationGeneration
        guard await exactAuthSnapshot(matching: expected) != nil,
              activeExactAuthRequestScope == nil,
              ExactAuthRequestOrigin(baseURL) == origin,
              exactAuthDestinationGeneration == destinationGeneration
        else {
            state.failContinuity()
            return nil
        }
        let scope = ExactAuthGeneratedRequestScope(
            id: id,
            expected: expected,
            networkServiceID: exactAuthRequestScopeServiceID,
            origin: origin,
            destinationGeneration: destinationGeneration,
            state: state
        )
        activeExactAuthRequestScope = scope
        return scope
    }

    func endExactAuthGeneratedRequestScope(_ scope: ExactAuthGeneratedRequestScope) {
        guard activeExactAuthRequestScope?.id == scope.id else { return }
        activeExactAuthRequestScope = nil
    }

    func setExactAuthScopeWaitLimit(_ limit: Duration) {
        exactAuthScopeWaitLimit = limit
    }

    /// Holds an ordinary request back while an exact-auth scope owns this service.
    ///
    /// A scope lasts one request, so unrelated work that arrives meanwhile (a feed load next
    /// to a draft sync) waits for it rather than failing and taking the scoped request down
    /// with it. Nothing is sent while the scope is active either way. Returns once no scope is
    /// active, or at the wait limit with one still active: the caller then refuses the
    /// request, which is what stops a request that escaped a scope's own operation and is
    /// being awaited by it.
    private func waitForExactAuthRequestScopeToEnd() async throws {
        let deadline = ContinuousClock.now + exactAuthScopeWaitLimit
        while activeExactAuthRequestScope != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func isExactAuthGeneratedRequestScopeActive(_ scope: ExactAuthGeneratedRequestScope) -> Bool {
        isActiveExactAuthRequestScope(scope)
    }

    private func installAuthContinuityObserverIfNeeded(
        for provider: any AuthContinuityProviding,
        at revision: UInt64
    ) async -> Bool {
        let providerID = ObjectIdentifier(provider)
        if authContinuityObserverProviderID == providerID {
            return isCurrentAuthContinuityProvider(provider, at: revision)
        }

        let installationTask: Task<Void, Never>
        if let installation = authContinuityObserverInstallation,
           installation.providerID == providerID,
           installation.revision == revision
        {
            installationTask = installation.task
        } else {
            let observer: @Sendable () async -> Void = { [weak self] in
                await self?.markAuthContinuityMutation()
            }
            installationTask = Task {
                await provider.installAuthContinuityObserver(observer)
            }
            authContinuityObserverInstallation = (providerID, revision, installationTask)
        }
        await installationTask.value

        guard isCurrentAuthContinuityProvider(provider, at: revision) else {
            clearAuthContinuityObserverInstallation(providerID: providerID, revision: revision)
            return false
        }
        authContinuityObserverProviderID = providerID
        clearAuthContinuityObserverInstallation(providerID: providerID, revision: revision)
        return true
    }

    private func clearAuthContinuityObserverInstallation(
        providerID: ObjectIdentifier,
        revision: UInt64
    ) {
        guard authContinuityObserverInstallation?.providerID == providerID,
              authContinuityObserverInstallation?.revision == revision
        else {
            return
        }
        authContinuityObserverInstallation = nil
    }

    private func isCurrentAuthContinuityProvider(
        _ provider: any AuthContinuityProviding,
        at revision: UInt64
    ) -> Bool {
        guard authContinuityRevision == revision,
              let currentProvider = authProvider as? any AuthContinuityProviding
        else {
            return false
        }
        return currentProvider === provider
    }

    private func exactAuthProvider(
        matching expected: AuthContinuitySnapshot
    ) async -> (provider: any AuthContinuityProviding, revision: UInt64)? {
        let revision = authContinuityRevision
        guard let provider = authProvider as? any AuthContinuityProviding,
              await installAuthContinuityObserverIfNeeded(for: provider, at: revision),
              await exactAuthSnapshot(
                  for: provider,
                  at: revision,
                  matching: expected
              )
        else {
            return nil
        }
        return (provider, revision)
    }

    private func exactAuthSnapshot(
        matching expected: AuthContinuitySnapshot
    ) async -> AuthContinuitySnapshot? {
        guard await exactAuthProvider(matching: expected) != nil else { return nil }
        return expected
    }

    private func exactAuthSnapshot(
        for provider: any AuthContinuityProviding,
        at revision: UInt64,
        matching expected: AuthContinuitySnapshot
    ) async -> Bool {
        guard !authContinuityRevisionExhausted,
              isCurrentAuthContinuityProvider(provider, at: revision)
        else {
            return false
        }
        let providerState = await provider.authContinuityProviderSnapshot()
        guard isCurrentAuthContinuityProvider(provider, at: revision),
              case let .stable(providerSnapshot) = providerState
        else {
            return false
        }
        return AuthContinuitySnapshot(
            did: providerSnapshot.did,
            mode: providerSnapshot.mode,
            generation: revision
        ) == expected
    }

    private func markAuthContinuityMutation() {
        guard !authContinuityRevisionExhausted else { return }
        guard authContinuityRevision < .max - 1 else {
            authContinuityRevision = .max
            authContinuityRevisionExhausted = true
            return
        }
        authContinuityRevision += 1
    }

    #if DEBUG
        func setAuthContinuityRevisionForTesting(_ revision: UInt64) {
            authContinuityRevision = revision
            authContinuityRevisionExhausted = revision == .max
        }
    #endif

    /// Endpoints that go directly to PDS and should never be proxied
    private let neverProxyEndpoints: Set<String> = [
        "app.bsky.actor.getPreferences",
        "app.bsky.actor.putPreferences",
    ]

    // MARK: - Initialization

    /// Initializes a new NetworkService with the specified base URL and authentication service.
    /// - Parameters:
    ///   - baseURL: The base URL for API requests.
    ///   - authService: The authentication service to use for authenticated requests.
    ///   - limits: Network response limits for wire/decoded bytes and expansion ratios.
    ///   - requirePinnedPeerVerification: When `true`, refuses remote HTTPS connections unless
    ///     the transport can verify the final connected peer address (fails closed on Linux
    ///     `FoundationNetworking`, where `libcurl` resolves again without delivering task metrics).
    ///   - allowsLoopback: Whether loopback hosts (`localhost`, `127.0.0.1`, `::1`) are permitted.
    ///     Defaults to ``defaultAllowsLoopback`` (`true` in Debug builds, `false` in Release builds).
    public init(
        baseURL: URL,
        authService: AuthenticationProvider? = nil,
        limits: NetworkResponseLimits = .default,
        requirePinnedPeerVerification: Bool = false,
        allowsLoopback: Bool = NetworkService.defaultAllowsLoopback
    ) {
        self.baseURL = baseURL
        authProvider = authService
        self.limits = limits
        self.allowsLoopback = allowsLoopback

        // Configure URL session
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120.0
        config.timeoutIntervalForResource = 604_800 // 1 week
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false

        // Add standard headers
        config.httpAdditionalHeaders = [
            "Accept": "application/json",
            "Content-Type": "application/json",
            "X-Requested-With": "XMLHttpRequest",
        ]

        config.httpMaximumConnectionsPerHost = 5
        #if DEBUG
            config.protocolClasses = Self.networkTestProtocolClassesLock.withLock {
                Self.networkTestProtocolClasses
            }
        #endif

        // Create a session with a delegate for enhanced security
        let sessionDelegate = HardenedURLSessionDelegate(
            allowsRedirects: true,
            limits: limits,
            requirePinnedPeerVerification: requirePinnedPeerVerification,
            allowsLoopback: allowsLoopback
        )
        self.sessionDelegate = sessionDelegate
        #if DEBUG && canImport(Network) && canImport(Security)
            if let fixture = sessionDelegate.fixtureTransport {
                do { try fixture.configure(config) } catch { preconditionFailure("Invalid debug fixture session") }
            }
        #endif
        session = URLSession(configuration: config, delegate: sessionDelegate, delegateQueue: nil)
        let exactConfig = URLSessionConfiguration.ephemeral
        exactConfig.timeoutIntervalForRequest = config.timeoutIntervalForRequest
        exactConfig.timeoutIntervalForResource = config.timeoutIntervalForResource
        exactConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        exactConfig.httpShouldSetCookies = false
        exactConfig.httpCookieStorage = nil
        exactConfig.urlCredentialStorage = nil
        exactConfig.urlCache = nil
        exactConfig.httpMaximumConnectionsPerHost = 1
        #if DEBUG
            exactConfig.protocolClasses = Self.networkTestProtocolClassesLock.withLock {
                Self.networkTestProtocolClasses
            }
        #endif
        let exactAuthDelegate = HardenedURLSessionDelegate(
            allowsRedirects: false,
            limits: limits,
            requirePinnedPeerVerification: requirePinnedPeerVerification,
            allowsLoopback: allowsLoopback
        )
        exactAuthSessionDelegate = exactAuthDelegate
        #if DEBUG && canImport(Network) && canImport(Security)
            if let fixture = exactAuthDelegate.fixtureTransport {
                do { try fixture.configure(exactConfig) } catch { preconditionFailure("Invalid debug fixture session") }
            }
        #endif
        exactAuthSession = URLSession(
            configuration: exactConfig,
            delegate: exactAuthDelegate,
            delegateQueue: nil
        )
        let anonymousDelegate = HardenedURLSessionDelegate(
            allowsRedirects: true,
            limits: limits,
            requirePinnedPeerVerification: requirePinnedPeerVerification,
            allowsLoopback: allowsLoopback
        )
        anonymousSessionDelegate = anonymousDelegate
        anonymousSession = URLSession(configuration: exactConfig, delegate: anonymousDelegate, delegateQueue: nil)
        LogManager.logDebug("Network Service initialized")
    }

    // MARK: - NetworkServiceProtocol Methods

    func setProtectedResourceMetadata(_ metadata: ProtectedResourceMetadata) {
        exactAuthDestinationGeneration = UUID()
        protectedResourceMetadata = metadata
        LogManager.logInfo("Network Service - Protected Resource Metadata updated")
    }

    func setAuthorizationServerMetadata(_ metadata: AuthorizationServerMetadata) {
        exactAuthDestinationGeneration = UUID()
        authorizationServerMetadata = metadata
        LogManager.logInfo("Network Service - Authorization Server Metadata updated")
    }

    /// Sets the base URL for API requests.
    /// - Parameter url: The new base URL.
    public func setBaseURL(_ url: URL) async {
        exactAuthDestinationGeneration = UUID()
        baseURL = url
        LogManager.logInfo("Network Service - Base URL updated to: \(LogManager.sanitizeURLForLogging(url))")
    }

    public func setGatewayMode(_ enabled: Bool) async {
        exactAuthDestinationGeneration = UUID()
        gatewayMode = enabled
        LogManager.logInfo("🔍 [GATEWAY DEBUG] setGatewayMode called with: \(enabled)")
    }

    /// Sets a custom header for all requests.
    /// - Parameters:
    ///   - name: The header name.
    ///   - value: The header value.
    public func setHeader(name: String, value: String) async {
        LogManager.logSensitiveValue(value, label: "Network Service - Setting header: \(name)", category: .network)
        // Header names are case-insensitive: replace any earlier spelling of this name.
        headers.setHTTPHeader(name, value)
    }

    /// Gets the value of a custom header, matching the name case-insensitively
    /// - Parameter name: Header name
    /// - Returns: Header value if it exists
    func getHeader(name: String) async -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// Removes a custom header, matching the name case-insensitively
    /// - Parameter name: Header name to remove
    public func removeHeader(name: String) async {
        LogManager.logDebug("Network Service - Removing header: \(name)")
        headers.setHTTPHeader(name, nil)
    }

    /// Clears all custom headers
    func clearHeaders() async {
        LogManager.logDebug("Network Service - Clearing all custom headers")
        headers.removeAll()
    }

    /// Sends a fresh request identifier (a UUID) in the named header on every request this
    /// service sends to the client's own origin, so a server or gateway you operate can
    /// correlate its logs with the client's. Requests to third-party hosts that receive no
    /// account credentials never carry it.
    ///
    /// Petrel sends no request-identifier header unless you set one.
    /// - Parameter name: The header name, for example `X-Request-Id`; `nil` stops sending it.
    public func setRequestIDHeader(name: String?) async {
        requestIDHeaderName = name?.isEmpty == true ? nil : name
    }

    /// Sets the User-Agent header
    /// - Parameter userAgent: The user agent string
    public func setUserAgent(_ userAgent: String) async {
        self.userAgent = userAgent
        await setHeader(name: "User-Agent", value: userAgent)
    }

    /// Sets the atproto-proxy header for directing requests to specific services
    /// - Parameters:
    ///   - did: The DID of the target service
    ///   - service: The service identifier
    func setProxyHeader(did: String, service: String) async {
        await setHeader(name: "atproto-proxy", value: "\(did)#\(service)")
    }

    /// Sets the atproto-accept-labelers header with proper formatting
    /// - Parameter labelers: Array of tuples containing labeler DIDs and redaction flags
    func setAcceptLabelers(_ labelers: [(did: String, redact: Bool)]) async {
        // Format according to RFC-8941 structured syntax
        let headerValue = labelers.map { labeler -> String in
            if labeler.redact {
                return "\(labeler.did);redact"
            } else {
                return labeler.did
            }
        }.joined(separator: ", ")

        if !headerValue.isEmpty {
            await setHeader(name: "atproto-accept-labelers", value: headerValue)
        } else {
            // If empty, remove the header
            await removeHeader(name: "atproto-accept-labelers")
        }
    }

    /// Sets the service DID for a given lexicon namespace prefix
    /// - Parameters:
    ///   - serviceDID: The service DID (e.g., "did:web:api.bsky.app#bsky_appview")
    ///   - namespace: The lexicon namespace prefix (e.g., "app.bsky", "chat.bsky")
    public func setServiceDID(_ serviceDID: String, for namespace: String) async {
        serviceDIDMapping[namespace] = serviceDID
        LogManager.logInfo("Network Service - Set service DID '\(serviceDID)' for namespace '\(namespace)'")
        LogManager.logDebug("Network Service - Current service DID mappings: \(serviceDIDMapping)")
    }

    /// Gets the service DID for a given endpoint, if configured
    /// - Parameter endpoint: The full endpoint (e.g., "app.bsky.feed.getTimeline")
    /// - Returns: The service DID if one is configured for this endpoint's namespace, nil otherwise
    public func getServiceDID(for endpoint: String) async -> String? {
        // Special case: preferences endpoints go directly to PDS, never proxied
        if neverProxyEndpoints.contains(endpoint) {
            LogManager.logDebug("Network Service - getServiceDID for preferences endpoint '\(endpoint)': nil (PDS direct)")
            return nil
        }

        // Find the matching namespace prefix
        // Try longest match first (e.g., "chat.bsky" before "chat")
        let sortedPrefixes = serviceDIDMapping.keys.sorted { $0.count > $1.count }
        for prefix in sortedPrefixes {
            if endpoint.hasPrefix(prefix + ".") || endpoint == prefix {
                let did = serviceDIDMapping[prefix]
                LogManager.logDebug("Network Service - getServiceDID for '\(endpoint)' matched prefix '\(prefix)': \(did ?? "nil")")
                return did
            }
        }

        LogManager.logDebug("Network Service - getServiceDID for '\(endpoint)': No matching prefix found")
        return nil
    }

    /// Extracts the content labelers from a response header
    /// - Parameter response: The HTTP response
    /// - Returns: Array of tuples containing labeler DIDs and redaction flags
    nonisolated func extractContentLabelers(from response: HTTPURLResponse) async -> [(
        did: String, redact: Bool
    )] {
        // Header names are case-insensitive; `allHeaderFields` is keyed as the
        // transport delivered them (lower case over HTTP/2, canonicalised by
        // Darwin, as received on Linux), so look the name up without regard to case.
        guard let contentLabelers = response.value(forHTTPHeaderField: "atproto-content-labelers")
        else {
            return []
        }

        return parseLabelerHeader(contentLabelers)
    }

    /// Validates a queued gateway rejection against this provider's current storage.
    public func isCurrentGatewaySessionFailure(_ context: GatewaySessionFailureContext) async -> Bool {
        guard gatewayMode, let authProvider else { return false }
        return await authProvider.isCurrentGatewaySessionFailure(context)
    }

    /// Revalidates and consumes the rejection without releasing the provider's mutation gate.
    public func withCurrentGatewaySessionFailure(
        _ context: GatewaySessionFailureContext,
        perform: @MainActor @Sendable () -> Void
    ) async -> Bool {
        guard gatewayMode, let authProvider else { return false }
        return await authProvider.withCurrentGatewaySessionFailure(context, perform: perform)
    }

    /// Sets the authentication provider for authenticated requests.
    public func setAuthenticationProvider(_ provider: AuthenticationProvider) async {
        await requestDeduplicator.cancelAllRequests()
        if let continuityProvider = provider as? any AuthContinuityProviding,
           let currentProvider = authProvider as? any AuthContinuityProviding,
           currentProvider === continuityProvider
        {
            let revision = authContinuityRevision
            _ = await installAuthContinuityObserverIfNeeded(for: continuityProvider, at: revision)
            return
        }

        markAuthContinuityMutation()
        authProvider = provider
        authContinuityObserverProviderID = nil
        if let continuityProvider = provider as? any AuthContinuityProviding {
            let revision = authContinuityRevision
            _ = await installAuthContinuityObserverIfNeeded(for: continuityProvider, at: revision)
        }
    }

    /// Sets the connection policy adapter for controlling connection routing
    /// - Parameter adapter: The connection policy adapter
    public func setConnectionPolicyAdapter(_ adapter: any ConnectionPolicyAdapter?) {
        exactAuthDestinationGeneration = UUID()
        connectionPolicyAdapter = adapter
        LogManager.logInfo("Network Service - Connection policy adapter \(adapter == nil ? "removed" : "set")")
    }

    enum EndpointType {
        case authorizationServer
        case protectedResource
        case other
    }

    func determineSecurityPolicy(for url: URL) -> RequestSecurityPolicy {
        guard let origin = ExactAuthRequestOrigin(url) else {
            // Non-HTTPS or invalid URL -> unauthenticated
            return .unauthenticated
        }

        // Public discovery and unauthenticated endpoints
        let path = url.path
        if path.hasPrefix("/.well-known/") || path.hasPrefix("/oauth/") || url.host?.lowercased() == "plc.directory" {
            return .unauthenticated
        }

        let segments = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let isXRPC = segments.contains("xrpc")

        // In gateway mode, xrpc requests targeting the authorized gateway origin require auth
        if gatewayMode {
            if isXRPC {
                if let baseOrigin = ExactAuthRequestOrigin(baseURL), origin == baseOrigin {
                    return .authenticated(recipient: origin)
                }
            }
            return .unauthenticated
        }

        if segments.contains("com.atproto.server.createSession") {
            return .unauthenticated
        }
        // Standard OAuth mode - check metadata match
        if let authServerMetadata = authorizationServerMetadata,
           let authServerURL = URL(string: authServerMetadata.issuer),
           let authOrigin = ExactAuthRequestOrigin(authServerURL),
           origin == authOrigin
        {
            if url.absoluteString == authServerMetadata.tokenEndpoint
                || url.absoluteString == authServerMetadata.authorizationEndpoint
                || url.absoluteString == authServerMetadata.pushedAuthorizationRequestEndpoint
            {
                return .unauthenticated
            } else {
                return .authenticated(recipient: origin)
            }
        } else if let protectedResourceMetadata = protectedResourceMetadata,
                  let resOrigin = ExactAuthRequestOrigin(protectedResourceMetadata.resource),
                  origin == resOrigin
        {
            return .authenticated(recipient: origin)
        } else if let baseOrigin = ExactAuthRequestOrigin(baseURL), origin == baseOrigin, isXRPC {
            return .authenticated(recipient: origin)
        } else {
            return .unauthenticated
        }
    }

    func determineEndpointTypeAndAuthRequirement(for url: URL) -> (EndpointType, Bool) {
        let policy = determineSecurityPolicy(for: url)
        switch policy {
        case .unauthenticated:
            return (.other, false)
        case .authenticated:
            return (.protectedResource, true)
        }
    }

    func request(_ request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url else {
            throw NetworkError.invalidURL
        }
        let approvedAddresses: Set<String>
        do {
            approvedAddresses = try await validateAndResolveURL(url)
        } catch {
            LogManager.logError("Security validation failed for URL: \(LogManager.sanitizeURLForLogging(url))")
            throw error
        }
        let policy = determineSecurityPolicy(for: url)
        var authCtx_simple: AuthContext? = nil
        defer {
            authCtx_simple?.releaseAuthenticationLease()
        }
        let (authedRequest, authedCtx) = try await attachCredentialsIfAuthorized(request, policy: policy)
        authCtx_simple = authedCtx
        // As in the retrying path: a third-party origin that is sent no credentials is sent no
        // client-wide or session default headers either.
        let anonymousRequest = Self.anonymousThirdPartyRequest(
            authedRequest,
            additionalHeaders: nil,
            clientHeaders: headers,
            policy: policy,
            authContext: authedCtx,
            baseURL: baseURL
        )
        let requestToSend = anonymousRequest.map(Self.withAnonymousSessionDefaults) ?? authedRequest
        // Perform the request using the internal session
        do {
            LogManager.logRequest(requestToSend)
            let launchedCtx = authCtx_simple
            let (data, response) = try await Self.executeDataTask(
                requestToSend,
                using: anonymousRequest == nil ? session : anonymousSession,
                delegate: anonymousRequest == nil ? sessionDelegate : anonymousSessionDelegate,
                limits: Self.scopedResponseLimits,
                approvedAddresses: approvedAddresses,
                onLaunch: { launchedCtx?.releaseAuthenticationLease() }
            )
            authCtx_simple?.releaseAuthenticationLease()

            if let httpResponse = response as? HTTPURLResponse {
                LogManager.logResponse(httpResponse, data: data)

                // Immediately capture and store DPoP-Nonce (case-insensitive) before any status handling
                if let authProvider = authProvider, let url = requestToSend.url {
                    var foundNonce: String? = nil
                    for (key, value) in httpResponse.allHeaderFields {
                        if let keyString = key as? String,
                           keyString.caseInsensitiveCompare("DPoP-Nonce") == .orderedSame
                        {
                            foundNonce = value as? String
                            break
                        }
                    }

                    if let nonce = foundNonce {
                        LogManager.logSensitiveValue(
                            nonce,
                            label: "Network Service (simple) - Storing nonce from status \(httpResponse.statusCode) for \(url.host ?? "N/A")",
                            category: .network
                        )
                        await authProvider.updateDPoPNonce(
                            for: url,
                            from: ["DPoP-Nonce": nonce],
                            did: authCtx_simple?.did,
                            jkt: authCtx_simple?.jkt
                        )
                    }
                }
            }
            // Basic check for HTTP errors, more detailed handling is in the other request method
            if let httpResponse = response as? HTTPURLResponse,
               !(200 ..< 300).contains(httpResponse.statusCode)
            {
                LogManager.logDebug(
                    "Request to \(LogManager.sanitizeURLForLogging(url)) failed with status code: \(httpResponse.statusCode)"
                )
            }
            return (data, response)
        } catch {
            if let netError = error as? NetworkError {
                throw netError
            }
            LogManager.logError("Network request failed for \(LogManager.sanitizeURLForLogging(url)): \(error)")
            throw NetworkError.requestFailed
        }
    }

    /// Performs a network request with the provided URLRequest.
    /// - Parameter request: The URLRequest to perform.
    /// - Parameter skipTokenRefresh: Whether to skip token refresh.
    /// - Parameter additionalHeaders: Optional additional headers to include with this specific request.
    /// - Returns: A tuple containing the response data and URLResponse.
    func request(_ request: URLRequest, skipTokenRefresh: Bool = false, additionalHeaders: [String: String]? = nil) async throws -> (
        Data, URLResponse
    ) {
        guard let requestURL = request.url else {
            throw NetworkError.invalidURL
        }
        // One final policy gate: validate URL before any send (including exact auth continuity)
        let approvedAddresses: Set<String>
        do {
            approvedAddresses = try await validateAndResolveURL(requestURL)
        } catch {
            LogManager.logError("Security validation failed for URL: \(LogManager.sanitizeURLForLogging(requestURL))")
            throw error
        }

        if let scope = ExactAuthGeneratedRequestScopeContext.current {
            return try await requestWithExactAuthContinuity(
                request,
                additionalHeaders: additionalHeaders,
                scope: scope,
                approvedAddresses: approvedAddresses
            )
        }
        try await waitForExactAuthRequestScopeToEnd()
        if let activeExactAuthRequestScope {
            activeExactAuthRequestScope.state.failContinuity()
            throw ExactAuthGeneratedRequestContinuityError()
        }

        let currentRequest = request
        let returnsTerminalHTTPErrorResponses =
            Self.terminalHTTPErrorResponseRequest ==
            HTTPErrorResponseRequestIdentity(
                networkService: self,
                request: currentRequest
            )

        let policy = determineSecurityPolicy(for: requestURL)
        let scopedLimits = Self.scopedResponseLimits
        let initialDestinationGeneration = exactAuthDestinationGeneration
        let initialBaseURL = baseURL
        let initialActiveDID = await authProvider?.currentAuthenticatedAccountDID()
        var boundAuthDID = initialActiveDID

        var retryCount = 0

        while retryCount < maxRetries {
            if retryCount > 0 {
                let currentActiveDID = await authProvider?.currentAuthenticatedAccountDID()
                guard exactAuthDestinationGeneration == initialDestinationGeneration,
                      baseURL == initialBaseURL,
                      determineSecurityPolicy(for: requestURL) == policy,
                      currentActiveDID == initialActiveDID
                else {
                    LogManager.logError(
                        "Network Service - Aborting retry \(retryCount)/\(maxRetries) due to destination or account drift for \(LogManager.sanitizeURLForLogging(requestURL))"
                    )
                    throw NetworkError.authenticationRequired
                }
            }

            var requestToSend = currentRequest
            var authCtx: AuthContext? = nil
            defer {
                authCtx?.releaseAuthenticationLease()
            }

            let (authedRequest, authedCtx) = try await attachCredentialsIfAuthorized(
                requestToSend,
                policy: policy,
                skipTokenRefresh: skipTokenRefresh
            )
            requestToSend = authedRequest
            authCtx = authedCtx

            let postAttachActiveDID = await authProvider?.currentAuthenticatedAccountDID()
            guard exactAuthDestinationGeneration == initialDestinationGeneration,
                  baseURL == initialBaseURL,
                  postAttachActiveDID == initialActiveDID
            else {
                LogManager.logError(
                    "Network Service - Aborting request after credential preparation due to destination or account drift for \(LogManager.sanitizeURLForLogging(requestURL))"
                )
                throw NetworkError.authenticationRequired
            }
            if retryCount == 0 {
                if let attachedDID = authedCtx?.did {
                    if let expectedDID = boundAuthDID, attachedDID != expectedDID {
                        LogManager.logError(
                            "Network Service - Aborting request after credential preparation due to account drift for \(LogManager.sanitizeURLForLogging(requestURL))"
                        )
                        throw NetworkError.authenticationRequired
                    }
                    boundAuthDID = attachedDID
                } else {
                    boundAuthDID = nil
                }
            } else if authedCtx?.did != boundAuthDID {
                LogManager.logError(
                    "Network Service - Aborting retry \(retryCount)/\(maxRetries): credential DID changed mid-flight for \(LogManager.sanitizeURLForLogging(requestURL))"
                )
                throw NetworkError.authenticationRequired
            }

            // A third-party origin that is sent no account credentials (a handle host, a did:web
            // host, the PLC directory) is sent nothing else about the account or the app: no
            // client-wide headers such as atproto-proxy and atproto-accept-labelers, no request
            // correlation headers, and no session default headers.
            let anonymousRequest = Self.anonymousThirdPartyRequest(
                requestToSend,
                additionalHeaders: additionalHeaders,
                clientHeaders: headers,
                policy: policy,
                authContext: authCtx,
                baseURL: baseURL
            )
            let isAnonymousThirdParty = anonymousRequest != nil
            if let anonymousRequest {
                requestToSend = anonymousRequest
            }

            // Add custom headers
            for (name, value) in headers
                where !isAnonymousThirdParty || name.caseInsensitiveCompare("User-Agent") == .orderedSame
            {
                requestToSend.setValue(value, forHTTPHeaderField: name)
            }

            // Add additional headers for this specific request
            if let additionalHeaders = additionalHeaders {
                for (name, value) in additionalHeaders {
                    // If we're not targeting the PDS host, do not attach atproto-proxy
                    if name.lowercased() == "atproto-proxy",
                       let h = requestToSend.url?.host,
                       h != baseURL.host
                    {
                        // Skip proxy header for direct-to-service requests
                        continue
                    }
                    requestToSend.setValue(value, forHTTPHeaderField: name)
                    if name == "atproto-proxy" {
                        LogManager.logDebug("Network Service - Setting atproto-proxy header: \(value) for endpoint: \(requestToSend.url?.path ?? "unknown")")
                    }
                }
            }
            if let userAgent = userAgent {
                requestToSend.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            }

            // Request ID for log correlation; sent only when the app opted in.
            #if DEBUG
                let requestId = UUID().uuidString
            #endif
            if isAnonymousThirdParty {
                requestToSend = Self.withAnonymousSessionDefaults(requestToSend)
            } else if let requestIDHeaderName {
                #if DEBUG
                    requestToSend.setValue(requestId, forHTTPHeaderField: requestIDHeaderName)
                #else
                    requestToSend.setValue(UUID().uuidString, forHTTPHeaderField: requestIDHeaderName)
                #endif
            }

            // Log structured request shape for debugging
            #if DEBUG
                let requestStartTime = Date()
                if let url = requestToSend.url {
                    let bodySize = requestToSend.httpBody?.count ?? 0
                    let bodyShape = requestToSend.httpBody.flatMap { LogManager.jsonShape(from: $0) }
                    LogManager.logStructuredRequest(
                        requestId: requestId,
                        method: requestToSend.httpMethod ?? "GET",
                        url: url,
                        bodySize: bodySize,
                        bodyShape: bodyShape,
                        gatewayMode: gatewayMode
                    )
                }
            #endif

            // Perform the request with deduplication
            do {
                LogManager.logRequest(requestToSend)

                let request = requestToSend

                // Use deduplicator for non-refresh requests to prevent concurrent identical calls
                // Gateway requests must stay distinct across same-DID bearer rotation.
                let authIdentity = gatewayMode
                    ? request.value(forHTTPHeaderField: "Authorization")
                    : (authCtx?.did ?? request.value(forHTTPHeaderField: "Authorization"))
                // The lifecycle lease only has to cover credential attachment through task launch.
                // Holding it until the response arrives serializes every authenticated gateway
                // request; stale-credential 401s are already scoped by the credential-bound proof.
                let launchedCtx = authCtx
                let releaseLease: @Sendable () -> Void = { launchedCtx?.releaseAuthenticationLease() }
                let transportSession = isAnonymousThirdParty ? anonymousSession : session
                let transportDelegate = isAnonymousThirdParty ? anonymousSessionDelegate : sessionDelegate
                let (data, response) = if !skipTokenRefresh, scopedLimits == nil {
                    try await requestDeduplicator.deduplicate(
                        request: request,
                        authIdentity: authIdentity,
                        ignoringHeaders: requestIDHeaderName.map { [$0] } ?? [],
                        onJoinExisting: releaseLease
                    ) { @Sendable [transportSession, transportDelegate, approvedAddresses] in
                        try await Self.executeDataTask(
                            request,
                            using: transportSession,
                            delegate: transportDelegate,
                            approvedAddresses: approvedAddresses,
                            onLaunch: releaseLease
                        )
                    }
                } else {
                    // Skip deduplication for refresh requests to avoid circular dependencies,
                    // and for scoped response limits so no request shares another's limits.
                    try await Self.executeDataTask(
                        requestToSend,
                        using: transportSession,
                        delegate: transportDelegate,
                        limits: scopedLimits,
                        approvedAddresses: approvedAddresses,
                        onLaunch: releaseLease
                    )
                }
                authCtx?.releaseAuthenticationLease()

                // Get data and ensure we have a valid HTTP response
                guard let httpResponse = response as? HTTPURLResponse else {
                    LogManager.logError(
                        "Network Service - Received non-HTTP response for \(requestToSend.url.map { LogManager.sanitizeURLForLogging($0) } ?? "Unknown URL")"
                    )
                    throw NetworkError.invalidResponse(description: "Received non-HTTP response")
                }
                // executeDataTask has already applied the shared response pipeline.
                let decompressedData = data
                // Log structured response shape for BFF debugging
                #if DEBUG
                    let elapsedMs = Int(Date().timeIntervalSince(requestStartTime) * 1000)
                    let responseShape = LogManager.jsonShape(from: decompressedData)
                    LogManager.logStructuredResponse(
                        requestId: requestId,
                        status: httpResponse.statusCode,
                        elapsedMs: elapsedMs,
                        bodySize: decompressedData.count,
                        bodyShape: responseShape
                    )
                #endif

                // Log the response
                LogManager.logResponse(httpResponse, data: decompressedData) // *** STORE NONCE IMMEDIATELY AFTER RECEIVING RESPONSE ***
                // This ensures the nonce is stored *before* any retry logic based on status code.
                if let authProvider = authProvider, let url = requestToSend.url {
                    // Look for DPoP-Nonce header with case-insensitive matching
                    var foundNonce: String? = nil

                    // Iterate through headers and compare keys case-insensitively
                    for (key, value) in httpResponse.allHeaderFields {
                        if let keyString = key as? String, // Make sure key is a String
                           keyString.caseInsensitiveCompare("DPoP-Nonce") == .orderedSame
                        { // Case-insensitive compare
                            foundNonce = value as? String // Get the value if key matches
                            LogManager.logDebug("Network Service - Found nonce with header name: \(keyString)")
                            break // Stop searching once found
                        }
                    }

                    if let nonce = foundNonce {
                        LogManager.logSensitiveValue(
                            nonce,
                            label: "Network Service - Storing nonce from \(httpResponse.statusCode) response for \(url.host ?? "N/A")",
                            category: .network
                        )

                        // Create a header dictionary with the expected case for the key
                        let nonceHeaders = ["DPoP-Nonce": nonce]

                        // Pass the found nonce to the auth provider, scoping to DID and JKT
                        await authProvider.updateDPoPNonce(
                            for: url,
                            from: nonceHeaders,
                            did: authCtx?.did,
                            jkt: authCtx?.jkt
                        )

                        LogManager.logDebug(
                            "Network Service - Nonce storage complete for \(url.host ?? "N/A")", category: .network
                        )
                    } else {
                        LogManager.logDebug(
                            "Network Service - No DPoP-Nonce header found in \(httpResponse.statusCode) response."
                        )
                    }
                } else if skipTokenRefresh {
                    LogManager.logDebug("Network Service - Skipping automatic nonce update because skipTokenRefresh is true.")
                }

                // Handle response based on status code
                switch httpResponse.statusCode {
                case 200 ..< 300:
                    // Success - just return the data and response
                    return (decompressedData, httpResponse)

                case 401:
                    // A third-party origin that was sent no account credentials cannot report on
                    // the account session. Its 401 must not force a token refresh, must not get
                    // the request sent again with credentials attached by the auth strategy,
                    // and must not broadcast an automatic logout.
                    if isAnonymousThirdParty {
                        LogManager.logInfo(
                            "Network Service - 401 from a third-party origin that received no credentials; not a session failure."
                        )
                        if returnsTerminalHTTPErrorResponses {
                            return (decompressedData, httpResponse)
                        }
                        throw NetworkError.responseError(statusCode: 401)
                    }

                    // Handle unauthorized (401)
                    guard let authProvider = authProvider, let url = requestToSend.url else {
                        // No session was involved (an unauthenticated client), so there is
                        // nothing to refresh and no session to log out of. The server's
                        // error body goes to the caller unchanged.
                        LogManager.logInfo(
                            "Network Service - 401 without an auth provider for \(requestToSend.url.map { LogManager.sanitizeURLForLogging($0) } ?? "Unknown URL"); not a session failure."
                        )
                        if returnsTerminalHTTPErrorResponses {
                            return (decompressedData, httpResponse)
                        }
                        throw NetworkError.authenticationRequired
                    }

                    LogManager.logInfo("Network Service - Received 401 for \(LogManager.sanitizeURLForLogging(url)). Analyzing response.")

                    // A 401 minted by a proxied service (atproto-proxy) for its own
                    // device/authorization state is not a PDS session failure: refreshing
                    // cannot fix it and auto-logout destroys a healthy session. Only the
                    // codes that actually mean "your account session is bad" fall through.
                    if let proxyTarget = requestToSend.value(forHTTPHeaderField: "atproto-proxy"),
                       let serviceError = Self.serviceScopedUnauthorizedError(in: decompressedData)
                    {
                        LogManager.logInfo(
                            "Network Service - 401 from proxied service \(proxyTarget) is service-scoped (\(serviceError)); not refreshing session."
                        )
                        if returnsTerminalHTTPErrorResponses {
                            return (decompressedData, httpResponse)
                        }
                        throw NetworkError.serverError(code: 401, message: serviceError)
                    }

                    // In gateway mode, don't try to handle DPoP nonce errors - gateway should handle them
                    // Just delegate to the auth provider's handleUnauthorizedResponse
                    if gatewayMode {
                        LogManager.logInfo("Network Service - Gateway mode: delegating 401 to auth provider")
                        do {
                            let (retryData, retryResponse) = try await authProvider.handleUnauthorizedResponse(
                                httpResponse, data: decompressedData, for: requestToSend, context: authCtx
                            )
                            return (retryData, retryResponse)
                        } catch let rejection as ScopedGatewaySessionRejection {
                            // Await delivery; do not create another unstructured event task.
                            // Consumers still revalidate, since observers can suspend.
                            if await authProvider.isCurrentGatewaySessionFailure(rejection.context) {
                                await AuthEventBroadcaster.shared.broadcast(.gatewaySessionRejected(
                                    context: rejection.context, reason: rejection.reason
                                ))
                            }
                            throw NetworkError.authenticationRequired
                        } catch let gatewayError as ConfidentialGatewayStrategy.GatewayError {
                            LogManager.logError(
                                "Network Service - Gateway mode: auth provider returned gateway error: \(gatewayError)"
                            )

                            // Without a credential-bound proof, this is a request failure,
                            // never authority to invalidate whichever account is now active.
                            throw NetworkError.authenticationRequired
                        } catch {
                            LogManager.logError("Network Service - Gateway mode: auth provider failed to handle 401: \(error)")
                            // Storage/transport/unknown errors cannot prove session expiry.
                            throw NetworkError.authenticationRequired
                        }
                    }

                    // Nonce was already stored above, before the switch statement.

                    // 2. Check if it's specifically a 'use_dpop_nonce' error
                    var isNonceError = false
                    if let errorResponse = try? PetrelJSON.decode(OAuthErrorResponse.self, from: decompressedData),
                       errorResponse.error == "use_dpop_nonce"
                    {
                        isNonceError = true
                        LogManager.logInfo("Network Service - 401 error is 'use_dpop_nonce'.")
                    } else {
                        // Also check WWW-Authenticate header (though Bluesky uses response body)
                        // RFC 9449 §9 signals this through the header; header names
                        // are case-insensitive, so no literal-key dictionary lookup.
                        if let wwwAuth = httpResponse.value(forHTTPHeaderField: "WWW-Authenticate"),
                           wwwAuth.lowercased().contains("error=\"use_dpop_nonce\"")
                        {
                            isNonceError = true
                            LogManager.logInfo(
                                "Network Service - 401 error is 'use_dpop_nonce' (found in WWW-Authenticate)."
                            )
                        } else {
                            LogManager.logInfo(
                                "Network Service - 401 error is NOT 'use_dpop_nonce'. Will attempt standard token refresh."
                            )
                        }
                    }

                    // 3. Handle based on error type
                    if isNonceError {
                        LogManager.logInfo("METRIC dpop_nonce_retry_total origin=protected_resource jkt=\(authCtx?.jkt ?? "unknown")")
                        // If it's a nonce error, make sure nonce is stored properly before retrying
                        if let nonce = httpResponse.value(forHTTPHeaderField: "DPoP-Nonce") {
                            let responseHeaders = ["DPoP-Nonce": nonce]
                            // Explicitly store the nonce again, to be double-sure
                            LogManager.logSensitiveValue(
                                nonce,
                                label: "Network Service - Re-storing nonce for domain \(url.host?.lowercased() ?? "unknown") before retry",
                                category: .network
                            )

                            // Store the nonce specifically for this retry, using DID/JKT captured for this request if present
                            await authProvider.updateDPoPNonce(
                                for: url,
                                from: responseHeaders,
                                did: authCtx?.did,
                                jkt: authCtx?.jkt
                            )

                            LogManager.logInfo(
                                "Network Service - Nonce storage completed, proceeding with retry."
                            )
                        }

                        // Limit nonce-based retry strictly to one attempt
                        if retryCount >= 1 {
                            LogManager.logError("Network Service - Already retried once for use_dpop_nonce; aborting further retries.")
                            throw NetworkError.maxRetryAttemptsReached
                        }
                        retryCount = 1
                        LogManager.logInfo(
                            "Network Service - Retrying request (\(retryCount)/\(maxRetries)) after storing DPoP nonce for \(LogManager.sanitizeURLForLogging(url))."
                        )

                        continue // Continue to the next iteration of the while loop
                    } else if !skipTokenRefresh {
                        // If it's NOT a nonce error, and we're allowed to refresh, attempt standard token refresh via handleUnauthorizedResponse
                        LogManager.logInfo(
                            "Network Service - Attempting standard token refresh/handling for 401 on \(LogManager.sanitizeURLForLogging(url))."
                        )
                        guard exactAuthDestinationGeneration == initialDestinationGeneration,
                              baseURL == initialBaseURL,
                              await authProvider.currentAuthenticatedAccountDID() == initialActiveDID
                        else {
                            throw NetworkError.authenticationRequired
                        }
                        do {
                            // Use the authProvider's handler (which should attempt refresh)
                            let (retryData, retryResponse) = try await authProvider.handleUnauthorizedResponse(
                                httpResponse, data: decompressedData, for: requestToSend, context: authCtx
                            )
                            LogManager.logInfo(
                                "Network Service - Successfully handled non-nonce 401 via authProvider."
                            )
                            return (retryData, retryResponse) // Return the result of the successful handling
                        } catch let statusError as AccountStatusError {
                            // The server refused because of the account's hosting
                            // status, not its credentials: report that, and leave
                            // the session alone for the app to act on.
                            throw statusError
                        } catch {
                            LogManager.logError(
                                "Network Service - authProvider failed to handle non-nonce 401: \(error). Giving up."
                            )
                            let autoLogoutDID = authCtx?.did ?? ""
                            // Broadcast auto-logout event so UI can redirect to reauth
                            Task {
                                await AuthEventBroadcaster.shared.broadcast(.autoLogoutTriggered(did: autoLogoutDID, reason: "401_token_refresh_failed"))
                            }
                            throw NetworkError.authenticationRequired // Throw if handling fails
                        }
                    } else {
                        // Is NOT a nonce error, but we are skipping token refresh (e.g., during refresh itself)
                        LogManager.logError("Network Service - Received non-nonce 401 but skipping refresh for \(LogManager.sanitizeURLForLogging(url)). Cannot proceed.")
                        let autoLogoutDID = authCtx?.did ?? ""
                        // Broadcast auto-logout event so UI can redirect to reauth
                        Task {
                            await AuthEventBroadcaster.shared.broadcast(.autoLogoutTriggered(did: autoLogoutDID, reason: "401_skip_refresh"))
                        }
                        throw NetworkError.authenticationRequired // Cannot handle this 401
                    }

                // Handle 400 responses - check for ExpiredToken error which needs token refresh
                case 400:
                    let maxDiag = NetworkResponseLimits.default.maximumDiagnosticBytes
                    let diagData = decompressedData.prefix(maxDiag)
                    let responseBody = String(data: diagData, encoding: .utf8) ?? "<binary data>"
                    let truncatedSuffix = decompressedData.count > maxDiag ? "... [truncated to \(maxDiag) bytes]" : ""
                    let redactedBody = (responseBody.count > 500 ? String(responseBody.prefix(500)) + "..." : responseBody) + truncatedSuffix
                    LogManager.logError(
                        "Network Service - 400 Bad Request for \(requestToSend.url.map { LogManager.sanitizeURLForLogging($0) } ?? "Unknown URL")"
                    )
                    LogManager.logError(
                        "Network Service - 400 Response body: \(redactedBody)"
                    )

                    // Check if this is an ExpiredToken error that needs refresh
                    if Self.xrpcErrorName(in: decompressedData) == "ExpiredToken",
                       let authProvider = authProvider, !skipTokenRefresh
                    {
                        LogManager.logError(
                            "Network Service - 400 ExpiredToken detected, attempting token refresh for \(requestToSend.url.map { LogManager.sanitizeURLForLogging($0) } ?? "Unknown URL")"
                        )

                        // Attempt token refresh
                        do {
                            let refreshResult = try await authProvider.refreshTokenIfNeeded()
                            LogManager.logError(
                                "Network Service - Token refresh result after ExpiredToken: \(refreshResult)"
                            )

                            // Retry the request with the new token
                            retryCount += 1
                            if retryCount < maxRetries {
                                LogManager.logError(
                                    "Network Service - Retrying request after ExpiredToken refresh (attempt \(retryCount)/\(maxRetries))"
                                )
                                continue // Go to next iteration of the while loop
                            }
                        } catch {
                            LogManager.logError(
                                "Network Service - Token refresh failed after ExpiredToken: \(error)"
                            )
                        }
                    }

                    // Log request headers (redact auth)
                    if let headers = requestToSend.allHTTPHeaderFields {
                        let redactedHeaders = Self.redactedHeadersForLogging(headers)
                        LogManager.logError(
                            "Network Service - 400 Request headers: \(redactedHeaders)"
                        )
                    }
                    return (decompressedData, httpResponse) // Return data and response for caller inspection

                case 402 ..< 500: // Other client errors
                    LogManager.logError(
                        "Network Service - Client error \(httpResponse.statusCode) for \(requestToSend.url.map { LogManager.sanitizeURLForLogging($0) } ?? "Unknown URL")"
                    )
                    if returnsTerminalHTTPErrorResponses {
                        return (decompressedData, httpResponse)
                    }
                    throw NetworkError.responseError(statusCode: httpResponse.statusCode)

                case 500 ..< 600:
                    // Server errors - may be worth retrying
                    LogManager.logError(
                        "Network Service - Server error \(httpResponse.statusCode) for \(requestToSend.url.map { LogManager.sanitizeURLForLogging($0) } ?? "Unknown URL"). Retry \(retryCount + 1)/\(maxRetries)."
                    )
                    retryCount += 1
                    // 501 means the endpoint is not implemented: the XRPC specification says
                    // not to retry. A request that is not a GET may have been processed
                    // before the gateway failed, so sending it again could apply it twice.
                    let mayRetry = httpResponse.statusCode != 501 && Self.isSafeToResend(requestToSend)
                    if retryCount >= maxRetries || !mayRetry {
                        if returnsTerminalHTTPErrorResponses {
                            return (decompressedData, httpResponse)
                        }
                        throw NetworkError.responseError(statusCode: httpResponse.statusCode)
                    }

                    // Exponential backoff with jitter, or the delay the server asked for.
                    let baseDelay = min(pow(2.0, Double(retryCount)), 8.0) // Cap at 8 seconds
                    let jitter = Double.random(in: 0.8 ... 1.2) // Add ±20% jitter
                    let delaySeconds = Self.retryAfterSeconds(in: httpResponse) ?? baseDelay * jitter

                    LogManager.logInfo(
                        "Network Service - Waiting \(String(format: "%.1f", delaySeconds))s before retry \(retryCount)/\(maxRetries)"
                    )
                    #if DEBUG
                        Self.retryDelayObserver?(delaySeconds)
                    #endif
                    try await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                    continue // Go to next iteration of the while loop

                default:
                    // 1xx, 3xx that were not followed, and codes outside HTTP's range: the
                    // caller still gets the status and, on the typed path, the body.
                    LogManager.logError(
                        "Network Service - Unexpected status code \(httpResponse.statusCode) for \(requestToSend.url.map { LogManager.sanitizeURLForLogging($0) } ?? "Unknown URL")"
                    )
                    if returnsTerminalHTTPErrorResponses {
                        return (decompressedData, httpResponse)
                    }
                    throw NetworkError.responseError(statusCode: httpResponse.statusCode)
                }

            } catch let error as URLError
                where error.code == .timedOut || error.code == .cannotFindHost
                || error.code == .cannotConnectToHost || error.code == .networkConnectionLost
            {
                LogManager.logDebug(
                    "Network Service - Network error: \(error.localizedDescription). Retry \(retryCount + 1)/\(maxRetries)."
                )
                retryCount += 1
                // A failure to reach the host means nothing was sent, so any request can be
                // retried. A timeout or a dropped connection may come after the server
                // processed the request; only a GET is safe to send again then.
                let neverSent = error.code == .cannotFindHost || error.code == .cannotConnectToHost
                if retryCount >= maxRetries || !(neverSent || Self.isSafeToResend(currentRequest)) {
                    LogManager.logError("Network Service - Not retrying after network error.")
                    throw NetworkError.requestFailed // Or map specific URLError codes
                }

                // Enhanced exponential backoff for network errors with jitter
                let baseDelay = min(pow(2.0, Double(retryCount)), 10.0) // Cap at 10 seconds for network errors
                let jitter = Double.random(in: 0.7 ... 1.3) // Add ±30% jitter for network errors
                let delaySeconds = baseDelay * jitter

                LogManager.logInfo(
                    "Network Service - Waiting \(String(format: "%.1f", delaySeconds))s before network retry \(retryCount)/\(maxRetries)"
                )
                try await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                continue // Go to next iteration
            } catch {
                // Handle other errors
                LogManager.logError("Network Service - Unhandled error during request: \(error)")
                throw error // Rethrow other errors
            }
        }

        // If loop finishes without returning/throwing (e.g., max retries for 5xx errors)
        LogManager.logError(
            "Network Service - Max retry attempts reached for \(currentRequest.url.map { LogManager.sanitizeURLForLogging($0) } ?? "Unknown URL")."
        )
        throw NetworkError.maxRetryAttemptsReached
    }

    private func requestWithExactAuthContinuity(
        _ request: URLRequest,
        additionalHeaders: [String: String]?,
        scope: ExactAuthGeneratedRequestScope,
        approvedAddresses preResolvedAddresses: Set<String>? = nil
    ) async throws -> (Data, URLResponse) {
        guard let boundURL = request.url else {
            scope.state.failContinuity()
            throw ExactAuthGeneratedRequestContinuityError()
        }
        let approvedAddresses: Set<String>
        if let preResolvedAddresses {
            approvedAddresses = preResolvedAddresses
        } else {
            do {
                approvedAddresses = try await validateAndResolveURL(boundURL)
            } catch {
                scope.state.failContinuity()
                throw error
            }
        }
        guard isActiveExactAuthRequestScope(scope),
              ExactAuthRequestOrigin(boundURL) == scope.origin,
              request.httpBodyStream == nil,
              !Task.isCancelled,
              let captured = await exactAuthProvider(matching: scope.expected)
        else {
            scope.state.failContinuity()
            throw ExactAuthGeneratedRequestContinuityError()
        }

        var requestToPrepare = request
        for field in ["Authorization", "DPoP", "Cookie", "Proxy-Authorization"] {
            requestToPrepare.setValue(nil, forHTTPHeaderField: field)
        }
        for (name, value) in headers {
            guard !Self.isCredentialHeader(name) else { continue }
            requestToPrepare.setValue(value, forHTTPHeaderField: name)
        }
        if let additionalHeaders {
            for (name, value) in additionalHeaders {
                guard !Self.isCredentialHeader(name) else { continue }
                if name.lowercased() == "atproto-proxy",
                   requestToPrepare.url?.host != baseURL.host
                {
                    continue
                }
                requestToPrepare.setValue(value, forHTTPHeaderField: name)
            }
        }
        if let userAgent {
            requestToPrepare.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        if let requestIDHeaderName {
            requestToPrepare.setValue(UUID().uuidString, forHTTPHeaderField: requestIDHeaderName)
        }

        let prepared: URLRequest
        var authCtx: AuthContext? = nil
        defer {
            authCtx?.releaseAuthenticationLease()
        }
        do {
            let (preparedRequest, context) = try await captured.provider.prepareAuthenticatedRequestWithContext(requestToPrepare)
            prepared = preparedRequest
            authCtx = context
        } catch {
            scope.state.failContinuity()
            throw ExactAuthGeneratedRequestContinuityError()
        }

        guard !Task.isCancelled,
              isActiveExactAuthRequestScope(scope),
              prepared.url?.absoluteString == boundURL.absoluteString,
              prepared.httpMethod == request.httpMethod,
              prepared.httpBody == request.httpBody,
              prepared.httpBodyStream == nil,
              let authorization = prepared.value(forHTTPHeaderField: "Authorization"),
              !authorization.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              prepared.value(forHTTPHeaderField: "Cookie") == nil,
              prepared.value(forHTTPHeaderField: "Proxy-Authorization") == nil,
              await exactAuthSnapshot(
                  for: captured.provider,
                  at: captured.revision,
                  matching: scope.expected
              ),
              scope.state.claimLaunch()
        else {
            scope.state.failContinuity()
            throw ExactAuthGeneratedRequestContinuityError()
        }

        let (data, response) = try await Self.executeDataTask(
            prepared,
            using: exactAuthSession,
            delegate: exactAuthSessionDelegate,
            limits: Self.scopedResponseLimits,
            approvedAddresses: approvedAddresses
        )
        authCtx?.releaseAuthenticationLease()
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse(description: "Received non-HTTP response")
        }

        guard await exactAuthSnapshot(
            for: captured.provider,
            at: captured.revision,
            matching: scope.expected
        ),
            isActiveExactAuthRequestScope(scope),
            httpResponse.url?.absoluteString == boundURL.absoluteString,
            scope.state.completeResponse()
        else {
            scope.state.failContinuity()
            throw ExactAuthGeneratedRequestContinuityError()
        }
        return (data, httpResponse)
    }

    /// `limits` replaces the delegate's response limits for this request only.
    ///
    /// With `unsuccessfulBodyIsBestEffort`, a response whose status is not 2xx is always returned:
    /// with its body when that is within the limits and decodes, and with an empty body
    /// otherwise. Use it when the status of such a response is the answer, so an oversized or
    /// oddly encoded error page reads as the status it carries instead of as a failed request.
    package static func executeDataTask(
        _ request: URLRequest,
        using targetSession: URLSession,
        delegate: HardenedURLSessionDelegate,
        limits: NetworkResponseLimits? = nil,
        unsuccessfulBodyIsBestEffort: Bool = false,
        approvedAddresses: Set<String>? = nil,
        onLaunch: (@Sendable () -> Void)? = nil
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        guard let url = request.url, let host = url.host?.lowercased() else {
            throw NetworkError.invalidURL
        }
        let isLocal = Self.isLoopbackHost(host)
        if IPAddress.isDisallowedLoopbackHost(host, allowLoopback: delegate.allowsLoopback) {
            throw NetworkError.securityViolation
        }
        let addresses: Set<String>
        if let approvedAddresses {
            addresses = approvedAddresses
        } else {
            #if DEBUG && canImport(Network) && canImport(Security)
                if let fixture = delegate.fixtureTransport {
                    addresses = try fixture.approvedAddresses(for: url)
                } else {
                    addresses = try await Self.resolveApprovedAddresses(
                        host: host,
                        isLocal: isLocal,
                        exemptHosts: delegate.addressPolicyExemptHosts(covering: url),
                        allowLoopback: delegate.allowsLoopback
                    )
                }
            #else
                addresses = try await Self.resolveApprovedAddresses(
                    host: host,
                    isLocal: isLocal,
                    exemptHosts: delegate.addressPolicyExemptHosts(covering: url),
                    allowLoopback: delegate.allowsLoopback
                )
            #endif
        }
        let task = targetSession.dataTask(with: request)
        // Register before anything can cancel the task. URLSession reports a task cancelled
        // before `resume()` as complete (asynchronously, and `resume()` does not undo it); if that
        // report reached the delegate before the task was registered, it was dropped and the
        // request never returned. The cancellation handler below runs before its operation when
        // the caller is already cancelled, so the registration cannot happen inside it.
        let completion = DataTaskCompletion()
        delegate.contextManager.register(
            task, limits: limits, unsuccessfulBodyIsBestEffort: unsuccessfulBodyIsBestEffort
        ) { result in
            completion.finish(result)
        }
        delegate.contextManager.setApprovedAddresses(addresses, for: task)
        #if DEBUG
            dataTaskCreatedHook?(task, targetSession)
        #endif
        let rawResult: (Data, URLResponse) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion.install(continuation)
                task.resume()
                onLaunch?()
                if Task.isCancelled {
                    task.cancel()
                }
            }
        } onCancel: {
            task.cancel()
        }
        if unsuccessfulBodyIsBestEffort,
           let response = rawResult.1 as? HTTPURLResponse,
           !(200 ..< 300).contains(response.statusCode)
        {
            let body = try? ContentDecoding.normalizeResponse(
                rawResult.0, response: rawResult.1, limits: limits ?? delegate.limits
            )
            return (body ?? Data(), rawResult.1)
        }
        return try (
            ContentDecoding.normalizeResponse(rawResult.0, response: rawResult.1, limits: limits ?? delegate.limits),
            rawResult.1
        )
    }

    package static func executeStreamingFileTask(
        _ request: URLRequest,
        destinationFileURL: URL,
        maxErrorBytes: Int = 8 * 1024,
        using targetSession: URLSession,
        delegate: HardenedURLSessionDelegate,
        limits: NetworkResponseLimits,
        approvedAddresses: Set<String>? = nil
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        guard let url = request.url, let host = url.host?.lowercased() else {
            throw NetworkError.invalidURL
        }
        let isLocal = Self.isLoopbackHost(host)
        if IPAddress.isDisallowedLoopbackHost(host, allowLoopback: delegate.allowsLoopback) {
            throw NetworkError.securityViolation
        }
        let addresses: Set<String>
        if let approvedAddresses {
            addresses = approvedAddresses
        } else {
            #if DEBUG && canImport(Network) && canImport(Security)
                if let fixture = delegate.fixtureTransport {
                    addresses = try fixture.approvedAddresses(for: url)
                } else {
                    addresses = try await Self.resolveApprovedAddresses(
                        host: host,
                        isLocal: isLocal,
                        exemptHosts: delegate.addressPolicyExemptHosts(covering: url),
                        allowLoopback: delegate.allowsLoopback
                    )
                }
            #else
                addresses = try await Self.resolveApprovedAddresses(
                    host: host,
                    isLocal: isLocal,
                    exemptHosts: delegate.addressPolicyExemptHosts(covering: url),
                    allowLoopback: delegate.allowsLoopback
                )
            #endif
        }
        var rawRequest = request
        rawRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = targetSession.dataTask(with: rawRequest)
        let completion = DataTaskCompletion()
        delegate.contextManager.register(
            task,
            limits: limits,
            unsuccessfulBodyIsBestEffort: true,
            fileSinkURL: destinationFileURL,
            maxErrorBytes: maxErrorBytes
        ) { result in
            completion.finish(result)
        }
        delegate.contextManager.setApprovedAddresses(addresses, for: task)
        #if DEBUG
            dataTaskCreatedHook?(task, targetSession)
        #endif
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion.install(continuation)
                task.resume()
                if Task.isCancelled {
                    task.cancel()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// The authentication provider installed on this service, for the
    /// hand-written authentication API layered over `ATProtoClient`.
    var authenticationProvider: AuthenticationProvider? {
        authProvider
    }

    /// Sends an authentication-protocol request (OAuth server metadata, pushed
    /// authorization request, token, revocation; app-password session refresh
    /// and deletion) exactly as the authentication layer built it.
    ///
    /// Unlike `request(_:)`, nothing is inferred from the URL: the caller's own
    /// `DPoP` proof and `Authorization` header are kept and the active account's
    /// credentials are never substituted for them, no response nonce is filed
    /// under the active account, and redirects are never followed, so a proof,
    /// authorization code or refresh token cannot be forwarded to another origin.
    package func executeAuthProtocolRequest(
        _ request: URLRequest
    ) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await executeUnauthenticatedRequest(request, keepingCallerCredentials: true)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NetworkError.requestFailed
        }
        return (data, httpResponse)
    }

    func executeUnauthenticatedRequest(
        _ request: URLRequest,
        keepingCallerCredentials: Bool = false
    ) async throws -> (Data, URLResponse) {
        guard let url = request.url else {
            throw NetworkError.invalidURL
        }
        let approvedAddresses: Set<String>
        do {
            approvedAddresses = try await validateAndResolveURL(url)
        } catch {
            LogManager.logError("Security validation failed for unauthenticated request URL: \(LogManager.sanitizeURLForLogging(url))")
            throw error
        }
        var sanitizedRequest = request
        for header in ["Authorization", "DPoP", "Cookie", "Proxy-Authorization", "atproto-proxy"] {
            if keepingCallerCredentials, header == "DPoP" || header == "Authorization" {
                continue
            }
            sanitizedRequest.setValue(nil, forHTTPHeaderField: header)
        }
        if let userAgent = userAgent {
            sanitizedRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        return try await Self.executeDataTask(
            sanitizedRequest,
            using: exactAuthSession,
            delegate: exactAuthSessionDelegate,
            limits: Self.scopedResponseLimits,
            approvedAddresses: approvedAddresses
        )
    }

    private func isActiveExactAuthRequestScope(_ scope: ExactAuthGeneratedRequestScope) -> Bool {
        guard scope.networkServiceID == exactAuthRequestScopeServiceID,
              activeExactAuthRequestScope?.id == scope.id,
              activeExactAuthRequestScope?.expected == scope.expected,
              activeExactAuthRequestScope?.origin == scope.origin,
              activeExactAuthRequestScope?.destinationGeneration == scope.destinationGeneration,
              exactAuthDestinationGeneration == scope.destinationGeneration,
              ExactAuthRequestOrigin(baseURL) == scope.origin
        else {
            return false
        }
        return true
    }

    /// The request to send when it goes to an origin other than this client's own service and
    /// carries no account credentials, neither attached by the auth provider nor supplied by
    /// the caller; `nil` for every other request.
    ///
    /// The returned request has the client-wide headers removed again (`createURLRequest` copies
    /// them into every request), except `User-Agent`. The client's own origin is excluded: a
    /// loopback `http` development service has an unauthenticated policy and still needs the
    /// client's headers and its 401 handling.
    private nonisolated static func anonymousThirdPartyRequest(
        _ request: URLRequest,
        additionalHeaders: [String: String]?,
        clientHeaders: [String: String],
        policy: RequestSecurityPolicy,
        authContext: AuthContext?,
        baseURL: URL
    ) -> URLRequest? {
        guard case .unauthenticated = policy, authContext == nil, let url = request.url else { return nil }
        func origin(_ url: URL) -> (String, String, Int)? {
            guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
            let defaultPort = (scheme == "https" || scheme == "wss") ? 443 : 80
            return (scheme, host, url.port ?? defaultPort)
        }
        if let target = origin(url), let own = origin(baseURL), target == own {
            return nil
        }
        var anonymous = request
        for (name, value) in clientHeaders
            where name.caseInsensitiveCompare("User-Agent") != .orderedSame
            && anonymous.value(forHTTPHeaderField: name) == value
        {
            anonymous.setValue(nil, forHTTPHeaderField: name)
        }
        let headerNames = Array((anonymous.allHTTPHeaderFields ?? [:]).keys) + Array((additionalHeaders ?? [:]).keys)
        guard !headerNames.contains(where: isCredentialHeader) else { return nil }
        return anonymous
    }

    /// The anonymous session adds no default headers; this keeps the content negotiation the
    /// default session would have supplied.
    private nonisolated static func withAnonymousSessionDefaults(_ request: URLRequest) -> URLRequest {
        var request = request
        if request.value(forHTTPHeaderField: "Accept") == nil {
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        if request.httpBody != nil, request.value(forHTTPHeaderField: "Content-Type") == nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// The `error` name of an XRPC error envelope (`{"error": "...", "message": "..."}`), or
    /// `nil` when the body is not one.
    nonisolated static func xrpcErrorName(in body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return nil
        }
        return object["error"] as? String
    }

    /// Request headers safe to write to a log: every credential header (by name, whatever its
    /// value looks like) and any value that looks like a bearer or DPoP token is replaced.
    nonisolated static func redactedHeadersForLogging(_ headers: [String: String]) -> [String: String] {
        var redacted: [String: String] = [:]
        for (name, value) in headers {
            let lowered = value.lowercased()
            let isSecret = isCredentialHeader(name) || lowered.contains("bearer") || lowered.contains("dpop")
            redacted[name] = isSecret ? "<REDACTED>" : value
        }
        return redacted
    }

    private nonisolated static func isCredentialHeader(_ name: String) -> Bool {
        switch name.lowercased() {
        case "authorization", "dpop", "cookie", "proxy-authorization":
            return true
        default:
            return false
        }
    }

    /// Error codes on a 401 that mean the *account session* itself is invalid and a
    /// refresh (or re-login) is the right response. Everything else on a proxied
    /// request is the target service's own verdict about this device/actor.
    private static let sessionScopedUnauthorizedCodes: Set<String> = [
        "AccountSessionExpired", "AuthenticationRequired", "ExpiredToken", "InvalidToken",
        "invalid_token", "use_dpop_nonce", "AuthMissing",
    ]

    /// The lexicon `error` code of a proxied service's 401 when it is not about the
    /// account session; `nil` when the body is unparseable or names a session code.
    nonisolated static func serviceScopedUnauthorizedError(in data: Data) -> String? {
        guard let code = try? PetrelJSON.decode(XRPCErrorBody.self, from: data).error,
              !code.isEmpty,
              !sessionScopedUnauthorizedCodes.contains(code)
        else { return nil }
        return code
    }

    /// Performs a GET request to the specified endpoint.
    /// - Parameters:
    ///   - endpoint: The API endpoint path.
    ///   - queryItems: Optional query parameters.
    ///   - requiresAuth: Whether the request requires authentication.
    ///   - additionalHeaders: Optional additional headers to include with this specific request.
    /// - Returns: The decoded response data.
    func get<T: Decodable & Sendable>(
        endpoint: String,
        queryItems: [URLQueryItem]? = nil,
        requiresAuth: Bool = true,
        additionalHeaders: [String: String]? = nil
    ) async throws -> T {
        let urlRequest = try await createURLRequest(
            endpoint: endpoint,
            method: "GET",
            headers: [:],
            body: nil,
            queryItems: queryItems
        )

        let (data, _) = try await request(urlRequest, additionalHeaders: additionalHeaders)

        do {
            return try PetrelJSON.decode(T.self, from: data, fallback: jsonDecoder)
        } catch {
            // DIAGNOSTIC: Log raw response bytes to debug ANSI escape code issue
            let hexPrefix = data.prefix(40).map { String(format: "%02x", $0) }.joined(separator: " ")
            let stringPrefix = String(data: data.prefix(200), encoding: .utf8) ?? "<non-UTF8>"
            LogManager.logError("Network Service - GET Decoding error for \(endpoint)")
            LogManager.logError("  First 40 bytes (hex): \(hexPrefix)")
            LogManager.logError("  First 200 chars: \(stringPrefix)")
            LogManager.logError("  Decode error: \(error)")
            throw NetworkError.decodingError
        }
    }

    /// Performs a POST request to the specified endpoint.
    /// - Parameters:
    ///   - endpoint: The API endpoint path.
    ///   - body: The request body to send.
    ///   - requiresAuth: Whether the request requires authentication.
    ///   - additionalHeaders: Optional additional headers to include with this specific request.
    /// - Returns: The decoded response data.
    func post<T: Decodable & Sendable, B: Encodable & Sendable>(
        endpoint: String,
        body: B? = nil,
        requiresAuth: Bool = true,
        additionalHeaders: [String: String]? = nil
    ) async throws -> T {
        var bodyData: Data? = nil
        if let body = body {
            bodyData = try PetrelJSON.encode(body, fallback: jsonEncoder)
        }

        let urlRequest = try await createURLRequest(
            endpoint: endpoint,
            method: "POST",
            headers: [:],
            body: bodyData,
            queryItems: nil
        )

        let (data, _) = try await request(urlRequest, additionalHeaders: additionalHeaders)

        do {
            return try PetrelJSON.decode(T.self, from: data, fallback: jsonDecoder)
        } catch {
            // DIAGNOSTIC: Log raw response bytes to debug ANSI escape code issue
            let hexPrefix = data.prefix(40).map { String(format: "%02x", $0) }.joined(separator: " ")
            let stringPrefix = String(data: data.prefix(200), encoding: .utf8) ?? "<non-UTF8>"
            LogManager.logError("Network Service - POST Decoding error for \(endpoint)")
            LogManager.logError("  First 40 bytes (hex): \(hexPrefix)")
            LogManager.logError("  First 200 chars: \(stringPrefix)")
            LogManager.logError("  Decode error: \(error)")
            throw NetworkError.decodingError
        }
    }

    // MARK: - Compatibility Methods

    /// Creates a URLRequest with the specified parameters (compatibility method)
    /// - Parameters:
    ///   - endpoint: The API endpoint path.
    ///   - method: The HTTP method (GET, POST, etc.).
    ///   - headers: Additional HTTP headers.
    ///   - body: The HTTP body data.
    ///   - queryItems: Optional query parameters.
    /// - Returns: The configured URLRequest.
    public func createURLRequest(
        endpoint: String,
        method: String,
        headers: [String: String],
        body: Data?,
        queryItems: [URLQueryItem]?
    ) async throws -> URLRequest {
        // Construct the URL
        let url: URL
        var components: URLComponents?
        if endpoint.lowercased().starts(with: "http") {
            // Absolute URL
            guard let absoluteURL = URL(string: endpoint) else {
                throw NetworkError.invalidURL
            }
            url = absoluteURL
            components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        } else {
            // Relative endpoint to base URL, or to the service a per-call option names.
            let xrpcPath = endpoint.starts(with: "/") ? "xrpc\(endpoint)" : "xrpc/\(endpoint)"
            url = (Self.scopedCallOptions?.service ?? baseURL).appendingPathComponent(xrpcPath)
            components = URLComponents(url: url, resolvingAgainstBaseURL: true)

            // NOTE: Service DIDs (e.g., app.bsky -> did:web:api.bsky.app#bsky_appview) are
            // used for the atproto-proxy header, NOT for changing the request host.
            // Requests should always go to the user's PDS with the service DID in the header.
            // The PDS will proxy the request to the appropriate service.
        }

        // Add query items if provided
        if let queryItems = queryItems, !queryItems.isEmpty {
            components?.queryItems = queryItems
            let escapedQuery = Self.xrpcQueryEscapingPlus(components?.percentEncodedQuery)
            components?.percentEncodedQuery = escapedQuery
        }

        guard let finalURL = components?.url else {
            throw NetworkError.invalidURL
        }

        // Apply connection policy adapter if set (e.g., for bypassing proxy for WebSockets)
        let resolvedURL: URL
        if let adapter = connectionPolicyAdapter {
            resolvedURL = await adapter.resolveConnectionURL(finalURL, endpoint: endpoint)
            if resolvedURL != finalURL {
                LogManager.logInfo("Network Service - Connection policy adapter resolved URL: \(LogManager.sanitizeURLForLogging(finalURL)) -> \(LogManager.sanitizeURLForLogging(resolvedURL))")
            }
        } else {
            resolvedURL = finalURL
        }

        // Validate URL scheme, host, and literal IPs synchronously without blocking on DNS;
        // the send pipeline validates and resolves the host before launching any task.
        do {
            try validateURLSynchronously(resolvedURL)
        } catch {
            LogManager.logError("Security validation failed for URL: \(LogManager.sanitizeURLForLogging(resolvedURL)).")
            throw error
        }

        // Create the request
        var request = URLRequest(url: resolvedURL)
        request.httpMethod = method

        // Let URLSession negotiate transparent decoding or wire transfer;
        // executeDataTask normalizes the response through ContentDecoding.normalizeResponse.
        // Add custom headers
        for (key, value) in self.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        // Add request-specific headers (will be filtered later based on host)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        // Add user agent if available
        if let userAgent = userAgent, request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }

        // Add body if provided
        if let body = body {
            request.httpBody = body
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }

        return request
    }

    /// Whether sending `request` a second time cannot change server state: XRPC queries
    /// (GET) and HEAD requests. Procedures (POST) are not idempotent.
    static func isSafeToResend(_ request: URLRequest) -> Bool {
        let method = (request.httpMethod ?? "GET").uppercased()
        return method == "GET" || method == "HEAD"
    }

    /// The delay a `Retry-After` header asks for, when it is a number of seconds, capped
    /// at 30 seconds so a hostile or misconfigured server cannot park a caller.
    static func retryAfterSeconds(in response: HTTPURLResponse) -> Double? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After"),
              let seconds = Double(value.trimmingCharacters(in: .whitespaces)),
              seconds >= 0
        else {
            return nil
        }
        return min(seconds, 30)
    }

    /// Percent-encodes `+` in an already percent-encoded query string.
    ///
    /// `URLComponents.queryItems` leaves `+` literal, and servers that parse the
    /// query as `application/x-www-form-urlencoded` (the reference PDS and AppView
    /// do, through `URLSearchParams`) read a literal `+` as a space. That corrupts
    /// `q=c++`, datetimes with a `+00:00` offset and base64 cursors.
    static func xrpcQueryEscapingPlus(_ percentEncodedQuery: String?) -> String? {
        percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    }

    /// Performs a network request (compatibility method)
    /// - Parameters:
    ///   - request: The URLRequest to perform.
    ///   - skipTokenRefresh: Whether to skip token refresh.
    ///   - additionalHeaders: Optional additional headers to include with this specific request.
    /// - Returns: A tuple containing the response data and HTTPURLResponse.
    public func performRequest(_ request: URLRequest, skipTokenRefresh: Bool, additionalHeaders: [String: String]? = nil) async throws -> (
        Data, HTTPURLResponse
    ) {
        // Per-call options apply to the service the call is addressed to, not to any other
        // host a request of the same task reaches (an OAuth authorization server, say).
        var headers = additionalHeaders
        if let options = Self.scopedCallOptions, request.url?.host == (options.service ?? baseURL).host {
            headers = options.requestHeaders(over: additionalHeaders)
        }
        let (data, response) = try await self.request(request, skipTokenRefresh: skipTokenRefresh, additionalHeaders: headers)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse(description: "Response is not an HTTP response")
        }
        Self.responseMetadataCollector?.record(httpResponse)
        return (data, httpResponse)
    }

    /// Performs a request while returning terminal HTTP error responses to the
    /// caller for structured endpoint-error parsing.
    ///
    /// This follows the same validation, authentication, DPoP nonce, token
    /// refresh, and retry pipeline as `performRequest`. Successful responses
    /// and status 400 are returned as before. Statuses 402 through 499 are
    /// returned after authentication handling, and 5xx responses are returned
    /// only after the existing retry budget is exhausted. A 401 remains owned
    /// by the authentication pipeline; any awaited built-in authentication
    /// retry inherits this terminal-status policy. Transport, cancellation,
    /// validation, and authentication failures still throw.
    ///
    /// - Parameters:
    ///   - request: The URL request to perform.
    ///   - skipTokenRefresh: Whether to skip token refresh.
    ///   - additionalHeaders: Optional headers for this request.
    /// - Returns: The response body and final HTTP response.
    public func performRequestReturningHTTPErrorResponses(
        _ request: URLRequest,
        skipTokenRefresh: Bool,
        additionalHeaders: [String: String]? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let identity = HTTPErrorResponseRequestIdentity(
            networkService: self,
            request: request
        )
        return try await Self.$terminalHTTPErrorResponseRequest.withValue(identity) {
            try await self.performRequest(
                request,
                skipTokenRefresh: skipTokenRefresh,
                additionalHeaders: additionalHeaders
            )
        }
    }

    /// The ceiling for every field of a scoped limit: 128 MiB, the same bound
    /// as `SpaceSTAR.defaultMaximumArchiveBytes`.
    static let maximumScopedResponseBytes = SpaceSTAR.defaultMaximumArchiveBytes

    /// Runs `operation` with `limits` replacing the response limits of every
    /// `NetworkService` request it sends, so one generated call can accept a
    /// response above the default 10 MiB:
    ///
    /// ```swift
    /// let bytes = SpaceSTAR.defaultMaximumArchiveBytes
    /// let limits = NetworkResponseLimits(maximumWireBytes: bytes, maximumDecodedBytes: bytes)
    /// let (code, output) = try await NetworkService.withResponseLimits(limits) {
    ///     try await client.com.atproto.space.getBlob(input: input)
    /// }
    /// ```
    ///
    /// Each field of `limits` is clamped to `0 ... 128 MiB`
    /// (`SpaceSTAR.defaultMaximumArchiveBytes`). The limits apply to requests
    /// sent from this task and its child tasks until `operation` returns,
    /// including any authentication refresh or retry those requests trigger,
    /// and to unstructured tasks created inside `operation`, which inherit
    /// task-local values. Detached tasks do not inherit them. Requests under a
    /// scope are not deduplicated with other in-flight requests. All other
    /// transport checks are unchanged.
    ///
    /// Requests that `SpaceCredentialManager` and `SpaceHostResolver` send on
    /// their own sessions do not read this scope. The `authorizeSpaceSync`
    /// exchange passes no per-request limits, so it gets those of the
    /// manager's session: `NetworkResponseLimits.default` (10 MiB) when the
    /// manager created that session itself. The signed request of
    /// `SpaceCredentialManager.get` also uses the session's limits, except
    /// that its `maximumArchiveBytes` (for `getRepo`) and `maximumBlobBytes`
    /// (for `getBlob`) replace the wire and decoded byte limits for that one
    /// request. The static fetch methods of `SpaceHostResolver` take a
    /// `limits` argument instead, and a resolver made with
    /// `init(didResolver:)` fetches with `NetworkResponseLimits.default`.
    /// Work these types run through a `NetworkService` does read the scope: a
    /// credential exchange that starts inside a scope requests its delegation
    /// token with the scoped limits, because the default delegation-token
    /// provider is a generated `com.atproto.space.getDelegationToken` call on
    /// the manager's `ATProtoClient`. The same applies to any custom provider
    /// that sends through a `NetworkService`.
    ///
    /// - Parameters:
    ///   - limits: The response limits to apply, before clamping.
    ///   - operation: The work whose requests use `limits`.
    /// - Returns: The value `operation` returns.
    public static func withResponseLimits<T: Sendable>(
        _ limits: NetworkResponseLimits,
        operation: @Sendable () async throws -> T
    ) async rethrows -> T {
        try await $scopedResponseLimits.withValue(clampedScopedResponseLimits(limits)) {
            try await operation()
        }
    }

    /// `limits` with every field clamped to `0 ... maximumScopedResponseBytes`.
    /// Clamping the expansion ratio also keeps the decompression arithmetic
    /// (`data.count * maximumExpansionRatio`) from overflowing.
    static func clampedScopedResponseLimits(_ limits: NetworkResponseLimits) -> NetworkResponseLimits {
        func clamp(_ value: Int) -> Int {
            max(0, min(value, maximumScopedResponseBytes))
        }
        return NetworkResponseLimits(
            maximumWireBytes: clamp(limits.maximumWireBytes),
            maximumDecodedBytes: clamp(limits.maximumDecodedBytes),
            maximumExpansionRatio: clamp(limits.maximumExpansionRatio),
            maximumDiagnosticBytes: clamp(limits.maximumDiagnosticBytes)
        )
    }

    /// Performs a network request (protocol compatibility method)
    /// - Parameters:
    ///   - request: The URLRequest to perform.
    ///   - skipTokenRefresh: Whether to skip token refresh.
    /// - Returns: A tuple containing the response data and HTTPURLResponse.
    public func performRequest(_ request: URLRequest, skipTokenRefresh: Bool) async throws -> (
        Data, HTTPURLResponse
    ) {
        try await performRequest(request, skipTokenRefresh: skipTokenRefresh, additionalHeaders: nil)
    }

    /// Performs a network request (compatibility method)
    /// - Parameter request: The URLRequest to perform.
    /// - Returns: A tuple containing the response data and HTTPURLResponse.
    nonisolated func performRequest(_ request: URLRequest) async throws -> (
        Data, HTTPURLResponse
    ) {
        try await performRequest(request, skipTokenRefresh: false)
    }

    // MARK: - Server-Sent Events (SSE) Support

    /// Prepares an authenticated URLRequest for streaming (SSE, WebSocket, etc.)
    /// - Parameters:
    ///   - request: The original URLRequest
    ///   - additionalHeaders: Optional additional headers (e.g., atproto-proxy)
    /// - Returns: PreparedStreamingRequest containing the URLRequest and its authentication lease
    public func prepareStreamingRequest(
        _ request: URLRequest,
        additionalHeaders: [String: String]? = nil
    ) async throws -> PreparedStreamingRequest {
        guard let url = request.url else {
            throw NetworkError.invalidURL
        }

        if try !(await validateURL(url)) {
            LogManager.logError("Security validation failed for streaming URL: \(LogManager.sanitizeURLForLogging(url))")
            throw NetworkError.securityViolation
        }

        let policy = determineSecurityPolicy(for: url)
        let (authedRequest, authCtx) = try await attachCredentialsIfAuthorized(request, policy: policy)
        var finalRequest = authedRequest

        // Add custom headers
        for (name, value) in headers {
            finalRequest.setValue(value, forHTTPHeaderField: name)
        }

        // Add additional headers for this specific request
        if let additionalHeaders = additionalHeaders {
            for (name, value) in additionalHeaders {
                // If we're not targeting the PDS host, do not attach atproto-proxy
                if name.lowercased() == "atproto-proxy",
                   let h = finalRequest.url?.host,
                   h != baseURL.host
                {
                    // Skip proxy header for direct-to-service requests
                    continue
                }
                finalRequest.setValue(value, forHTTPHeaderField: name)
                if name == "atproto-proxy" {
                    LogManager.logDebug("Setting atproto-proxy header for streaming: \(value)")
                }
            }
        }

        // Add user agent
        if let userAgent = userAgent {
            finalRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }

        return PreparedStreamingRequest(request: finalRequest, authContext: authCtx)
    }

    // MARK: - WebSocket Subscription Support

    /// Subscribe to a WebSocket event stream
    /// - Parameters:
    ///   - endpoint: The subscription endpoint
    ///   - parameters: Optional query parameters
    /// - Returns: An async throwing stream of decoded messages
    public func subscribe<Message: Codable & Sendable>(
        endpoint: String,
        parameters: any Parametrizable?
    ) async throws -> AsyncThrowingStream<Message, Error> {
        // Options from an enclosing `withCallOptions` scope apply here as they do to HTTP
        // calls: `service` picks the host, `proxy` (or a caller's own atproto-proxy header)
        // routes through the PDS, and headers and labelers go on the upgrade request.
        let scoped = Self.scopedCallOptions
        let scopedProxy = scoped?.proxy ?? scoped?.headers.first {
            $0.key.caseInsensitiveCompare("atproto-proxy") == .orderedSame
        }?.value

        // Build WebSocket URL
        var urlComponents = URLComponents()
        urlComponents.scheme = "wss"

        var resolvedDID: String?
        if let service = scoped?.service {
            urlComponents.scheme = service.scheme?.lowercased() == "http" ? "ws" : "wss"
            urlComponents.host = service.host
            urlComponents.port = service.port
            resolvedDID = scopedProxy
        } else if let scopedProxy {
            // An explicit proxy is a request for the PDS to forward the subscription.
            urlComponents.host = baseURL.host
            resolvedDID = scopedProxy
        } else {
            // Resolve service DID with strongest signal first (full endpoint),
            // then fall back to the three-part namespace (e.g., com.example.chat)
            let fullEndpoint = endpoint
            let threePartNamespace = endpoint.split(separator: ".").prefix(3).joined(separator: ".")

            resolvedDID = await getServiceDID(for: fullEndpoint)
            if resolvedDID == nil {
                resolvedDID = await getServiceDID(for: String(threePartNamespace))
            }

            if let did = resolvedDID, let serviceHost = extractHostFromDID(did) {
                // Prefer connecting directly to the service host for WS
                urlComponents.host = serviceHost
            } else {
                // Fallback to the PDS host (baseURL)
                urlComponents.host = baseURL.host
            }
        }

        let servicePath = scoped?.service.map { $0.path.hasSuffix("/") ? String($0.path.dropLast()) : $0.path } ?? ""
        urlComponents.path = "\(servicePath)/xrpc/\(endpoint)"

        // Add query parameters if provided
        if let params = parameters, !params.asQueryItems().isEmpty {
            urlComponents.queryItems = params.asQueryItems()
            let escapedQuery = Self.xrpcQueryEscapingPlus(urlComponents.percentEncodedQuery)
            urlComponents.percentEncodedQuery = escapedQuery
        }

        guard let url = urlComponents.url else {
            throw NetworkError.invalidURL
        }

        // Apply connection policy adapter if set (e.g., for direct WebSocket connections bypassing proxy)
        let resolvedURL: URL
        if let adapter = connectionPolicyAdapter {
            resolvedURL = await adapter.resolveConnectionURL(url, endpoint: endpoint)
            if resolvedURL != url {
                LogManager.logInfo("Network Service - Connection policy adapter resolved WebSocket URL: \(LogManager.sanitizeURLForLogging(url)) -> \(LogManager.sanitizeURLForLogging(resolvedURL))")
            }
        } else {
            resolvedURL = url
        }

        // Validate WebSocket URL for security and capture approved addresses once
        let websocketAddresses: Set<String>
        do {
            websocketAddresses = try await validateAndResolveURL(resolvedURL)
        } catch {
            LogManager.logError("Security validation failed for WebSocket URL: \(LogManager.sanitizeURLForLogging(resolvedURL))")
            throw error
        }

        // Create URLRequest to add auth headers and optional proxy header
        var request = URLRequest(url: resolvedURL)
        // Client-wide headers apply to the upgrade request as to any other request.
        // Credential headers come only from the auth strategy.
        for (name, value) in headers where !Self.isCredentialHeader(name) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let userAgent {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }

        // If we are connecting via the PDS host, attach atproto-proxy so the PDS can forward
        if resolvedURL.host == baseURL.host, let did = resolvedDID {
            request.setValue(did, forHTTPHeaderField: "atproto-proxy")
            LogManager.logDebug("Network Service - Setting atproto-proxy header: \(did) for endpoint: \(resolvedURL.path)")
        }
        // This upgrade request is the scoped call itself, wherever it was routed.
        // setValue replaces an earlier header whatever its case.
        let scopedHeaders = scoped?.requestHeaders(over: nil) ?? [:]
        for (name, value) in scopedHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        var authCtx: AuthContext? = nil
        defer {
            authCtx?.releaseAuthenticationLease()
        }
        let policy = determineSecurityPolicy(for: resolvedURL)
        let (authedRequest, authedCtx) = try await attachCredentialsIfAuthorized(request, policy: policy)
        request = authedRequest
        authCtx = authedCtx
        // A third-party stream host that gets no credentials gets no client-wide headers either.
        // Headers this call asked for explicitly are kept, even when a client-wide header has
        // the same name and value.
        let inheritedClientHeaders = headers.filter { name, _ in
            !scopedHeaders.keys.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        }
        if let anonymous = Self.anonymousThirdPartyRequest(
            request,
            additionalHeaders: nil,
            clientHeaders: inheritedClientHeaders,
            policy: policy,
            authContext: authCtx,
            baseURL: baseURL
        ) {
            request = anonymous
        }
        let webSocketTask: any WebSocketTaskProtocol = {
            #if DEBUG
                if let override = Self.webSocketTaskOverride {
                    return override(request)
                }
            #endif
            return session.webSocketTask(with: request)
        }()
        if let urlSessionTask = webSocketTask as? URLSessionTask {
            sessionDelegate.contextManager.setApprovedAddresses(websocketAddresses, for: urlSessionTask)
        }
        if let urlSessionWebSocketTask = webSocketTask as? URLSessionWebSocketTask {
            // URLSession refuses messages above 1 MiB by default; event-stream frames may
            // be up to 5 MB.
            urlSessionWebSocketTask.maximumMessageSize = ATProtoWebSocketFrameDecoder.maximumFrameBytes
        }
        webSocketTask.resume()

        return Self.makeSubscriptionStream(
            webSocketTask: webSocketTask,
            sessionDelegate: sessionDelegate,
            endpoint: endpoint
        )
    }

    private nonisolated static func makeSubscriptionJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .useDefaultKeys
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private nonisolated static func makeSubscriptionStream<Message: Codable & Sendable>(
        webSocketTask: any WebSocketTaskProtocol,
        sessionDelegate: HardenedURLSessionDelegate,
        endpoint: String
    ) -> AsyncThrowingStream<Message, Error> {
        // Create bounded async throwing stream with buffer size 1000
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1000)) { continuation in
            let receiveTask = Task.detached {
                await Self.runSubscriptionReceiveLoop(
                    webSocketTask: webSocketTask,
                    sessionDelegate: sessionDelegate,
                    endpoint: endpoint,
                    continuation: continuation
                )
            }

            continuation.onTermination = { @Sendable _ in
                receiveTask.cancel()
                webSocketTask.cancel(with: .goingAway, reason: nil)
                if let urlSessionTask = webSocketTask as? URLSessionTask {
                    sessionDelegate.contextManager.pruneCompletedTask(urlSessionTask)
                }
                LogManager.logDebug("WebSocket task cancelled")
            }
        }
    }

    private nonisolated static func runSubscriptionReceiveLoop<Message: Codable & Sendable>(
        webSocketTask: any WebSocketTaskProtocol,
        sessionDelegate: HardenedURLSessionDelegate,
        endpoint: String,
        continuation: AsyncThrowingStream<Message, Error>.Continuation
    ) async {
        defer {
            if let urlSessionTask = webSocketTask as? URLSessionTask {
                sessionDelegate.contextManager.pruneCompletedTask(urlSessionTask)
            }
        }
        let decoder = Self.makeSubscriptionJSONDecoder()
        do {
            while !Task.isCancelled {
                let message = try await webSocketTask.receive()
                let shouldContinue = Self.handleSubscriptionMessage(
                    message,
                    webSocketTask: webSocketTask,
                    endpoint: endpoint,
                    decoder: decoder,
                    continuation: continuation
                )
                if !shouldContinue {
                    return
                }
            }
        } catch {
            Self.handleSubscriptionError(
                error,
                webSocketTask: webSocketTask,
                sessionDelegate: sessionDelegate,
                continuation: continuation
            )
        }
    }

    private nonisolated static func handleSubscriptionMessage<Message: Codable & Sendable>(
        _ message: URLSessionWebSocketTask.Message,
        webSocketTask: any WebSocketTaskProtocol,
        endpoint: String,
        decoder: JSONDecoder,
        continuation: AsyncThrowingStream<Message, Error>.Continuation
    ) -> Bool {
        switch message {
        case let .data(data):
            do {
                guard let decodedMessage = try Self.decodeSubscriptionFrame(
                    data,
                    as: Message.self,
                    endpoint: endpoint,
                    fallbackDecoder: decoder
                ) else {
                    // Unknown frame operation or message type: the event-stream
                    // specification says clients ignore these.
                    return true
                }
                return Self.yieldSubscriptionMessage(
                    decodedMessage,
                    webSocketTask: webSocketTask,
                    continuation: continuation
                )
            } catch {
                LogManager.logError("Failed to decode WebSocket frame: \(error)")
                continuation.finish(throwing: error)
                webSocketTask.cancel(with: .goingAway, reason: nil)
                return false
            }

        case let .string(text):
            LogManager.logError("Received unexpected text frame on subscription: \(text.utf8.count) bytes")
            continuation.finish(throwing: NetworkError.invalidResponse(description: "Unexpected text frame received on binary WebSocket subscription"))
            webSocketTask.cancel(with: .goingAway, reason: nil)
            return false

        @unknown default:
            LogManager.logError("Received unknown WebSocket message type")
            continuation.finish(throwing: NetworkError.invalidResponse(description: "Unknown WebSocket message type"))
            webSocketTask.cancel(with: .goingAway, reason: nil)
            return false
        }
    }

    private nonisolated static func yieldSubscriptionMessage<Message: Codable & Sendable>(
        _ decodedMessage: Message,
        webSocketTask: any WebSocketTaskProtocol,
        continuation: AsyncThrowingStream<Message, Error>.Continuation
    ) -> Bool {
        switch continuation.yield(decodedMessage) {
        case .enqueued:
            return true
        case .dropped:
            LogManager.logError("Subscription stream dropped messages due to full buffer - terminating with overflow")
            continuation.finish(throwing: NetworkError.streamOverflow)
            webSocketTask.cancel(with: .goingAway, reason: nil)
            return false
        case .terminated:
            webSocketTask.cancel(with: .goingAway, reason: nil)
            return false
        @unknown default:
            LogManager.logError("Unknown yield result on subscription stream - terminating")
            continuation.finish(throwing: NetworkError.invalidResponse(description: "Unknown stream yield result"))
            webSocketTask.cancel(with: .goingAway, reason: nil)
            return false
        }
    }

    private nonisolated static func handleSubscriptionError<Message: Codable & Sendable>(
        _ error: Error,
        webSocketTask: any WebSocketTaskProtocol,
        sessionDelegate: HardenedURLSessionDelegate,
        continuation: AsyncThrowingStream<Message, Error>.Continuation
    ) {
        if let urlSessionTask = webSocketTask as? URLSessionTask {
            if sessionDelegate.contextManager.isSecurityViolation(for: urlSessionTask) {
                sessionDelegate.contextManager.pruneCompletedTask(urlSessionTask)
                LogManager.logError("WebSocket terminated due to security violation")
                continuation.finish(throwing: NetworkError.securityViolation)
                return
            }
            if sessionDelegate.contextManager.isLimitExceeded(for: urlSessionTask) {
                sessionDelegate.contextManager.pruneCompletedTask(urlSessionTask)
                LogManager.logError("WebSocket terminated due to response limit exceeded")
                continuation.finish(throwing: NetworkError.responseLimitExceeded("Response limit exceeded"))
                return
            }
            sessionDelegate.contextManager.pruneCompletedTask(urlSessionTask)
        }
        if error is CancellationError {
            LogManager.logInfo("WebSocket connection closed")
            continuation.finish()
        } else if let urlError = error as? URLError, urlError.code == .cancelled {
            LogManager.logInfo("WebSocket connection closed")
            continuation.finish()
        } else {
            LogManager.logError("WebSocket error: \(error)")
            continuation.finish(throwing: error)
        }
    }

    /// Decode a subscription WebSocket frame containing two DAG-CBOR objects.
    ///
    /// Returns `nil` for a frame the consumer must skip, as the event-stream
    /// specification asks: a header `op` other than `1` (message) or `-1` (error), or a
    /// message type the `Message` union does not declare. An error frame throws its
    /// ``EventStreamError``; a malformed frame throws.
    nonisolated func decodeSubscriptionFrame<Message: Codable & Sendable>(
        _ data: Data,
        as messageType: Message.Type,
        endpoint: String
    ) throws -> Message? {
        try Self.decodeSubscriptionFrame(
            data,
            as: messageType,
            endpoint: endpoint,
            fallbackDecoder: Self.makeSubscriptionJSONDecoder()
        )
    }

    private nonisolated static func decodeSubscriptionFrame<Message: Codable & Sendable>(
        _ data: Data,
        as messageType: Message.Type,
        endpoint: String,
        fallbackDecoder: JSONDecoder
    ) throws -> Message? {
        switch try ATProtoWebSocketFrameDecoder._decodeEventStreamFrame(
            data,
            as: messageType,
            defaultLexicon: endpoint,
            includeSequence: false,
            fallback: fallbackDecoder
        ) {
        case let .message(decoded, _, _):
            return decoded
        case let .error(error):
            throw error
        case let .unknownOperation(operation):
            LogManager.logDebug("Skipping event-stream frame with unknown operation \(operation) on \(endpoint)")
            return nil
        case let .unknownMessageType(resolvedType, _):
            LogManager.logDebug("Skipping event-stream message of unknown type \(resolvedType) on \(endpoint)")
            return nil
        case let .undecodablePayload(resolvedType, _, error):
            LogManager.logError("Failed to decode payload for message type: \(resolvedType)")
            throw error
        }
    }

    // MARK: - Helper Methods

    /// Helper to parse a labeler header value according to RFC-8941
    /// - Parameter header: The header value to parse
    /// - Returns: Array of tuples containing labeler DIDs and redaction flags
    private nonisolated func parseLabelerHeader(_ header: String) -> [(did: String, redact: Bool)] {
        let components = header.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }

        return components.compactMap { component in
            let parts = component.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let did = parts.first, !did.isEmpty else { return nil }

            // Check if redact parameter is present
            let redact = parts.count > 1 && parts.contains("redact")

            return (did: String(did), redact: redact)
        }
    }

    /// Extract hostname from a DID (e.g., "did:web:chat.example.com#example_chat" -> "chat.example.com", or nested path "did:web:evil.example:a:b" -> "evil.example")
    /// - Parameter did: The DID string
    /// - Returns: The hostname if extractable, nil otherwise
    private func extractHostFromDID(_ did: String) -> String? {
        guard did.hasPrefix("did:web:") else { return nil }
        let withoutPrefix = did.dropFirst("did:web:".count)
        let withoutFragment = withoutPrefix.split(separator: "#").first ?? withoutPrefix[...]
        // did:web separates authority and path components with colons ':'
        // e.g. did:web:example.com:user:alice -> authority is example.com
        let segments = withoutFragment.split(separator: ":", omittingEmptySubsequences: false)
        guard let rawAuthority = segments.first else { return nil }
        let rawAuthorityStr = String(rawAuthority)
        // Handle percent-encoded port (e.g. host%3A8080)
        let authorityParts = rawAuthorityStr.components(separatedBy: "%3A")
        guard let hostSegment = authorityParts.first, !hostSegment.isEmpty else { return nil }
        let host = hostSegment.removingPercentEncoding ?? hostSegment
        return host.isEmpty ? nil : host
    }

    private func validateURL(_ url: URL) async throws -> Bool {
        #if DEBUG && canImport(Network) && canImport(Security)
            if let fixture = sessionDelegate.fixtureTransport {
                return fixture.permits(url)
            }
        #endif
        return try await Self.validateURL(
            url,
            addressPolicyExemptHosts: sessionDelegate.addressPolicyExemptHosts,
            allowLoopback: allowsLoopback
        )
    }

    private func validateURLSynchronously(_ url: URL) throws {
        #if DEBUG && canImport(Network) && canImport(Security)
            if let fixture = sessionDelegate.fixtureTransport {
                guard fixture.permits(url) else {
                    throw NetworkError.securityViolation
                }
                return
            }
        #endif
        _ = try Self.validateURLSchemeHostAndLiteralIP(
            url,
            addressPolicyExemptHosts: sessionDelegate.addressPolicyExemptHosts,
            allowLoopback: allowsLoopback
        )
    }

    private func validateAndResolveURL(_ url: URL) async throws -> Set<String> {
        #if DEBUG && canImport(Network) && canImport(Security)
            if let fixture = sessionDelegate.fixtureTransport {
                guard fixture.permits(url) else {
                    throw NetworkError.securityViolation
                }
                return try fixture.approvedAddresses(for: url)
            }
        #endif
        return try await Self.validateAndResolveURL(
            url,
            addressPolicyExemptHosts: sessionDelegate.addressPolicyExemptHosts,
            allowLoopback: allowsLoopback
        )
    }

    /// Sets the hosts this service's transports exempt from the private/reserved address
    /// policy. Pass only hosts taken from the app's own configuration, never a host read from
    /// the network; see ``AddressPolicyExemption``.
    package nonisolated func setAddressPolicyExemptHosts(_ hosts: Set<String>) {
        sessionDelegate.setAddressPolicyExemptHosts(hosts)
        exactAuthSessionDelegate.setAddressPolicyExemptHosts(hosts)
        anonymousSessionDelegate.setAddressPolicyExemptHosts(hosts)
    }

    private static func isIPLiteral(_ normalizedHost: String) -> Bool {
        #if canImport(Network)
            return IPv4Address(normalizedHost) != nil || IPv6Address(normalizedHost) != nil
        #else
            let isIPv4 = normalizedHost.split(separator: ".").count == 4 && normalizedHost.allSatisfy { $0.isNumber || $0 == "." }
            let isIPv6 = normalizedHost.contains(":")
            return isIPv4 || isIPv6
        #endif
    }

    /// Synchronously validates scheme, host, and literal IP addresses without performing DNS.
    /// Returns the normalized host, whether it is a loopback target, and the applicable exempt hosts.
    package static func validateURLSchemeHostAndLiteralIP(
        _ url: URL,
        addressPolicyExemptHosts: Set<String> = [],
        allowLoopback: Bool = defaultAllowsLoopback
    ) throws -> (normalizedHost: String, isLocalTarget: Bool, exemptHosts: Set<String>) {
        guard let scheme = url.scheme?.lowercased() else {
            LogManager.logError("Missing URL scheme")
            throw NetworkError.securityViolation
        }

        guard let host = url.host, !host.isEmpty else {
            throw NetworkError.securityViolation
        }
        let normalizedHost = host.lowercased()
        let isLocalTarget = isLoopbackHost(normalizedHost)
        if IPAddress.isDisallowedLoopbackHost(normalizedHost, allowLoopback: allowLoopback) {
            LogManager.logError("Rejected loopback target while loopback is disabled: \(host)")
            throw NetworkError.securityViolation
        }

        // Remote traffic requires HTTPS or WSS. HTTP and WS are only permitted for verified loopback targets.
        if scheme == "http" || scheme == "ws" {
            guard isLocalTarget else {
                LogManager.logError("Rejected cleartext scheme (\(scheme)) for remote host: \(host)")
                throw NetworkError.securityViolation
            }
        } else if scheme != "https", scheme != "wss" {
            LogManager.logError("Invalid URL scheme: \(scheme)")
            throw NetworkError.securityViolation
        }

        if isIPLiteral(normalizedHost) {
            let normalizedIP = IPAddress.normalizeIPv4MappedIPv6(normalizedHost)
            if isLocalTarget {
                guard normalizedIP == "127.0.0.1" || normalizedIP == "::1" else {
                    throw NetworkError.securityViolation
                }
            } else if IPAddress.isPrivateOrReservedAddress(normalizedIP) {
                throw NetworkError.securityViolation
            }
        }

        let exemptHosts = AddressPolicyExemption.covers(url, hosts: addressPolicyExemptHosts) ? addressPolicyExemptHosts : []
        return (normalizedHost, isLocalTarget, exemptHosts)
    }

    /// Validates the URL scheme and host and returns the approved normalized IP addresses.
    /// Throws `NetworkError.securityViolation` when the scheme, host, or resolved addresses violate policy.
    package static func validateAndResolveURL(
        _ url: URL,
        addressPolicyExemptHosts: Set<String> = [],
        allowLoopback: Bool = defaultAllowsLoopback
    ) async throws -> Set<String> {
        let (normalizedHost, isLocalTarget, exemptHosts) = try validateURLSchemeHostAndLiteralIP(
            url,
            addressPolicyExemptHosts: addressPolicyExemptHosts,
            allowLoopback: allowLoopback
        )
        return try await Self.resolveApprovedAddresses(
            host: normalizedHost,
            isLocal: isLocalTarget,
            exemptHosts: exemptHosts,
            allowLoopback: allowLoopback
        )
    }

    /// Validates the URL for security against scheme policy and DNS rebinding / private ranges.
    /// - Parameters:
    ///   - url: The URL to validate.
    ///   - addressPolicyExemptHosts: Hosts the app names as its own backend. An `https` or
    ///     `wss` URL on one of them skips the private/reserved range check, not the scheme check.
    ///   - allowLoopback: Whether loopback hosts (`localhost`, `127.0.0.1`, `::1`) are permitted.
    /// - Returns: A boolean indicating whether the URL is valid.
    package static func validateURL(
        _ url: URL,
        addressPolicyExemptHosts: Set<String> = [],
        allowLoopback: Bool = defaultAllowsLoopback
    ) async throws -> Bool {
        guard let scheme = url.scheme?.lowercased() else {
            LogManager.logError("Missing URL scheme")
            return false
        }

        guard let host = url.host, !host.isEmpty else { return false }
        let normalizedHost = host.lowercased()

        let isLocalTarget = isLoopbackHost(normalizedHost)
        if IPAddress.isDisallowedLoopbackHost(normalizedHost, allowLoopback: allowLoopback) {
            LogManager.logError("Rejected loopback target while loopback is disabled: \(host)")
            throw NetworkError.securityViolation
        }

        // Remote traffic requires HTTPS or WSS. HTTP and WS are only permitted for verified loopback targets.
        if scheme == "http" || scheme == "ws" {
            guard isLocalTarget else {
                LogManager.logError("Rejected cleartext scheme (\(scheme)) for remote host: \(host)")
                return false
            }
        } else if scheme != "https", scheme != "wss" {
            LogManager.logError("Invalid URL scheme: \(scheme)")
            return false
        }

        _ = try await Self.resolveApprovedAddresses(
            host: normalizedHost,
            isLocal: isLocalTarget,
            exemptHosts: AddressPolicyExemption.covers(url, hosts: addressPolicyExemptHosts) ? addressPolicyExemptHosts : [],
            allowLoopback: allowLoopback
        )
        return true
    }

    /// Resolves and validates host IP addresses against private and reserved ranges.
    /// Returns the set of approved normalized IP addresses, or throws `NetworkError.securityViolation`.
    ///
    /// A host in `exemptHosts` bypasses blocking `getaddrinfo()` because `HardenedURLSessionDelegate`
    /// already exempts it from peer-IP checks and relies on TLS hostname authentication.
    /// Callers pass exempt hosts only for an `https` or `wss` request; see ``AddressPolicyExemption``.
    package static func resolveApprovedAddresses(
        host: String,
        isLocal: Bool,
        exemptHosts: Set<String> = [],
        allowLoopback: Bool = defaultAllowsLoopback
    ) async throws -> Set<String> {
        let normalizedHost = host.lowercased()
        if (isLocal && !allowLoopback) || IPAddress.isDisallowedLoopbackHost(normalizedHost, allowLoopback: allowLoopback) {
            throw NetworkError.securityViolation
        }
        if !isLocal, AddressPolicyExemption.covers(host: normalizedHost, hosts: exemptHosts) {
            return []
        }
        let rawAddresses: [String]
        if isIPLiteral(normalizedHost) {
            rawAddresses = [normalizedHost]
        } else {
            #if DEBUG
                if dnsResolverOverride != nil {
                    rawAddresses = try await resolveHostIPsOffActor(host: normalizedHost)
                } else {
                    rawAddresses = try await dnsResolutionCache.resolve(normalizedHost) { targetHost in
                        try await Self.resolveHostIPsOffActor(host: targetHost)
                    }
                }
            #else
                rawAddresses = try await dnsResolutionCache.resolve(normalizedHost) { targetHost in
                    try await Self.resolveHostIPsOffActor(host: targetHost)
                }
            #endif
        }
        let addresses = Set(rawAddresses.map { IPAddress.normalizeIPv4MappedIPv6($0) })
        guard !addresses.isEmpty else {
            throw NetworkError.requestFailed
        }
        if isLocal {
            guard addresses.allSatisfy({ $0 == "127.0.0.1" || $0 == "::1" }) else {
                throw NetworkError.securityViolation
            }
        } else {
            guard !addresses.contains(where: IPAddress.isPrivateOrReservedAddress) else {
                throw NetworkError.securityViolation
            }
        }
        return addresses
    }

    /// Attaches credentials to a request if authorized by policy and provider is available.
    /// If policy is `.authenticated` and the target matches recipient origin, credentials are attached.
    /// If no active account is currently signed in (`AuthError.noActiveAccount`), the request proceeds unauthenticated.
    private func attachCredentialsIfAuthorized(
        _ request: URLRequest,
        policy: RequestSecurityPolicy,
        skipTokenRefresh: Bool = false
    ) async throws -> (URLRequest, AuthContext?) {
        guard let url = request.url else {
            return (request, nil)
        }
        let requiresAuth: Bool
        switch policy {
        case .unauthenticated:
            requiresAuth = false
        case let .authenticated(recipient):
            if let origin = ExactAuthRequestOrigin(url), origin == recipient {
                requiresAuth = true
            } else {
                requiresAuth = false
            }
        }
        guard requiresAuth else {
            LogManager.logDebug("No authentication required for: \(LogManager.sanitizeURLForLogging(url))")
            return (request, nil)
        }
        guard let authProvider = authProvider else {
            LogManager.logDebug("Authentication required but no auth provider set for: \(LogManager.sanitizeURLForLogging(url))")
            return (request, nil)
        }

        do {
            let (authed, ctx) = try await authProvider.prepareAuthenticatedRequestWithContext(
                request,
                skipTokenRefresh: skipTokenRefresh
            )
            LogManager.logDebug("Prepared authenticated request for: \(LogManager.sanitizeURLForLogging(url))")
            return (authed, ctx)
        } catch AuthError.noActiveAccount {
            LogManager.logError("No active account for authenticated request: \(LogManager.sanitizeURLForLogging(url)). Proceeding without authentication.")
            return (request, nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch let statusError as AccountStatusError {
            // A refresh refused because the account is taken down, suspended or
            // deactivated: the caller needs that status, not a generic failure.
            throw statusError
        } catch let netErr as NetworkError {
            throw netErr
        } catch {
            LogManager.logError("Failed to prepare authenticated request for \(LogManager.sanitizeURLForLogging(url)): \(error)")
            if let authErr = error as? AuthError {
                throw authErr
            }
            if Task.isCancelled {
                throw CancellationError()
            }
            throw NetworkError.authenticationFailed
        }
    }

    static func resolveHostIPsOffActor(host: String) async throws -> [String] {
        try Task.checkCancellation()

        final class ResolutionState: Sendable {
            private struct Inner: @unchecked Sendable {
                var continuation: CheckedContinuation<[String], Error>?
                weak var operation: Operation?
                var isFinished = false
            }

            private let inner = Mutex(Inner())

            func attach(continuation cont: CheckedContinuation<[String], Error>, operation op: Operation) {
                let alreadyFinished = inner.withLock { s -> Bool in
                    if s.isFinished {
                        return true
                    }
                    s.continuation = cont
                    s.operation = op
                    return false
                }
                if alreadyFinished {
                    cont.resume(throwing: CancellationError())
                    op.cancel()
                }
            }

            func finish(with ips: [String]) {
                let cont = inner.withLock { s -> CheckedContinuation<[String], Error>? in
                    guard !s.isFinished else { return nil }
                    s.isFinished = true
                    let c = s.continuation
                    s.continuation = nil
                    s.operation = nil
                    return c
                }
                cont?.resume(returning: ips)
            }

            func cancel() {
                let pending = inner.withLock { s -> (CheckedContinuation<[String], Error>?, Operation?)? in
                    guard !s.isFinished else { return nil }
                    s.isFinished = true
                    let c = s.continuation
                    let op = s.operation
                    s.continuation = nil
                    s.operation = nil
                    return (c, op)
                }
                guard let (cont, op) = pending else { return }
                op?.cancel()
                cont?.resume(throwing: CancellationError())
            }
        }

        let state = ResolutionState()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let operation = BlockOperation()
                operation.addExecutionBlock { [weak operation] in
                    guard let operation, !operation.isCancelled else { return }

                    #if DEBUG
                        if let hook = dnsResolutionHook {
                            hook(host) { operation.isCancelled }
                        }
                    #endif

                    guard !operation.isCancelled else { return }
                    let ips = resolveHostIPs(host: host)
                    guard !operation.isCancelled else { return }
                    state.finish(with: ips)
                }
                state.attach(continuation: continuation, operation: operation)
                dnsResolutionQueue.addOperation(operation)
            }
        } onCancel: {
            state.cancel()
        }
    }

    // MARK: - SSRF Hardeners

    private static func resolveHostIPs(host: String) -> [String] {
        #if DEBUG
            if let override = dnsResolverOverride, let ips = override(host) {
                return ips
            }
            if let override = dnsCachedResolverOverride, let ips = override(host) {
                return ips
            }
        #endif
        var results: [String] = []
        var hints = addrinfo()
        hints.ai_flags = AI_ADDRCONFIG
        hints.ai_family = AF_UNSPEC
        #if os(Linux)
            hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
            hints.ai_socktype = SOCK_STREAM
        #endif
        var res: UnsafeMutablePointer<addrinfo>? = nil
        let status = getaddrinfo(host, nil, &hints, &res)
        if status == 0, let head = res {
            defer { freeaddrinfo(head) }
            let capacity = Int(NI_MAXHOST)
            withUnsafeTemporaryAllocation(of: CChar.self, capacity: capacity) { hostBuf in
                guard let base = hostBuf.baseAddress else { return }
                var ptr: UnsafeMutablePointer<addrinfo>? = head
                while let ai = ptr?.pointee {
                    if let sa = ai.ai_addr {
                        base[0] = 0
                        if getnameinfo(
                            sa,
                            socklen_t(ai.ai_addrlen),
                            base,
                            socklen_t(capacity),
                            nil,
                            0,
                            NI_NUMERICHOST
                        ) == 0 {
                            results.append(String(cString: base))
                        }
                    }
                    ptr = ai.ai_next
                }
            }
        }
        return results
    }
}

/// Extension to help with task value extraction
extension Task where Success == Never, Failure == Never {
    /// Use sleep(0) instead of recursively calling Task.yield()
    static func yield() async {
        try? await Task.sleep(nanoseconds: 0)
    }
}

extension Result {
    var success: Success? {
        guard case let .success(value) = self else { return nil }
        return value
    }

    var failure: Failure? {
        guard case let .failure(error) = self else { return nil }
        return error
    }
}

/// The result of one data task, handed to the request awaiting it whichever arrives first: the
/// delegate's completion or the request's continuation.
final class DataTaskCompletion: Sendable {
    private struct State {
        var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        var result: Result<(Data, URLResponse), Error>?
    }

    private let state = Mutex(State())

    /// Resumes `continuation` with the result: now if it has arrived, otherwise when it does.
    func install(_ continuation: CheckedContinuation<(Data, URLResponse), Error>) {
        let immediate: Result<(Data, URLResponse), Error>? = state.withLock { s in
            if let result = s.result {
                return result
            }
            s.continuation = continuation
            return nil
        }
        if let immediate {
            continuation.resume(with: immediate)
        }
    }

    /// Records the task's result; a second result is ignored.
    func finish(_ result: Result<(Data, URLResponse), Error>) {
        let cont: CheckedContinuation<(Data, URLResponse), Error>? = state.withLock { s in
            guard s.result == nil else { return nil }
            s.result = result
            let c = s.continuation
            s.continuation = nil
            return c
        }
        cont?.resume(with: result)
    }
}
