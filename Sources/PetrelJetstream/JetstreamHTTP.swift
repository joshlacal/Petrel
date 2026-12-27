import Foundation
import Petrel
import PetrelCore
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - JetstreamKind Codable

extension JetstreamKind: Codable {}

// MARK: - HTTP Transport

enum JetstreamHTTPLimits {
    static let maxPlanBytes = 4 * 1024 * 1024
    static let maxBlockBytes = 64 * 1024 * 1024
    static let maxSegmentBytes = 256 * 1024 * 1024
    static let maxDictionaryBytes = 2 * 1024 * 1024
    static let maxProbeBytes = 64 * 1024
    static let maxDefaultDataBytes = 16 * 1024 * 1024
    static let maxErrorDiagnosticBytes = 8 * 1024
}

public protocol JetstreamHTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func download(for request: URLRequest) async throws -> (URL, HTTPURLResponse)
    func data(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse)
    func download(for request: URLRequest, maxBytes: Int) async throws -> (URL, HTTPURLResponse)
}

public extension JetstreamHTTPTransport {
    func data(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await self.data(for: request)
        if (200 ..< 300).contains(response.statusCode) {
            guard data.count <= maxBytes else {
                throw NetworkError.responseLimitExceeded("Jetstream response exceeded \(maxBytes) bytes")
            }
            return (data, response)
        }
        if data.count > JetstreamHTTPLimits.maxErrorDiagnosticBytes {
            return (Data(data.prefix(JetstreamHTTPLimits.maxErrorDiagnosticBytes)), response)
        }
        return (data, response)
    }

    func download(for request: URLRequest, maxBytes: Int) async throws -> (URL, HTTPURLResponse) {
        let (url, response) = try await download(for: request)
        if (200 ..< 300).contains(response.statusCode),
           let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > Int64(maxBytes)
        {
            try? FileManager.default.removeItem(at: url)
            throw NetworkError.responseLimitExceeded("Jetstream segment exceeded \(maxBytes) bytes")
        }
        return (url, response)
    }
}

private final class ManagedHardenedJetstreamSession: Sendable {
    let session: URLSession
    let delegate: HardenedURLSessionDelegate

    init(
        requirePinnedPeerVerification: Bool = false,
        allowsLoopback: Bool = NetworkService.defaultAllowsLoopback
    ) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        // No process-wide test URL protocol here: tests that need a stub pass their own
        // session to `init(session:)`. Adopting the global hook let another suite's stub
        // answer this transport's requests when suites ran in parallel.
        let limits = NetworkResponseLimits(
            maximumWireBytes: JetstreamHTTPLimits.maxDefaultDataBytes,
            maximumDecodedBytes: JetstreamHTTPLimits.maxDefaultDataBytes
        )
        let delegate = HardenedURLSessionDelegate(
            allowsRedirects: false,
            limits: limits,
            requirePinnedPeerVerification: requirePinnedPeerVerification,
            allowsLoopback: allowsLoopback
        )
        self.delegate = delegate
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }
}

public struct URLSessionJetstreamHTTPTransport: JetstreamHTTPTransport {
    public let session: URLSession
    /// Whether loopback hosts (`localhost`, `127.0.0.1`, `::1`) are permitted.
    public let allowsLoopback: Bool
    private let managed: ManagedHardenedJetstreamSession?

    public init(allowsLoopback: Bool = NetworkService.defaultAllowsLoopback) {
        let managed = ManagedHardenedJetstreamSession(allowsLoopback: allowsLoopback)
        self.managed = managed
        self.allowsLoopback = allowsLoopback
        session = managed.session
    }

    public init(session: URLSession, allowsLoopback: Bool? = nil) {
        managed = nil
        self.session = session
        let delegate = session.delegate as? HardenedURLSessionDelegate
        self.allowsLoopback = allowsLoopback ?? delegate?.allowsLoopback ?? NetworkService.defaultAllowsLoopback
    }

    private func validateTarget(_ request: URLRequest) async throws -> Set<String> {
        guard let url = request.url else {
            throw URLError(.badURL)
        }
        return try await NetworkService.validateAndResolveURL(url, allowLoopback: allowsLoopback)
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request, maxBytes: JetstreamHTTPLimits.maxDefaultDataBytes)
    }

    public func data(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        let approvedAddresses = try await validateTarget(request)
        var hardenedRequest = request
        hardenedRequest.httpShouldHandleCookies = false
        hardenedRequest.cachePolicy = .reloadIgnoringLocalCacheData

        if let managed {
            defer { withExtendedLifetime(managed) {} }
            let limits = NetworkResponseLimits(
                maximumWireBytes: maxBytes,
                maximumDecodedBytes: maxBytes
            )
            let (data, response) = try await NetworkService.executeDataTask(
                hardenedRequest,
                using: managed.session,
                delegate: managed.delegate,
                limits: limits,
                unsuccessfulBodyIsBestEffort: true,
                approvedAddresses: approvedAddresses
            )
            guard let httpResponse = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            if !(200 ..< 300).contains(httpResponse.statusCode),
               data.count > JetstreamHTTPLimits.maxErrorDiagnosticBytes
            {
                return (Data(data.prefix(JetstreamHTTPLimits.maxErrorDiagnosticBytes)), httpResponse)
            }
            return (data, httpResponse)
        }

        let (data, response) = try await session.data(for: hardenedRequest)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if (200 ..< 300).contains(httpResponse.statusCode) {
            guard data.count <= maxBytes else {
                throw NetworkError.responseLimitExceeded("Jetstream response exceeded \(maxBytes) bytes")
            }
            return (data, httpResponse)
        }
        return (Data(data.prefix(JetstreamHTTPLimits.maxErrorDiagnosticBytes)), httpResponse)
    }

    public func download(for request: URLRequest) async throws -> (URL, HTTPURLResponse) {
        try await download(for: request, maxBytes: JetstreamHTTPLimits.maxSegmentBytes)
    }

    public func download(for request: URLRequest, maxBytes: Int) async throws -> (URL, HTTPURLResponse) {
        let approvedAddresses = try await validateTarget(request)
        var hardenedRequest = request
        hardenedRequest.httpShouldHandleCookies = false
        hardenedRequest.cachePolicy = .reloadIgnoringLocalCacheData

        if let managed {
            defer { withExtendedLifetime(managed) {} }
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(
                "jetstream_dl_\(UUID().uuidString).tmp"
            )
            do {
                let limits = NetworkResponseLimits(
                    maximumWireBytes: maxBytes,
                    maximumDecodedBytes: maxBytes
                )
                let (diagData, response) = try await NetworkService.executeStreamingFileTask(
                    hardenedRequest,
                    destinationFileURL: tempURL,
                    maxErrorBytes: JetstreamHTTPLimits.maxErrorDiagnosticBytes,
                    using: managed.session,
                    delegate: managed.delegate,
                    limits: limits,
                    approvedAddresses: approvedAddresses
                )
                guard let httpResponse = response as? HTTPURLResponse else {
                    try? FileManager.default.removeItem(at: tempURL)
                    throw URLError(.badServerResponse)
                }
                if !(200 ..< 300).contains(httpResponse.statusCode) {
                    let errURL = FileManager.default.temporaryDirectory.appendingPathComponent(
                        "jetstream_err_\(UUID().uuidString).tmp"
                    )
                    try? diagData.prefix(JetstreamHTTPLimits.maxErrorDiagnosticBytes).write(to: errURL)
                    return (errURL, httpResponse)
                }
                return (tempURL, httpResponse)
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                throw error
            }
        }

        let (url, response) = try await session.download(for: hardenedRequest)
        guard let httpResponse = response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: url)
            throw URLError(.badServerResponse)
        }
        if (200 ..< 300).contains(httpResponse.statusCode),
           let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > Int64(maxBytes)
        {
            try? FileManager.default.removeItem(at: url)
            throw NetworkError.responseLimitExceeded("Jetstream segment exceeded \(maxBytes) bytes")
        }
        return (url, httpResponse)
    }
}

// MARK: - XRPC Error

public struct JetstreamXRPCError: Error, Sendable, Equatable {
    public let status: Int
    public let error: String?
    public let message: String?

    public init(status: Int, error: String? = nil, message: String? = nil) {
        self.status = status
        self.error = error
        self.message = message
    }
}

// MARK: - Snapshot Plan Types

public struct SnapshotPlanRequest: Codable, Sendable, Equatable {
    public var kinds: [JetstreamKind]?
    public var dids: [String]?
    public var collections: [String]?
    public var afterSeq: Int64?
    public var beforeSeq: Int64?

    public init(filter: JetstreamFilter, afterSeq: Int64? = nil, beforeSeq: Int64? = nil) {
        kinds = filter.kinds.isEmpty ? nil : filter.kinds
        dids = filter.dids.isEmpty ? nil : filter.dids
        collections = filter.collections.isEmpty ? nil : filter.collections
        self.afterSeq = afterSeq
        self.beforeSeq = beforeSeq
    }

    public init(
        kinds: [JetstreamKind]? = nil,
        dids: [String]? = nil,
        collections: [String]? = nil,
        afterSeq: Int64? = nil,
        beforeSeq: Int64? = nil
    ) {
        self.kinds = kinds?.isEmpty == true ? nil : kinds
        self.dids = dids?.isEmpty == true ? nil : dids
        self.collections = collections?.isEmpty == true ? nil : collections
        self.afterSeq = afterSeq
        self.beforeSeq = beforeSeq
    }
}

public struct SnapshotBlockRange: Codable, Sendable, Equatable {
    public let first: Int
    public let last: Int

    public init(first: Int, last: Int) {
        self.first = first
        self.last = last
    }
}

public struct SnapshotPlanSegment: Codable, Sendable, Equatable {
    public let name: String
    public let index: Int
    public let checksum: String
    public let minSeq: Int64
    public let maxSeq: Int64
    public let mode: String
    public let blocks: [SnapshotBlockRange]?

    public init(
        name: String,
        index: Int,
        checksum: String,
        minSeq: Int64,
        maxSeq: Int64,
        mode: String,
        blocks: [SnapshotBlockRange]? = nil
    ) {
        self.name = name
        self.index = index
        self.checksum = checksum
        self.minSeq = minSeq
        self.maxSeq = maxSeq
        self.mode = mode
        self.blocks = blocks
    }
}

public struct SnapshotPlanStats: Codable, Sendable, Equatable {
    public let segmentsExamined: Int
    public let segmentsMatched: Int
    public let blocksMatched: Int
    public let entries: Int

    public init(
        segmentsExamined: Int,
        segmentsMatched: Int,
        blocksMatched: Int,
        entries: Int
    ) {
        self.segmentsExamined = segmentsExamined
        self.segmentsMatched = segmentsMatched
        self.blocksMatched = blocksMatched
        self.entries = entries
    }
}

public struct SnapshotPlan: Codable, Sendable, Equatable {
    public let plannedThroughSeq: Int64
    public let sealedTipSeq: Int64
    public let segments: [SnapshotPlanSegment]
    public let stats: SnapshotPlanStats

    public init(
        plannedThroughSeq: Int64,
        sealedTipSeq: Int64,
        segments: [SnapshotPlanSegment],
        stats: SnapshotPlanStats
    ) {
        self.plannedThroughSeq = plannedThroughSeq
        self.sealedTipSeq = sealedTipSeq
        self.segments = segments
        self.stats = stats
    }
}

// MARK: - XRPC Client

public struct JetstreamXRPCClient: Sendable {
    public let host: URL
    public let transport: any JetstreamHTTPTransport
    /// Raw API key for Bluesky-hosted metered replay endpoints; sent as
    /// `Authorization: Bearer <key>` on every request. The live websocket
    /// needs no key.
    public let apiKey: String?

    public init(host: URL, transport: any JetstreamHTTPTransport, apiKey: String? = nil) {
        self.host = host
        self.transport = transport
        self.apiKey = apiKey
    }

    private func makeRequest(url: URL, method: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let apiKey {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func validateSegmentName(_ name: String) throws {
        let utf8 = Array(name.utf8)
        guard (1 ... 128).contains(utf8.count),
              name != ".",
              name != "..",
              !name.contains("..")
        else {
            throw JetstreamXRPCError(status: 400, error: "InvalidSegmentName", message: "Invalid segment name")
        }
        let validBytes = utf8.allSatisfy { b in
            (0x30 ... 0x39).contains(b)
                || (0x41 ... 0x5A).contains(b)
                || (0x61 ... 0x7A).contains(b)
                || b == 0x2E || b == 0x5F || b == 0x2D
        }
        guard validBytes else {
            throw JetstreamXRPCError(status: 400, error: "InvalidSegmentName", message: "Invalid segment name")
        }
    }

    public func planSnapshot(_ request: SnapshotPlanRequest) async throws -> SnapshotPlan {
        let url = try buildURL(nsid: "network.bsky.jetstream.planSnapshot")
        var urlRequest = makeRequest(url: url, method: "POST")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.httpBody = try JSONCoders.encode(request)

        let (data, response) = try await transport.data(for: urlRequest, maxBytes: JetstreamHTTPLimits.maxPlanBytes)
        try validateResponse(response, data: data)
        return try JSONCoders.decode(SnapshotPlan.self, from: data)
    }

    public func getBlock(segment: String, blockIndex: Int) async throws -> Data {
        try Self.validateSegmentName(segment)
        guard blockIndex >= 0 else {
            throw JetstreamXRPCError(status: 400, error: "InvalidBlockIndex", message: "Negative block index")
        }
        let queryItems = [
            URLQueryItem(name: "segment", value: segment),
            URLQueryItem(name: "blockIndex", value: String(blockIndex)),
        ]
        let url = try buildURL(nsid: "network.bsky.jetstream.getBlock", queryItems: queryItems)
        let urlRequest = makeRequest(url: url, method: "GET")

        let (data, response) = try await transport.data(for: urlRequest, maxBytes: JetstreamHTTPLimits.maxBlockBytes)
        try validateResponse(response, data: data)
        return data
    }

    public func getSegment(name: String) async throws -> URL {
        try Self.validateSegmentName(name)
        let queryItems = [
            URLQueryItem(name: "name", value: name),
        ]
        let url = try buildURL(nsid: "network.bsky.jetstream.getSegment", queryItems: queryItems)
        let urlRequest = makeRequest(url: url, method: "GET")

        let (tempURL, response) = try await transport.download(for: urlRequest, maxBytes: JetstreamHTTPLimits.maxSegmentBytes)
        var shouldCleanupTemp = true
        defer {
            if shouldCleanupTemp {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
        guard (200 ..< 300).contains(response.statusCode) else {
            let data = Self.readBoundedErrorBytes(from: tempURL, maxBytes: JetstreamHTTPLimits.maxErrorDiagnosticBytes)
            let envelope = try? JSONCoders.decode(XRPCErrorEnvelope.self, from: data)
            throw JetstreamXRPCError(
                status: response.statusCode,
                error: envelope?.error,
                message: envelope?.message
            )
        }

        let destinationURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "jetstream_segment_\(UUID().uuidString).jss"
        )
        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.moveItem(at: tempURL, to: destinationURL)
        shouldCleanupTemp = false
        return destinationURL
    }

    public func getZstdDictionary(id: UInt32? = nil) async throws -> Data {
        var queryItems: [URLQueryItem]?
        if let id {
            queryItems = [URLQueryItem(name: "id", value: String(id))]
        }
        let url = try buildURL(nsid: "network.bsky.jetstream.getZstdDictionary", queryItems: queryItems)
        let urlRequest = makeRequest(url: url, method: "GET")

        let (data, response) = try await transport.data(for: urlRequest, maxBytes: JetstreamHTTPLimits.maxDictionaryBytes)
        try validateResponse(response, data: data)
        return data
    }

    // MARK: - Private Helpers

    private static func readBoundedErrorBytes(from url: URL, maxBytes: Int) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return Data()
        }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: maxBytes)) ?? Data()
    }

    private struct XRPCErrorEnvelope: Decodable {
        let error: String?
        let message: String?
    }

    private func buildURL(nsid: String, queryItems: [URLQueryItem]? = nil) throws -> URL {
        guard var components = URLComponents(url: host, resolvingAgainstBaseURL: true) else {
            throw URLError(.badURL)
        }
        let basePath = components.path
        let trimmedBasePath = basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath
        components.path = "\(trimmedBasePath)/xrpc/\(nsid)"
        if let queryItems, !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw URLError(.badURL)
        }
        return url
    }

    private func validateResponse(_ response: HTTPURLResponse, data: Data) throws {
        guard (200 ..< 300).contains(response.statusCode) else {
            let envelope = try? JSONCoders.decode(XRPCErrorEnvelope.self, from: data)
            throw JetstreamXRPCError(
                status: response.statusCode,
                error: envelope?.error,
                message: envelope?.message
            )
        }
    }
}
