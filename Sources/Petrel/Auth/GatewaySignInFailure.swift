import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Why a gateway sign-in callback did not produce a session.
///
/// Build one from an error thrown by `ATProtoClient.handleOAuthCallback(url:)` in gateway mode:
///
/// ```swift
/// do {
///     try await client.handleOAuthCallback(url: url)
/// } catch {
///     if let failure = GatewaySignInFailure(error) { report(failure) }
/// }
/// ```
///
/// A value names the step that failed and, where the system gave one, a numeric code. It never
/// carries an account, a URL, an authorization code or a nonce, so it is safe to show and to report.
public enum GatewaySignInFailure: Sendable, Hashable {
    /// The URL is not a sign-in callback this client can use: it has the wrong address, carries a
    /// fragment, or its code is missing or too long.
    case callbackMalformed

    /// The callback answers a sign-in that was already declined on this device, or it arrived at
    /// a different redirect address from the one sign-in started with.
    case callbackRejected

    /// No saved sign-in was waiting for this callback: none was started here, it was already
    /// used, or it was cleared.
    case pendingStateMissing

    /// The saved sign-in was older than the ten minutes a callback is allowed to take.
    case pendingStateExpired

    /// A saved sign-in may exist, but secure storage could not read it.
    case pendingStateUnreadable

    /// Before the first sign-in request was sent, the client's address safety check refused to
    /// connect to the gateway. Nothing reached the gateway. This applies to a gateway the check
    /// still covers: one given as an IP literal, or as a host name that is not `https`. A
    /// gateway named by an `https` host name is exempt from the check, so a VPN, proxy or
    /// content filter that answers DNS with placeholder addresses does not cause this for it.
    case preflightAddressRefused

    /// The address safety check refused a request after the first one was cleared to go: when the
    /// request re-checked the host name, when the connection's peer was not an address the check
    /// had approved, or on the session lookup that follows the code exchange.
    case connectionAddressRefused

    /// The gateway's host name resolved to no address at all.
    case hostLookupFailed

    /// The request failed in transit. `urlErrorCode` is the `URLError` code when there is one.
    case transport(urlErrorCode: Int?)

    /// The gateway answered with this HTTP error status.
    case httpStatus(Int)

    /// The gateway's answer could not be used to sign in: it was unreadable, the session was
    /// inactive, it was for a different account from the one being signed in again, or a
    /// permission change for the account is still pending.
    case sessionUnusable

    /// The failure `error` describes, or `nil` when `error` has no gateway sign-in reading
    /// (a cancellation, a storage failure after the gateway accepted the sign-in, or an error
    /// from another part of the SDK).
    ///
    /// A request to the gateway that was cancelled while in flight is a cancellation too, in
    /// every form the transport reports it, so it also gives `nil`.
    public init?(_ error: any Error) {
        if let gatewayError = error as? ConfidentialGatewayStrategy.GatewayError {
            guard let failure = Self.failure(for: gatewayError) else { return nil }
            self = failure
            return
        }
        // The code exchange lets its preflight error through unwrapped, so an unwrapped
        // `NetworkError` here is the check that runs before anything is sent.
        switch error as? NetworkError {
        case .securityViolation: self = .preflightAddressRefused
        case .requestFailed: self = .hostLookupFailed
        default: return nil
        }
    }

    private static func failure(for error: ConfidentialGatewayStrategy.GatewayError) -> Self? {
        switch error {
        case let .invalidCallbackURL(refusal):
            switch refusal {
            case .malformed: return .callbackMalformed
            case .rejected: return .callbackRejected
            case .pendingStateMissing: return .pendingStateMissing
            case .pendingStateExpired: return .pendingStateExpired
            case .pendingStateUnreadable: return .pendingStateUnreadable
            }
        case let .networkError(underlying):
            return transportFailure(for: underlying)
        case .sessionExpired:
            // Only a 401 from the gateway produces this during sign-in.
            return .httpStatus(401)
        case let .exchangeRejected(statusCode), let .temporarilyUnavailable(statusCode):
            return .httpStatus(statusCode)
        case .invalidSession:
            return .sessionUnusable
        case .missingSession, .invalidGatewayURL, .authenticationRequired,
             .upgradeTemporarilyUnavailable, .upgradeFailed:
            return nil
        }
    }

    private static func transportFailure(for underlying: any Error) -> Self? {
        // The session lookup wraps an error the request already wrapped, so peel every layer.
        if case let ConfidentialGatewayStrategy.GatewayError.networkError(inner) = underlying {
            return transportFailure(for: inner)
        }
        if underlying is CancellationError {
            return nil
        }
        if let networkError = underlying as? NetworkError {
            switch networkError {
            case .securityViolation: return .connectionAddressRefused
            case .requestFailed: return .hostLookupFailed
            default: return .transport(urlErrorCode: nil)
            }
        }
        // Cancelling the task that runs the sign-in makes the request fail with the transport's
        // own "cancelled" code, which the request then wraps like any other error.
        let cancelled = URLError.Code.cancelled.rawValue
        if let urlError = underlying as? URLError {
            return urlError.code.rawValue == cancelled ? nil : .transport(urlErrorCode: urlError.code.rawValue)
        }
        let nsError = underlying as NSError
        if nsError.domain == NSURLErrorDomain {
            return nsError.code == cancelled ? nil : .transport(urlErrorCode: nsError.code)
        }
        return .transport(urlErrorCode: nil)
    }
}
