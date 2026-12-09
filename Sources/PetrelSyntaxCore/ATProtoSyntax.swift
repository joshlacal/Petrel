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

// MARK: - Grammar scanners

/// Each scanner returns `nil` when the input is valid, or the reason it is not.
public enum ATProtoSyntax {
    public enum URISpanCheckResult: Sendable, Equatable {
        case valid
        case invalid(String)
        case needsScalarFallback
    }

    // MARK: DID

    /// https://atproto.com/specs/did — "DID Identifier Syntax".
    /// Validates DID bytes and returns `(methodEnd, secondColon)` offsets on success.
    @inline(__always)
    public static func parseDIDOffsets(_ bytes: Span<UInt8>) -> Result<(methodEnd: Int, secondColon: Int), SyntaxFailure> {
        let count = bytes.count
        guard count <= 2048 else { return .failure("longer than 2048 characters") }
        guard count >= 4, bytes[0] == 0x64, bytes[1] == 0x69, bytes[2] == 0x64,
              bytes[3] == SyntaxByte.colon
        else {
            return .failure("must start with lowercase \"did:\"")
        }

        var index = 4
        // Fast check for 3-letter methods ("plc:", "web:", "key:")
        if count >= 8, bytes[7] == SyntaxByte.colon,
           SyntaxByte.isLower(bytes[4]), SyntaxByte.isLower(bytes[5]), SyntaxByte.isLower(bytes[6])
        {
            index = 7
        } else {
            while index < count, SyntaxByte.isLower(bytes[index]) {
                index += 1
            }
            guard index > 4 else { return .failure("method must be one or more lowercase letters") }
            guard index < count, bytes[index] == SyntaxByte.colon else {
                return .failure("method must be lowercase letters followed by \":\"")
            }
        }
        let methodEnd = index
        index += 1
        guard index < count else { return .failure("method-specific identifier is empty") }

        let bodyLen = count - index
        if bodyLen >= 16 {
            let simdOk = bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var pos = index
                let limit = count - 16
                while pos <= limit {
                    if !SyntaxByte.isLowerOrDigit16(SyntaxByte.loadSIMD16(base, at: pos)) {
                        return false
                    }
                    pos += 16
                }
                if pos < count {
                    return SyntaxByte.isLowerOrDigit16(SyntaxByte.loadSIMD16(base, at: limit))
                }
                return true
            }
            if simdOk {
                return .success((methodEnd, -1))
            }
        }

        var secondColon = -1
        while index < count {
            let byte = bytes[index]
            if byte == SyntaxByte.colon {
                if secondColon == -1 { secondColon = index }
            } else {
                guard SyntaxByte.matchesMask(byte, lo: SyntaxByte.didBodyNoColLo, hi: SyntaxByte.didBodyNoColHi) else {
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
    public static func didFailureBytes(_ bytes: Span<UInt8>) -> String? {
        switch parseDIDOffsets(bytes) {
        case .success: return nil
        case let .failure(f): return f.reason
        }
    }

    public static func didFailure(_ did: String) -> String? {
        withSyntaxSpan(did, didFailureBytes)
    }

    // MARK: Handle

    /// https://atproto.com/specs/handle — "Handle Identifier Syntax".
    /// Returns `hasUppercase` on success.
    @inline(__always)
    public static func validateHandleBytes(_ bytes: Span<UInt8>) -> Result<Bool, SyntaxFailure> {
        let count = bytes.count
        guard count > 0 else { return .failure("is empty") }
        guard count <= 253 else { return .failure("longer than 253 characters") }

        var labelCount = 0
        var labelStart = 0
        var lastLabelStart = 0
        var hasUppercase = false
        var index = 0
        while index < count {
            let byte = bytes[index]
            if byte == SyntaxByte.dot {
                let length = index - labelStart
                guard length >= 1 else { return .failure("has an empty label") }
                guard length <= 63 else { return .failure("has a label longer than 63 characters") }
                guard bytes[labelStart] != SyntaxByte.hyphen, bytes[index - 1] != SyntaxByte.hyphen else {
                    return .failure("has a label that starts or ends with a hyphen")
                }
                labelCount += 1
                lastLabelStart = labelStart
                labelStart = index + 1
            } else if SyntaxByte.matchesMask(byte, lo: SyntaxByte.handleLowLo, hi: SyntaxByte.handleLowHi) {
                // fast lowercase/digit/hyphen path
            } else if SyntaxByte.isUpper(byte) {
                hasUppercase = true
            } else {
                return .failure("contains a character outside A-Z a-z 0-9 . -")
            }
            index += 1
        }

        let finalLength = count - labelStart
        guard finalLength >= 1 else { return .failure("has an empty label") }
        guard finalLength <= 63 else { return .failure("has a label longer than 63 characters") }
        guard bytes[labelStart] != SyntaxByte.hyphen, bytes[count - 1] != SyntaxByte.hyphen else {
            return .failure("has a label that starts or ends with a hyphen")
        }
        labelCount += 1
        lastLabelStart = labelStart

        guard labelCount >= 2 else { return .failure("needs at least two labels") }
        guard SyntaxByte.isAlpha(bytes[lastLabelStart]) else {
            return .failure("top-level domain must start with a letter")
        }
        return .success(hasUppercase)
    }

    @inline(__always)
    public static func handleFailureBytes(_ bytes: Span<UInt8>) -> String? {
        switch validateHandleBytes(bytes) {
        case .success: return nil
        case let .failure(f): return f.reason
        }
    }

    public static func handleFailure(_ handle: String) -> String? {
        withSyntaxSpan(handle, handleFailureBytes)
    }

    /// Lowercases ASCII uppercase letters (`A`–`Z`) only, matching `Handle` normalization.
    public static func asciiLowercase(_ string: String) -> String {
        withSyntaxSpan(string) { bytes in
            let count = bytes.count
            return String(unsafeUninitializedCapacity: count) { out in
                var dst = MutableSpan(_unsafeElements: out)
                for i in 0 ..< count {
                    let b = bytes[i]
                    dst[i] = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
                }
                return count
            }
        }
    }

    // MARK: NSID

    /// https://atproto.com/specs/nsid — "NSID Syntax".
    /// Returns the byte offset of the last `.` separator on success.
    @inline(__always)
    public static func validateNSIDBytes(_ bytes: Span<UInt8>) -> Result<Int, SyntaxFailure> {
        let count = bytes.count
        guard count > 0 else { return .failure("is empty") }
        guard count <= 317 else { return .failure("longer than 317 characters") }

        var segmentCount = 0
        var segmentStart = 0
        var lastSegmentStart = 0
        var sawHyphenInCurrent = false
        var index = 0
        while index < count {
            let byte = bytes[index]
            if byte == SyntaxByte.dot {
                let length = index - segmentStart
                guard length >= 1 else { return .failure("has an empty segment") }
                guard length <= 63 else { return .failure("has a segment longer than 63 characters") }
                guard bytes[segmentStart] != SyntaxByte.hyphen, bytes[index - 1] != SyntaxByte.hyphen else {
                    return .failure("has a segment that starts or ends with a hyphen")
                }
                segmentCount += 1
                lastSegmentStart = segmentStart
                segmentStart = index + 1
                sawHyphenInCurrent = false
            } else {
                guard SyntaxByte.matchesMask(byte, lo: SyntaxByte.nsidCharLo, hi: SyntaxByte.nsidCharHi) else {
                    return .failure("contains a character outside A-Z a-z 0-9 . -")
                }
                if byte == SyntaxByte.hyphen {
                    sawHyphenInCurrent = true
                }
            }
            index += 1
        }

        let finalLength = count - segmentStart
        guard finalLength >= 1 else { return .failure("has an empty segment") }
        guard finalLength <= 63 else { return .failure("has a segment longer than 63 characters") }
        guard bytes[segmentStart] != SyntaxByte.hyphen, bytes[count - 1] != SyntaxByte.hyphen else {
            return .failure("has a segment that starts or ends with a hyphen")
        }
        segmentCount += 1
        lastSegmentStart = segmentStart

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
        guard !sawHyphenInCurrent else {
            return .failure("name segment must contain only letters and digits")
        }
        return .success(lastSegmentStart - 1)
    }

    @inline(__always)
    public static func nsidFailureBytes(_ bytes: Span<UInt8>) -> String? {
        switch validateNSIDBytes(bytes) {
        case .success: return nil
        case let .failure(f): return f.reason
        }
    }

    public static func nsidFailure(_ nsid: String) -> String? {
        withSyntaxSpan(nsid, nsidFailureBytes)
    }

    // MARK: Record key

    /// https://atproto.com/specs/record-key — "Record Key Syntax".
    @inline(__always)
    public static func recordKeyFailureBytes(_ bytes: Span<UInt8>) -> String? {
        let count = bytes.count
        guard count >= 1 else { return "is empty" }
        guard count <= 512 else { return "longer than 512 characters" }
        if count >= 16 {
            let simdOk = bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var pos = 0
                let limit = count - 16
                while pos <= limit {
                    if !SyntaxByte.isAlnum16(SyntaxByte.loadSIMD16(base, at: pos)) {
                        return false
                    }
                    pos += 16
                }
                if pos < count {
                    return SyntaxByte.isAlnum16(SyntaxByte.loadSIMD16(base, at: limit))
                }
                return true
            }
            if simdOk {
                return nil
            }
        }
        for idx in 0 ..< count {
            if !SyntaxByte.matchesMask(bytes[idx], lo: SyntaxByte.rkeyCharLo, hi: SyntaxByte.rkeyCharHi) {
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

    public static func recordKeyFailure(_ key: String) -> String? {
        withSyntaxSpan(key, recordKeyFailureBytes)
    }

    // MARK: TID

    /// The base32-sortable alphabet, in value order.
    public static let tidAlphabet: [UInt8] = Array("234567abcdefghijklmnopqrstuvwxyz".utf8)

    /// Value of one base32-sortable character, or `nil` if the byte is outside the alphabet.
    @inline(__always)
    public static func tidDigit(_ byte: UInt8) -> UInt64? {
        if (byte &- 0x61) <= 25 {
            return UInt64(byte &- 0x61 &+ 6)
        }
        if (byte &- 0x32) <= 5 {
            return UInt64(byte &- 0x32)
        }
        return nil
    }

    /// https://atproto.com/specs/tid — "TID Syntax". Returns the decoded 64-bit value.
    @inline(__always)
    public static func tidValueBytes(_ bytes: Span<UInt8>) -> Result<UInt64, SyntaxFailure> {
        guard bytes.count == 13 else { return .failure("must be exactly 13 characters") }
        var value: UInt64 = 0
        for idx in 0 ..< 13 {
            guard let digit = tidDigit(bytes[idx]) else {
                return .failure("contains a character outside 234567abcdefghijklmnopqrstuvwxyz")
            }
            value = (value &<< 5) | digit
        }
        // 13 characters carry 65 bits, so the first may only use its low four.
        guard let first = tidDigit(bytes[0]), first < 16 else {
            return .failure("first character must be one of 234567abcdefghij")
        }
        return .success(value)
    }

    /// https://atproto.com/specs/tid — "TID Syntax". Returns the decoded 64-bit value.
    public static func tidValue(_ tid: String) -> Result<UInt64, SyntaxFailure> {
        withSyntaxSpan(tid, tidValueBytes)
    }

    /// Encodes a 64-bit value as 13 base32-sortable characters directly into small-string storage.
    public static func tidString(_ value: UInt64) -> String {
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
    @inline(__always)
    public static func cidFailureBytes(_ bytes: Span<UInt8>) -> String? {
        let count = bytes.count
        guard count >= 8 else { return "shorter than 8 characters" }
        guard count <= 256 else { return "longer than 256 characters" }
        if count >= 16 {
            let simdOk = bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var pos = 0
                let limit = count - 16
                while pos <= limit {
                    if !SyntaxByte.isAlnum16(SyntaxByte.loadSIMD16(base, at: pos)) {
                        return false
                    }
                    pos += 16
                }
                if pos < count {
                    return SyntaxByte.isAlnum16(SyntaxByte.loadSIMD16(base, at: limit))
                }
                return true
            }
            if simdOk {
                if count == 46, bytes[0] == 0x51, bytes[1] == 0x6D {
                    return "CIDv0 (\"Qm…\") is not supported"
                }
                return nil
            }
        }
        for idx in 0 ..< count {
            if !SyntaxByte.matchesMask(bytes[idx], lo: SyntaxByte.cidCharLo, hi: SyntaxByte.cidCharHi) {
                return "contains a character outside A-Z a-z 0-9 + ="
            }
        }
        if count == 46, bytes[0] == 0x51, bytes[1] == 0x6D {
            return "CIDv0 (\"Qm…\") is not supported"
        }
        return nil
    }

    public static func cidFailure(_ cid: String) -> String? {
        withSyntaxSpan(cid, cidFailureBytes)
    }

    // MARK: Generic URI

    /// Zero-copy `Span<UInt8>` check for Lexicon `uri` syntax.
    @inline(__always)
    public static func uriFailureBytes(_ bytes: Span<UInt8>) -> URISpanCheckResult {
        let count = bytes.count
        guard count <= 8192 else { return .invalid("longer than 8192 bytes") }
        guard count > 0, SyntaxByte.isAlpha(bytes[0]) else {
            return .invalid("must start with a scheme (a letter, then letters, digits, \"+\", \"-\" or \".\")")
        }
        var idx = 1
        // Fast path for "https://" (the vast majority of URIs in Bluesky feeds/profiles).
        if count >= 9,
           bytes[0] == 0x68, bytes[1] == 0x74, bytes[2] == 0x74, bytes[3] == 0x70,
           bytes[4] == 0x73, bytes[5] == 0x3A, bytes[6] == 0x2F, bytes[7] == 0x2F
        {
            idx = 6
        } else {
            while idx < count, bytes[idx] != SyntaxByte.colon {
                guard SyntaxByte.matchesMask(bytes[idx], lo: SyntaxByte.uriSchemeLo, hi: SyntaxByte.uriSchemeHi) else {
                    return .invalid("scheme contains a character other than a letter, digit, \"+\", \"-\" or \".\"")
                }
                idx += 1
            }
            guard idx < count else { return .invalid("has no scheme") }
            idx += 1 // past ':'
        }

        let remStart = idx
        var afterScheme = remStart
        if count - afterScheme >= 2, bytes[afterScheme] == SyntaxByte.slash, bytes[afterScheme + 1] == SyntaxByte.slash {
            afterScheme += 2
        }
        guard afterScheme < count else { return .invalid("has nothing after the scheme") }

        let remLen = count - remStart
        if remLen >= 16 {
            let simdOk = bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var pos = remStart
                let limit = count - 16
                while pos <= limit {
                    if !SyntaxByte.isURIPrintableASCII16(SyntaxByte.loadSIMD16(base, at: pos)) {
                        return false
                    }
                    pos += 16
                }
                if pos < count {
                    return SyntaxByte.isURIPrintableASCII16(SyntaxByte.loadSIMD16(base, at: limit))
                }
                return true
            }
            if simdOk {
                return .valid
            }
        }

        while idx < count {
            let b = bytes[idx]
            if b <= 0x20 || b == 0x7F {
                return .invalid("contains whitespace or a control character")
            }
            if b >= 0x80 {
                return .needsScalarFallback
            }
            idx += 1
        }
        return .valid
    }

    public static func uriFailureScalarFallback(_ uri: String) -> String? {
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

    /// Syntax-level check for the Lexicon `uri` string format: an RFC 3986 scheme,
    /// a colon, and a non-empty remainder with no whitespace or control
    /// characters, at most 8 KB in total.
    public static func uriFailure(_ uri: String) -> String? {
        switch withSyntaxSpan(uri, uriFailureBytes) {
        case .valid:
            return nil
        case let .invalid(reason):
            return reason
        case .needsScalarFallback:
            return uriFailureScalarFallback(uri)
        }
    }
}
