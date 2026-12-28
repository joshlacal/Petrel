import Foundation
import PetrelSyntaxCore

/// Identifier syntax checks used by service authentication.
///
/// Generic DID, NSID, `did:plc`, and `did:web` validation delegate to the
/// zero-dependency `PetrelSyntaxCore` target, while `did:key` multikey
/// decoding (`PLCDIDKeyCodec`) and DID-reference fragment rules remain local
/// to `PetrelCrypto`.
package enum ServiceAuthSyntax {
    package struct Failure: Error, Equatable, Sendable {
        package let reason: String

        package init(_ reason: String) {
            self.reason = reason
        }
    }
    /// Longest DID the protocol allows.
    static let maximumDIDBytes = 2048
    /// Longest NSID the protocol allows.
    static let maximumNSIDBytes = 317
    /// Longest fragment accepted after a DID.
    static let maximumFragmentBytes = 512

    // MARK: DID

    /// The generic DID syntax: `did:` + lowercase method + `:` + an
    /// identifier of `A-Z a-z 0-9 . _ : % -` that does not end in `:` or `%`.
    static func isGenericDID(_ value: String) -> Bool {
        ATProtoSyntax.isValidDID(value)
    }

    /// A DID a service-auth token may name as its issuer or audience: the
    /// generic syntax, plus the method rules for the methods the protocol
    /// defines.
    ///
    /// - `did:plc`: 24 base32 characters.
    /// - `did:web`: a hostname only — no path; a port only on `localhost`.
    /// - `did:key`: a P-256 or K-256 multikey.
    /// - any other method: generic syntax only.
    static func didFailureReason(_ value: String) -> String? {
        guard ATProtoSyntax.isValidDID(value) else { return "service DID is not a valid DID" }
        if value.hasPrefix("did:plc:") {
            return BlessedDIDSyntax.isValidDIDPlc(value)
                ? nil
                : "did:plc identifier must be 24 base32 characters (a-z, 2-7)"
        }
        if value.hasPrefix("did:web:") {
            return BlessedDIDSyntax.isValidWebDID(value, policy: .serviceAuth)
                ? nil
                : "did:web identifier must be a lowercase hostname (no path; port allowed only on localhost)"
        }
        if value.hasPrefix("did:key:") {
            return (try? PLCDIDKeyCodec.decode(value)) != nil
                ? nil
                : "did:key identifier is not a valid P-256 or secp256k1 multikey"
        }
        return nil
    }

    static func isDID(_ value: String) -> Bool {
        didFailureReason(value) == nil
    }

    // MARK: DID with fragment

    /// Splits `did` or `did#fragment`, returning the exact failure reason on invalid input.
    package static func splitDIDReferenceWithReason(
        _ value: String
    ) -> Result<(did: String, fragment: String?), Failure> {
        let parts = value.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first else {
            return .failure(Failure("service reference is empty"))
        }
        let didString = String(first)
        if let reason = didFailureReason(didString) {
            return .failure(Failure(reason))
        }
        guard parts.count == 2 else { return .success((didString, nil)) }
        let fragment = String(parts[1])
        guard isFragment(fragment) else {
            if fragment.isEmpty {
                return .failure(Failure("service identifier after \"#\" is empty"))
            }
            if fragment.utf8.count > maximumFragmentBytes {
                return .failure(Failure("service identifier is longer than \(maximumFragmentBytes) bytes"))
            }
            return .failure(Failure("service identifier contains a character outside A-Z a-z 0-9 . _ ~ : % -"))
        }
        return .success((didString, fragment))
    }

    /// Splits `did` or `did#fragment`. Returns `nil` unless the DID passes
    /// ``isDID(_:)`` and the fragment, if any, passes ``isFragment(_:)``.
    static func splitDIDReference(_ value: String) -> (did: String, fragment: String?)? {
        try? splitDIDReferenceWithReason(value).get()
    }

    /// A DID-document fragment name without its `#`: 1–512 characters of
    /// `A-Z a-z 0-9 . _ ~ : % -`. Service identifiers (`bsky_appview`,
    /// `atproto_labeler`) and key identifiers (`atproto`) all fit.
    static func isFragment(_ value: String) -> Bool {
        let bytes = value.utf8
        guard !bytes.isEmpty, bytes.count <= maximumFragmentBytes else { return false }
        return bytes.allSatisfy {
            SyntaxByte.isAlphanumeric($0) || $0 == 0x2E || $0 == 0x5F || $0 == 0x7E || $0 == 0x3A || $0 == 0x25 || $0 == 0x2D
        }
    }

    /// A `kid` header value: `#` followed by a fragment name, no DID.
    static func isKeyID(_ value: String) -> Bool {
        value.hasPrefix("#") && isFragment(String(value.dropFirst()))
    }

    // MARK: NSID

    /// NSID syntax: at least three period-separated segments, a domain
    /// authority of hostname labels whose first segment does not start with
    /// a digit, and a name of letters and digits that does not start with a
    /// digit.
    static func isNSID(_ value: String) -> Bool {
        ATProtoSyntax.isValidNSID(value)
    }

    // MARK: Opaque claim values

    /// Non-empty printable ASCII without spaces, at most `maximumBytes` long.
    static func isPrintableASCII(_ value: String, maximumBytes: Int) -> Bool {
        let bytes = value.utf8
        return !bytes.isEmpty && bytes.count <= maximumBytes && bytes.allSatisfy { $0 >= 0x21 && $0 <= 0x7E }
    }
}
