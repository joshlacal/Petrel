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
    /// Allocation-free `Bool` validator directly over `Span<UInt8>`.
    @inlinable
    public static func isValidDIDBytes(_ bytes: Span<UInt8>) -> Bool {
        let count = bytes.count
        // Minimum valid DID is "did:a:b" (7 bytes); maximum is 2048 bytes.
        guard count >= 7 && count <= 2048 else { return false }
        guard bytes[0] == 0x64, bytes[1] == 0x69, bytes[2] == 0x64, bytes[3] == 0x3A else {
            return false
        }

        var index = 4
        // Fast check for 3-letter methods ("plc:", "web:", "key:")
        if count >= 9, bytes[7] == 0x3A,
           SyntaxByte.isLower(bytes[4]), SyntaxByte.isLower(bytes[5]), SyntaxByte.isLower(bytes[6])
        {
            index = 8
        } else {
            while index < count, SyntaxByte.isLower(bytes[index]) {
                index &+= 1
            }
            guard index > 4, index < count, bytes[index] == 0x3A else { return false }
            index &+= 1
            guard index < count else { return false }
        }

        let bodyLen = count &- index
        if bodyLen >= 16 {
            let simdOk = bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var pos = index
                let limit = count &- 16
                while pos <= limit {
                    if !SyntaxByte.isLowerOrDigit16(SyntaxByte.loadSIMD16(base, at: pos)) {
                        return false
                    }
                    pos &+= 16
                }
                if pos < count {
                    return SyntaxByte.isLowerOrDigit16(SyntaxByte.loadSIMD16(base, at: limit))
                }
                return true
            }
            if simdOk {
                return true
            }
        }

        while index < count {
            let byte = bytes[index]
            if byte != 0x3A && !SyntaxByte.isDIDBodyNoCol(byte) {
                return false
            }
            index &+= 1
        }

        let last = bytes[count &- 1]
        return last != 0x3A && last != 0x25
    }

    @inlinable
    public static func isValidDID(_ did: String) -> Bool {
        withSyntaxSpan(did) { isValidDIDBytes($0) }
    }

    @inlinable
    public static func isValidATIdentifierBytes(_ bytes: Span<UInt8>) -> Bool {
        if bytes.count >= 4,
           bytes[0] == 0x64, bytes[1] == 0x69, bytes[2] == 0x64, bytes[3] == 0x3A
        {
            return isValidDIDBytes(bytes)
        }
        return isValidHandleBytes(bytes)
    }

    @inlinable
    public static func isValidATIdentifier(_ string: String) -> Bool {
        withSyntaxSpan(string) { isValidATIdentifierBytes($0) }
    }

    /// https://atproto.com/specs/did — "DID Identifier Syntax".
    /// Validates DID bytes and returns `(methodEnd, secondColon)` offsets on success.
    @inlinable
    public static func parseDIDOffsets(_ bytes: Span<UInt8>) -> Result<(methodEnd: Int, secondColon: Int), SyntaxFailure> {
        let count = bytes.count
        guard count <= 2048 else { return .failure("longer than 2048 characters") }
        guard count >= 4, bytes[0] == 0x64, bytes[1] == 0x69, bytes[2] == 0x64,
              bytes[3] == 0x3A
        else {
            return .failure("must start with lowercase \"did:\"")
        }

        var index = 4
        // Fast check for 3-letter methods ("plc:", "web:", "key:")
        if count >= 8, bytes[7] == 0x3A,
           SyntaxByte.isLower(bytes[4]), SyntaxByte.isLower(bytes[5]), SyntaxByte.isLower(bytes[6])
        {
            index = 7
        } else {
            while index < count, SyntaxByte.isLower(bytes[index]) {
                index &+= 1
            }
            guard index > 4 else { return .failure("method must be one or more lowercase letters") }
            guard index < count, bytes[index] == 0x3A else {
                return .failure("method must be lowercase letters followed by \":\"")
            }
        }
        let methodEnd = index
        index &+= 1
        guard index < count else { return .failure("method-specific identifier is empty") }

        let bodyLen = count &- index
        if bodyLen >= 16 {
            let simdOk = bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var pos = index
                let limit = count &- 16
                while pos <= limit {
                    if !SyntaxByte.isLowerOrDigit16(SyntaxByte.loadSIMD16(base, at: pos)) {
                        return false
                    }
                    pos &+= 16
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
            if byte == 0x3A {
                if secondColon == -1 { secondColon = index }
            } else {
                guard SyntaxByte.isDIDBodyNoCol(byte) else {
                    return .failure("contains a character outside A-Z a-z 0-9 . _ : % -")
                }
            }
            index &+= 1
        }

        let last = bytes[count &- 1]
        guard last != 0x3A, last != 0x25 else {
            return .failure("must not end in \":\" or \"%\"")
        }
        return .success((methodEnd, secondColon))
    }

    @inlinable
    public static func didFailureBytes(_ bytes: Span<UInt8>) -> String? {
        switch parseDIDOffsets(bytes) {
        case .success: return nil
        case let .failure(f): return f.reason
        }
    }

    @inlinable
    public static func didFailure(_ did: String) -> String? {
        withSyntaxSpan(did) { didFailureBytes($0) }
    }

    // MARK: Handle

    /// https://atproto.com/specs/handle — "Handle Identifier Syntax".
    /// Allocation-free `Bool` validator directly over `Span<UInt8>`.
    @inlinable
    public static func isValidHandleBytes(_ bytes: Span<UInt8>) -> Bool {
        let count = bytes.count
        // Minimum valid handle is "a.b" (3 bytes); maximum is 253 bytes.
        guard count >= 3 && count <= 253 else { return false }

        var labelCount = 0
        var labelStart = 0
        var index = 0

        if count >= 16 {
            let (newIdx, newStart, newCount, ok) = bytes.withUnsafeBufferPointer { buf -> (Int, Int, Int, Bool) in
                guard let base = buf.baseAddress else { return (0, 0, 0, true) }
                var pos = 0
                var lStart = 0
                var lCount = 0
                let limit = count &- 16
                let dotVec = SIMD16<UInt8>(repeating: 0x2E)
                while pos <= limit {
                    let vec = SyntaxByte.loadSIMD16(base, at: pos)
                    guard SyntaxByte.isHandleOrDot16(vec) else { return (pos, lStart, lCount, false) }
                    var dotMask = SyntaxByte.bitmask16(vec .== dotVec)
                    while dotMask != 0 {
                        let dotPos = pos &+ dotMask.trailingZeroBitCount
                        let length = dotPos &- lStart
                        guard length >= 1 && length <= 63 else { return (pos, lStart, lCount, false) }
                        guard base[lStart] != 0x2D && base[dotPos &- 1] != 0x2D else {
                            return (pos, lStart, lCount, false)
                        }
                        lCount &+= 1
                        lStart = dotPos &+ 1
                        dotMask &= dotMask &- 1
                    }
                    pos &+= 16
                }
                return (pos, lStart, lCount, true)
            }
            if !ok { return false }
            index = newIdx
            labelStart = newStart
            labelCount = newCount
        }

        while index < count {
            let byte = bytes[index]
            if byte == 0x2E {
                let length = index &- labelStart
                guard length >= 1 && length <= 63 else { return false }
                guard bytes[labelStart] != 0x2D && bytes[index &- 1] != 0x2D else { return false }
                labelCount &+= 1
                labelStart = index &+ 1
            } else if !SyntaxByte.isNSIDChar(byte) {
                return false
            }
            index &+= 1
        }

        let finalLength = count &- labelStart
        guard finalLength >= 1 && finalLength <= 63 else { return false }
        guard bytes[labelStart] != 0x2D && bytes[count &- 1] != 0x2D else { return false }
        return labelCount >= 1 && SyntaxByte.isAlpha(bytes[labelStart])
    }

    @inlinable
    public static func isValidHandle(_ handle: String) -> Bool {
        withSyntaxSpan(handle) { isValidHandleBytes($0) }
    }

    /// https://atproto.com/specs/handle — "Handle Identifier Syntax".
    /// Returns `hasUppercase` on success.
    @inlinable
    public static func validateHandleBytes(_ bytes: Span<UInt8>) -> Result<Bool, SyntaxFailure> {
        let count = bytes.count
        guard count > 0 else { return .failure("is empty") }
        guard count <= 253 else { return .failure("longer than 253 characters") }

        var labelCount = 0
        var labelStart = 0
        var hasUppercase = false
        var index = 0

        if count >= 16 {
            let (newIdx, newStart, newCount, simdErr) = bytes.withUnsafeBufferPointer { buf -> (Int, Int, Int, Int) in
                guard let base = buf.baseAddress else { return (0, 0, 0, 0) }
                var pos = 0
                var lStart = 0
                var lCount = 0
                let limit = count &- 16
                let dotVec = SIMD16<UInt8>(repeating: 0x2E)
                while pos <= limit {
                    let vec = SyntaxByte.loadSIMD16(base, at: pos)
                    guard SyntaxByte.isLowerHandleOrDot16(vec) else { return (pos, lStart, lCount, 0) }
                    var dotMask = SyntaxByte.bitmask16(vec .== dotVec)
                    while dotMask != 0 {
                        let dotPos = pos &+ dotMask.trailingZeroBitCount
                        let length = dotPos &- lStart
                        if length < 1 { return (pos, lStart, lCount, 1) }
                        if length > 63 { return (pos, lStart, lCount, 2) }
                        if base[lStart] == 0x2D || base[dotPos &- 1] == 0x2D {
                            return (pos, lStart, lCount, 3)
                        }
                        lCount &+= 1
                        lStart = dotPos &+ 1
                        dotMask &= dotMask &- 1
                    }
                    pos &+= 16
                }
                return (pos, lStart, lCount, 0)
            }
            if simdErr == 1 { return .failure("has an empty label") }
            if simdErr == 2 { return .failure("has a label longer than 63 characters") }
            if simdErr == 3 { return .failure("has a label that starts or ends with a hyphen") }
            index = newIdx
            labelStart = newStart
            labelCount = newCount
        }

        while index < count {
            let byte = bytes[index]
            if byte == 0x2E {
                let length = index &- labelStart
                guard length >= 1 else { return .failure("has an empty label") }
                guard length <= 63 else { return .failure("has a label longer than 63 characters") }
                guard bytes[labelStart] != 0x2D, bytes[index &- 1] != 0x2D else {
                    return .failure("has a label that starts or ends with a hyphen")
                }
                labelCount &+= 1
                labelStart = index &+ 1
            } else if SyntaxByte.isHandleLow(byte) {
                // fast lowercase/digit/hyphen path
            } else if SyntaxByte.isUpper(byte) {
                hasUppercase = true
            } else {
                return .failure("contains a character outside A-Z a-z 0-9 . -")
            }
            index &+= 1
        }

        let finalLength = count &- labelStart
        guard finalLength >= 1 else { return .failure("has an empty label") }
        guard finalLength <= 63 else { return .failure("has a label longer than 63 characters") }
        guard bytes[labelStart] != 0x2D, bytes[count &- 1] != 0x2D else {
            return .failure("has a label that starts or ends with a hyphen")
        }
        labelCount &+= 1

        guard labelCount >= 2 else { return .failure("needs at least two labels") }
        guard SyntaxByte.isAlpha(bytes[labelStart]) else {
            return .failure("top-level domain must start with a letter")
        }
        return .success(hasUppercase)
    }

    @inlinable
    public static func handleFailureBytes(_ bytes: Span<UInt8>) -> String? {
        switch validateHandleBytes(bytes) {
        case .success: return nil
        case let .failure(f): return f.reason
        }
    }

    @inlinable
    public static func handleFailure(_ handle: String) -> String? {
        withSyntaxSpan(handle) { handleFailureBytes($0) }
    }

    /// Lowercases ASCII uppercase letters (`A`–`Z`) only, matching `Handle` normalization.
    @inlinable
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
    /// Allocation-free `Bool` validator directly over `Span<UInt8>`.
    @inlinable
    public static func isValidNSIDBytes(_ bytes: Span<UInt8>) -> Bool {
        let count = bytes.count
        // Minimum valid NSID is "a.b.c" (5 bytes); maximum is 317 bytes.
        guard count >= 5 && count <= 317 else { return false }
        guard SyntaxByte.isAlpha(bytes[0]) else { return false }

        var segmentCount = 0
        var segmentStart = 0
        var sawHyphenInCurrent = false
        var index = 0

        if count >= 16 {
            let (newIdx, newStart, newCount, newSawHyphen, ok) = bytes.withUnsafeBufferPointer { buf -> (Int, Int, Int, Bool, Bool) in
                guard let base = buf.baseAddress else { return (0, 0, 0, false, true) }
                var pos = 0
                var sStart = 0
                var sCount = 0
                var sawHyphen = false
                let limit = count &- 16
                let dotVec = SIMD16<UInt8>(repeating: 0x2E)
                let hyphenVec = SIMD16<UInt8>(repeating: 0x2D)
                while pos <= limit {
                    let vec = SyntaxByte.loadSIMD16(base, at: pos)
                    guard SyntaxByte.isHandleOrDot16(vec) else { return (pos, sStart, sCount, sawHyphen, false) }
                    var dotMask = SyntaxByte.bitmask16(vec .== dotVec)
                    let hyphenMask = SyntaxByte.bitmask16(vec .== hyphenVec)
                    if dotMask == 0 {
                        if hyphenMask != 0 { sawHyphen = true }
                    } else {
                        var lastDotBit = 0
                        while dotMask != 0 {
                            let tz = dotMask.trailingZeroBitCount
                            lastDotBit = tz
                            let dotPos = pos &+ tz
                            let length = dotPos &- sStart
                            guard length >= 1 && length <= 63 else { return (pos, sStart, sCount, sawHyphen, false) }
                            guard base[sStart] != 0x2D && base[dotPos &- 1] != 0x2D else {
                                return (pos, sStart, sCount, sawHyphen, false)
                            }
                            sCount &+= 1
                            sStart = dotPos &+ 1
                            dotMask &= dotMask &- 1
                        }
                        sawHyphen = (UInt32(hyphenMask) &>> UInt32(lastDotBit &+ 1)) != 0
                    }
                    pos &+= 16
                }
                return (pos, sStart, sCount, sawHyphen, true)
            }
            if !ok { return false }
            index = newIdx
            segmentStart = newStart
            segmentCount = newCount
            sawHyphenInCurrent = newSawHyphen
        }

        while index < count {
            let byte = bytes[index]
            if byte == 0x2E {
                let length = index &- segmentStart
                guard length >= 1 && length <= 63 else { return false }
                guard bytes[segmentStart] != 0x2D && bytes[index &- 1] != 0x2D else { return false }
                segmentCount &+= 1
                segmentStart = index &+ 1
                sawHyphenInCurrent = false
            } else {
                guard SyntaxByte.isNSIDChar(byte) else { return false }
                if byte == 0x2D {
                    sawHyphenInCurrent = true
                }
            }
            index &+= 1
        }

        let finalLength = count &- segmentStart
        guard finalLength >= 1 && finalLength <= 63 else { return false }
        guard !sawHyphenInCurrent else { return false }
        return segmentCount >= 2 && SyntaxByte.isAlpha(bytes[segmentStart])
    }

    @inlinable
    public static func isValidNSID(_ nsid: String) -> Bool {
        withSyntaxSpan(nsid) { isValidNSIDBytes($0) }
    }

    /// https://atproto.com/specs/nsid — "NSID Syntax".
    /// Returns the byte offset of the last `.` separator on success.
    @inlinable
    public static func validateNSIDBytes(_ bytes: Span<UInt8>) -> Result<Int, SyntaxFailure> {
        let count = bytes.count
        guard count > 0 else { return .failure("is empty") }
        guard count <= 317 else { return .failure("longer than 317 characters") }

        var segmentCount = 0
        var segmentStart = 0
        var sawHyphenInCurrent = false
        var index = 0

        if count >= 16 {
            let (newIdx, newStart, newCount, newSawHyphen, simdErr) = bytes.withUnsafeBufferPointer { buf -> (Int, Int, Int, Bool, Int) in
                guard let base = buf.baseAddress else { return (0, 0, 0, false, 0) }
                var pos = 0
                var sStart = 0
                var sCount = 0
                var sawHyphen = false
                let limit = count &- 16
                let dotVec = SIMD16<UInt8>(repeating: 0x2E)
                let hyphenVec = SIMD16<UInt8>(repeating: 0x2D)
                while pos <= limit {
                    let vec = SyntaxByte.loadSIMD16(base, at: pos)
                    guard SyntaxByte.isHandleOrDot16(vec) else { return (pos, sStart, sCount, sawHyphen, 0) }
                    var dotMask = SyntaxByte.bitmask16(vec .== dotVec)
                    let hyphenMask = SyntaxByte.bitmask16(vec .== hyphenVec)
                    if dotMask == 0 {
                        if hyphenMask != 0 { sawHyphen = true }
                    } else {
                        var lastDotBit = 0
                        while dotMask != 0 {
                            let tz = dotMask.trailingZeroBitCount
                            lastDotBit = tz
                            let dotPos = pos &+ tz
                            let length = dotPos &- sStart
                            if length < 1 { return (pos, sStart, sCount, sawHyphen, 1) }
                            if length > 63 { return (pos, sStart, sCount, sawHyphen, 2) }
                            if base[sStart] == 0x2D || base[dotPos &- 1] == 0x2D {
                                return (pos, sStart, sCount, sawHyphen, 3)
                            }
                            sCount &+= 1
                            sStart = dotPos &+ 1
                            dotMask &= dotMask &- 1
                        }
                        sawHyphen = (UInt32(hyphenMask) &>> UInt32(lastDotBit &+ 1)) != 0
                    }
                    pos &+= 16
                }
                return (pos, sStart, sCount, sawHyphen, 0)
            }
            if simdErr == 1 { return .failure("has an empty segment") }
            if simdErr == 2 { return .failure("has a segment longer than 63 characters") }
            if simdErr == 3 { return .failure("has a segment that starts or ends with a hyphen") }
            index = newIdx
            segmentStart = newStart
            segmentCount = newCount
            sawHyphenInCurrent = newSawHyphen
        }

        while index < count {
            let byte = bytes[index]
            if byte == 0x2E {
                let length = index &- segmentStart
                guard length >= 1 else { return .failure("has an empty segment") }
                guard length <= 63 else { return .failure("has a segment longer than 63 characters") }
                guard bytes[segmentStart] != 0x2D, bytes[index &- 1] != 0x2D else {
                    return .failure("has a segment that starts or ends with a hyphen")
                }
                segmentCount &+= 1
                segmentStart = index &+ 1
                sawHyphenInCurrent = false
            } else {
                guard SyntaxByte.isNSIDChar(byte) else {
                    return .failure("contains a character outside A-Z a-z 0-9 . -")
                }
                if byte == 0x2D {
                    sawHyphenInCurrent = true
                }
            }
            index &+= 1
        }

        let finalLength = count &- segmentStart
        guard finalLength >= 1 else { return .failure("has an empty segment") }
        guard finalLength <= 63 else { return .failure("has a segment longer than 63 characters") }
        guard bytes[segmentStart] != 0x2D, bytes[count &- 1] != 0x2D else {
            return .failure("has a segment that starts or ends with a hyphen")
        }
        segmentCount &+= 1

        guard segmentCount >= 3 else { return .failure("needs at least three segments") }
        guard SyntaxByte.isAlpha(bytes[0]) else {
            return .failure("first segment must start with a letter")
        }
        // The specification text caps the domain authority at 253 characters, but
        // the official nsid_syntax_valid vectors include a 317-character NSID whose
        // authority is longer, and the reference implementation enforces only the
        // 317 total. The vectors are followed here.
        guard SyntaxByte.isAlpha(bytes[segmentStart]) else {
            return .failure("name segment must start with a letter")
        }
        guard !sawHyphenInCurrent else {
            return .failure("name segment must contain only letters and digits")
        }
        return .success(segmentStart &- 1)
    }

    @inlinable
    public static func nsidFailureBytes(_ bytes: Span<UInt8>) -> String? {
        switch validateNSIDBytes(bytes) {
        case .success: return nil
        case let .failure(f): return f.reason
        }
    }

    @inlinable
    public static func nsidFailure(_ nsid: String) -> String? {
        withSyntaxSpan(nsid) { nsidFailureBytes($0) }
    }

    // MARK: Record key

    /// https://atproto.com/specs/record-key — "Record Key Syntax".
    /// Allocation-free `Bool` validator directly over `Span<UInt8>`.
    @inlinable
    public static func isValidRecordKeyBytes(_ bytes: Span<UInt8>) -> Bool {
        let count = bytes.count
        guard count >= 1 && count <= 512 else { return false }
        if count >= 16 {
            return bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var pos = 0
                let limit = count &- 16
                while pos <= limit {
                    if !SyntaxByte.isRkeyChar16(SyntaxByte.loadSIMD16(base, at: pos)) {
                        return false
                    }
                    pos &+= 16
                }
                if pos < count {
                    return SyntaxByte.isRkeyChar16(SyntaxByte.loadSIMD16(base, at: limit))
                }
                return true
            }
        }
        if count >= 8 {
            return bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                return SyntaxByte.isRkeyChar8(SyntaxByte.loadSIMD8(base, at: 0))
                    && SyntaxByte.isRkeyChar8(SyntaxByte.loadSIMD8(base, at: count &- 8))
            }
        }
        if count <= 2 && bytes[0] == 0x2E && (count == 1 || bytes[1] == 0x2E) {
            return false
        }
        for idx in 0 ..< count {
            if !SyntaxByte.isRkeyChar(bytes[idx]) {
                return false
            }
        }
        return true
    }

    @inlinable
    public static func isValidRecordKey(_ key: String) -> Bool {
        withSyntaxSpan(key) { isValidRecordKeyBytes($0) }
    }

    /// https://atproto.com/specs/record-key — "Record Key Syntax".
    @inlinable
    public static func recordKeyFailureBytes(_ bytes: Span<UInt8>) -> String? {
        let count = bytes.count
        guard count >= 1 else { return "is empty" }
        guard count <= 512 else { return "longer than 512 characters" }
        if count >= 16 {
            let ok = bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var pos = 0
                let limit = count &- 16
                while pos <= limit {
                    if !SyntaxByte.isRkeyChar16(SyntaxByte.loadSIMD16(base, at: pos)) {
                        return false
                    }
                    pos &+= 16
                }
                if pos < count {
                    return SyntaxByte.isRkeyChar16(SyntaxByte.loadSIMD16(base, at: limit))
                }
                return true
            }
            return ok ? nil : "contains a character outside A-Z a-z 0-9 . - _ : ~"
        }
        if count >= 8 {
            let ok = bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                return SyntaxByte.isRkeyChar8(SyntaxByte.loadSIMD8(base, at: 0))
                    && SyntaxByte.isRkeyChar8(SyntaxByte.loadSIMD8(base, at: count &- 8))
            }
            return ok ? nil : "contains a character outside A-Z a-z 0-9 . - _ : ~"
        }
        for idx in 0 ..< count {
            if !SyntaxByte.isRkeyChar(bytes[idx]) {
                return "contains a character outside A-Z a-z 0-9 . - _ : ~"
            }
        }
        if count <= 2 && bytes[0] == 0x2E && (count == 1 || bytes[1] == 0x2E) {
            return "must not be \".\" or \"..\""
        }
        return nil
    }

    @inlinable
    public static func recordKeyFailure(_ key: String) -> String? {
        withSyntaxSpan(key) { recordKeyFailureBytes($0) }
    }

    // MARK: TID

    /// The base32-sortable alphabet, in value order.
    public static let tidAlphabet: [UInt8] = Array("234567abcdefghijklmnopqrstuvwxyz".utf8)

    /// Value of one base32-sortable character, or `nil` if the byte is outside the alphabet.
    @inline(__always)
    @inlinable
    public static func tidDigit(_ byte: UInt8) -> UInt64? {
        if (byte &- 0x61) <= 25 {
            return UInt64(byte &- 0x61 &+ 6)
        }
        if (byte &- 0x32) <= 5 {
            return UInt64(byte &- 0x32)
        }
        return nil
    }

    /// https://atproto.com/specs/tid — "TID Syntax".
    /// Allocation-free `Bool` validator directly over `Span<UInt8>`.
    @inline(__always)
    @inlinable
    public static func isValidTIDBytes(_ bytes: Span<UInt8>) -> Bool {
        guard bytes.count == 13 else { return false }
        let b0 = bytes[0]
        // First character must be in 234567ab (top bit of the 64-bit value is 0).
        guard (b0 &- 0x32) <= 5 || (b0 &- 0x61) <= 1 else { return false }
        for idx in 1 ..< 13 {
            let b = bytes[idx]
            guard (b &- 0x61) <= 25 || (b &- 0x32) <= 5 else { return false }
        }
        return true
    }

    @inline(__always)
    @inlinable
    public static func isValidTID(_ tid: String) -> Bool {
        withSyntaxSpan(tid) { isValidTIDBytes($0) }
    }

    /// https://atproto.com/specs/tid — "TID Syntax". Returns the decoded 64-bit value.
    @inlinable
    public static func tidValueBytes(_ bytes: Span<UInt8>) -> Result<UInt64, SyntaxFailure> {
        guard bytes.count == 13 else { return .failure("must be exactly 13 characters") }
        guard let first = tidDigit(bytes[0]) else {
            return .failure("contains a character outside 234567abcdefghijklmnopqrstuvwxyz")
        }
        var value: UInt64 = first
        for idx in 1 ..< 13 {
            guard let digit = tidDigit(bytes[idx]) else {
                return .failure("contains a character outside 234567abcdefghijklmnopqrstuvwxyz")
            }
            value = (value &<< 5) | digit
        }
        // 13 characters carry 65 bits; the top bit must be 0, so the first digit is < 8.
        guard first < 8 else {
            return .failure("first character must be one of 234567ab")
        }
        return .success(value)
    }

    /// https://atproto.com/specs/tid — "TID Syntax". Returns the decoded 64-bit value.
    @inlinable
    public static func tidValue(_ tid: String) -> Result<UInt64, SyntaxFailure> {
        withSyntaxSpan(tid) { tidValueBytes($0) }
    }

    /// Encodes a 64-bit value as 13 base32-sortable characters directly into small-string storage.
    @inlinable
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

    /// Allocation-free `Bool` validator for the Lexicon `cid` string format.
    @inlinable
    public static func isValidCIDBytes(_ bytes: Span<UInt8>) -> Bool {
        let count = bytes.count
        guard count >= 8 && count <= 256 else { return false }
        if count == 46 && bytes[0] == 0x51 && bytes[1] == 0x6D {
            return false
        }
        if count >= 16 {
            let simdOk = bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var pos = 0
                let limit = count &- 16
                while pos <= limit {
                    if !SyntaxByte.isAlnum16(SyntaxByte.loadSIMD16(base, at: pos)) {
                        return false
                    }
                    pos &+= 16
                }
                if pos < count {
                    return SyntaxByte.isAlnum16(SyntaxByte.loadSIMD16(base, at: limit))
                }
                return true
            }
            if simdOk {
                return true
            }
        }
        for idx in 0 ..< count {
            if !SyntaxByte.isCIDChar(bytes[idx]) {
                return false
            }
        }
        return true
    }

    @inlinable
    public static func isValidCID(_ cid: String) -> Bool {
        withSyntaxSpan(cid) { isValidCIDBytes($0) }
    }

    /// Syntax-level check for the Lexicon `cid` string format, matching the
    /// official `cid_syntax_*` vectors: 8–256 characters from `A-Z a-z 0-9 + =`,
    /// and not a CIDv0 (`Qm…`, 46 base58btc characters).
    @inlinable
    public static func cidFailureBytes(_ bytes: Span<UInt8>) -> String? {
        let count = bytes.count
        guard count >= 8 else { return "shorter than 8 characters" }
        guard count <= 256 else { return "longer than 256 characters" }
        if count >= 16 {
            let simdOk = bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var pos = 0
                let limit = count &- 16
                while pos <= limit {
                    if !SyntaxByte.isAlnum16(SyntaxByte.loadSIMD16(base, at: pos)) {
                        return false
                    }
                    pos &+= 16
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
            if !SyntaxByte.isCIDChar(bytes[idx]) {
                return "contains a character outside A-Z a-z 0-9 + ="
            }
        }
        if count == 46, bytes[0] == 0x51, bytes[1] == 0x6D {
            return "CIDv0 (\"Qm…\") is not supported"
        }
        return nil
    }

    @inlinable
    public static func cidFailure(_ cid: String) -> String? {
        withSyntaxSpan(cid) { cidFailureBytes($0) }
    }

    // MARK: Generic URI

    /// Compact ASCII-only check: returns `1` = valid, `0` = invalid, `-1` = needs non-ASCII scalar fallback.
    @inlinable
    internal static func _isValidURIAsciiBytes(_ bytes: Span<UInt8>) -> Int8 {
        let count = bytes.count
        // Shortest valid URI is "a:b" (3 bytes); maximum is 8192 bytes.
        guard count >= 3 && count <= 8192 else { return 0 }
        guard SyntaxByte.isAlpha(bytes[0]) else { return 0 }

        var idx = 1
        // Fast path for "https://" (the vast majority of URIs in Bluesky feeds/profiles).
        if count >= 9,
           bytes[0] == 0x68, bytes[1] == 0x74, bytes[2] == 0x74, bytes[3] == 0x70,
           bytes[4] == 0x73, bytes[5] == 0x3A, bytes[6] == 0x2F, bytes[7] == 0x2F
        {
            idx = 6
        } else {
            while idx < count, bytes[idx] != 0x3A {
                guard SyntaxByte.isURISchemeChar(bytes[idx]) else { return 0 }
                idx &+= 1
            }
            guard idx < count else { return 0 }
            idx &+= 1 // past ':'
            var afterScheme = idx
            if count &- afterScheme >= 2, bytes[afterScheme] == 0x2F, bytes[afterScheme &+ 1] == 0x2F {
                afterScheme &+= 2
            }
            guard afterScheme < count else { return 0 }
        }

        let remStart = idx
        let remLen = count &- remStart
        if remLen >= 16 {
            let simdOk = bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var pos = remStart
                let limit = count &- 16
                while pos <= limit {
                    if !SyntaxByte.isURIPrintableASCII16(SyntaxByte.loadSIMD16(base, at: pos)) {
                        return false
                    }
                    pos &+= 16
                }
                if pos < count {
                    return SyntaxByte.isURIPrintableASCII16(SyntaxByte.loadSIMD16(base, at: limit))
                }
                return true
            }
            if simdOk {
                return 1
            }
        }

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
    internal static func _isValidURIScalarFallbackBytes(_ bytes: Span<UInt8>) -> Bool {
        let uri = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        return uriFailureScalarFallback(uri) == nil
    }

    /// Allocation-free `Bool` validator directly over `Span<UInt8>` (allocates only for rare non-ASCII URIs).
    @inlinable
    public static func isValidURIBytes(_ bytes: Span<UInt8>) -> Bool {
        let rc = _isValidURIAsciiBytes(bytes)
        if rc > 0 { return true }
        if rc == 0 { return false }
        return _isValidURIScalarFallbackBytes(bytes)
    }

    /// Allocation-free `Bool` validator for the Lexicon `uri` string format.
    @inlinable
    public static func isValidURI(_ uri: String) -> Bool {
        let rc = withSyntaxSpan(uri) { _isValidURIAsciiBytes($0) }
        if rc > 0 { return true }
        if rc == 0 { return false }
        return uriFailureScalarFallback(uri) == nil
    }

    /// Zero-copy `Span<UInt8>` check for Lexicon `uri` syntax.
    @inlinable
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
            while idx < count, bytes[idx] != 0x3A {
                guard SyntaxByte.isURISchemeChar(bytes[idx]) else {
                    return .invalid("scheme contains a character other than a letter, digit, \"+\", \"-\" or \".\"")
                }
                idx &+= 1
            }
            guard idx < count else { return .invalid("has no scheme") }
            idx &+= 1 // past ':'
        }

        let remStart = idx
        var afterScheme = remStart
        if count &- afterScheme >= 2, bytes[afterScheme] == 0x2F, bytes[afterScheme &+ 1] == 0x2F {
            afterScheme &+= 2
        }
        guard afterScheme < count else { return .invalid("has nothing after the scheme") }

        let remLen = count &- remStart
        if remLen >= 16 {
            let simdOk = bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                var pos = remStart
                let limit = count &- 16
                while pos <= limit {
                    if !SyntaxByte.isURIPrintableASCII16(SyntaxByte.loadSIMD16(base, at: pos)) {
                        return false
                    }
                    pos &+= 16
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
            idx &+= 1
        }
        return .valid
    }

    @inline(never)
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
    @inlinable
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
