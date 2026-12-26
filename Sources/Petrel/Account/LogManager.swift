//
//  LogManager.swift
//  Petrel
//
//  Created by Josh LaCalamito on 4/21/24.
//

import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Logging
import Synchronization

public struct PetrelLogEvent: Sendable {
    public enum Level: Sendable { case debug, info, warning, error }
    public let level: Level
    public let category: LogCategory
    public let message: String
}

/// Internal logger that also broadcasts events to optional observers.
public class LogManager {
    /// Petrel's loggers. A library must not call `LoggingSystem.bootstrap`: it can run only
    /// once per process, so doing it here would take that choice from the app (and trap if the
    /// app bootstraps too). On Apple platforms Petrel's own loggers write to the unified log
    /// through ``OSLogHandler``; elsewhere they use whatever handler the app bootstrapped
    /// (swift-log's default, standard error, if none).
    private static func makeLogger(_ label: String) -> Logger {
        #if canImport(os)
            Logger(label: label, factory: { OSLogHandler(label: $0) })
        #else
            Logger(label: label)
        #endif
    }

    private static let networkLogger = makeLogger("com.joshlacalamito.Petrel.Network")
    private static let authLogger = makeLogger("com.joshlacalamito.Petrel.Authentication")
    private static let generalLogger = makeLogger("com.joshlacalamito.Petrel.General")

    private static let sensitiveHeaders = [
        "authorization", "dpop", "x-dpop", "dpop-nonce", "cookie", "set-cookie",
        "x-api-key", "x-auth-token", "bearer",
    ]

    static let tokenEndpointPaths = [
        "/xrpc/com.atproto.server.createSession",
        "/xrpc/com.atproto.server.refreshSession",
        "/xrpc/com.atproto.server.getServiceAuth",
        "/xrpc/com.atproto.space.getDelegationToken",
        "/oauth/token", "/token",
        "/auth/exchange", "/auth/session",
        "/auth/upgrade/exchange", "/auth/upgrade/commit",
    ]

    static func isTokenEndpoint(_ url: URL) -> Bool {
        var normalizedPath = url.path.lowercased()
        while normalizedPath.count > 1, normalizedPath.hasSuffix("/") {
            normalizedPath.removeLast()
        }
        return tokenEndpointPaths.contains { endpoint in
            let normalizedEndpoint = endpoint.lowercased()
            return normalizedPath == normalizedEndpoint || normalizedPath.hasSuffix(normalizedEndpoint)
        }
    }

    // MARK: - Observer support (Swift Concurrency safe)

    // DEPRECATED: Use PetrelAuthEvents for authentication event observation instead

    private actor ObserverStore {
        private var observers: [@Sendable (PetrelLogEvent) -> Void] = []
        private(set) var hasObservers = false

        func add(_ observer: @escaping @Sendable (PetrelLogEvent) -> Void) {
            observers.append(observer)
            hasObservers = true
        }

        func snapshot() -> [@Sendable (PetrelLogEvent) -> Void] {
            observers
        }
    }

    private static let observerStore = ObserverStore()

    /// Cache for observer existence check (set once, read many times).
    private static let cachedHasObservers = Mutex(false)

    /// Register a callback to receive Petrel log events.
    /// - Warning: DEPRECATED - Use `PetrelAuthEvents.addObserver()` for authentication events.
    /// This method is maintained for backwards compatibility but should not be used for new code.
    @available(*, deprecated, message: "Use PetrelAuthEvents.addObserver() for authentication events instead")
    static func addObserver(_ observer: @escaping @Sendable (PetrelLogEvent) -> Void) {
        Task {
            await observerStore.add(observer)
            cachedHasObservers.withLock { hasObservers in
                hasObservers = true
            }
        }
    }

    private static func notifyObservers(_ event: PetrelLogEvent) {
        // Fast path: check cached flag first to avoid Task creation when no observers
        let hasObservers = cachedHasObservers.withLock { cachedValue in
            cachedValue
        }
        guard hasObservers else { return }

        // Only notify for auth-related warnings/errors to preserve backwards compatibility
        // Regular logging (debug/info/network) no longer triggers observers
        guard event.category == .authentication else { return }
        guard event.level == .warning || event.level == .error else { return }

        Task(priority: .background) {
            let current = await observerStore.snapshot()
            current.forEach { $0(event) }
        }
    }

    public static func logInfo(_ message: @autoclosure () -> String, category: LogCategory = .general) {
        let msg = message()
        getLogger(for: category).info("\(msg)")
        notifyObservers(.init(level: .info, category: category, message: msg))
    }

    public static func logDebug(_ message: @autoclosure () -> String, category: LogCategory = .general) {
        #if DEBUG
            let msg = message()
            getLogger(for: category).debug("\(msg)")
            // In Release builds, skip observer notification for debug entirely
            notifyObservers(.init(level: .debug, category: category, message: msg))
        #endif
    }

    /// Warning-level logging for noteworthy but non-fatal issues
    public static func logWarning(_ message: @autoclosure () -> String, category: LogCategory = .general) {
        let msg = message()
        getLogger(for: category).warning("\(msg)")
        notifyObservers(.init(level: .warning, category: category, message: msg))
    }

    public static func logError(_ message: @autoclosure () -> String, category: LogCategory = .general) {
        let msg = message()
        getLogger(for: category).error("\(msg)")
        notifyObservers(.init(level: .error, category: category, message: msg))
    }

    /// Logs a sensitive value with only the first few characters visible
    public static func logSensitiveValue(_ value: String?, label: String, category: LogCategory = .authentication) {
        #if DEBUG
            if let value = value, !value.isEmpty {
                logDebug("\(label): \(value.prefix(4))…(\(value.count) chars)", category: category)
            } else {
                logDebug("\(label): nil", category: category)
            }
        #endif
    }

    /// Returns a DID for logging (DIDs are public identifiers, not sensitive)
    public static func logDID(_ did: String?) -> String {
        return did ?? "nil"
    }

    public static func logRequest(_ request: URLRequest) {
        #if DEBUG
            let url = request.url.map { sanitizeURLForLogging($0) } ?? "N/A"
            var debugMessage = "Request URL: \(url)\n"
            debugMessage += "Method: \(request.httpMethod ?? "N/A")\n"
            // Filter sensitive headers
            var filteredHeaders: [String: String] = [:]
            request.allHTTPHeaderFields?.forEach { key, value in
                filteredHeaders[key] = sensitiveHeaders.contains(key.lowercased()) ? "[REDACTED]" : value
            }
            debugMessage += "Headers: \(filteredHeaders)"

            // Don't log body for token endpoints or if it contains sensitive data
            if let url = request.url {
                let isTokenEndpoint = isTokenEndpoint(url)
                if !isTokenEndpoint,
                   let bodyData = request.httpBody,
                   let bodyString = String(data: bodyData, encoding: .utf8)
                {
                    // Check if body might contain sensitive data
                    let lowerBody = bodyString.lowercased()
                    if lowerBody.contains("password") || lowerBody.contains("token") ||
                        lowerBody.contains("client_secret") || lowerBody.contains("code") ||
                        lowerBody.contains("session_id")
                    {
                        debugMessage += "\nBody: [CONTAINS_SENSITIVE_DATA]"
                    } else {
                        let maxLen = 1000
                        let truncatedBody = bodyString.count > maxLen ? String(bodyString.prefix(maxLen)) + "… [truncated]" : bodyString
                        debugMessage += "\nBody: \(truncatedBody)"
                    }
                }
            }
            logDebug(debugMessage, category: .network)
        #endif
    }

    public static func logResponse(_ response: HTTPURLResponse, data: Data) {
        #if DEBUG
            let url = response.url.map { sanitizeURLForLogging($0) } ?? "N/A"
            var debugMessage = "Response URL: \(url)\n"
            debugMessage += "Status Code: \(response.statusCode)\n"
            // Filter sensitive headers
            var filteredHeaders: [String: Any] = [:]
            for (key, value) in response.allHeaderFields {
                if let keyString = key as? String,
                   sensitiveHeaders.contains(keyString.lowercased())
                {
                    filteredHeaders[keyString] = "[REDACTED]"
                } else {
                    filteredHeaders["\(key)"] = value
                }
            }
            debugMessage += "Headers: \(filteredHeaders)"

            // Don't log response body for token endpoints
            if let url = response.url {
                let isTokenEndpoint = isTokenEndpoint(url)
                if !isTokenEndpoint {
                    if let responseString = String(data: data, encoding: .utf8) {
                        let maxLen = 1000
                        let truncated = responseString.count > maxLen ? String(responseString.prefix(maxLen)) + "… [truncated]" : responseString
                        debugMessage += "\nBody: \(truncated)"
                    }
                } else {
                    debugMessage += "\nBody: [TOKEN_ENDPOINT_RESPONSE]"
                }
            }
            logDebug(debugMessage, category: .network)
        #endif
    }

    // MARK: - Structured Request/Response Logging for BFF Debugging

    /// Extracts JSON shape information: top-level keys and array lengths (no values)
    static func jsonShape(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return describeJSONShape(json)
    }

    private static func describeJSONShape(_ value: Any, depth: Int = 0) -> String {
        guard depth < 3 else { return "..." } // Limit recursion depth
        if let dict = value as? [String: Any] {
            let keys = dict.keys.sorted().map { key -> String in
                let childShape = describeJSONShape(dict[key]!, depth: depth + 1)
                return "\(key):\(childShape)"
            }
            return "{\(keys.joined(separator: ","))}"
        } else if let arr = value as? [Any] {
            if arr.isEmpty { return "[]" }
            let first = describeJSONShape(arr[0], depth: depth + 1)
            return "[\(arr.count)x\(first)]"
        } else if value is String {
            return "str"
        } else if value is NSNumber {
            return "num"
        } else if value is NSNull {
            return "null"
        } else {
            return "?"
        }
    }

    public static let allowedQueryParamNames: Set<String> = [
        "cursor", "limit", "resolve", "purpose", "type", "scope", "format", "version",
        "response_type", "client_id", "redirect_uri", "grant_type"
    ]

    /// Allowlist of safe parameter names where parameter values are safe to log, or query parameter keys.
    /// Emits normalized path plus allowlisted parameter names only.
    /// All values are stripped from query parameters to prevent leaks of codes, email, state, tokens, handles, IDs.
    /// Userinfo, host, password, fragments, and non-allowlisted query parameters are completely omitted.
    public static func sanitizeURLForLogging(_ url: URL) -> String {
        let path = url.path.isEmpty ? "/" : url.path
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return path
        }
        if let queryItems = components.queryItems, !queryItems.isEmpty {
            // Keep only allowlisted parameter names; do NOT emit query values
            let filtered = queryItems.compactMap { item -> String? in
                let lower = item.name.lowercased()
                if allowedQueryParamNames.contains(lower) {
                    return item.name
                }
                return nil
            }
            if !filtered.isEmpty {
                return "\(path)?\(filtered.joined(separator: "&"))"
            }
        }
        return path
    }

    /// Logs a structured request with shape information for BFF debugging
    /// - Parameters:
    ///   - requestId: UUID for correlating with BFF logs
    ///   - method: HTTP method
    ///   - url: Request URL (will be sanitized)
    ///   - bodySize: Size of request body in bytes
    ///   - bodyShape: JSON shape of request body (keys + array lengths)
    ///   - gatewayMode: Whether request is going through gateway
    static func logStructuredRequest(
        requestId: String,
        method: String,
        url: URL,
        bodySize: Int,
        bodyShape: String?,
        gatewayMode: Bool
    ) {
        #if DEBUG
            let path = sanitizeURLForLogging(url)
            let mode = gatewayMode ? "gateway" : "direct"
            let shape = bodyShape ?? "nil"

            logInfo(
                "[XRPC-REQ] id=\(requestId) mode=\(mode) method=\(method) url=\(path) bodyBytes=\(bodySize) shape=\(shape)",
                category: .network
            )
        #endif
    }
    /// Logs a structured response with shape information for BFF debugging
    /// - Parameters:
    ///   - requestId: UUID for correlating with request
    ///   - status: HTTP status code
    ///   - elapsedMs: Request duration in milliseconds
    ///   - bodySize: Size of response body in bytes
    ///   - bodyShape: JSON shape of response body (keys + array lengths)
    static func logStructuredResponse(
        requestId: String,
        status: Int,
        elapsedMs: Int,
        bodySize: Int,
        bodyShape: String?
    ) {
        #if DEBUG
            let shape = bodyShape ?? "nil"

            logInfo(
                "[XRPC-RES] id=\(requestId) status=\(status) elapsed=\(elapsedMs)ms bodyBytes=\(bodySize) shape=\(shape)",
                category: .network
            )
        #endif
    }

    public static func logError(_ error: Error, category: LogCategory = .general) {
        logError("Error: \(error.localizedDescription)", category: category)
    }

    /// Emits a structured authentication incident with rich context as a single-line JSON payload
    /// - Parameters:
    ///   - type: Incident type (e.g., "RefreshInvalidGrant", "AccountAutoSwitched", "LogoutNoAutoSwitch")
    ///   - details: Arbitrary key-value context (strings, numbers, bools)
    ///   - category: Log category (defaults to authentication)
    public static func logAuthIncident(_ type: String, details: [String: Any], category: LogCategory = .authentication) {
        var payload: [String: Any] = [
            "type": type,
            "ts": Int(Date().timeIntervalSince1970),
        ]
        // Merge details, do not overwrite core keys
        details.forEach { k, v in if payload[k] == nil { payload[k] = v } }

        let json: String
        if JSONSerialization.isValidJSONObject(payload),
           let data = try? JSONSerialization.data(withJSONObject: payload, options: [])
        {
            json = String(data: data, encoding: .utf8) ?? "{}"
        } else {
            // Best-effort fallback
            json = "{\"type\":\"\(type)\"}"
        }

        // Emit as a warning to stand out without being fatal
        let line = "AUTH_INCIDENT \(json)"
        logWarning(line, category: category)

        // Also broadcast via new dedicated auth event system
        broadcastAuthEvent(type: type, details: details)
    }

    /// Converts auth incident type and details into AuthEvent and broadcasts it
    private static func broadcastAuthEvent(type: String, details: [String: Any]) {
        guard let event = convertToAuthEvent(type: type, details: details) else {
            return
        }
        PetrelAuthEvents.broadcast(event)
    }

    /// Converts a representable incident and its required fields to a typed event.
    /// Incidents without a truthful `AuthEvent` representation remain structured logs only.
    static func convertToAuthEvent(type: String, details: [String: Any]) -> AuthEvent? {
        func requiredString(_ key: String) -> String? {
            guard let value = details[key] as? String, !value.isEmpty else {
                return nil
            }
            return value
        }

        func optionalString(_ key: String) -> String? {
            guard let value = details[key] as? String, !value.isEmpty else {
                return nil
            }
            return value
        }

        switch type {
        // Startup & Recovery Events
        case "StartupRecovery_InconsistentState":
            guard let did = requiredString("did"),
                  let hasAccount = details["hasAccount"] as? Bool,
                  let hasSession = details["hasSession"] as? Bool,
                  let hasDPoPKey = details["hasDPoPKey"] as? Bool
            else { return nil }
            return .startupInconsistentState(did: did, hasAccount: hasAccount, hasSession: hasSession, hasDPoPKey: hasDPoPKey)
        case "StartupRecovery_MissingSession":
            guard let did = requiredString("did"),
                  let hasDPoPKey = details["hasDPoPKey"] as? Bool
            else { return nil }
            return .startupMissingSession(did: did, hasDPoPKey: hasDPoPKey)
        case "StartupRecovery_MissingDPoPKey":
            guard let did = requiredString("did"),
                  let hasSession = details["hasSession"] as? Bool
            else { return nil }
            return .startupMissingDPoPKey(did: did, hasSession: hasSession)
        case "StartupRecovery_StateHealthy":
            guard let did = requiredString("did") else { return nil }
            return .startupStateHealthy(did: did)
        // Account Switching Events
        case "AccountAutoSwitchAfterRemoval":
            guard let previousDid = requiredString("previousDid"),
                  let newDid = requiredString("newDid"),
                  let reason = requiredString("reason")
            else { return nil }
            return .accountAutoSwitched(previousDid: previousDid, newDid: newDid, reason: reason)
        case "CurrentAccountChanged":
            guard let newDid = requiredString("newDid") else { return nil }
            return .currentAccountChanged(previousDid: optionalString("previousDid"), newDid: newDid)
        // Session & Token Events
        case "SessionMissingForAccount":
            guard let did = requiredString("did"),
                  let endpoint = requiredString("endpoint")
            else { return nil }
            return .sessionMissing(did: did, context: endpoint)
        case "RefreshInvalidGrant":
            guard let did = requiredString("did"),
                  let statusCode = details["status"] as? Int,
                  let error = requiredString("error")
            else { return nil }
            return .refreshTokenInvalid(did: did, statusCode: statusCode, error: error)
        case "InvalidClientMetadata":
            guard let did = requiredString("did"),
                  let statusCode = details["status"] as? Int,
                  let error = requiredString("error")
            else { return nil }
            return .invalidClientMetadata(did: did, statusCode: statusCode, error: error)
        case "InvalidClient":
            guard let did = requiredString("did"),
                  let statusCode = details["status"] as? Int,
                  let error = requiredString("error")
            else { return nil }
            return .invalidClient(did: did, statusCode: statusCode, error: error)
        case "DPoPNonceMismatchRefresh":
            guard let did = requiredString("did"),
                  let retryAttempt = details["retry"] as? Int
            else { return nil }
            return .dpopNonceMismatch(did: did, retryAttempt: retryAttempt)
        // Logout Events
        case "LogoutStart":
            guard let did = requiredString("did") else { return nil }
            return .logoutStarted(did: did, reason: optionalString("reason"))
        case "AccountAutoSwitchedAfterLogout":
            guard let previousDid = requiredString("previousDid"),
                  let newDid = requiredString("newDid")
            else { return nil }
            return .logoutAutoSwitched(previousDid: previousDid, newDid: newDid)
        case "LogoutNoAutoSwitch":
            guard let did = requiredString("did") else { return nil }
            return .logoutNoAutoSwitch(did: did)
        case "LogoutClearedCurrentAccount":
            guard let previousDid = requiredString("previousDid") else { return nil }
            return .logoutClearedCurrentAccount(previousDid: previousDid)
        case "AutoLogoutTriggered":
            guard let did = requiredString("did"),
                  let reason = requiredString("reason")
            else { return nil }
            return .autoLogoutTriggered(did: did, reason: reason)
        // Error Events
        case "SetCurrentAccount_AccountNotFound":
            guard let did = requiredString("did") else { return nil }
            return .accountNotFound(did: did)
        case "SetCurrentAccount_NoSession":
            guard let did = requiredString("did") else { return nil }
            return .setCurrentAccountNoSession(did: did)
        case "SetCurrentAccount_StorageFailed":
            guard let did = requiredString("did"),
                  let error = requiredString("error")
            else { return nil }
            return .storageFailure(did: did, error: error)
        case "InconsistentAuthState_MissingSession":
            guard let did = requiredString("did") else { return nil }
            return .inconsistentStateMissingSession(did: did)
        case "InconsistentAuthState_MissingAccount":
            guard let did = requiredString("did") else { return nil }
            return .inconsistentStateMissingAccount(did: did)
        default:
            return nil
        }
    }

    private static func getLogger(for category: LogCategory) -> Logger {
        switch category {
        case .network:
            return networkLogger
        case .authentication:
            return authLogger
        case .general:
            return generalLogger
        }
    }
}

public enum LogCategory: Sendable {
    case network
    case authentication
    case general
}

/// Public facade to register for Petrel log events without exposing internal logger type.
/// - Warning: DEPRECATED - Use `PetrelAuthEvents.addObserver()` for authentication events.
@available(*, deprecated, message: "Use PetrelAuthEvents.addObserver() for authentication events instead")
public enum PetrelLog {
    public static func addObserver(_ observer: @escaping @Sendable (PetrelLogEvent) -> Void) {
        LogManager.addObserver(observer)
    }
}
