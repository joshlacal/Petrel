//
//  ATProtoSyntax+Policies.swift
//
//  Explicit validation policies for ATProto CID and URI string formats,
//  separating stricter consumer validation from Lexicon compatibility rules.
//

import Foundation

public extension ATProtoSyntax {
    /// Validation policy for the Lexicon `cid` string format.
    enum CIDPolicy: Sendable, Equatable {
        /// Strict consumer policy (`Petrel`'s `CIDSyntax`): rejects CIDv0 (`Qm…`)
        /// only at the 46-character base58btc length.
        case strict
        /// Existing Lexicon `cid` format compatibility mode: rejects any string
        /// starting with `"Qm"` regardless of length.
        case lexicon
    }

    /// Validation policy for the Lexicon `uri` string format.
    enum URIPolicy: Sendable, Equatable {
        /// Strict consumer policy (`Petrel`'s `URI`): requires non-empty content
        /// after `://`, and rejects `U+FEFF` (BOM) and all Unicode control
        /// characters (`generalCategory == .control`).
        case strict
        /// Existing Lexicon `uri` format compatibility mode: requires only a
        /// non-empty remainder after `:` (so `https://` passes), and rejects
        /// Unicode whitespace plus ASCII control characters (`< 0x20` or `0x7F`).
        case lexicon
    }

    /// Allocation-free `Bool` validator for the `cid` string format under an explicit policy.
    @inlinable
    static func isValidCIDBytes(_ bytes: Span<UInt8>, policy: CIDPolicy) -> Bool {
        if policy == .lexicon, bytes.count >= 2, bytes[0] == 0x51, bytes[1] == 0x6D {
            return false
        }
        return isValidCIDBytes(bytes)
    }

    /// Validator for the `cid` string format under an explicit policy.
    @inlinable
    static func isValidCID(_ cid: String, policy: CIDPolicy) -> Bool {
        withSyntaxSpan(cid) { isValidCIDBytes($0, policy: policy) }
    }

    /// Allocation-free `Bool` validator for the `uri` string format under an explicit policy.
    @inlinable
    static func isValidURIBytes(_ bytes: Span<UInt8>, policy: URIPolicy) -> Bool {
        switch policy {
        case .strict:
            return isValidURIBytes(bytes)
        case .lexicon:
            let rc = _isValidLexiconURIAsciiBytes(bytes)
            if rc > 0 { return true }
            if rc == 0 { return false }
            return _isValidLexiconURIScalarFallbackBytes(bytes)
        }
    }

    /// Validator for the `uri` string format under an explicit policy.
    @inlinable
    static func isValidURI(_ uri: String, policy: URIPolicy) -> Bool {
        switch policy {
        case .strict:
            return isValidURI(uri)
        case .lexicon:
            let rc = withSyntaxSpan(uri) { _isValidLexiconURIAsciiBytes($0) }
            if rc > 0 { return true }
            if rc == 0 { return false }
            return _isValidLexiconURIScalarFallback(uri)
        }
    }

    /// Compact ASCII-only check for `.lexicon` URI rules:
    /// returns `1` = valid, `0` = invalid, `-1` = needs non-ASCII scalar fallback.
    @inlinable
    internal static func _isValidLexiconURIAsciiBytes(_ bytes: Span<UInt8>) -> Int8 {
        let count = bytes.count
        guard count >= 3 && count <= 8192 else { return 0 }
        guard SyntaxByte.isAlpha(bytes[0]) else { return 0 }

        var idx = 1
        while idx < count, bytes[idx] != 0x3A {
            guard SyntaxByte.isURISchemeChar(bytes[idx]) else { return 0 }
            idx &+= 1
        }
        guard idx < count else { return 0 }
        idx &+= 1 // past ':'
        guard idx < count else { return 0 }

        while idx < count {
            let b = bytes[idx]
            if b <= 0x20 || b == 0x7F { return 0 }
            if b >= 0x80 { return -1 }
            idx &+= 1
        }
        return 1
    }

    @usableFromInline
    @inline(never)
    internal static func _isValidLexiconURIScalarFallbackBytes(_ bytes: Span<UInt8>) -> Bool {
        guard let uri = bytes.withUnsafeBufferPointer({ String(bytes: $0, encoding: .utf8) }) else {
            return false
        }
        return _isValidLexiconURIScalarFallback(uri)
    }

    @usableFromInline
    @inline(never)
    internal static func _isValidLexiconURIScalarFallback(_ uri: String) -> Bool {
        for scalar in uri.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.value < 0x20 || scalar.value == 0x7F {
                return false
            }
        }
        return true
    }
}
