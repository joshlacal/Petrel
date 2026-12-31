import Foundation
import PetrelSyntaxCore

/// Syntax validation for the identifiers of an AT Protocol account.
public enum AccountIdentifiers {
    /// Top-level domains a handle or a `did:web` host may not use:
    /// `.alt`, `.arpa`, `.example`, `.internal`, `.invalid`, `.local`,
    /// `.localhost`, `.onion`.
    public static let disallowedTLDs: Set<String> = BlessedDIDSyntax.disallowedTLDs

    /// Validates an account DID under AT Protocol's rules for its two
    /// supported methods ("Blessed DID Methods", https://atproto.com/specs/did):
    ///
    /// - `did:plc`: exactly 24 base32 characters (`a-z`, `2-7`).
    /// - `did:web`: a bare hostname. No path segments, and no port, so
    ///   `did:web:example.com:user` and `did:web:example.com%3A8080` are
    ///   refused. The hostname follows the handle rules: at least two
    ///   labels, a final label that starts with a letter, and not under a
    ///   reserved top-level domain (``disallowedTLDs``). `localhost`, with
    ///   an optional `%3A<port>`, is accepted for development.
    ///
    /// Delegates to `PetrelSyntaxCore`'s ``BlessedDIDSyntax`` using the same
    /// `.atprotoAccount(allowLocalhost:)` policy as `DID.isValidAtprotoDID`
    /// in `Petrel`.
    ///
    /// - Parameters:
    ///   - did: The DID to check.
    ///   - allowLocalhost: Whether `did:web:localhost` is accepted. Pass
    ///     `false` on production paths.
    /// - Returns: `did`, unchanged.
    /// - Throws: ``PetrelPLCError/invalidIdentifier(_:)``.
    public static func validateDID(_ did: String, allowLocalhost: Bool = true) throws -> String {
        guard ATProtoSyntax.isValidDID(did) else {
            throw PetrelPLCError.invalidIdentifier("account DID")
        }
        if did.hasPrefix("did:plc:") {
            guard BlessedDIDSyntax.isValidDIDPlc(did) else {
                throw PetrelPLCError.invalidIdentifier("account DID")
            }
            return did
        }
        guard did.hasPrefix("did:web:") else {
            throw PetrelPLCError.invalidIdentifier("unsupported account DID method")
        }
        switch BlessedDIDSyntax.validateWebDID(did, policy: .atprotoAccount(allowLocalhost: allowLocalhost)) {
        case .success:
            return did
        case let .failure(failure):
            throw mapWebDIDFailure(failure)
        }
    }

    private static func mapWebDIDFailure(_ failure: BlessedDIDSyntax.WebDIDFailure) -> PetrelPLCError {
        switch failure {
        case .invalidSyntax:
            return .invalidIdentifier("account DID")
        case .pathNotAllowed:
            return .invalidIdentifier("did:web must be a bare hostname")
        case .invalidPort, .portNotAllowed:
            return .invalidIdentifier("did:web port")
        case .localhostNotAllowed:
            return .invalidIdentifier("did:web:localhost is for development only")
        case .invalidHost:
            return .invalidIdentifier("did:web host")
        case .disallowedTLD:
            return .invalidIdentifier("did:web host uses a reserved top-level domain")
        }
    }

    /// Validates a handle (a DNS name of at least two labels) and returns it
    /// lower-cased.
    ///
    /// - Throws: ``PetrelPLCError/invalidIdentifier(_:)``.
    public static func canonicalHandle(_ handle: String) throws -> String {
        let hasUpper = try withSyntaxSpan(handle) { bytes -> Bool in
            switch ATProtoSyntax.validateHandleBytes(bytes) {
            case let .success(upper):
                return upper
            case .failure:
                throw PetrelPLCError.invalidIdentifier("account handle")
            }
        }
        return hasUpper ? handle.lowercased() : handle
    }
}
