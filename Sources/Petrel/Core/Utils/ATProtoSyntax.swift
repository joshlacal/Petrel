//
//  ATProtoSyntax.swift
//
//  Thin @usableFromInline forwarding layer inside `Petrel` delegating to
//  `PetrelSyntaxCore`, so `@inlinable` callers in `PetrelCore+NewCodable.swift`
//  and `@testable import Petrel` tests share the exact same byte validators
//  used by `PetrelMacrosPlugin` without exporting `PetrelSyntaxCore`.
//

import Foundation
import PetrelSyntaxCore

@usableFromInline
internal enum SyntaxByte {
    @usableFromInline static let percent: UInt8 = PetrelSyntaxCore.SyntaxByte.percent
    @usableFromInline static let plus: UInt8 = PetrelSyntaxCore.SyntaxByte.plus
    @usableFromInline static let hyphen: UInt8 = PetrelSyntaxCore.SyntaxByte.hyphen
    @usableFromInline static let dot: UInt8 = PetrelSyntaxCore.SyntaxByte.dot
    @usableFromInline static let slash: UInt8 = PetrelSyntaxCore.SyntaxByte.slash
    @usableFromInline static let colon: UInt8 = PetrelSyntaxCore.SyntaxByte.colon
    @usableFromInline static let equals: UInt8 = PetrelSyntaxCore.SyntaxByte.equals
    @usableFromInline static let underscore: UInt8 = PetrelSyntaxCore.SyntaxByte.underscore
    @usableFromInline static let tilde: UInt8 = PetrelSyntaxCore.SyntaxByte.tilde

    @inline(__always) @usableFromInline static func isLower(_ byte: UInt8) -> Bool {
        PetrelSyntaxCore.SyntaxByte.isLower(byte)
    }

    @inline(__always) @usableFromInline static func isUpper(_ byte: UInt8) -> Bool {
        PetrelSyntaxCore.SyntaxByte.isUpper(byte)
    }

    @inline(__always) @usableFromInline static func isAlpha(_ byte: UInt8) -> Bool {
        PetrelSyntaxCore.SyntaxByte.isAlpha(byte)
    }

    @inline(__always) @usableFromInline static func isDigit(_ byte: UInt8) -> Bool {
        PetrelSyntaxCore.SyntaxByte.isDigit(byte)
    }

    @inline(__always) @usableFromInline static func isAlphanumeric(_ byte: UInt8) -> Bool {
        PetrelSyntaxCore.SyntaxByte.isAlphanumeric(byte)
    }
}

@inline(__always)
@usableFromInline
internal func withSyntaxSpan<Result>(
    _ string: borrowing String,
    _ body: (Span<UInt8>) throws -> Result
) rethrows -> Result {
    try PetrelSyntaxCore.withSyntaxSpan(string, body)
}

@inline(__always)
internal func withSyntaxBytes<Result>(
    _ string: borrowing String,
    _ body: (UnsafeBufferPointer<UInt8>) throws -> Result
) rethrows -> Result {
    try PetrelSyntaxCore.withSyntaxBytes(string, body)
}

@usableFromInline
internal func syntaxExcerpt(_ input: String) -> String {
    PetrelSyntaxCore.syntaxExcerpt(input)
}

/// A validation failure carrying its reason; expressible by a string literal
/// (with interpolation) so scanners can write `.failure("reason")`.
@usableFromInline
internal struct SyntaxFailure: Error, ExpressibleByStringInterpolation {
    @usableFromInline let reason: String

    @usableFromInline
    init(stringLiteral value: String) {
        reason = value
    }

    @usableFromInline
    init(_ failure: PetrelSyntaxCore.SyntaxFailure) {
        reason = failure.reason
    }
}

@usableFromInline
internal enum ATProtoSyntax {
    @usableFromInline
    enum URISpanCheckResult {
        case valid
        case invalid(String)
        case needsScalarFallback
    }

    @inline(__always)
    @usableFromInline
    static func parseDIDOffsets(_ bytes: Span<UInt8>) -> Result<(methodEnd: Int, secondColon: Int), SyntaxFailure> {
        PetrelSyntaxCore.ATProtoSyntax.parseDIDOffsets(bytes).mapError(SyntaxFailure.init)
    }

    @inline(__always)
    @usableFromInline
    static func didFailureBytes(_ bytes: Span<UInt8>) -> String? {
        PetrelSyntaxCore.ATProtoSyntax.didFailureBytes(bytes)
    }

    @usableFromInline
    static func didFailure(_ did: String) -> String? {
        PetrelSyntaxCore.ATProtoSyntax.didFailure(did)
    }

    @inline(__always)
    @usableFromInline
    static func validateHandleBytes(_ bytes: Span<UInt8>) -> Result<Bool, SyntaxFailure> {
        PetrelSyntaxCore.ATProtoSyntax.validateHandleBytes(bytes).mapError(SyntaxFailure.init)
    }

    @inline(__always)
    @usableFromInline
    static func handleFailureBytes(_ bytes: Span<UInt8>) -> String? {
        PetrelSyntaxCore.ATProtoSyntax.handleFailureBytes(bytes)
    }

    @usableFromInline
    static func handleFailure(_ handle: String) -> String? {
        PetrelSyntaxCore.ATProtoSyntax.handleFailure(handle)
    }

    @inline(__always)
    @usableFromInline
    static func validateNSIDBytes(_ bytes: Span<UInt8>) -> Result<Int, SyntaxFailure> {
        PetrelSyntaxCore.ATProtoSyntax.validateNSIDBytes(bytes).mapError(SyntaxFailure.init)
    }

    @inline(__always)
    @usableFromInline
    static func nsidFailureBytes(_ bytes: Span<UInt8>) -> String? {
        PetrelSyntaxCore.ATProtoSyntax.nsidFailureBytes(bytes)
    }

    @usableFromInline
    static func nsidFailure(_ nsid: String) -> String? {
        PetrelSyntaxCore.ATProtoSyntax.nsidFailure(nsid)
    }

    @inline(__always)
    @usableFromInline
    static func recordKeyFailureBytes(_ bytes: Span<UInt8>) -> String? {
        PetrelSyntaxCore.ATProtoSyntax.recordKeyFailureBytes(bytes)
    }

    @usableFromInline
    static func recordKeyFailure(_ key: String) -> String? {
        PetrelSyntaxCore.ATProtoSyntax.recordKeyFailure(key)
    }

    static let tidAlphabet: [UInt8] = PetrelSyntaxCore.ATProtoSyntax.tidAlphabet

    @inline(__always)
    @usableFromInline
    static func tidDigit(_ byte: UInt8) -> UInt64? {
        PetrelSyntaxCore.ATProtoSyntax.tidDigit(byte)
    }

    @inline(__always)
    @usableFromInline
    static func tidValueBytes(_ bytes: Span<UInt8>) -> Result<UInt64, SyntaxFailure> {
        PetrelSyntaxCore.ATProtoSyntax.tidValueBytes(bytes).mapError(SyntaxFailure.init)
    }

    @usableFromInline
    static func tidValue(_ tid: String) -> Result<UInt64, SyntaxFailure> {
        PetrelSyntaxCore.ATProtoSyntax.tidValue(tid).mapError(SyntaxFailure.init)
    }

    static func tidString(_ value: UInt64) -> String {
        PetrelSyntaxCore.ATProtoSyntax.tidString(value)
    }

    @inline(__always)
    @usableFromInline
    static func cidFailureBytes(_ bytes: Span<UInt8>) -> String? {
        PetrelSyntaxCore.ATProtoSyntax.cidFailureBytes(bytes)
    }

    @usableFromInline
    static func cidFailure(_ cid: String) -> String? {
        PetrelSyntaxCore.ATProtoSyntax.cidFailure(cid)
    }

    @inline(__always)
    @usableFromInline
    static func uriFailureBytes(_ bytes: Span<UInt8>) -> URISpanCheckResult {
        switch PetrelSyntaxCore.ATProtoSyntax.uriFailureBytes(bytes) {
        case .valid:
            return .valid
        case let .invalid(reason):
            return .invalid(reason)
        case .needsScalarFallback:
            return .needsScalarFallback
        }
    }

    @usableFromInline
    static func uriFailureScalarFallback(_ uri: String) -> String? {
        PetrelSyntaxCore.ATProtoSyntax.uriFailureScalarFallback(uri)
    }

    @usableFromInline
    static func uriFailure(_ uri: String) -> String? {
        PetrelSyntaxCore.ATProtoSyntax.uriFailure(uri)
    }
}

// MARK: - CID string syntax

/// Syntax-level validation of the Lexicon `cid` string format.
///
/// This answers "is this string shaped like a CID?" the way the official
/// `cid_syntax_valid.txt` / `cid_syntax_invalid.txt` interop vectors define it:
/// 8 to 256 characters drawn from `A-Z a-z 0-9 + =`, excluding CIDv0 (`Qm…`).
/// Any multibase encoding passes, so base32 (`b…`), base58btc (`z…`), base64
/// (`m…`), base16 (`f…`) and base8 (`7…`) are all accepted.
///
/// It is deliberately separate from `CID.parse(_:)`, which decodes a CID and
/// accepts only the forms AT Protocol repositories use (CIDv1, base32, known
/// codecs). Use `CIDSyntax` to validate a `format: cid` string field, and
/// `CID.parse(_:)` when the bytes are needed.
public enum CIDSyntax {
    /// Whether `string` has valid Lexicon `cid` string syntax.
    public static func isValid(_ string: String) -> Bool {
        ATProtoSyntax.cidFailure(string) == nil
    }

    /// Throws ``ATProtocolError/invalidCID(_:)`` unless `string` has valid
    /// Lexicon `cid` string syntax.
    public static func validate(_ string: String) throws {
        if let reason = ATProtoSyntax.cidFailure(string) {
            throw ATProtocolError.invalidCID("Invalid CID string \(syntaxExcerpt(string)): \(reason)")
        }
    }
}
