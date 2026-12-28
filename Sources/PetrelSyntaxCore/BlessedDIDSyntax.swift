//
//  BlessedDIDSyntax.swift
//
//  Canonical ATProto blessed-DID (`did:plc`, `did:web`) and reserved-TLD
//  validation shared across Petrel, PetrelPLC, PetrelCrypto, and
//  PetrelOAuthScopes with explicit policy modes.
//

import Foundation

/// Canonical ATProto blessed-DID (`did:plc`, `did:web`) and reserved-TLD
/// validation with explicit policy modes.
public enum BlessedDIDSyntax {
    /// The two DID methods blessed by AT Protocol.
    public enum AtprotoDIDMethod: Equatable, Sendable {
        case plc
        case web
    }

    /// Explicit policy modes for `did:web` validation across Petrel targets.
    ///
    /// Differences between ATProto account/handle resolution, service-auth
    /// token validation, and `@atproto/oauth-scopes` WHATWG URL compatibility
    /// are declared here as typed options rather than accidental divergences.
    public enum WebDIDPolicy: Equatable, Sendable {
        /// Strict ATProto account/handle host rules (used by `Petrel`
        /// `DID.isValidAtprotoDID` and `PetrelPLC` `AccountIdentifiers`):
        /// - No path segments (`:`).
        /// - Case-insensitive `%3A` port delimiter on case-insensitive
        ///   `localhost` only, port in `1...65535` (leading zeros permitted).
        /// - Non-localhost hosts must be valid ATProto handles (2+ labels,
        ///   TLD starts with ASCII letter, mixed-case ASCII allowed) and must
        ///   not end in a reserved TLD (``disallowedTLDs``).
        case atprotoAccount(allowLocalhost: Bool = true)

        /// Strict lowercase service-auth rules (used by `PetrelCrypto`
        /// `ServiceAuthSyntax`):
        /// - No path segments (`:`).
        /// - Uppercase `%3A` port delimiter on exact lowercase `localhost`
        ///   only, port in `1...65535` with no leading zeros.
        /// - Non-localhost hosts must be lowercase DNS hostnames (`[a-z0-9-]`,
        ///   2+ labels, TLD starts with a lowercase letter); reserved TLDs are
        ///   not rejected.
        case serviceAuth

        /// WHATWG URL compatibility rules (used by `PetrelOAuthScopes`
        /// `AtprotoSyntax`, matching `@atproto/did`'s `isAtprotoDidWeb`):
        /// - Requires DID Core MSID syntax (uppercase `%XX` hex escapes, no
        ///   trailing `:`).
        /// - No path segments (`:`).
        /// - Uppercase `%3A` port delimiter on exact lowercase `localhost`
        ///   only, port empty or `0...65535` (leading zeros permitted).
        /// - Percent-decoded ASCII host validated against WHATWG forbidden
        ///   domain code points, RFC 3492 Punycode `xn--` labels, and WHATWG
        ///   IPv4 address rules; reserved TLDs are not rejected.
        case oauthScopeWHATWG
    }

    /// Structured failure reasons for `did:web` validation.
    public enum WebDIDFailure: Error, Equatable, Sendable {
        case invalidSyntax
        case pathNotAllowed
        case invalidPort
        case portNotAllowed
        case localhostNotAllowed
        case invalidHost
        case disallowedTLD
    }

    // MARK: - Reserved TLDs

    /// Registration-time reserved top-level domains that ATProto handles and
    /// strict `did:web` account hosts may not use (matches `@atproto/syntax`
    /// `DISALLOWED_TLDS`). Note: `.test` is intentionally permitted.
    public static let disallowedTLDs: Set<String> = [
        ".alt", ".arpa", ".example", ".internal", ".invalid", ".local", ".localhost", ".onion",
    ]

    /// Whether `hostname` does not end with one of ``disallowedTLDs``.
    ///
    /// - Parameters:
    ///   - hostname: The handle or hostname to check.
    ///   - caseInsensitive: Pass `false` for exact upstream `@atproto/syntax`
    ///     `isValidTld` parity (which checks lowercase suffixes without
    ///     lowercasing input), or `true` for case-insensitive host checks.
    @inlinable
    public static func isValidTLD(_ hostname: String, caseInsensitive: Bool = false) -> Bool {
        withSyntaxSpan(hostname) { bytes in
            isValidTLDBytes(bytes, caseInsensitive: caseInsensitive)
        }
    }

    /// Allocation-free byte check for ``isValidTLD(_:caseInsensitive:)``.
    @inlinable
    public static func isValidTLDBytes(_ bytes: Span<UInt8>, caseInsensitive: Bool = false) -> Bool {
        guard let dotIndex = trailingDotIndex(in: bytes, maxSuffixLength: 10) else {
            return true
        }
        let tldStart = dotIndex &+ 1
        let tldLen = bytes.count &- tldStart

        switch tldLen {
        case 3:
            return !matchesTLD(bytes, start: tldStart, length: tldLen, literal: "alt", caseInsensitive: caseInsensitive)
        case 4:
            return !matchesTLD(bytes, start: tldStart, length: tldLen, literal: "arpa", caseInsensitive: caseInsensitive)
        case 5:
            return !matchesTLD(bytes, start: tldStart, length: tldLen, literal: "local", caseInsensitive: caseInsensitive)
                && !matchesTLD(bytes, start: tldStart, length: tldLen, literal: "onion", caseInsensitive: caseInsensitive)
        case 7:
            return !matchesTLD(bytes, start: tldStart, length: tldLen, literal: "example", caseInsensitive: caseInsensitive)
                && !matchesTLD(bytes, start: tldStart, length: tldLen, literal: "invalid", caseInsensitive: caseInsensitive)
        case 8:
            return !matchesTLD(bytes, start: tldStart, length: tldLen, literal: "internal", caseInsensitive: caseInsensitive)
        case 9:
            return !matchesTLD(bytes, start: tldStart, length: tldLen, literal: "localhost", caseInsensitive: caseInsensitive)
        default:
            return true
        }
    }

    @usableFromInline
    static func trailingDotIndex(in bytes: Span<UInt8>, maxSuffixLength: Int) -> Int? {
        let count = bytes.count
        guard count >= 4 else { return nil }
        let searchStart = count > maxSuffixLength ? count &- maxSuffixLength : 0
        var i = count &- 1
        while i >= searchStart {
            if bytes[i] == SyntaxByte.dot {
                return i
            }
            i &-= 1
        }
        return nil
    }

    @usableFromInline
    @inline(__always)
    static func matchesTLD(
        _ bytes: Span<UInt8>,
        start: Int,
        length: Int,
        literal: StaticString,
        caseInsensitive: Bool
    ) -> Bool {
        guard length == literal.utf8CodeUnitCount else { return false }
        let ptr = literal.utf8Start
        for j in 0 ..< length {
            var b = bytes[start &+ j]
            if caseInsensitive, SyntaxByte.isUpper(b) {
                b &+= 0x20
            }
            if b != ptr[j] { return false }
        }
        return true
    }

    // MARK: - did:plc

    /// Whether `bytes` is a valid 24-character lowercase base32 `did:plc`
    /// method-specific identifier (`[a-z2-7]{24}`).
    @inlinable
    public static func isValidPLCIdentifierBytes(_ bytes: Span<UInt8>) -> Bool {
        guard bytes.count == 24 else { return false }
        for i in 0 ..< 24 {
            let b = bytes[i]
            guard SyntaxByte.isLower(b) || (b >= 0x32 && b <= 0x37) else {
                return false
            }
        }
        return true
    }

    /// Whether `bytes` is a valid `did:plc:` DID (32 bytes: `did:plc:` +
    /// 24 base32 characters `[a-z2-7]`).
    @inlinable
    public static func isValidDIDPlcBytes(_ bytes: Span<UInt8>) -> Bool {
        guard bytes.count == 32,
              bytes[0] == 0x64, bytes[1] == 0x69, bytes[2] == 0x64, bytes[3] == 0x3A,
              bytes[4] == 0x70, bytes[5] == 0x6C, bytes[6] == 0x63, bytes[7] == 0x3A
        else {
            return false
        }
        return isValidPLCIdentifierBytes(bytes.extracting(8 ..< 32))
    }

    /// Whether `did` is a valid `did:plc:` DID.
    @inlinable
    public static func isValidDIDPlc(_ did: String) -> Bool {
        withSyntaxSpan(did) { isValidDIDPlcBytes($0) }
    }

    // MARK: - Blessed ATProto DIDs

    /// Returns the blessed ATProto DID method (`.plc` or `.web`) if `did` is
    /// valid under `webPolicy`, or `nil` otherwise.
    public static func atprotoDIDMethod(
        _ did: String,
        webPolicy: WebDIDPolicy = .atprotoAccount()
    ) -> AtprotoDIDMethod? {
        if isValidDIDPlc(did) {
            return .plc
        }
        if isValidWebDID(did, policy: webPolicy) {
            return .web
        }
        return nil
    }

    /// Whether `did` is a valid ATProto `did:plc` or `did:web` under `webPolicy`.
    @inlinable
    public static func isValidAtprotoDID(
        _ did: String,
        webPolicy: WebDIDPolicy = .atprotoAccount()
    ) -> Bool {
        atprotoDIDMethod(did, webPolicy: webPolicy) != nil
    }

    // MARK: - did:web

    /// Whether `did` is a valid `did:web:` DID under `policy`.
    @inlinable
    public static func isValidWebDID(
        _ did: String,
        policy: WebDIDPolicy = .atprotoAccount()
    ) -> Bool {
        if case .success = validateWebDID(did, policy: policy) {
            return true
        }
        return false
    }

    /// Validates a full `did:web:` DID string under `policy`.
    public static func validateWebDID(
        _ did: String,
        policy: WebDIDPolicy = .atprotoAccount()
    ) -> Result<Void, WebDIDFailure> {
        switch policy {
        case .atprotoAccount, .serviceAuth:
            guard ATProtoSyntax.isValidDID(did), did.hasPrefix("did:web:") else {
                return .failure(.invalidSyntax)
            }
            return validateWebDIDIdentifier(String(did.dropFirst(8)), policy: policy)

        case .oauthScopeWHATWG:
            guard hasBytePrefix(did, "did:web:") else {
                return .failure(.invalidSyntax)
            }
            return validateWebDIDIdentifier(String(did.dropFirst(8)), policy: policy)
        }
    }

    /// Validates the method-specific identifier of a `did:web:` DID (the
    /// substring after `did:web:`) under `policy`.
    public static func validateWebDIDIdentifier(
        _ identifier: String,
        policy: WebDIDPolicy = .atprotoAccount()
    ) -> Result<Void, WebDIDFailure> {
        switch policy {
        case let .atprotoAccount(allowLocalhost):
            return validateAccountWebDIDIdentifier(identifier, allowLocalhost: allowLocalhost)
        case .serviceAuth:
            return validateServiceAuthWebDIDIdentifier(identifier)
        case .oauthScopeWHATWG:
            return validateOAuthScopeWHATWGWebDIDIdentifier(identifier)
        }
    }
}
