//
//  ATProtoSyntax.swift
//
//  Byte-level validators for the AT Protocol identifier grammars.
//
//  Every grammar here is ASCII-only, so validation runs over UTF-8 bytes. That
//  rules out a class of bugs regular expressions invite: `$` matching before a
//  final line terminator, `Character`-level checks treating "\r\n" as one ASCII
//  character, and Unicode look-alikes slipping through case-insensitive classes.
//

import Foundation

// MARK: - Byte classes

enum SyntaxByte {
    static let percent: UInt8 = 0x25
    static let plus: UInt8 = 0x2B
    static let hyphen: UInt8 = 0x2D
    static let dot: UInt8 = 0x2E
    static let slash: UInt8 = 0x2F
    static let colon: UInt8 = 0x3A
    static let equals: UInt8 = 0x3D
    static let underscore: UInt8 = 0x5F
    static let tilde: UInt8 = 0x7E

    @inline(__always) static func isLower(_ byte: UInt8) -> Bool {
        byte >= 0x61 && byte <= 0x7A
    }

    @inline(__always) static func isUpper(_ byte: UInt8) -> Bool {
        byte >= 0x41 && byte <= 0x5A
    }

    @inline(__always) static func isAlpha(_ byte: UInt8) -> Bool {
        isLower(byte) || isUpper(byte)
    }

    @inline(__always) static func isDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }

    @inline(__always) static func isAlphanumeric(_ byte: UInt8) -> Bool {
        isAlpha(byte) || isDigit(byte)
    }
}

/// Runs `body` over the UTF-8 bytes of `string` as a zero-copy `Span<UInt8>`
/// without copying when the string has contiguous storage (the common case).
@inline(__always)
func withSyntaxSpan<Result>(
    _ string: String,
    _ body: (Span<UInt8>) throws -> Result
) rethrows -> Result {
    if let result = try string.utf8.withContiguousStorageIfAvailable({ buf in
        try body(Span(_unsafeElements: buf))
    }) {
        return result
    }
    return try Array(string.utf8).withUnsafeBufferPointer { buf in
        try body(Span(_unsafeElements: buf))
    }
}

/// Runs `body` over the UTF-8 bytes of `string` without copying when the string
/// has contiguous storage (the common case).
@inline(__always)
func withSyntaxBytes<Result>(
    _ string: String,
    _ body: (UnsafeBufferPointer<UInt8>) throws -> Result
) rethrows -> Result {
    if let result = try string.utf8.withContiguousStorageIfAvailable(body) {
        return result
    }
    return try Array(string.utf8).withUnsafeBufferPointer(body)
}

/// Quotes an input for an error message, shortened so that an 8 KB rejected
/// value does not end up verbatim in logs.
func syntaxExcerpt(_ input: String) -> String {
    let limit = 80
    guard input.count > limit else { return "\"\(input)\"" }
    return "\"\(input.prefix(limit))…\" (\(input.utf8.count) bytes)"
}

// MARK: - Grammar scanners

/// Each scanner returns `nil` when the input is valid, or the reason it is not.
enum ATProtoSyntax {
    // MARK: DID

    /// https://atproto.com/specs/did — "DID Identifier Syntax".
    /// Validates DID bytes and returns `(methodEnd, secondColon)` offsets on success.
    @inline(__always)
    static func parseDIDOffsets(_ bytes: Span<UInt8>) -> Result<(methodEnd: Int, secondColon: Int), SyntaxFailure> {
        let count = bytes.count
        guard count <= 2048 else { return .failure("longer than 2048 characters") }
        guard count >= 4, bytes[0] == 0x64, bytes[1] == 0x69, bytes[2] == 0x64,
              bytes[3] == SyntaxByte.colon
        else {
            return .failure("must start with lowercase \"did:\"")
        }

        var index = 4
        while index < count, SyntaxByte.isLower(bytes[index]) {
            index += 1
        }
        guard index > 4 else { return .failure("method must be one or more lowercase letters") }
        guard index < count, bytes[index] == SyntaxByte.colon else {
            return .failure("method must be lowercase letters followed by \":\"")
        }
        let methodEnd = index
        index += 1
        guard index < count else { return .failure("method-specific identifier is empty") }

        var secondColon = -1
        while index < count {
            let byte = bytes[index]
            if byte == SyntaxByte.colon {
                if secondColon == -1 { secondColon = index }
            } else {
                guard SyntaxByte.isAlphanumeric(byte) || byte == SyntaxByte.dot
                    || byte == SyntaxByte.underscore || byte == SyntaxByte.percent
                    || byte == SyntaxByte.hyphen
                else {
                    return .failure("contains a character outside A-Z a-z 0-9 . _ : % -")
                }
            }
            index += 1
        }

        let last = bytes[count - 1]
        guard last != SyntaxByte.colon, last != SyntaxByte.percent else {
            return .failure("must not end in \":\" or \"%\"")
        }
        return .success((methodEnd, secondColon))
    }

    @inline(__always)
    static func didFailureBytes(_ bytes: Span<UInt8>) -> String? {
        switch parseDIDOffsets(bytes) {
        case .success: return nil
        case let .failure(f): return f.reason
        }
    }

    static func didFailure(_ did: String) -> String? {
        withSyntaxSpan(did, didFailureBytes)
    }

    // MARK: Handle

    /// https://atproto.com/specs/handle — "Handle Identifier Syntax".
    /// Returns `hasUppercase` on success.
    @inline(__always)
    static func validateHandleBytes(_ bytes: Span<UInt8>) -> Result<Bool, SyntaxFailure> {
        let count = bytes.count
        guard count > 0 else { return .failure("is empty") }
        guard count <= 253 else { return .failure("longer than 253 characters") }

        var labelCount = 0
        var labelStart = 0
        var lastLabelStart = 0
        var hasUppercase = false
        for index in 0 ... count {
            if index == count || bytes[index] == SyntaxByte.dot {
                let length = index - labelStart
                guard length >= 1 else { return .failure("has an empty label") }
                guard length <= 63 else { return .failure("has a label longer than 63 characters") }
                guard bytes[labelStart] != SyntaxByte.hyphen, bytes[index - 1] != SyntaxByte.hyphen else {
                    return .failure("has a label that starts or ends with a hyphen")
                }
                labelCount += 1
                lastLabelStart = labelStart
                labelStart = index + 1
            } else {
                let byte = bytes[index]
                if SyntaxByte.isLower(byte) || SyntaxByte.isDigit(byte) || byte == SyntaxByte.hyphen {
                    continue
                } else if SyntaxByte.isUpper(byte) {
                    hasUppercase = true
                } else {
                    return .failure("contains a character outside A-Z a-z 0-9 . -")
                }
            }
        }

        guard labelCount >= 2 else { return .failure("needs at least two labels") }
        guard SyntaxByte.isAlpha(bytes[lastLabelStart]) else {
            return .failure("top-level domain must start with a letter")
        }
        return .success(hasUppercase)
    }

    @inline(__always)
    static func handleFailureBytes(_ bytes: Span<UInt8>) -> String? {
        switch validateHandleBytes(bytes) {
        case .success: return nil
        case let .failure(f): return f.reason
        }
    }

    static func handleFailure(_ handle: String) -> String? {
        withSyntaxSpan(handle, handleFailureBytes)
    }

    // MARK: NSID

    /// https://atproto.com/specs/nsid — "NSID Syntax".
    /// Returns the byte offset of the last `.` separator on success.
    @inline(__always)
    static func validateNSIDBytes(_ bytes: Span<UInt8>) -> Result<Int, SyntaxFailure> {
        let count = bytes.count
        guard count > 0 else { return .failure("is empty") }
        guard count <= 317 else { return .failure("longer than 317 characters") }

        var segmentCount = 0
        var segmentStart = 0
        var lastSegmentStart = 0
        for index in 0 ... count {
            if index == count || bytes[index] == SyntaxByte.dot {
                let length = index - segmentStart
                guard length >= 1 else { return .failure("has an empty segment") }
                guard length <= 63 else { return .failure("has a segment longer than 63 characters") }
                guard bytes[segmentStart] != SyntaxByte.hyphen, bytes[index - 1] != SyntaxByte.hyphen else {
                    return .failure("has a segment that starts or ends with a hyphen")
                }
                segmentCount += 1
                lastSegmentStart = segmentStart
                segmentStart = index + 1
            } else {
                let byte = bytes[index]
                guard SyntaxByte.isAlphanumeric(byte) || byte == SyntaxByte.hyphen else {
                    return .failure("contains a character outside A-Z a-z 0-9 . -")
                }
            }
        }

        guard segmentCount >= 3 else { return .failure("needs at least three segments") }
        guard SyntaxByte.isAlpha(bytes[0]) else {
            return .failure("first segment must start with a letter")
        }
        // The specification text caps the domain authority at 253 characters, but
        // the official nsid_syntax_valid vectors include a 317-character NSID whose
        // authority is longer, and the reference implementation enforces only the
        // 317 total. The vectors are followed here.
        guard SyntaxByte.isAlpha(bytes[lastSegmentStart]) else {
            return .failure("name segment must start with a letter")
        }
        for index in lastSegmentStart ..< count where !SyntaxByte.isAlphanumeric(bytes[index]) {
            return .failure("name segment must contain only letters and digits")
        }
        return .success(lastSegmentStart - 1)
    }

    @inline(__always)
    static func nsidFailureBytes(_ bytes: Span<UInt8>) -> String? {
        switch validateNSIDBytes(bytes) {
        case .success: return nil
        case let .failure(f): return f.reason
        }
    }

    static func nsidFailure(_ nsid: String) -> String? {
        withSyntaxSpan(nsid, nsidFailureBytes)
    }

    // MARK: Record key

    /// https://atproto.com/specs/record-key — "Record Key Syntax".
    @inline(__always)
    static func recordKeyFailureBytes(_ bytes: Span<UInt8>) -> String? {
        let count = bytes.count
        guard count >= 1 else { return "is empty" }
        guard count <= 512 else { return "longer than 512 characters" }
        for idx in bytes.indices {
            let byte = bytes[idx]
            guard SyntaxByte.isAlphanumeric(byte) || byte == SyntaxByte.dot
                || byte == SyntaxByte.hyphen || byte == SyntaxByte.underscore
                || byte == SyntaxByte.colon || byte == SyntaxByte.tilde
            else {
                return "contains a character outside A-Z a-z 0-9 . - _ : ~"
            }
        }
        if count == 1 && bytes[0] == SyntaxByte.dot {
            return "must not be \".\" or \"..\""
        }
        if count == 2 && bytes[0] == SyntaxByte.dot && bytes[1] == SyntaxByte.dot {
            return "must not be \".\" or \"..\""
        }
        return nil
    }

    static func recordKeyFailure(_ key: String) -> String? {
        withSyntaxSpan(key, recordKeyFailureBytes)
    }

    // MARK: TID

    /// The base32-sortable alphabet, in value order.
    static let tidAlphabet: [UInt8] = Array("234567abcdefghijklmnopqrstuvwxyz".utf8)

    /// Value of one base32-sortable character, or `nil` if the byte is outside the alphabet.
    @inline(__always) static func tidDigit(_ byte: UInt8) -> UInt64? {
        switch byte {
        case 0x32 ... 0x37: return UInt64(byte - 0x32)
        case 0x61 ... 0x7A: return UInt64(byte - 0x61) + 6
        default: return nil
        }
    }

    /// https://atproto.com/specs/tid — "TID Syntax". Returns the decoded 64-bit value.
    static func tidValue(_ tid: String) -> Result<UInt64, SyntaxFailure> {
        withSyntaxSpan(tid) { bytes -> Result<UInt64, SyntaxFailure> in
            guard bytes.count == 13 else { return .failure("must be exactly 13 characters") }
            var value: UInt64 = 0
            for idx in bytes.indices {
                guard let digit = tidDigit(bytes[idx]) else {
                    return .failure("contains a character outside 234567abcdefghijklmnopqrstuvwxyz")
                }
                value = value << 5 | digit
            }
            // 13 characters carry 65 bits, so the first may only use its low four.
            guard let first = tidDigit(bytes[0]), first < 16 else {
                return .failure("first character must be one of 234567abcdefghij")
            }
            return .success(value)
        }
    }

    /// Encodes a 64-bit value as 13 base32-sortable characters directly into small-string storage.
    static func tidString(_ value: UInt64) -> String {
        String(unsafeUninitializedCapacity: 13) { raw in
            var out = MutableSpan(_unsafeElements: raw)
            var remaining = value
            var index = 12
            while index >= 0 {
                let digit = UInt8(remaining & 0x1F)
                out[index] = digit < 6 ? (0x32 &+ digit) : (0x61 &+ (digit &- 6))
                remaining >>= 5
                index -= 1
            }
            return 13
        }
    }

    // MARK: CID (string form)

    /// Syntax-level check for the Lexicon `cid` string format, matching the
    /// official `cid_syntax_*` vectors: 8–256 characters from `A-Z a-z 0-9 + =`,
    /// and not a CIDv0 (`Qm…`, 46 base58btc characters).
    static func cidFailure(_ cid: String) -> String? {
        withSyntaxSpan(cid) { bytes -> String? in
            let count = bytes.count
            guard count >= 8 else { return "shorter than 8 characters" }
            guard count <= 256 else { return "longer than 256 characters" }
            for idx in bytes.indices {
                let byte = bytes[idx]
                guard SyntaxByte.isAlphanumeric(byte) || byte == SyntaxByte.plus || byte == SyntaxByte.equals else {
                    return "contains a character outside A-Z a-z 0-9 + ="
                }
            }
            if count == 46, bytes[0] == 0x51, bytes[1] == 0x6D {
                return "CIDv0 (\"Qm…\") is not supported"
            }
            return nil
        }
    }

    // MARK: Generic URI

    /// Syntax-level check for the Lexicon `uri` string format: an RFC 3986 scheme,
    /// a colon, and a non-empty remainder with no whitespace or control
    /// characters, at most 8 KB in total.
    static func uriFailure(_ uri: String) -> String? {
        // Fast byte-level path for pure ASCII URIs; falls back to scalar checks only when non-ASCII bytes appear.
        let fastResult: (handled: Bool, failure: String?) = withSyntaxSpan(uri) { bytes in
            let count = bytes.count
            guard count <= 8192 else { return (true, "longer than 8192 bytes") }
            guard count > 0, SyntaxByte.isAlpha(bytes[0]) else {
                if count > 0 && bytes[0] >= 0x80 {
                    return (true, "must start with a scheme (a letter, then letters, digits, \"+\", \"-\" or \".\")")
                }
                return (true, "must start with a scheme (a letter, then letters, digits, \"+\", \"-\" or \".\")")
            }
            var idx = 1
            while idx < count, bytes[idx] != SyntaxByte.colon {
                let b = bytes[idx]
                guard SyntaxByte.isAlphanumeric(b) || b == SyntaxByte.plus
                    || b == SyntaxByte.hyphen || b == SyntaxByte.dot
                else {
                    return (true, "scheme contains a character other than a letter, digit, \"+\", \"-\" or \".\"")
                }
                idx += 1
            }
            guard idx < count else { return (true, "has no scheme") }
            idx += 1 // past ':'
            let remStart = idx
            var sawNonASCII = false
            while idx < count {
                let b = bytes[idx]
                if b <= 0x20 || b == 0x7F {
                    return (true, "contains whitespace or a control character")
                }
                if b >= 0x80 {
                    sawNonASCII = true
                    break
                }
                idx += 1
            }
            if sawNonASCII {
                return (false, nil)
            }
            var afterScheme = remStart
            if count - afterScheme >= 2, bytes[afterScheme] == SyntaxByte.slash, bytes[afterScheme + 1] == SyntaxByte.slash {
                afterScheme += 2
            }
            guard afterScheme < count else { return (true, "has nothing after the scheme") }
            return (true, nil)
        }
        if fastResult.handled {
            return fastResult.failure
        }

        let scalars = uri.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex, scalars[index] != ":" {
            index = scalars.index(after: index)
        }
        guard index < scalars.endIndex else { return "has no scheme" }
        index = scalars.index(after: index) // the colon

        var remainder = scalars[index...]
        for scalar in remainder {
            guard !scalar.properties.isWhitespace, scalar != "\u{FEFF}",
                  scalar.properties.generalCategory != .control
            else {
                return "contains whitespace or a control character"
            }
        }
        if remainder.starts(with: "//".unicodeScalars) {
            remainder = remainder.dropFirst(2)
        }
        guard !remainder.isEmpty else { return "has nothing after the scheme" }
        return nil
    }
}

/// A validation failure carrying its reason; expressible by a string literal
/// (with interpolation) so scanners can write `.failure("reason")`.
struct SyntaxFailure: Error, ExpressibleByStringInterpolation {
    let reason: String

    init(stringLiteral value: String) {
        reason = value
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
