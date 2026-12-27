//
//  ConfidentialGatewayStrategy.swift
//  Petrel
//
//  Created by Josh LaCalamito on 1/19/26.
//

import Foundation
import Logging
import Synchronization
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

private let logger = Logger(label: "Petrel.ConfidentialGatewayStrategy")

/// Session information returned by the gateway's /auth/session endpoint.
public struct GatewaySessionInfo: Codable, Sendable {
    public let did: String
    public let handle: String?
    public let active: Bool?
    public let granted_scopes: [String]?

    public init(
        did: String,
        handle: String? = nil,
        active: Bool? = nil,
        granted_scopes: [String]? = nil
    ) {
        self.did = did
        self.handle = handle
        self.active = active
        self.granted_scopes = granted_scopes
    }
}

private struct StrictAnyCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        intValue = nil
    }

    init?(intValue: Int) {
        stringValue = "\(intValue)"
        self.intValue = intValue
    }
}

private struct UpgradeStartRequest: Encodable, Sendable {
    let additional_scopes: [String]
    let browser_nonce: String
}

private struct UpgradeStartResponse: Decodable, Sendable {
    let authorization_url: String

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case authorization_url
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: StrictAnyCodingKey.self)
        let allowed = Set(CodingKeys.allCases.map(\.rawValue))
        let present = Set(container.allKeys.map(\.stringValue))
        guard present.isSubset(of: allowed) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown keys in UpgradeStartResponse: \(present.subtracting(allowed))")
            )
        }
        guard let key = StrictAnyCodingKey(stringValue: "authorization_url") else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing key authorization_url"))
        }
        authorization_url = try container.decode(String.self, forKey: key)
    }
}

private struct UpgradeExchangeRequest: Encodable, Sendable {
    let code: String
    let browser_nonce: String
}

private struct UpgradeExchangeResponse: Decodable, Sendable {
    let candidate_session_id: String
    let did: String
    let granted_scopes: [String]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case candidate_session_id
        case did
        case granted_scopes
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: StrictAnyCodingKey.self)
        let allowed = Set(CodingKeys.allCases.map(\.rawValue))
        let present = Set(container.allKeys.map(\.stringValue))
        guard present.isSubset(of: allowed) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown keys in UpgradeExchangeResponse: \(present.subtracting(allowed))")
            )
        }
        guard let csidKey = StrictAnyCodingKey(stringValue: "candidate_session_id"),
              let didKey = StrictAnyCodingKey(stringValue: "did"),
              let scopesKey = StrictAnyCodingKey(stringValue: "granted_scopes")
        else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Invalid keys"))
        }
        let rawCSID = try container.decode(String.self, forKey: csidKey)
        guard let uuid = UUID(uuidString: rawCSID) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: [csidKey], debugDescription: "candidate_session_id is not a valid UUID: \(rawCSID)")
            )
        }
        candidate_session_id = uuid.uuidString.lowercased()
        did = try container.decode(String.self, forKey: didKey)
        granted_scopes = try container.decode([String].self, forKey: scopesKey)
    }
}

private enum CommitStatus: String, Decodable, Sendable {
    case committed
}

private struct UpgradeCommitResponse: Decodable, Sendable {
    let status: CommitStatus
    let session_id: String
    let did: String
    let granted_scopes: [String]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case status
        case session_id
        case did
        case granted_scopes
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: StrictAnyCodingKey.self)
        let allowed = Set(CodingKeys.allCases.map(\.rawValue))
        let present = Set(container.allKeys.map(\.stringValue))
        guard present.isSubset(of: allowed) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown keys in UpgradeCommitResponse: \(present.subtracting(allowed))")
            )
        }
        guard let statusKey = StrictAnyCodingKey(stringValue: "status"),
              let sidKey = StrictAnyCodingKey(stringValue: "session_id"),
              let didKey = StrictAnyCodingKey(stringValue: "did"),
              let scopesKey = StrictAnyCodingKey(stringValue: "granted_scopes")
        else {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Invalid keys"))
        }
        status = try container.decode(CommitStatus.self, forKey: statusKey)
        let rawSID = try container.decode(String.self, forKey: sidKey)
        guard let uuid = UUID(uuidString: rawSID) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: [sidKey], debugDescription: "session_id is not a valid UUID: \(rawSID)")
            )
        }
        session_id = uuid.uuidString.lowercased()
        did = try container.decode(String.self, forKey: didKey)
        granted_scopes = try container.decode([String].self, forKey: scopesKey)
    }
}

private struct PendingGatewayUpgradeState: Codable, Sendable {
    let oldSession: String
    let expectedDID: String
    let requestedScopes: [String]
    let priorScopes: [String]
    let browserNonce: String
    let callbackURL: URL
    var candidateSession: String?
    var candidateGrantedScopes: [String]?
    var createdAt: Date? = nil

    var hasCandidate: Bool {
        if let candidateSession, !candidateSession.isEmpty {
            return true
        }
        if let candidateGrantedScopes, !candidateGrantedScopes.isEmpty {
            return true
        }
        return false
    }

    var isPreCandidateExpired: Bool {
        guard !hasCandidate, let createdAt else { return false }
        // Matches the gateway protocol upgrade-flow TTL (600s / 10 minutes)
        return Date().timeIntervalSince(createdAt) > 600
    }
}

private struct GatewayErrorResponse: Decodable {
    let error: String?
    let message: String?
}

enum UnauthorizedDisposition {
    case terminal(reason: String)
    case transient(reason: String)
}

func classifyUnauthorizedGatewayResponse(_ data: Data) -> UnauthorizedDisposition {
    if data.isEmpty {
        return .transient(reason: "empty_body")
    }

    let responseBody = String(data: data, encoding: .utf8) ?? ""
    let bodyLower = responseBody.lowercased()

    if bodyLower.contains("invalid token audience") {
        return .transient(reason: "invalid_audience")
    }

    let payload = try? JSONCoders.decode(GatewayErrorResponse.self, from: data)
    let errorCode = (payload?.error ?? "").lowercased()
    let message = (payload?.message ?? responseBody).lowercased()

    let terminalCodes: Set = [
        "expiredtoken",
        "invalidtoken",
        "session_expired",
        "invalid_session",
        "token_refresh_failed",
    ]

    if terminalCodes.contains(errorCode) {
        return .terminal(reason: errorCode)
    }

    if errorCode == "authenticationrequired",
       message.contains("missing authentication session")
    {
        return .terminal(reason: "authentication_required_missing_session")
    }

    if message.contains("session expired")
        || message.contains("invalid session")
        || message.contains("please log in again")
        || message.contains("token refresh rejected")
    {
        return .terminal(reason: "message_indicates_expiry")
    }

    let transientCodes: Set = [
        "temporarilyunavailable",
        "use_dpop_nonce",
        "upstream_error",
    ]

    if transientCodes.contains(errorCode)
        || message.contains("temporarily unavailable")
        || message.contains("please retry")
        || message.contains("timeout")
    {
        return .transient(reason: errorCode.isEmpty ? "transient_message" : errorCode)
    }

    return .transient(reason: "unknown_401")
}

func isTerminalGatewayUnauthorized(data: Data, request: URLRequest, gatewayURL: URL) -> Bool {
    guard isRequestToGatewayOrigin(request, gatewayURL: gatewayURL) else { return false }
    if case .terminal = classifyUnauthorizedGatewayResponse(data) {
        return true
    }
    return false
}

private func isRequestToGatewayOrigin(_ request: URLRequest, gatewayURL: URL) -> Bool {
    guard let requestURL = request.url,
          requestURL.scheme?.lowercased() == gatewayURL.scheme?.lowercased(),
          requestURL.host?.lowercased() == gatewayURL.host?.lowercased()
    else {
        return false
    }

    return effectivePort(for: requestURL) == effectivePort(for: gatewayURL)
}

private func effectivePort(for url: URL) -> Int? {
    if let port = url.port {
        return port
    }
    switch url.scheme?.lowercased() {
    case "http":
        return 80
    case "https":
        return 443
    default:
        return nil
    }
}

/// Authentication strategy that delegates auth to the app's own confidential gateway.
/// The gateway handles ATProto OAuth (PAR, PKCE, DPoP) and token management.
/// The client only stores a gateway session UUID and attaches it as a Bearer token.
/// Every URL it trusts (gateway, sign-in and permission callbacks) comes from its
/// `GatewayConfiguration`; there are no built-in hosts.
actor ConfidentialGatewayStrategy: AuthStrategy {
    enum GatewayError: Error, LocalizedError {
        /// Why a sign-in callback was refused before any request was made. Diagnostic detail
        /// only: every value is the same refusal to callers. See `GatewaySignInFailure`.
        enum CallbackRefusal: Sendable, Equatable {
            /// Not a sign-in callback this client can use, or its code is missing or too long.
            case malformed
            /// Answers a sign-in already declined here, or arrived at another redirect address.
            case rejected
            case pendingStateMissing
            case pendingStateExpired
            case pendingStateUnreadable
        }

        case missingSession
        case invalidCallbackURL(CallbackRefusal)
        case invalidGatewayURL
        case invalidSession
        case sessionExpired
        /// A 401 occurred from a non-gateway upstream while in gateway mode.
        /// This should not be treated as a gateway session expiration.
        case authenticationRequired
        case networkError(Error)
        case upgradeTemporarilyUnavailable
        /// The gateway answered `/auth/session` with a rate limit (429) or a server error
        /// (5xx). The session itself may be fine, so this must never be read as sign-out.
        case temporarilyUnavailable(statusCode: Int)
        /// The gateway answered the sign-in code exchange with an error status other than 401.
        case exchangeRejected(statusCode: Int)
        case upgradeFailed(String)
        var errorDescription: String? {
            switch self {
            case .missingSession:
                return "No gateway session found. Please log in again."
            case .invalidCallbackURL:
                return "Invalid OAuth callback URL from gateway."
            case .invalidGatewayURL:
                return "Invalid gateway URL configuration."
            case .invalidSession:
                return "Gateway session is invalid."
            case .sessionExpired:
                return "Gateway session has expired. Please log in again."
            case .authenticationRequired:
                return "Authentication required."
            case let .networkError(error):
                return "Network error: \(error.localizedDescription)"
            case .upgradeTemporarilyUnavailable:
                return "Gateway upgrade is temporarily unavailable. Please try again later."
            case .temporarilyUnavailable:
                return "The sign-in server is busy. Please try again in a moment."
            case let .exchangeRejected(statusCode):
                return "The sign-in server refused the sign-in (HTTP \(statusCode))."
            case let .upgradeFailed(message):
                return message
            }
        }
    }

    /// Coordinates stateful lifecycle operations with writer-preferring reader-writer
    /// semantics: steady-state read paths acquire shared leases concurrently while
    /// stateful lifecycle mutations acquire exclusive leases that wait for active
    /// leases to drain and block new shared arrivals.
    final class SerialOperationCoordinator: Sendable {
        private enum LeaseMode: Sendable {
            case shared
            case exclusive
        }

        private struct Waiter {
            let id: UUID
            let mode: LeaseMode
            let continuation: CheckedContinuation<AuthenticationRequestLease, Error>
        }

        private struct State {
            var activeReaders: Int = 0
            var activeWriter: Bool = false
            var exclusiveWaiters: [Waiter] = []
            var sharedWaiters: [Waiter] = []
            var canceledWaiterIDs: Set<UUID> = []
            var onBeforeRegistrationHook: (@Sendable (UUID) -> Void)?
        }

        private let state = Mutex(State())

        /// Test hook run just before a waiter registers. Lock-protected, because tests set it
        /// while another task may be inside `acquireSharedLease` / `acquireExclusiveLease`.
        var _onBeforeRegistration: (@Sendable (UUID) -> Void)? {
            get { state.withLock { $0.onBeforeRegistrationHook } }
            set { state.withLock { $0.onBeforeRegistrationHook = newValue } }
        }

        func acquireLease() async throws -> AuthenticationRequestLease {
            try await acquireExclusiveLease()
        }

        func acquireSharedLease() async throws -> AuthenticationRequestLease {
            try await acquireLease(mode: .shared)
        }

        func acquireExclusiveLease() async throws -> AuthenticationRequestLease {
            try await acquireLease(mode: .exclusive)
        }

        private func acquireLease(mode: LeaseMode) async throws -> AuthenticationRequestLease {
            try Task.checkCancellation()

            let waiterID = UUID()
            defer {
                cleanupWaiter(id: waiterID)
            }

            let lease: AuthenticationRequestLease = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    _onBeforeRegistration?(waiterID)

                    var shouldResumeCanceled = false
                    var immediateLease: AuthenticationRequestLease?

                    state.withLock { s in
                        if Task.isCancelled || s.canceledWaiterIDs.remove(waiterID) != nil {
                            shouldResumeCanceled = true
                            return
                        }

                        switch mode {
                        case .shared:
                            if !s.activeWriter && s.exclusiveWaiters.isEmpty {
                                s.activeReaders += 1
                                immediateLease = makeLease(mode: .shared)
                            } else {
                                s.sharedWaiters.append(
                                    Waiter(id: waiterID, mode: .shared, continuation: continuation)
                                )
                            }
                        case .exclusive:
                            if !s.activeWriter && s.activeReaders == 0 {
                                s.activeWriter = true
                                immediateLease = makeLease(mode: .exclusive)
                            } else {
                                s.exclusiveWaiters.append(
                                    Waiter(id: waiterID, mode: .exclusive, continuation: continuation)
                                )
                            }
                        }
                    }

                    if shouldResumeCanceled {
                        continuation.resume(throwing: CancellationError())
                    } else if let immediateLease {
                        continuation.resume(returning: immediateLease)
                    }
                }
            } onCancel: {
                self.cancelWaiter(id: waiterID)
            }

            if Task.isCancelled {
                lease.release()
                throw CancellationError()
            }
            return lease
        }

        private func cleanupWaiter(id: UUID) {
            state.withLock { s in
                _ = s.canceledWaiterIDs.remove(id)
            }
        }

        private func makeLease(mode: LeaseMode) -> AuthenticationRequestLease {
            AuthenticationRequestLease { [weak self] in
                self?.releaseLease(mode: mode)
            }
        }

        private func drainWaitersLocked(
            _ s: inout State
        ) -> (granted: [(Waiter, LeaseMode)], canceled: [Waiter]) {
            var granted: [(Waiter, LeaseMode)] = []
            var canceled: [Waiter] = []

            while let first = s.exclusiveWaiters.first,
                  s.canceledWaiterIDs.remove(first.id) != nil
            {
                s.exclusiveWaiters.removeFirst()
                canceled.append(first)
            }

            if !s.activeWriter && s.activeReaders == 0, !s.exclusiveWaiters.isEmpty {
                let writer = s.exclusiveWaiters.removeFirst()
                s.activeWriter = true
                granted.append((writer, .exclusive))
                return (granted, canceled)
            }

            if !s.activeWriter && s.exclusiveWaiters.isEmpty && !s.sharedWaiters.isEmpty {
                let readers = s.sharedWaiters
                s.sharedWaiters.removeAll()
                for reader in readers {
                    if s.canceledWaiterIDs.remove(reader.id) != nil {
                        canceled.append(reader)
                    } else {
                        s.activeReaders += 1
                        granted.append((reader, .shared))
                    }
                }
            }

            return (granted, canceled)
        }

        private func resumeDrained(
            granted: [(Waiter, LeaseMode)],
            canceled: [Waiter]
        ) {
            for waiter in canceled {
                waiter.continuation.resume(throwing: CancellationError())
            }
            for (waiter, mode) in granted {
                waiter.continuation.resume(returning: makeLease(mode: mode))
            }
        }

        private func cancelWaiter(id: UUID) {
            let drained: (granted: [(Waiter, LeaseMode)], canceled: [Waiter]) = state.withLock { s in
                if let index = s.exclusiveWaiters.firstIndex(where: { $0.id == id }) {
                    let waiter = s.exclusiveWaiters.remove(at: index)
                    s.canceledWaiterIDs.remove(id)
                    let followUp = drainWaitersLocked(&s)
                    return (followUp.granted, [waiter] + followUp.canceled)
                }
                if let index = s.sharedWaiters.firstIndex(where: { $0.id == id }) {
                    let waiter = s.sharedWaiters.remove(at: index)
                    s.canceledWaiterIDs.remove(id)
                    return ([], [waiter])
                }
                s.canceledWaiterIDs.insert(id)
                return ([], [])
            }
            resumeDrained(granted: drained.granted, canceled: drained.canceled)
        }

        private func releaseLease(mode: LeaseMode) {
            let drained: (granted: [(Waiter, LeaseMode)], canceled: [Waiter]) = state.withLock { s in
                switch mode {
                case .shared:
                    if s.activeReaders > 0 {
                        s.activeReaders -= 1
                    }
                case .exclusive:
                    s.activeWriter = false
                }
                return drainWaitersLocked(&s)
            }
            resumeDrained(granted: drained.granted, canceled: drained.canceled)
        }

        func run<T: Sendable>(_ operation: @Sendable @escaping () async throws -> T) async throws -> T {
            try await runExclusive(operation)
        }

        func runShared<T: Sendable>(
            _ operation: @Sendable @escaping () async throws -> T
        ) async throws -> T {
            let lease = try await acquireSharedLease()
            defer {
                lease.release()
            }
            return try await operation()
        }

        func runExclusive<T: Sendable>(
            _ operation: @Sendable @escaping () async throws -> T
        ) async throws -> T {
            let lease = try await acquireExclusiveLease()
            defer {
                lease.release()
            }
            return try await operation()
        }

        deinit {
            let remaining: [Waiter] = state.withLock { s in
                let waiters = s.exclusiveWaiters + s.sharedWaiters
                s.exclusiveWaiters.removeAll()
                s.sharedWaiters.removeAll()
                s.canceledWaiterIDs.removeAll()
                s.activeReaders = 0
                s.activeWriter = false
                return waiters
            }
            for waiter in remaining {
                waiter.continuation.resume(throwing: CancellationError())
            }
        }
    }

    let coordinator = SerialOperationCoordinator()

    private let configuration: GatewayConfiguration
    private nonisolated var gatewayURL: URL {
        configuration.gatewayURL
    }

    private let storage: KeychainStorage
    private let accountManager: AccountManaging
    private let urlSession: URLSession
    private let sessionDelegate: HardenedURLSessionDelegate?
    private let allowsLoopback: Bool
    private var inFlightLoginStateTokens: Set<String> = []
    private var cancellationGeneration: UInt64 = 0
    private var deniedStateTokens: Set<String> = []
    private var deniedStateTokensOrder: [String] = []
    private static let maxDeniedStateTokens = 64

    private func recordDeniedStateToken(_ token: String) {
        guard !token.isEmpty else { return }
        if deniedStateTokens.insert(token).inserted {
            deniedStateTokensOrder.append(token)
            if deniedStateTokensOrder.count > Self.maxDeniedStateTokens {
                let oldest = deniedStateTokensOrder.removeFirst()
                deniedStateTokens.remove(oldest)
            }
        }
    }

    private func consumeDeniedStateTokenIfPresent(_ token: String) -> Bool {
        guard !token.isEmpty, deniedStateTokens.contains(token) else { return false }
        deniedStateTokens.remove(token)
        if let index = deniedStateTokensOrder.firstIndex(of: token) {
            deniedStateTokensOrder.remove(at: index)
        }
        return true
    }

    private static let sessionKey = "gatewaySession"

    init(
        configuration: GatewayConfiguration,
        storage: KeychainStorage,
        accountManager: AccountManaging,
        urlSession: URLSession? = nil,
        allowsLoopback: Bool? = nil
    ) {
        self.configuration = configuration
        self.storage = storage
        self.accountManager = accountManager
        let effectiveAllowsLoopback = allowsLoopback ?? configuration.allowsLoopback
        self.allowsLoopback = effectiveAllowsLoopback
        if let urlSession {
            self.urlSession = urlSession
            sessionDelegate = urlSession.delegate as? HardenedURLSessionDelegate
        } else {
            let config = URLSessionConfiguration.ephemeral
            #if DEBUG
                if let testClasses = NetworkService.getNetworkTestProtocolClasses() {
                    config.protocolClasses = testClasses
                }
            #endif
            let delegate = HardenedURLSessionDelegate(
                allowsRedirects: false,
                limits: .default,
                addressPolicyExemptHosts: configuration.addressPolicyExemptHosts,
                allowsLoopback: effectiveAllowsLoopback
            )
            sessionDelegate = delegate
            #if DEBUG && canImport(Network) && canImport(Security)
                if let fixture = delegate.fixtureTransport {
                    do { try fixture.configure(config) } catch { preconditionFailure("Invalid debug fixture session") }
                }
            #endif
            self.urlSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        }
    }

    private func executeGatewayRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url else {
            throw GatewayError.invalidGatewayURL
        }
        let approvedAddresses: Set<String>?
        #if DEBUG && canImport(Network) && canImport(Security)
            if let fixture = sessionDelegate?.fixtureTransport {
                guard fixture.permits(url) else {
                    throw GatewayError.networkError(NetworkError.securityViolation)
                }
                approvedAddresses = try fixture.approvedAddresses(for: url)
            } else {
                approvedAddresses = try await NetworkService.validateAndResolveURL(
                    url,
                    addressPolicyExemptHosts: configuration.addressPolicyExemptHosts,
                    allowLoopback: allowsLoopback
                )
            }
        #else
            approvedAddresses = try await NetworkService.validateAndResolveURL(
                url,
                addressPolicyExemptHosts: configuration.addressPolicyExemptHosts,
                allowLoopback: allowsLoopback
            )
        #endif
        guard let delegate = sessionDelegate else {
            do {
                let (data, response) = try await urlSession.data(for: request)
                return (data, response)
            } catch {
                throw GatewayError.networkError(error)
            }
        }
        do {
            let (data, response) = try await NetworkService.executeDataTask(
                request, using: urlSession, delegate: delegate, approvedAddresses: approvedAddresses
            )
            return (data, response)
        } catch let error as NetworkError {
            throw GatewayError.networkError(error)
        } catch {
            throw GatewayError.networkError(error)
        }
    }

    private func gatewayStateKey() -> String {
        let scheme = gatewayURL.scheme?.lowercased() ?? "https"
        let host = gatewayURL.host?.lowercased() ?? "gateway"
        let port = gatewayURL.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)"
    }

    private static func validateGatewayBaseURL(_ url: URL) throws {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else {
            throw GatewayError.invalidGatewayURL
        }
        let isLocal = host == "localhost" || host == "127.0.0.1" || host == "::1"
        if scheme == "http" {
            guard isLocal else {
                throw GatewayError.invalidGatewayURL
            }
        } else if scheme != "https" {
            throw GatewayError.invalidGatewayURL
        }
    }

    // MARK: - AuthStrategy

    func startOAuthFlow(
        identifier: String?,
        bskyAppViewDID: String?,
        bskyChatDID: String?
    ) async throws -> URL {
        try await startOAuthFlowWithState(
            identifier: identifier,
            bskyAppViewDID: bskyAppViewDID,
            bskyChatDID: bskyChatDID
        ).url
    }

    func startOAuthFlowWithState(
        identifier: String? = nil,
        bskyAppViewDID: String? = nil,
        bskyChatDID: String? = nil
    ) async throws -> (url: URL, state: String) {
        try await coordinator.runExclusive { [self] in
            try await self.startOAuthFlowWithStateLocked(
                identifier: identifier,
                bskyAppViewDID: bskyAppViewDID,
                bskyChatDID: bskyChatDID
            )
        }
    }

    private func startOAuthFlowWithStateLocked(
        identifier: String?,
        bskyAppViewDID: String?,
        bskyChatDID: String?
    ) async throws -> (url: URL, state: String) {
        try Self.validateGatewayBaseURL(gatewayURL)

        var rng = SystemRandomNumberGenerator()
        var nonceBytes = [UInt8](repeating: 0, count: 32)
        for i in 0 ..< 32 {
            nonceBytes[i] = rng.next()
        }
        let browserNonce = JWTBase64URL.encode(Data(nonceBytes))
        let stateToken = UUID().uuidString

        let expectedDID = (identifier?.hasPrefix("did:") == true) ? identifier : nil
        let pending = PendingGatewayLoginState(
            browserNonce: browserNonce,
            stateToken: stateToken,
            redirectURI: configuration.callbackURL.absoluteString,
            expectedDID: expectedDID,
            createdAt: Date(),
            bskyAppViewDID: bskyAppViewDID,
            bskyChatDID: bskyChatDID
        )
        let currentGen = cancellationGeneration
        inFlightLoginStateTokens.insert(stateToken)
        inFlightLoginStateTokens.insert(gatewayStateKey())
        do {
            try await storage.savePendingGatewayLogin(pending, for: gatewayStateKey())
            if stateToken != gatewayStateKey() {
                try await storage.savePendingGatewayLogin(pending, for: stateToken)
            }
        } catch {
            inFlightLoginStateTokens.remove(stateToken)
            inFlightLoginStateTokens.remove(gatewayStateKey())
            throw error
        }

        if cancellationGeneration != currentGen || !inFlightLoginStateTokens.contains(stateToken) {
            try? await storage.deletePendingGatewayLogin(for: gatewayStateKey())
            try? await storage.deletePendingGatewayLogin(for: stateToken)
            inFlightLoginStateTokens.remove(stateToken)
            inFlightLoginStateTokens.remove(gatewayStateKey())
            throw AuthError.cancelled
        }
        guard var components = URLComponents(url: gatewayURL, resolvingAgainstBaseURL: false) else {
            throw GatewayError.invalidGatewayURL
        }
        components.path = "/auth/login"
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "browser_nonce", value: browserNonce),
            URLQueryItem(name: "redirect_to", value: configuration.callbackURL.absoluteString),
        ]
        if let identifier {
            queryItems.append(URLQueryItem(name: "identifier", value: identifier))
        }
        components.queryItems = queryItems
        guard let url = components.url else {
            throw GatewayError.invalidGatewayURL
        }
        return (url, stateToken)
    }

    func startOAuthFlowForSignUp(
        pdsURL: URL?,
        bskyAppViewDID: String?,
        bskyChatDID: String?
    ) async throws -> URL {
        try await coordinator.runExclusive { [self] in
            try await self.startOAuthFlowForSignUpLocked(
                pdsURL: pdsURL,
                bskyAppViewDID: bskyAppViewDID,
                bskyChatDID: bskyChatDID
            )
        }
    }

    private func startOAuthFlowForSignUpLocked(
        pdsURL: URL?,
        bskyAppViewDID: String?,
        bskyChatDID: String?
    ) async throws -> URL {
        try Self.validateGatewayBaseURL(gatewayURL)

        var rng = SystemRandomNumberGenerator()
        var nonceBytes = [UInt8](repeating: 0, count: 32)
        for i in 0 ..< 32 {
            nonceBytes[i] = rng.next()
        }
        let browserNonce = JWTBase64URL.encode(Data(nonceBytes))
        let stateToken = UUID().uuidString

        let pending = PendingGatewayLoginState(
            browserNonce: browserNonce,
            stateToken: stateToken,
            redirectURI: configuration.callbackURL.absoluteString,
            expectedDID: nil,
            createdAt: Date(),
            bskyAppViewDID: bskyAppViewDID,
            bskyChatDID: bskyChatDID
        )
        let currentGen = cancellationGeneration
        inFlightLoginStateTokens.insert(stateToken)
        inFlightLoginStateTokens.insert(gatewayStateKey())
        do {
            try await storage.savePendingGatewayLogin(pending, for: gatewayStateKey())
            if stateToken != gatewayStateKey() {
                try await storage.savePendingGatewayLogin(pending, for: stateToken)
            }
        } catch {
            inFlightLoginStateTokens.remove(stateToken)
            inFlightLoginStateTokens.remove(gatewayStateKey())
            throw error
        }

        if cancellationGeneration != currentGen || !inFlightLoginStateTokens.contains(stateToken) {
            try? await storage.deletePendingGatewayLogin(for: gatewayStateKey())
            try? await storage.deletePendingGatewayLogin(for: stateToken)
            inFlightLoginStateTokens.remove(stateToken)
            inFlightLoginStateTokens.remove(gatewayStateKey())
            throw AuthError.cancelled
        }
        guard var components = URLComponents(url: gatewayURL, resolvingAgainstBaseURL: false) else {
            throw GatewayError.invalidGatewayURL
        }
        components.path = "/auth/login"
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "browser_nonce", value: browserNonce),
            URLQueryItem(name: "redirect_to", value: configuration.callbackURL.absoluteString),
        ]
        if let pdsURL {
            queryItems.append(URLQueryItem(name: "pds", value: pdsURL.absoluteString))
        }
        components.queryItems = queryItems
        guard let url = components.url else {
            throw GatewayError.invalidGatewayURL
        }
        return url
    }

    private struct GatewayExchangeRequestBody: Encodable, Sendable {
        let code: String
        let browser_nonce: String
    }

    private struct GatewayExchangeResponseBody: Decodable, Sendable {
        let session_id: String
    }

    func handleOAuthCallback(url: URL) async throws -> (did: String, handle: String?, pdsURL: URL) {
        try await coordinator.runExclusive { [self] in
            try await self.handleOAuthCallbackLocked(url: url)
        }
    }

    #if DEBUG && canImport(Network) && canImport(Security)
        /// DEBUG qualification only: adopts an opaque session issued by the local client runtime
        /// gateway, which has no OAuth login. Refused unless a `DebugFixtureTransport` is installed
        /// and this strategy targets exactly that fixture's origin, so it can never touch a production gateway.
        func adoptFixtureGatewaySession(_ sessionId: String) async throws -> (did: String, handle: String?, pdsURL: URL) {
            try await coordinator.runExclusive { [self] in
                guard let fixture = DebugFixtureTransport.current, fixture.origin == gatewayURL,
                      !sessionId.isEmpty, sessionId.count <= 256
                else { throw GatewayError.invalidSession }
                let info = try await fetchSessionFromGateway(sessionId: sessionId)
                guard info.active != false,
                      fixture.accounts.contains(where: { $0.did == info.did })
                else { throw GatewayError.invalidSession }
                try await saveGatewaySession(sessionId, for: info.did)
                try await storage.saveAccount(Account(did: info.did, handle: info.handle, pdsURL: gatewayURL), for: info.did)
                try await accountManager.updateAccountFromStorage(did: info.did)
                try await accountManager.setCurrentAccount(did: info.did)
                return (did: info.did, handle: info.handle, pdsURL: gatewayURL)
            }
        }
    #endif

    /// Names why saved sign-in state could not be consumed, without the state token or its value.
    private static func callbackRefusal(forPendingStateError error: any Error) -> GatewayError.CallbackRefusal {
        if case KeychainError.expiredState = error {
            return .pendingStateExpired
        }
        if KeychainManager.isItemNotFound(error) {
            return .pendingStateMissing
        }
        return .pendingStateUnreadable
    }

    private func handleOAuthCallbackLocked(url: URL) async throws -> (did: String, handle: String?, pdsURL: URL) {
        // Legacy fragment session path is strictly rejected
        guard url.fragment == nil, configuration.isSignInCallback(url), let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems
        else {
            throw GatewayError.invalidCallbackURL(.malformed)
        }

        // On error callback, consume and purge pending state ONLY IF matching active flow
        if queryItems.contains(where: { $0.name == "error" }) {
            guard let stateParam = queryItems.first(where: { $0.name == "state" })?.value,
                  !stateParam.isEmpty
            else {
                logger.debug("ConfidentialGatewayStrategy: Received error callback without state parameter; ignoring.")
                throw GatewayError.invalidCallbackURL(.malformed)
            }
            let pending: PendingGatewayLoginState
            do {
                pending = try await storage.consumePendingGatewayLogin(stateParam)
            } catch {
                logger.debug("ConfidentialGatewayStrategy: Received error callback with unmatched state parameter; ignoring.")
                throw GatewayError.invalidCallbackURL(Self.callbackRefusal(forPendingStateError: error))
            }
            recordDeniedStateToken(pending.stateToken)
            try? await storage.deletePendingGatewayLogin(for: pending.stateToken)
            try? await storage.deletePendingGatewayLogin(for: gatewayStateKey())
            inFlightLoginStateTokens.remove(stateParam)
            inFlightLoginStateTokens.remove(pending.stateToken)
            inFlightLoginStateTokens.remove(gatewayStateKey())
            throw AuthError.cancelled
        }

        guard let code = queryItems.first(where: { $0.name == "code" })?.value,
              !code.isEmpty,
              code.count <= 512
        else {
            throw GatewayError.invalidCallbackURL(.malformed)
        }

        let stateParam = queryItems.first(where: { $0.name == "state" })?.value
        if let stateParam, !stateParam.isEmpty, consumeDeniedStateTokenIfPresent(stateParam) {
            throw GatewayError.invalidCallbackURL(.rejected)
        }
        let stateKey = (stateParam != nil && !stateParam!.isEmpty) ? stateParam! : gatewayStateKey()
        // Atomically consume state before any network calls
        let pendingState: PendingGatewayLoginState
        do {
            pendingState = try await storage.consumePendingGatewayLogin(stateKey)
            if stateKey == gatewayStateKey() {
                try? await storage.deletePendingGatewayLogin(for: pendingState.stateToken)
            } else {
                try? await storage.deletePendingGatewayLogin(for: gatewayStateKey())
            }
            inFlightLoginStateTokens.remove(stateKey)
            inFlightLoginStateTokens.remove(pendingState.stateToken)
            inFlightLoginStateTokens.remove(gatewayStateKey())
        } catch {
            throw GatewayError.invalidCallbackURL(Self.callbackRefusal(forPendingStateError: error))
        }

        if consumeDeniedStateTokenIfPresent(pendingState.stateToken) {
            throw GatewayError.invalidCallbackURL(.rejected)
        }

        // Validate callback redirect URI against the persisted initiating redirect URI
        guard let expectedRedirect = URL(string: pendingState.redirectURI),
              components.scheme?.lowercased() == expectedRedirect.scheme?.lowercased(),
              components.host?.lowercased() == expectedRedirect.host?.lowercased(),
              components.port == expectedRedirect.port,
              (components.path.isEmpty ? "/" : components.path) == (expectedRedirect.path.isEmpty ? "/" : expectedRedirect.path)
        else {
            throw GatewayError.invalidCallbackURL(.rejected)
        }

        // Exchange code with browser nonce
        var exchangeReq = URLRequest(url: gatewayURL.appendingPathComponent("auth/exchange"))
        exchangeReq.httpMethod = "POST"
        exchangeReq.setValue(configuration.callbackOrigin, forHTTPHeaderField: "Origin")
        exchangeReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        exchangeReq.setValue("application/json", forHTTPHeaderField: "Accept")

        let exchangeBody = GatewayExchangeRequestBody(code: code, browser_nonce: pendingState.browserNonce)
        exchangeReq.httpBody = try JSONCoders.encode(exchangeBody)

        let (data, response) = try await executeGatewayRequest(exchangeReq)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw GatewayError.invalidSession
        }

        guard httpResponse.statusCode == 200 else {
            if httpResponse.statusCode == 401 {
                throw GatewayError.sessionExpired
            }
            throw GatewayError.exchangeRejected(statusCode: httpResponse.statusCode)
        }

        let exchangeResp: GatewayExchangeResponseBody
        do {
            exchangeResp = try JSONCoders.decode(GatewayExchangeResponseBody.self, from: data)
        } catch {
            throw GatewayError.invalidSession
        }

        let sessionId = exchangeResp.session_id
        guard !sessionId.isEmpty, sessionId.count <= 256 else {
            throw GatewayError.invalidSession
        }

        // Fetch session details from gateway to get authoritative DID and handle
        let sessionInfo = try await fetchSessionFromGateway(sessionId: sessionId)
        guard sessionInfo.active != false else {
            throw GatewayError.invalidSession
        }

        if let expectedDID = pendingState.expectedDID {
            guard sessionInfo.did == expectedDID else {
                throw GatewayError.invalidSession
            }
        }

        // A completed interactive sign-in is newer than any scope upgrade left pending for this
        // account (a dismissed consent sheet, an app killed mid-flow, a candidate the gateway
        // no longer accepts). Abandon that upgrade the way sign-out does, before saving the new
        // session, so a stuck upgrade can never lock the account out of signing in again.
        try await abandonPendingUpgradeLocked(for: sessionInfo.did, reason: "sign-in completed")

        // Store the session ID keyed by DID (for multi-account support)
        try await saveGatewaySession(sessionId, for: sessionInfo.did)
        // Keep the service DIDs this sign-in chose; otherwise keep the ones already saved for
        // the account, so signing in again never resets a chosen AppView or chat service.
        let savedAccount = (try? await storage.getAccount(for: sessionInfo.did)) ?? nil
        var account = Account(
            did: sessionInfo.did,
            handle: sessionInfo.handle,
            pdsURL: gatewayURL
        )
        if let appViewDID = pendingState.bskyAppViewDID ?? savedAccount?.bskyAppViewDID {
            account.bskyAppViewDID = appViewDID
        }
        if let chatDID = pendingState.bskyChatDID ?? savedAccount?.bskyChatDID {
            account.bskyChatDID = chatDID
        }
        try await storage.saveAccount(account, for: sessionInfo.did)
        try await accountManager.updateAccountFromStorage(did: sessionInfo.did)
        try await accountManager.setCurrentAccount(did: sessionInfo.did)

        return (did: sessionInfo.did, handle: sessionInfo.handle, pdsURL: gatewayURL)
    }

    func loginWithPassword(
        identifier: String,
        password: String,
        bskyAppViewDID: String?,
        bskyChatDID: String?
    ) async throws -> (did: String, handle: String?, pdsURL: URL) {
        // Gateway doesn't support password-based login directly
        throw AuthError.invalidOAuthConfiguration
    }

    func logout() async throws {
        try await coordinator.runExclusive { [self] in
            // Get the current account's DID for per-account session management
            guard let currentAccount = await accountManager.getCurrentAccount() else {
                logger.warning("🚪 No current account set, nothing to logout")
                return
            }
            try await self.logoutLocked(did: currentAccount.did)
        }
    }

    func logout(did: String) async throws {
        try await coordinator.runExclusive { [self] in
            try await self.logoutLocked(did: did)
        }
    }

    /// Revokes `did`'s gateway session (and any pending scope-upgrade candidate)
    /// server-side without modifying local state.
    /// - Returns: `true` only when at least one session token existed and the gateway
    ///   confirmed every revocation with HTTP 200.
    @discardableResult
    func revokeSession(for did: String) async -> Bool {
        do {
            return try await coordinator.runExclusive { [self] in
                await self.revokeSessionLocked(for: did)
            }
        } catch {
            logger.warning(
                "🚪 Gateway session revocation failed to acquire coordinator lease: \(error.localizedDescription)"
            )
            return false
        }
    }

    private func revokeSessionLocked(for did: String) async -> Bool {
        var candidateSessionToRetire: String? = nil
        if let pendingData = try? await storage.getPendingGatewayUpgradeData(for: did, bypassCache: true),
           let pendingState = try? JSONCoders.decode(PendingGatewayUpgradeState.self, from: pendingData),
           pendingState.expectedDID == did,
           let candidateSession = pendingState.candidateSession,
           let uuid = UUID(uuidString: candidateSession)
        {
            candidateSessionToRetire = uuid.uuidString.lowercased()
        }

        var tokensToLogout: [String] = []
        if let candidateSessionToRetire, !candidateSessionToRetire.isEmpty {
            tokensToLogout.append(candidateSessionToRetire)
        }
        if let localSession = try? await storage.getGatewaySession(for: did),
           !localSession.isEmpty,
           !tokensToLogout.contains(localSession)
        {
            tokensToLogout.append(localSession)
        }

        guard !tokensToLogout.isEmpty else {
            logger.info(
                "🚪 No gateway session found for DID \(did.prefix(20))..., nothing to revoke"
            )
            return false
        }

        let logoutURL = gatewayURL.appendingPathComponent("auth/logout")
        var allConfirmed = true
        for token in tokensToLogout {
            var request = URLRequest(url: logoutURL)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")

            do {
                let (data, response) = try await executeGatewayRequest(request)
                if let httpResponse = response as? HTTPURLResponse {
                    logger.info("🚪 Gateway revoke response: \(httpResponse.statusCode)")
                    if httpResponse.statusCode != 200 {
                        let body = String(data: data, encoding: .utf8) ?? "no body"
                        logger.warning("🚪 Gateway revoke non-200: \(body)")
                        allConfirmed = false
                    }
                } else {
                    allConfirmed = false
                }
            } catch {
                logger.warning(
                    "🚪 Gateway revoke request failed: \(error.localizedDescription)"
                )
                allConfirmed = false
            }
        }
        return allConfirmed
    }

    private func logoutLocked(did: String) async throws {
        logger.info("🚪 Gateway logout initiated for DID \(did.prefix(20))...")

        // Snapshot candidate session from pending state BEFORE deletion.
        // If pending read/decode fails, propagate immediately:
        // zero `/auth/logout` request, old session/current selector untouched.
        var candidateSessionToRetire: String? = nil
        if let pendingData = try await storage.getPendingGatewayUpgradeData(for: did, bypassCache: true) {
            let pendingState = try JSONCoders.decode(PendingGatewayUpgradeState.self, from: pendingData)
            if pendingState.expectedDID == did,
               let candidateSession = pendingState.candidateSession,
               let uuid = UUID(uuidString: candidateSession)
            {
                candidateSessionToRetire = uuid.uuidString.lowercased()
            }
        }

        // Delete pending gateway upgrade data FIRST.
        // If it throws, propagate immediately: zero `/auth/logout` request,
        // old session/current selector untouched. This is explicit abandonment ordering.
        logger.info("🚪 Clearing pending gateway upgrade data for DID \(did.prefix(20))...")
        try await storage.deletePendingGatewayUpgradeData(for: did)

        // Build deduplicated token list from candidate session (if any) + stored local gateway session.
        var tokensToLogout: [String] = []
        if let candidateSessionToRetire, !candidateSessionToRetire.isEmpty {
            tokensToLogout.append(candidateSessionToRetire)
        }
        if let localSession = try? await storage.getGatewaySession(for: did),
           !localSession.isEmpty,
           !tokensToLogout.contains(localSession)
        {
            tokensToLogout.append(localSession)
        }

        // Best-effort call to gateway to invalidate each session server-side without logging tokens
        if !tokensToLogout.isEmpty {
            let logoutURL = gatewayURL.appendingPathComponent("auth/logout")
            for token in tokensToLogout {
                logger.info(
                    "🚪 Calling gateway logout for DID \(did.prefix(20))...: \(logoutURL.absoluteString)"
                )

                var request = URLRequest(url: logoutURL)
                request.httpMethod = "POST"
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")

                do {
                    let (data, response) = try await executeGatewayRequest(request)
                    if let httpResponse = response as? HTTPURLResponse {
                        logger.info("🚪 Gateway logout response: \(httpResponse.statusCode)")
                        if httpResponse.statusCode != 200 {
                            let body = String(data: data, encoding: .utf8) ?? "no body"
                            logger.warning("🚪 Gateway logout non-200: \(body)")
                        }
                    }
                } catch {
                    // Don't fail logout if gateway is unreachable
                    logger.warning(
                        "🚪 Gateway logout request failed (continuing anyway): \(error.localizedDescription)"
                    )
                }
            }
        } else {
            logger.info(
                "🚪 No gateway session found for DID \(did.prefix(20))..., skipping gateway logout call"
            )
        }
        // Always clear local session for this account
        logger.info("🚪 Clearing local gateway session for DID \(did.prefix(20))...")
        try await storage.deleteGatewaySession(for: did)
        await accountManager.clearCurrentAccount(ifMatches: did)
        logger.info("🚪 Gateway logout complete")
    }

    func cancelOAuthFlow() async {
        _ = try? await coordinator.runExclusive { [self] in
            await self.cancelOAuthFlowLocked()
        }
    }

    private func cancelOAuthFlowLocked() async {
        cancellationGeneration &+= 1
        for token in inFlightLoginStateTokens where token != gatewayStateKey() {
            recordDeniedStateToken(token)
            do {
                try await storage.deletePendingGatewayLogin(for: token)
            } catch {
                logger.warning("Failed to delete pending gateway login: \(error.localizedDescription)")
            }
        }
        if let pending = try? await storage.consumePendingGatewayLogin(gatewayStateKey()) {
            recordDeniedStateToken(pending.stateToken)
            try? await storage.deletePendingGatewayLogin(for: pending.stateToken)
        } else {
            try? await storage.deletePendingGatewayLogin(for: gatewayStateKey())
        }
        inFlightLoginStateTokens.removeAll()
        guard let currentAccount = await accountManager.getCurrentAccount() else {
            return
        }
        let did = currentAccount.did
        do {
            guard let pendingData = try await storage.getPendingGatewayUpgradeData(for: did, bypassCache: true) else {
                return
            }
            let pendingState = try JSONCoders.decode(PendingGatewayUpgradeState.self, from: pendingData)
            guard pendingState.expectedDID == did else {
                logger.warning("cancelOAuthFlow: pending upgrade expected DID mismatch, retaining state")
                return
            }
            guard !pendingState.hasCandidate else {
                logger.info("cancelOAuthFlow: pending upgrade has candidate state, retaining for recovery")
                return
            }
            try await storage.deletePendingGatewayUpgradeData(for: did)
            logger.info("cancelOAuthFlow: cleared pre-candidate pending upgrade state")
        } catch {
            logger.warning("cancelOAuthFlow: failed to load or clear pending upgrade state: \(error.localizedDescription)")
        }
    }

    func tokensExist() async -> Bool {
        (try? await coordinator.runExclusive { [self] in
            await self.tokensExistLocked()
        }) ?? false
    }

    private func tokensExistLocked() async -> Bool {
        guard let currentAccount = await accountManager.getCurrentAccount() else {
            return false
        }
        return (try? await storage.getGatewaySession(for: currentAccount.did)) != nil
    }

    func setProgressDelegate(_ delegate: AuthProgressDelegate?) async {}

    func setFailureDelegate(_ delegate: AuthFailureDelegate?) async {}

    func attemptRecoveryFromServerFailures(for did: String?) async throws {
        try await coordinator.runExclusive { [self] in
            try await self.attemptRecoveryFromServerFailuresLocked(for: did)
        }
    }

    private func attemptRecoveryFromServerFailuresLocked(for did: String?) async throws {
        let targetDID: String
        if let did, !did.isEmpty {
            targetDID = did
        } else if let currentAccount = await accountManager.getCurrentAccount() {
            targetDID = currentAccount.did
        } else {
            return
        }

        guard let recovery = try await recoverablePendingCandidate(for: targetDID, bypassCache: true) else {
            return
        }
        // A durable candidate makes recovery mandatory; never authorize the old anchor.
        guard let currentAccount = await accountManager.getCurrentAccount(), currentAccount.did == targetDID else {
            throw AuthError.invalidCredentials
        }
        let storedState = try await storage.readGatewayCandidateRecoveryState(for: targetDID)
        guard storedState.currentDID == targetDID else {
            throw AuthError.invalidCredentials
        }
        let (pendingState, candidateSession, candidateGrants) = recovery
        guard let currentSession = storedState.session, !currentSession.isEmpty else {
            throw GatewayError.missingSession
        }

        if currentSession == candidateSession {
            try await storage.deletePendingGatewayUpgradeData(for: targetDID)
            return
        }

        guard currentSession == pendingState.oldSession else {
            throw GatewayError.invalidSession
        }

        // Retry candidate commit + CAS + cleanup.
        do {
            _ = try await commitAndPromoteCandidate(
                pendingState: pendingState,
                candidateSession: candidateSession,
                candidateGrants: candidateGrants,
                for: targetDID
            )
        } catch GatewayError.sessionExpired {
            try await abandonRejectedCandidateIfOldSessionLive(pendingState: pendingState, for: targetDID)
        } catch let GatewayError.upgradeFailed(message) {
            do {
                try await abandonRejectedCandidateIfOldSessionLive(pendingState: pendingState, for: targetDID)
            } catch {
                throw GatewayError.upgradeFailed(message)
            }
        }
    }

    /// The gateway refused to commit a staged candidate (401 or another 4xx). A commit that
    /// went through retires the old session, so an old session the gateway still reports as
    /// active for this account proves the candidate was never committed: drop the upgrade and
    /// keep the old session. Anything less certain stays fail-closed by rethrowing.
    private func abandonRejectedCandidateIfOldSessionLive(
        pendingState: PendingGatewayUpgradeState,
        for did: String
    ) async throws {
        let oldSessionInfo: GatewaySessionInfo
        do {
            oldSessionInfo = try await fetchSessionFromGateway(sessionId: pendingState.oldSession)
        } catch {
            logger.warning("Candidate commit refused and the old session could not be confirmed; keeping the pending upgrade")
            throw GatewayError.sessionExpired
        }
        guard oldSessionInfo.active != false, oldSessionInfo.did == did else {
            logger.warning("Candidate commit refused and the old session is no longer active; keeping the pending upgrade")
            throw GatewayError.sessionExpired
        }
        logger.info("Candidate commit refused while the old session is still active; abandoning the stale upgrade")
        try await abandonPendingUpgradeLocked(for: did, reason: "candidate refused by gateway")
    }

    /// Deletes any pending scope upgrade for `did` and retires its candidate session at the
    /// gateway (best effort, never with the account's current session). Sign-out does the
    /// same before revoking the account's own session.
    private func abandonPendingUpgradeLocked(for did: String, reason: String) async throws {
        guard let pendingData = try await storage.getPendingGatewayUpgradeData(for: did, bypassCache: true) else {
            return
        }
        var candidateToRetire: String?
        if let pendingState = try? JSONCoders.decode(PendingGatewayUpgradeState.self, from: pendingData),
           pendingState.expectedDID == did,
           let candidate = pendingState.candidateSession,
           let uuid = UUID(uuidString: candidate)
        {
            candidateToRetire = uuid.uuidString.lowercased()
        }
        try await storage.deletePendingGatewayUpgradeData(for: did)
        logger.info("Abandoned pending gateway scope upgrade (\(reason))")

        guard let candidateToRetire,
              candidateToRetire != (try? await storage.getGatewaySession(for: did))
        else {
            return
        }
        var request = URLRequest(url: gatewayURL.appendingPathComponent("auth/logout"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(candidateToRetire)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            _ = try await executeGatewayRequest(request)
        } catch {
            logger.warning("Retiring an abandoned upgrade candidate failed (continuing): \(error.localizedDescription)")
        }
    }

    /// The session candidate recovery left in place: the promoted candidate, or the old session
    /// when recovery abandoned a candidate the gateway refused while the old session stayed
    /// live (the pending upgrade is then gone). Nil when recovery settled neither way.
    private func sessionAfterCandidateRecovery(
        for did: String,
        oldSession: String,
        candidateSession: String
    ) async throws -> String? {
        guard let session = try await storage.getGatewaySession(for: did), !session.isEmpty else {
            return nil
        }
        if session == candidateSession {
            return session
        }
        if session == oldSession,
           try await storage.getPendingGatewayUpgradeData(for: did, bypassCache: true) == nil
        {
            return session
        }
        return nil
    }

    private func recoverablePendingCandidate(
        for did: String,
        bypassCache: Bool = false
    ) async throws -> (PendingGatewayUpgradeState, String, [String])? {
        guard let pendingData = try await storage.getPendingGatewayUpgradeData(
            for: did,
            bypassCache: bypassCache
        ) else {
            return nil
        }
        let pendingState = try JSONCoders.decode(PendingGatewayUpgradeState.self, from: pendingData)
        guard pendingState.expectedDID == did,
              let candidateSession = pendingState.candidateSession,
              let candidateGrants = pendingState.candidateGrantedScopes,
              !candidateSession.isEmpty,
              !candidateGrants.isEmpty
        else {
            return nil
        }
        return (pendingState, candidateSession, candidateGrants)
    }

    // MARK: - Gateway Scope Upgrade

    func startGatewayScopeUpgrade(
        requesting: Set<String>,
        for expectedDID: String,
        callbackURL: URL? = nil
    ) async throws -> URL {
        let callbackURL = callbackURL ?? configuration.permissionCallbackURL
        return try await coordinator.runExclusive { [self] in
            try await self.startGatewayScopeUpgradeLocked(
                requesting: requesting,
                for: expectedDID,
                callbackURL: callbackURL
            )
        }
    }

    /// Longest scope string an upgrade may ask for.
    static let maxUpgradeScopeLength = 1024

    private func startGatewayScopeUpgradeLocked(
        requesting: Set<String>,
        for expectedDID: String,
        callbackURL: URL
    ) async throws -> URL {
        // Validate scopes: a bounded, whitespace-free request. The length bound only keeps
        // the request body small; it sits above the longest scope the gateway allowlists
        // (a `space:` scope naming each collection, the Labyrinth mailbox one, is 531
        // characters). Wildcard characters are legitimate scope syntax (e.g. `authority=*`);
        // the gateway's exact-match allowlist is the authorization gate.
        guard !requesting.isEmpty, requesting.count <= 16 else {
            throw AuthError.invalidOAuthConfiguration
        }
        for scope in requesting {
            guard !scope.isEmpty, scope.count <= Self.maxUpgradeScopeLength, !scope.contains(where: \.isWhitespace) else {
                throw AuthError.invalidOAuthConfiguration
            }
        }

        // Reject an insecure or malformed gateway base URL before any
        // session, storage, or network work.
        try Self.validateGatewayBaseURL(gatewayURL)

        // Validate active identity strictly
        guard !expectedDID.isEmpty, let currentAccount = await accountManager.getCurrentAccount(), currentAccount.did == expectedDID, let keychainCurrentDID = try await storage.getCurrentDID(), keychainCurrentDID == expectedDID else {
            throw AuthError.invalidCredentials
        }
        // Validate exact callback URL
        guard configuration.isPermissionCallback(callbackURL),
              URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.query == nil
        else {
            throw AuthError.invalidCallbackURL
        }

        // Inspect pending data before old-session/prior-scope/network work
        if let pendingData = try await storage.getPendingGatewayUpgradeData(for: expectedDID, bypassCache: true) {
            let pendingState = try JSONCoders.decode(PendingGatewayUpgradeState.self, from: pendingData)
            guard pendingState.expectedDID == expectedDID else {
                throw AuthError.invalidCredentials
            }
            if let candidateSession = pendingState.candidateSession,
               let candidateGrants = pendingState.candidateGrantedScopes,
               !candidateSession.isEmpty,
               !candidateGrants.isEmpty
            {
                // Mandatory recovery of candidate; never authorize or bypass the old anchor
                try await attemptRecoveryFromServerFailuresLocked(for: expectedDID)
                guard try await sessionAfterCandidateRecovery(
                    for: expectedDID,
                    oldSession: pendingState.oldSession,
                    candidateSession: candidateSession
                ) != nil else {
                    throw GatewayError.invalidSession
                }
            } else {
                // A pre-candidate flow never reached the gateway's callback: its consent sheet was
                // dismissed, the app was killed, or it expired. Starts are serialized, so no other
                // browser flow can still be live here; a late callback from the old flow fails
                // the new flow's nonce check. Supersede it so the user can always retry.
                try await storage.deletePendingGatewayUpgradeData(for: expectedDID)
                logger.info("startGatewayScopeUpgrade: superseded an unfinished pre-candidate upgrade (expired: \(pendingState.isPreCandidateExpired))")
            }
        }

        guard let oldSession = try await storage.getGatewaySession(for: expectedDID), !oldSession.isEmpty, UUID(uuidString: oldSession) != nil else {
            throw AuthError.invalidCredentials
        }

        // Authoritatively fetch prior session info (throwing, no try?)
        let currentSessionInfo = try await fetchSessionFromGateway(sessionId: oldSession)
        guard currentSessionInfo.active != false, currentSessionInfo.did == expectedDID, let granted = currentSessionInfo.granted_scopes, !granted.isEmpty else {
            throw GatewayError.invalidSession
        }
        let priorScopeSet = Set(granted)
        guard priorScopeSet.contains("atproto") else {
            throw GatewayError.invalidSession
        }
        let priorScopes = granted.sorted()

        // Generate 32 cryptographically random bytes -> 43-char base64url unpadded nonce
        var rng = SystemRandomNumberGenerator()
        var nonceBytes = [UInt8](repeating: 0, count: 32)
        for i in 0 ..< 32 {
            nonceBytes[i] = rng.next()
        }
        let browserNonce = JWTBase64URL.encode(Data(nonceBytes))

        let sortedScopes = requesting.sorted()

        // (base URL validated at entry)
        var request = URLRequest(url: gatewayURL.appendingPathComponent("auth/upgrade"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(oldSession)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let startReqBody = UpgradeStartRequest(additional_scopes: sortedScopes, browser_nonce: browserNonce)
        request.httpBody = try JSONCoders.encode(startReqBody)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await executeGatewayRequest(request)
        } catch {
            throw GatewayError.networkError(error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw GatewayError.invalidSession
        }

        guard httpResponse.statusCode == 200 else {
            if httpResponse.statusCode == 401 {
                throw GatewayError.sessionExpired
            }
            if httpResponse.statusCode == 429 || (500 ... 599).contains(httpResponse.statusCode) {
                throw GatewayError.upgradeTemporarilyUnavailable
            }
            let serverMessage: String? = {
                if let errorPayload = try? JSONCoders.decode(GatewayErrorResponse.self, from: data) {
                    if let message = errorPayload.message, !message.isEmpty {
                        return message
                    }
                    if let error = errorPayload.error, !error.isEmpty {
                        return error
                    }
                }
                if let stringBody = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !stringBody.isEmpty, !stringBody.hasPrefix("<")
                {
                    return stringBody
                }
                return nil
            }()
            if let serverMessage {
                throw GatewayError.upgradeFailed(serverMessage)
            }
            if (400 ... 499).contains(httpResponse.statusCode) {
                throw GatewayError.upgradeFailed("Upgrade request failed (HTTP \(httpResponse.statusCode)).")
            }
            throw GatewayError.invalidSession
        }

        let startResponse = try JSONCoders.decode(UpgradeStartResponse.self, from: data)
        guard let authURL = URL(string: startResponse.authorization_url),
              let components = URLComponents(url: authURL, resolvingAgainstBaseURL: false),
              components.user == nil,
              components.password == nil,
              components.fragment == nil
        else {
            throw GatewayError.upgradeFailed("Invalid authorization URL received from gateway.")
        }
        do {
            try Self.validateGatewayBaseURL(authURL)
        } catch {
            throw GatewayError.upgradeFailed("Invalid authorization URL received from gateway.")
        }

        // Durably store pending upgrade state
        let pendingState = PendingGatewayUpgradeState(
            oldSession: oldSession,
            expectedDID: expectedDID,
            requestedScopes: sortedScopes,
            priorScopes: priorScopes,
            browserNonce: browserNonce,
            callbackURL: callbackURL,
            candidateSession: nil,
            candidateGrantedScopes: nil,
            createdAt: Date()
        )
        let stateData = try JSONCoders.encode(pendingState)
        try await storage.savePendingGatewayUpgradeData(stateData, for: expectedDID)

        return authURL
    }

    private func commitAndPromoteCandidate(
        pendingState: PendingGatewayUpgradeState,
        candidateSession: String,
        candidateGrants: [String],
        for expectedDID: String
    ) async throws -> Set<String> {
        let requiredScopes = configuration.requiredScopes(prior: pendingState.priorScopes, requested: pendingState.requestedScopes, for: expectedDID)

        // 1. Commit candidate
        var commitReq = URLRequest(url: gatewayURL.appendingPathComponent("auth/upgrade/commit"))
        commitReq.httpMethod = "POST"
        commitReq.setValue("Bearer \(candidateSession)", forHTTPHeaderField: "Authorization")
        commitReq.setValue("application/json", forHTTPHeaderField: "Accept")
        commitReq.httpBody = nil

        let (commitData, commitResponse): (Data, URLResponse)
        do {
            (commitData, commitResponse) = try await executeGatewayRequest(commitReq)
        } catch {
            throw GatewayError.networkError(error)
        }
        guard let httpCommitResp = commitResponse as? HTTPURLResponse else {
            throw GatewayError.invalidSession
        }
        if httpCommitResp.statusCode != 200 {
            if httpCommitResp.statusCode == 401 {
                throw GatewayError.sessionExpired
            }
            if httpCommitResp.statusCode == 429 || (500 ... 599).contains(httpCommitResp.statusCode) {
                throw GatewayError.upgradeTemporarilyUnavailable
            }
            let serverMessage: String? = {
                if let errorPayload = try? JSONCoders.decode(GatewayErrorResponse.self, from: commitData) {
                    if let message = errorPayload.message, !message.isEmpty {
                        return message
                    }
                    if let error = errorPayload.error, !error.isEmpty {
                        return error
                    }
                }
                if let stringBody = String(data: commitData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !stringBody.isEmpty, !stringBody.hasPrefix("<")
                {
                    return stringBody
                }
                return nil
            }()
            if let serverMessage {
                throw GatewayError.upgradeFailed(serverMessage)
            }
            if (400 ... 499).contains(httpCommitResp.statusCode) {
                throw GatewayError.upgradeFailed("Upgrade commit failed (HTTP \(httpCommitResp.statusCode)).")
            }
            throw GatewayError.invalidSession
        }
        guard let commitResp = try? JSONCoders.decode(UpgradeCommitResponse.self, from: commitData), commitResp.status == .committed,
              commitResp.session_id == candidateSession,
              commitResp.did == expectedDID
        else {
            throw GatewayError.invalidSession
        }
        let finalGrants = Set(commitResp.granted_scopes)
        guard finalGrants.contains("atproto"),
              GatewayScopeGrantMatching.grants(finalGrants, coverAll: requiredScopes, accountDID: expectedDID)
        else {
            throw GatewayError.invalidSession
        }

        // 2. CAS Promotion & 3. Cleanup — shielded from parent cancellation because
        // the gateway server has already committed `candidateSession`.
        let promoteAndCleanup: () async throws -> Void = {
            let casSuccess = try await self.storage.compareAndSwapGatewaySession(
                expectedOldSession: pendingState.oldSession,
                newSession: candidateSession,
                for: expectedDID
            )
            guard casSuccess else {
                throw GatewayError.invalidSession
            }
            try await self.storage.deletePendingGatewayUpgradeData(for: expectedDID)
        }
        if #available(macOS 27, iOS 27, tvOS 27, watchOS 27, visionOS 27, *) {
            try await withTaskCancellationShield {
                try await promoteAndCleanup()
            }
        } else {
            try await promoteAndCleanup()
        }

        return finalGrants
    }

    func completeGatewayScopeUpgrade(
        callbackURL: URL,
        for expectedDID: String
    ) async throws -> Set<String> {
        try await coordinator.runExclusive { [self] in
            try await self.completeGatewayScopeUpgradeLocked(
                callbackURL: callbackURL,
                for: expectedDID
            )
        }
    }

    private func completeGatewayScopeUpgradeLocked(
        callbackURL: URL,
        for expectedDID: String
    ) async throws -> Set<String> {
        // Validate active identity strictly
        guard !expectedDID.isEmpty, let currentAccount = await accountManager.getCurrentAccount(), currentAccount.did == expectedDID, let keychainCurrentDID = try await storage.getCurrentDID(), keychainCurrentDID == expectedDID else {
            throw AuthError.invalidCredentials
        }
        guard let pendingData = try await storage.getPendingGatewayUpgradeData(for: expectedDID, bypassCache: true) else {
            throw GatewayError.invalidSession
        }
        var pendingState = try JSONCoders.decode(PendingGatewayUpgradeState.self, from: pendingData)

        guard pendingState.expectedDID == expectedDID else {
            throw AuthError.invalidCredentials
        }
        guard configuration.isPermissionCallback(pendingState.callbackURL) else {
            throw AuthError.invalidCallbackURL
        }

        guard let currentSession = try await storage.getGatewaySession(for: expectedDID), !currentSession.isEmpty else {
            throw AuthError.invalidCredentials
        }

        if let candidateSession = pendingState.candidateSession,
           currentSession == candidateSession
        {
            try await storage.deletePendingGatewayUpgradeData(for: expectedDID)
            return Set(pendingState.candidateGrantedScopes ?? [])
        }

        // If current is any third session, fail before network
        guard currentSession == pendingState.oldSession else {
            throw GatewayError.invalidSession
        }

        // If candidate already persisted, skip callback/code parsing and commit/promote directly
        if let candidateSession = pendingState.candidateSession,
           let candidateGrants = pendingState.candidateGrantedScopes
        {
            return try await commitAndPromoteCandidate(
                pendingState: pendingState,
                candidateSession: candidateSession,
                candidateGrants: candidateGrants,
                for: expectedDID
            )
        }

        // Validate callback base URL
        guard configuration.isPermissionCallback(callbackURL) else {
            throw AuthError.invalidCallbackURL
        }

        // Parse query items
        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw AuthError.invalidCallbackURL
        }

        let queryItems = components.queryItems ?? []
        if queryItems.isEmpty {
            throw AuthError.invalidCallbackURL
        }

        if queryItems.contains(where: { $0.name == "error" }) {
            guard queryItems.allSatisfy({ $0.name == "error" || $0.name == "error_description" }) else {
                logger.debug("ConfidentialGatewayStrategy: Received invalid query parameters on scope upgrade error callback; ignoring.")
                throw AuthError.invalidCallbackURL
            }
            if !pendingState.hasCandidate {
                try await storage.deletePendingGatewayUpgradeData(for: expectedDID)
            }
            throw AuthError.cancelled
        }

        let codeItems = queryItems.filter { $0.name == "code" }
        // /auth/upgrade/exchange retries require the gateway to return a short-lived,
        // idempotent receipt keyed by old bearer + code + nonce. This is a deployment
        // prerequisite; there is no client-side fallback.
        guard codeItems.count == 1,
              let code = codeItems.first?.value,
              !code.isEmpty,
              code.count <= 512,
              queryItems.count == 1
        else {
            throw AuthError.invalidCallbackURL
        }

        let requiredScopes = configuration.requiredScopes(prior: pendingState.priorScopes, requested: pendingState.requestedScopes, for: expectedDID)

        // Exchange for candidate
        var exchangeReq = URLRequest(url: gatewayURL.appendingPathComponent("auth/upgrade/exchange"))
        exchangeReq.httpMethod = "POST"
        exchangeReq.setValue("Bearer \(pendingState.oldSession)", forHTTPHeaderField: "Authorization")
        exchangeReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        exchangeReq.setValue("application/json", forHTTPHeaderField: "Accept")
        exchangeReq.setValue(configuration.permissionCallbackOrigin, forHTTPHeaderField: "Origin")

        let exchangeBody = UpgradeExchangeRequest(code: code, browser_nonce: pendingState.browserNonce)
        exchangeReq.httpBody = try JSONCoders.encode(exchangeBody)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await executeGatewayRequest(exchangeReq)
        } catch {
            throw GatewayError.networkError(error)
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw GatewayError.invalidSession
        }
        guard httpResponse.statusCode == 200 else {
            if httpResponse.statusCode == 401 {
                throw GatewayError.sessionExpired
            }
            if httpResponse.statusCode == 429 || (500 ... 599).contains(httpResponse.statusCode) {
                throw GatewayError.upgradeTemporarilyUnavailable
            }
            let serverMessage: String? = {
                if let errorPayload = try? JSONCoders.decode(GatewayErrorResponse.self, from: data) {
                    if let message = errorPayload.message, !message.isEmpty {
                        return message
                    }
                    if let error = errorPayload.error, !error.isEmpty {
                        return error
                    }
                }
                if let stringBody = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !stringBody.isEmpty, !stringBody.hasPrefix("<")
                {
                    return stringBody
                }
                return nil
            }()
            if let serverMessage {
                throw GatewayError.upgradeFailed(serverMessage)
            }
            if (400 ... 499).contains(httpResponse.statusCode) {
                throw GatewayError.upgradeFailed("Upgrade exchange failed (HTTP \(httpResponse.statusCode)).")
            }
            throw GatewayError.invalidSession
        }
        let exchangeResp = try JSONCoders.decode(UpgradeExchangeResponse.self, from: data)

        // Validate candidate
        guard exchangeResp.did == expectedDID,
              !exchangeResp.candidate_session_id.isEmpty,
              exchangeResp.candidate_session_id != pendingState.oldSession
        else {
            throw GatewayError.invalidSession
        }

        let grantSet = Set(exchangeResp.granted_scopes)
        guard grantSet.contains("atproto"),
              GatewayScopeGrantMatching.grants(grantSet, coverAll: requiredScopes, accountDID: expectedDID)
        else {
            throw GatewayError.invalidSession
        }

        let candidateSession = exchangeResp.candidate_session_id
        let candidateGrants = exchangeResp.granted_scopes

        // Durably store candidate BEFORE commit
        pendingState.candidateSession = candidateSession
        pendingState.candidateGrantedScopes = candidateGrants
        let updatedData = try JSONCoders.encode(pendingState)
        try await storage.savePendingGatewayUpgradeData(updatedData, for: expectedDID)

        return try await commitAndPromoteCandidate(
            pendingState: pendingState,
            candidateSession: candidateSession,
            candidateGrants: candidateGrants,
            for: expectedDID
        )
    }

    func fetchGrantedScopes(for did: String?) async throws -> Set<String> {
        try await coordinator.runExclusive { [self] in
            try await self.fetchGrantedScopesLocked(for: did)
        }
    }

    private func fetchGrantedScopesLocked(for did: String?) async throws -> Set<String> {
        let targetDID: String
        if let did, !did.isEmpty {
            targetDID = did
        } else if let currentAccount = await accountManager.getCurrentAccount() {
            targetDID = currentAccount.did
        } else {
            throw AuthError.noActiveAccount
        }

        // If recoverable candidate exists, mandatory recovery before reading session or querying gateway
        if let recovery = try await recoverablePendingCandidate(for: targetDID, bypassCache: true) {
            try await attemptRecoveryFromServerFailuresLocked(for: targetDID)
            guard try await sessionAfterCandidateRecovery(
                for: targetDID,
                oldSession: recovery.0.oldSession,
                candidateSession: recovery.1
            ) != nil else {
                throw GatewayError.invalidSession
            }
        }
        // A browser flow in progress still permits a read of the active session.
        // An absent session invalidates cached grants. Storage errors remain retryable.

        guard let session = try await storage.getGatewaySession(for: targetDID), !session.isEmpty else {
            throw GatewayError.invalidSession
        }
        let sessionInfo = try await fetchSessionFromGateway(sessionId: session)

        guard sessionInfo.did == targetDID, sessionInfo.active != false, let grantedScopes = sessionInfo.granted_scopes, !grantedScopes.isEmpty else {
            throw GatewayError.invalidSession
        }
        let scopeSet = Set(grantedScopes)
        guard scopeSet.contains("atproto") else {
            throw GatewayError.invalidSession
        }

        return scopeSet
    }

    // MARK: - AuthenticationProvider

    func currentAuthenticatedAccountDID() async -> String? {
        await accountManager.getCurrentAccount()?.did
    }

    /// Prepares an authenticated request using the gateway session.
    /// Note: NetworkService protected paths use `prepareAuthenticatedRequestWithContext` to hold the authentication
    /// lifecycle lease through network request launch. Plain `prepareAuthenticatedRequest` executes under the lifecycle
    /// gate without returning a lease handle.
    func prepareAuthenticatedRequest(_ request: URLRequest) async throws -> URLRequest {
        let sharedResult: URLRequest? = try await coordinator.runShared { [self] in
            guard let identity = try await self.tryGatewaySessionShared() else {
                return nil
            }
            var authed = request
            LogManager.logDebug(
                "ConfidentialGatewayStrategy - Adding Bearer token to request: \(authed.url?.absoluteString ?? "unknown")"
            )
            authed.setValue("Bearer \(identity.session)", forHTTPHeaderField: "Authorization")
            return authed
        }
        if let sharedResult {
            return sharedResult
        }
        return try await coordinator.runExclusive { [self] in
            try await self.prepareAuthenticatedRequestLocked(request)
        }
    }

    func prepareAuthenticatedRequestWithContext(_ request: URLRequest) async throws -> (
        URLRequest, AuthContext
    ) {
        try await prepareAuthenticatedRequestWithContext(request, skipTokenRefresh: true)
    }

    func prepareAuthenticatedRequestWithContext(
        _ request: URLRequest,
        skipTokenRefresh: Bool
    ) async throws -> (URLRequest, AuthContext) {
        let sharedLease = try await coordinator.acquireSharedLease()
        let sharedIdentity: (did: String, session: String)?
        do {
            // Capture identity and bearer from one selection, before any suspension
            // can make a later getCurrentAccount refer to another account.
            sharedIdentity = try await tryGatewaySessionShared(allowRetryablePendingError: !skipTokenRefresh)
        } catch {
            sharedLease.release()
            throw error
        }

        if let identity = sharedIdentity {
            var authed = request
            authed.setValue("Bearer \(identity.session)", forHTTPHeaderField: "Authorization")
            return (authed, AuthContext(did: identity.did, jkt: nil, lease: sharedLease))
        }

        // Escalate safely: release the shared lease before acquiring an exclusive lease,
        // then re-check storage and finish pending-candidate recovery under exclusivity.
        sharedLease.release()

        let exclusiveLease = try await coordinator.acquireExclusiveLease()
        do {
            let identity = try await gatewaySessionLocked(enforceSettledRecovery: !skipTokenRefresh)
            var authed = request
            authed.setValue("Bearer \(identity.session)", forHTTPHeaderField: "Authorization")
            return (authed, AuthContext(did: identity.did, jkt: nil, lease: exclusiveLease))
        } catch {
            exclusiveLease.release()
            throw error
        }
    }

    private func prepareAuthenticatedRequestLocked(_ request: URLRequest) async throws -> URLRequest {
        var request = request
        let session = try await gatewaySessionLocked()
        LogManager.logDebug(
            "ConfidentialGatewayStrategy - Adding Bearer token to request: \(request.url?.absoluteString ?? "unknown")"
        )
        request.setValue("Bearer \(session.session)", forHTTPHeaderField: "Authorization")
        return request
    }

    func refreshTokenIfNeeded() async throws -> TokenRefreshResult {
        let sharedResult: TokenRefreshResult? = try await coordinator.runShared { [self] in
            try await self.tryRefreshTokenIfNeededShared()
        }
        if let sharedResult {
            return sharedResult
        }
        return try await coordinator.runExclusive { [self] in
            try await self.refreshTokenIfNeededLocked()
        }
    }

    private func tryRefreshTokenIfNeededShared() async throws -> TokenRefreshResult? {
        guard let currentAccount = await accountManager.getCurrentAccount() else {
            logger.warning("refreshTokenIfNeeded: No current account set")
            throw GatewayError.missingSession
        }

        do {
            if try (await recoverablePendingCandidate(for: currentAccount.did)) != nil {
                return nil
            }
        } catch {
            if isRetryableCandidateRecoveryError(error) {
                logger.warning("refreshTokenIfNeeded: candidate recovery encountered retryable error, preserving session continuity: \(error.localizedDescription)")
                return .stillValid
            } else {
                logger.warning("refreshTokenIfNeeded: candidate recovery encountered terminal error: \(error.localizedDescription)")
                throw error
            }
        }

        guard let session = try await storage.getGatewaySession(for: currentAccount.did),
              !session.isEmpty
        else {
            logger.warning(
                "refreshTokenIfNeeded: No gateway session found for DID: \(currentAccount.did.prefix(20))..."
            )
            throw GatewayError.missingSession
        }
        return .stillValid
    }

    private func refreshTokenIfNeededLocked() async throws -> TokenRefreshResult {
        // Gateway manages token refresh automatically - client session is long-lived
        guard let currentAccount = await accountManager.getCurrentAccount() else {
            logger.warning("refreshTokenIfNeeded: No current account set")
            throw GatewayError.missingSession
        }

        do {
            if let recovery = try await recoverablePendingCandidate(for: currentAccount.did, bypassCache: true) {
                try await attemptRecoveryFromServerFailuresLocked(for: currentAccount.did)
                guard try await sessionAfterCandidateRecovery(
                    for: currentAccount.did,
                    oldSession: recovery.0.oldSession,
                    candidateSession: recovery.1
                ) != nil else {
                    logger.warning("refreshTokenIfNeeded: candidate recovery did not settle the upgrade, marking session invalid")
                    throw GatewayError.invalidSession
                }
                return .stillValid
            }
        } catch {
            if isRetryableCandidateRecoveryError(error) {
                logger.warning("refreshTokenIfNeeded: candidate recovery encountered retryable error, preserving session continuity: \(error.localizedDescription)")
                return .stillValid
            } else {
                logger.warning("refreshTokenIfNeeded: candidate recovery encountered terminal error: \(error.localizedDescription)")
                throw error
            }
        }

        guard let session = try await storage.getGatewaySession(for: currentAccount.did),
              !session.isEmpty
        else {
            logger.warning(
                "refreshTokenIfNeeded: No gateway session found for DID: \(currentAccount.did.prefix(20))..."
            )
            throw GatewayError.missingSession
        }
        return .stillValid
    }

    private func isRetryableCandidateRecoveryError(_ error: Error) -> Bool {
        switch error {
        case GatewayError.networkError,
             GatewayError.upgradeTemporarilyUnavailable,
             GatewayError.temporarilyUnavailable:
            return true
        case let keychainError as KeychainError:
            switch keychainError {
            case .itemStoreError, .deletionError:
                // .itemStoreError: failure-atomic replacement preserves old state.
                // .deletionError: cleanup failure after session state preserved.
                return true
            case .dataFormatError, .unableToCreateKey, .storageUnavailable, .itemRetrievalError, .expiredState:
                // Corrupted storage, uninitialized backend, or retrieval failures are terminal.
                return false
            }
        case is URLError,
             is POSIXError:
            return true
        case let nsError as NSError where nsError.domain == NSURLErrorDomain || nsError.domain == NSPOSIXErrorDomain:
            return true
        default:
            return false
        }
    }

    func handleUnauthorizedResponse(
        _ response: HTTPURLResponse, data: Data, for request: URLRequest
    ) async throws -> (Data, HTTPURLResponse) {
        try await coordinator.runExclusive { [self] in
            try await self.handleUnauthorizedResponseLocked(response, data: data, for: request)
        }
    }

    func handleUnauthorizedResponse(
        _ response: HTTPURLResponse, data: Data, for request: URLRequest, context: AuthContext?
    ) async throws -> (Data, HTTPURLResponse) {
        // Network responses without a principal cannot authorize account mutation.
        guard let did = context?.did, !did.isEmpty else { throw GatewayError.authenticationRequired }
        return try await coordinator.runExclusive { [self] in
            try await self.handleUnauthorizedResponseLocked(
                response,
                data: data,
                for: request,
                requestDID: did,
                scopedFailure: true
            )
        }
    }

    private func handleUnauthorizedResponseLocked(
        _ response: HTTPURLResponse, data: Data, for request: URLRequest,
        requestDID: String? = nil, scopedFailure: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        // Only clear session if the 401 came from our gateway
        // 401s from other services (MLS, Bluesky API) shouldn't invalidate gateway session
        if isRequestToGatewayOrigin(request, gatewayURL: gatewayURL) {
            switch classifyUnauthorizedGatewayResponse(data) {
            case let .terminal(reason):
                guard let selectedAccount = await accountManager.getCurrentAccount(),
                      requestDID == nil || requestDID == selectedAccount.did,
                      let presentedToken = extractPresentedBearerToken(from: request)
                else {
                    throw GatewayError.authenticationRequired
                }
                guard try await storage.recordGatewaySessionFailure(
                    ifMatches: presentedToken, for: selectedAccount.did, deleteMatchingSession: false
                ) != nil else {
                    // The authoritative comparison can observe an external rotation
                    // while this storage actor still has the rejected bearer cached.
                    // Evict only the captured account's cache; never its stored value.
                    await storage.dropCachedGatewaySession(for: requestDID ?? selectedAccount.did)
                    throw GatewayError.authenticationRequired
                }
                let account = selectedAccount
                if let recovery = try await recoverablePendingCandidate(for: account.did, bypassCache: true) {
                    // A recoverable candidate owns the old anchor until CAS succeeds.
                    do {
                        try await attemptRecoveryFromServerFailuresLocked(for: account.did)
                        guard try await sessionAfterCandidateRecovery(
                            for: account.did,
                            oldSession: recovery.0.oldSession,
                            candidateSession: recovery.1
                        ) != nil else {
                            throw GatewayError.invalidSession
                        }
                        throw GatewayError.authenticationRequired
                    } catch {
                        if isRetryableCandidateRecoveryError(error) {
                            logger.warning(
                                "Gateway terminal 401: candidate recovery encountered retryable error, preserving old+pending state: \(error.localizedDescription)"
                            )
                            throw GatewayError.upgradeTemporarilyUnavailable
                        } else {
                            logger.warning(
                                "Gateway terminal 401: candidate recovery encountered terminal error: \(error.localizedDescription)"
                            )
                            if scopedFailure,
                               case GatewayError.sessionExpired = error,
                               let proof = try await storage.recordGatewaySessionFailure(
                                   ifMatches: presentedToken, for: selectedAccount.did,
                                   deleteMatchingSession: false
                               )
                            {
                                throw ScopedGatewaySessionRejection(context: proof, reason: reason)
                            }
                            throw error
                        }
                    }
                }
                guard let currentAccount = await accountManager.getCurrentAccount(),
                      currentAccount.did == selectedAccount.did
                else {
                    logger.warning(
                        "Gateway returned terminal auth error (reason: \(reason)) with no active account - preserving state"
                    )
                    throw GatewayError.authenticationRequired
                }

                let proof = try await storage.recordGatewaySessionFailure(
                    ifMatches: presentedToken, for: currentAccount.did, deleteMatchingSession: true
                )
                if let proof {
                    logger.warning(
                        "Gateway returned terminal auth error (reason: \(reason)) for matching presented session - clearing local session"
                    )
                    if scopedFailure {
                        throw ScopedGatewaySessionRejection(context: proof, reason: reason)
                    }
                    throw GatewayError.sessionExpired
                } else {
                    // The presented token is not the stored one, so this process
                    // is holding a session another process already rotated. Drop
                    // the in-memory copy so the next request re-reads storage,
                    // otherwise the stale token is retried until app restart.
                    await storage.dropCachedGatewaySession(for: currentAccount.did)
                    logger.warning(
                        "Gateway returned terminal auth error (reason: \(reason)) for stale presented session - preserving stored session and dropping cached copy"
                    )
                    throw GatewayError.authenticationRequired
                }
            case let .transient(reason):
                let bodyPreview = String((String(data: data, encoding: .utf8) ?? "").prefix(200))

                // A 401 on a proxied request was produced by the upstream service the
                // gateway forwarded to, not by the gateway session — which this branch
                // has just established is still valid. Collapsing it into
                // `authenticationRequired` discards the response body, so the caller is
                // told "log in again" instead of seeing its own protocol error. That
                // breaks the MLS device lifecycle outright: `DeviceNotRegistered` is
                // defined to start automatic enrollment, and logging in again never
                // enrolls a device, so the account cannot recover. Hand the response
                // back and let the caller decode it.
                //
                // This is the case the non-gateway branch below intends to cover; it is
                // unreachable for proxied traffic, which shares the gateway's origin.
                if request.value(forHTTPHeaderField: "atproto-proxy") != nil {
                    logger.warning(
                        "Upstream 401 on proxied request (reason: \(reason)) - returning body to caller. Body: \(bodyPreview)"
                    )
                    return (data, response)
                }

                logger.warning(
                    "Gateway returned transient 401 (reason: \(reason)) - preserving session. Body: \(bodyPreview)"
                )
                throw GatewayError.authenticationRequired
            }
        }

        // For non-gateway 401s, do NOT treat this as gateway session expiration.
        // Upstream services (e.g. MLS, bsky.chat) can return 401 for reasons unrelated
        // to the gateway session.
        logger.info(
            "Received 401 from non-gateway service: \(request.url?.absoluteString ?? "unknown")"
        )
        throw GatewayError.authenticationRequired
    }

    func updateDPoPNonce(for url: URL, from headers: [String: String], did: String?, jkt: String?)
        async
    {
        // Gateway handles DPoP nonces - client doesn't need to track them
    }

    // MARK: - Private Helpers

    private func extractPresentedBearerToken(from request: URLRequest) -> String? {
        guard let authHeader = request.value(forHTTPHeaderField: "Authorization") else {
            return nil
        }
        let components = authHeader.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        guard components.count == 2,
              components[0].caseInsensitiveCompare("Bearer") == .orderedSame
        else {
            return nil
        }
        let token = components[1]
        return token.isEmpty ? nil : token
    }

    /// Read-only fast path for steady-state request preparation under a shared lease.
    /// Returns nil when a recoverable pending candidate is present and callers must
    /// release the shared lease and escalate to an exclusive coordinator run.
    private func tryGatewaySessionShared(allowRetryablePendingError: Bool = false) async throws -> (did: String, session: String)? {
        guard let currentAccount = await accountManager.getCurrentAccount() else {
            LogManager.logError("ConfidentialGatewayStrategy - No current account set!")
            throw GatewayError.missingSession
        }
        do {
            if try (await recoverablePendingCandidate(for: currentAccount.did)) != nil {
                return nil
            }
        } catch {
            if allowRetryablePendingError, isRetryableCandidateRecoveryError(error) {
                logger.warning("prepareAuthenticatedRequestWithContext: candidate recovery encountered retryable error, preserving session continuity: \(error.localizedDescription)")
            } else {
                throw error
            }
        }
        guard let session = try await storage.getGatewaySession(for: currentAccount.did),
              !session.isEmpty
        else {
            LogManager.logError(
                "ConfidentialGatewayStrategy - No gateway session found for DID: \(currentAccount.did.prefix(20))..."
            )
            throw GatewayError.missingSession
        }
        LogManager.logDebug(
            "ConfidentialGatewayStrategy - Found gateway session for \(currentAccount.did.prefix(20))..."
        )
        return (currentAccount.did, session)
    }

    /// Gets the gateway session for the current account under an exclusive coordinator lease.
    private func gatewaySessionLocked(enforceSettledRecovery: Bool = false) async throws -> (did: String, session: String) {
        // Get the current account's DID
        guard let currentAccount = await accountManager.getCurrentAccount() else {
            LogManager.logError("ConfidentialGatewayStrategy - No current account set!")
            throw GatewayError.missingSession
        }
        if enforceSettledRecovery {
            if let settledSession = try await recoverSettledGatewaySessionLocked(for: currentAccount.did) {
                return (currentAccount.did, settledSession)
            }
        } else if try (await recoverablePendingCandidate(for: currentAccount.did, bypassCache: true)) != nil {
            try await attemptRecoveryFromServerFailuresLocked(for: currentAccount.did)
        }
        guard let session = try await storage.getGatewaySession(for: currentAccount.did),
              !session.isEmpty
        else {
            LogManager.logError(
                "ConfidentialGatewayStrategy - No gateway session found for DID: \(currentAccount.did.prefix(20))..."
            )
            throw GatewayError.missingSession
        }
        LogManager.logDebug(
            "ConfidentialGatewayStrategy - Found gateway session for \(currentAccount.did.prefix(20))..."
        )
        return (currentAccount.did, session)
    }

    private func recoverSettledGatewaySessionLocked(for did: String) async throws -> String? {
        do {
            guard let recovery = try await recoverablePendingCandidate(for: did, bypassCache: true) else {
                return nil
            }
            try await attemptRecoveryFromServerFailuresLocked(for: did)
            guard let settledSession = try await sessionAfterCandidateRecovery(
                for: did,
                oldSession: recovery.0.oldSession,
                candidateSession: recovery.1
            ) else {
                logger.warning("prepareAuthenticatedRequestWithContext: candidate recovery did not settle the upgrade, marking session invalid")
                throw GatewayError.invalidSession
            }
            return settledSession
        } catch {
            if isRetryableCandidateRecoveryError(error) {
                logger.warning("prepareAuthenticatedRequestWithContext: candidate recovery encountered retryable error, preserving session continuity: \(error.localizedDescription)")
                return nil
            }
            logger.warning("prepareAuthenticatedRequestWithContext: candidate recovery encountered terminal error: \(error.localizedDescription)")
            throw error
        }
    }

    private func saveGatewaySession(_ session: String, for did: String) async throws {
        try await storage.saveGatewaySession(session, for: did)
    }

    /// All accounts share this URL. Check the current grant even just after a switch.
    private func fetchSessionFromGateway(sessionId: String) async throws -> GatewaySessionInfo {
        var request = URLRequest(url: gatewayURL.appendingPathComponent("auth/session"), cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("Bearer \(sessionId)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await executeGatewayRequest(request)
        } catch {
            throw GatewayError.networkError(error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw GatewayError.invalidSession
        }

        switch httpResponse.statusCode {
        case 200:
            do {
                return try JSONCoders.decode(GatewaySessionInfo.self, from: data)
            } catch {
                throw GatewayError.invalidSession
            }
        case 401:
            throw GatewayError.sessionExpired
        case 429, 500 ... 599:
            // Rate limited or a gateway fault: the session is not known to be bad.
            throw GatewayError.temporarilyUnavailable(statusCode: httpResponse.statusCode)
        default:
            throw GatewayError.invalidSession
        }
    }
}
