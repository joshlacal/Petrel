//
//  LanguageTagSyntax.swift
//
//  RFC 5646 (BCP 47) language tag validator and component parser, shared
//  between Petrel's LanguageTag/LanguageCodeContainer and PetrelMacrosPlugin.
//

import Foundation

public enum LanguageTagSyntax {
    public struct ParsedComponents: Sendable, Equatable {
        public let rawValue: String
        public let language: String?
        public let extendedLanguages: [String]
        public let script: String?
        public let region: String?
        public let variants: [String]
        public let extensions: [String]
        public let privateUse: String?
        public let isGrandfathered: Bool

        @inlinable
        public init(
            rawValue: String,
            language: String? = nil,
            extendedLanguages: [String] = [],
            script: String? = nil,
            region: String? = nil,
            variants: [String] = [],
            extensions: [String] = [],
            privateUse: String? = nil,
            isGrandfathered: Bool = false
        ) {
            self.rawValue = rawValue
            self.language = language
            self.extendedLanguages = extendedLanguages
            self.script = script
            self.region = region
            self.variants = variants
            self.extensions = extensions
            self.privateUse = privateUse
            self.isGrandfathered = isGrandfathered
        }
    }

    public struct Parsed: Sendable, Equatable {
        public let components: ParsedComponents
        /// Why a well-formed tag is still rejected by the strict level, if it is.
        public let strictFailure: String?

        @inlinable
        public init(components: ParsedComponents, strictFailure: String?) {
            self.components = components
            self.strictFailure = strictFailure
        }
    }

    /// Validation policy for BCP 47 language tags.
    public enum Policy: Sendable, Equatable {
        /// Strict ATProto BCP 47 validity (`LanguageTag.isValid`): case-insensitive
        /// grandfathered tags, 2–3 lowercase primary subtag, and rejects repeated
        /// variants or repeated extension singletons.
        case strict
        /// Existing Lexicon `language` format compatibility mode: exact canonical-case
        /// grandfathered tags, 2–3 lowercase primary subtag (or `x`/`X` private-use),
        /// and accepts well-formed tags with repeated variants or extension singletons.
        case lexicon
        /// Pure RFC 5646 §2.1 well-formedness (`isWellFormed`): case-insensitive
        /// grandfathered tags, 2–8 ASCII letter primary subtag (any case), and allows
        /// repeated variants or extension singletons.
        case wellFormed
    }

    /// Zero-allocation `Span<UInt8>` check for RFC 5646 §2.1 well-formedness.
    @inlinable
    public static func isWellFormedBytes(_ bytes: Span<UInt8>) -> Bool {
        validateBytes(bytes, policy: .wellFormed)
    }

    /// Zero-allocation `Span<UInt8>` check for strict ATProto BCP 47 validity.
    @inlinable
    public static func isValidBytes(_ bytes: Span<UInt8>) -> Bool {
        validateBytes(bytes, policy: .strict)
    }

    /// Zero-allocation `Span<UInt8>` check under an explicit validation policy.
    @inlinable
    public static func isValidBytes(_ bytes: Span<UInt8>, policy: Policy) -> Bool {
        validateBytes(bytes, policy: policy)
    }

    @inlinable
    public static func isWellFormed(_ string: String) -> Bool {
        withSyntaxSpan(string) { isWellFormedBytes($0) }
    }

    @inlinable
    public static func isValid(_ string: String) -> Bool {
        withSyntaxSpan(string) { isValidBytes($0, policy: .strict) }
    }

    @inlinable
    public static func isValid(_ string: String, policy: Policy) -> Bool {
        withSyntaxSpan(string) { isValidBytes($0, policy: policy) }
    }

    @inline(never)
    private static func matchesASCII(_ bytes: Span<UInt8>, _ literal: StaticString, caseSensitive: Bool) -> Bool {
        let count = bytes.count
        guard count == literal.utf8CodeUnitCount else { return false }
        let ptr = literal.utf8Start
        if caseSensitive {
            for i in 0 ..< count where bytes[i] != ptr[i] {
                return false
            }
            return true
        }
        for i in 0 ..< count {
            let b = bytes[i]
            let p = ptr[i]
            let lb = ((b &- 0x41) <= 25) ? (b &+ 32) : b
            let lp = ((p &- 0x41) <= 25) ? (p &+ 32) : p
            if lb != lp { return false }
        }
        return true
    }

    @inline(never)
    private static func isGrandfatheredBytes(_ bytes: Span<UInt8>, caseSensitive: Bool = false) -> Bool {
        let count = bytes.count
        guard count >= 5 && count <= 11 else { return false }
        let firstLower = bytes[0] | 0x20
        switch firstLower {
        case 0x61: // 'a'
            return count == 10 && matchesASCII(bytes, "art-lojban", caseSensitive: caseSensitive)
        case 0x63: // 'c'
            return count == 11 && matchesASCII(bytes, "cel-gaulish", caseSensitive: caseSensitive)
        case 0x65: // 'e'
            return count == 9 && matchesASCII(bytes, "en-GB-oed", caseSensitive: caseSensitive)
        case 0x69: // 'i'
            switch count {
            case 5:
                return matchesASCII(bytes, "i-ami", caseSensitive: caseSensitive)
                    || matchesASCII(bytes, "i-bnn", caseSensitive: caseSensitive)
                    || matchesASCII(bytes, "i-hak", caseSensitive: caseSensitive)
                    || matchesASCII(bytes, "i-lux", caseSensitive: caseSensitive)
                    || matchesASCII(bytes, "i-pwn", caseSensitive: caseSensitive)
                    || matchesASCII(bytes, "i-tao", caseSensitive: caseSensitive)
                    || matchesASCII(bytes, "i-tay", caseSensitive: caseSensitive)
                    || matchesASCII(bytes, "i-tsu", caseSensitive: caseSensitive)
            case 7:
                return matchesASCII(bytes, "i-mingo", caseSensitive: caseSensitive)
            case 8:
                return matchesASCII(bytes, "i-navajo", caseSensitive: caseSensitive)
            case 9:
                return matchesASCII(bytes, "i-default", caseSensitive: caseSensitive)
                    || matchesASCII(bytes, "i-klingon", caseSensitive: caseSensitive)
            case 10:
                return matchesASCII(bytes, "i-enochian", caseSensitive: caseSensitive)
            default:
                return false
            }
        case 0x6E: // 'n'
            return count == 6 && (
                matchesASCII(bytes, "no-bok", caseSensitive: caseSensitive)
                    || matchesASCII(bytes, "no-nyn", caseSensitive: caseSensitive)
            )
        case 0x73: // 's'
            return count == 9 && (
                matchesASCII(bytes, "sgn-BE-FR", caseSensitive: caseSensitive)
                    || matchesASCII(bytes, "sgn-BE-NL", caseSensitive: caseSensitive)
                    || matchesASCII(bytes, "sgn-CH-DE", caseSensitive: caseSensitive)
            )
        case 0x7A: // 'z'
            switch count {
            case 6:
                return matchesASCII(bytes, "zh-min", caseSensitive: caseSensitive)
            case 8:
                return matchesASCII(bytes, "zh-guoyu", caseSensitive: caseSensitive)
                    || matchesASCII(bytes, "zh-hakka", caseSensitive: caseSensitive)
                    || matchesASCII(bytes, "zh-xiang", caseSensitive: caseSensitive)
            case 10:
                return matchesASCII(bytes, "zh-min-nan", caseSensitive: caseSensitive)
            default:
                return false
            }
        default:
            return false
        }
    }

    @inline(__always)
    private static func singletonBit(_ byte: UInt8) -> UInt64 {
        let lower = ((byte &- 0x41) <= 25) ? (byte &+ 32) : byte
        if (lower &- 0x30) <= 9 {
            return 1 &<< UInt64(lower &- 0x30)
        }
        return 1 &<< UInt64((lower &- 0x61) &+ 10)
    }

    @inline(__always)
    private static func equalCaseInsensitive(
        _ bytes: Span<UInt8>,
        _ aStart: Int, _ aLen: Int,
        _ bStart: Int, _ bLen: Int
    ) -> Bool {
        if aLen != bLen { return false }
        for i in 0 ..< aLen {
            let ca = bytes[aStart &+ i]
            let cb = bytes[bStart &+ i]
            let la = ((ca &- 0x41) <= 25) ? (ca &+ 32) : ca
            let lb = ((cb &- 0x41) <= 25) ? (cb &+ 32) : cb
            if la != lb { return false }
        }
        return true
    }

    @inlinable
    internal static func validateBytes(_ bytes: Span<UInt8>, policy: Policy) -> Bool {
        let count = bytes.count
        guard count >= 2 else { return false }
        let restrictPrimary = policy != .wellFormed

        // Fast path 1: single primary language subtag (no hyphens), e.g. "en", "ja", "pt".
        if count <= 8 {
            if restrictPrimary {
                if count == 2 {
                    if SyntaxByte.isLower(bytes[0]) && SyntaxByte.isLower(bytes[1]) {
                        return true
                    }
                } else if count == 3 {
                    if SyntaxByte.isLower(bytes[0]) && SyntaxByte.isLower(bytes[1]) && SyntaxByte.isLower(bytes[2]) {
                        return true
                    }
                }
            } else {
                var allAlpha = true
                for i in 0 ..< count {
                    if !SyntaxByte.isAlpha(bytes[i]) {
                        allAlpha = false
                        break
                    }
                }
                if allAlpha { return true }
            }
        }

        // Fast path 2: common 2-subtag tags like "en-US", "pt-BR", "zh-Hans", "es-419".
        if count >= 5 && count <= 8 && (bytes[2] == 0x2D || bytes[3] == 0x2D) {
            let hyphenIdx = bytes[2] == 0x2D ? 2 : 3
            let restStart = hyphenIdx &+ 1
            let restLen = count &- restStart
            if restLen == 2 || restLen == 3 || restLen == 4 {
                var primaryOK = true
                for i in 0 ..< hyphenIdx {
                    if restrictPrimary ? !SyntaxByte.isLower(bytes[i]) : !SyntaxByte.isAlpha(bytes[i]) {
                        primaryOK = false
                        break
                    }
                }
                if primaryOK {
                    if restLen == 2 || restLen == 4 {
                        // Region (2 alpha) or Script (4 alpha)
                        var allAlpha = true
                        for i in restStart ..< count where !SyntaxByte.isAlpha(bytes[i]) {
                            allAlpha = false
                            break
                        }
                        if allAlpha { return true }
                    } else {
                        // Region (3 digits) or extlang (3 alpha)
                        var allAlpha = true
                        var allDigit = true
                        for i in restStart ..< count {
                            let b = bytes[i]
                            if !SyntaxByte.isAlpha(b) { allAlpha = false }
                            if !SyntaxByte.isDigit(b) { allDigit = false }
                        }
                        if allAlpha || allDigit { return true }
                    }
                }
            }
        }

        return validateFullRFC5646(bytes, policy: policy)
    }

    private static func matchesFallbackPolicy(_ bytes: Span<UInt8>, policy: Policy) -> Bool {
        let s = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        switch parse(s) {
        case let .success(parsed):
            switch policy {
            case .wellFormed:
                return true
            case .strict:
                return parsed.strictFailure == nil
            case .lexicon:
                if parsed.components.isGrandfathered {
                    return isGrandfatheredBytes(bytes, caseSensitive: true)
                }
                return parsed.strictFailure != "primary language subtag must be two or three lowercase letters"
            }
        case .failure:
            return false
        }
    }

    /// Zero-allocation full RFC 5646 §2.1 (+ optional §4.1 / Lexicon policy) validator on `Span<UInt8>`.
    @usableFromInline
    @inline(never)
    internal static func validateFullRFC5646(_ bytes: Span<UInt8>, policy: Policy) -> Bool {
        let count = bytes.count
        if count > 65535 {
            return matchesFallbackPolicy(bytes, policy: policy)
        }

        // Single-pass stack-allocated subtag table (up to 32 subtags; rare >32 falls back to `parse`).
        // Packed UInt32: bits 16..31 = start, bits 8..15 = len, bits 0..7 = kind (0=alpha, 1=digit, 2=mixed).
        return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 32) { subtags in
            var sIdx = 0
            var segStart = 0
            var sawAlpha = false
            var sawDigit = false
            for i in 0 ... count {
                if i == count || bytes[i] == 0x2D {
                    let len = i &- segStart
                    guard len >= 1 && len <= 8 else { return false }
                    if sIdx == 32 {
                        return matchesFallbackPolicy(bytes, policy: policy)
                    }
                    let kind: UInt32 = (sawAlpha && sawDigit) ? 2 : (sawAlpha ? 0 : 1)
                    subtags[sIdx] = (UInt32(segStart) &<< 16) | (UInt32(len) &<< 8) | kind
                    sIdx &+= 1
                    segStart = i &+ 1
                    sawAlpha = false
                    sawDigit = false
                } else {
                    let b = bytes[i]
                    if SyntaxByte.isAlpha(b) {
                        sawAlpha = true
                    } else if SyntaxByte.isDigit(b) {
                        sawDigit = true
                    } else {
                        return false
                    }
                }
            }

            if isGrandfatheredBytes(bytes, caseSensitive: policy == .lexicon) {
                return true
            }

            @inline(__always)
            func subStart(_ n: Int) -> Int { Int(subtags[n] &>> 16) }
            @inline(__always)
            func subLen(_ n: Int) -> Int { Int((subtags[n] &>> 8) & 0xFF) }
            @inline(__always)
            func subKind(_ n: Int) -> UInt32 { subtags[n] & 0xFF }
            @inline(__always)
            func isX(_ n: Int) -> Bool {
                let st = subStart(n)
                return subLen(n) == 1 && (bytes[st] == 0x78 || bytes[st] == 0x58)
            }

            // privateuse = "x" 1*("-" (1*8alphanum))
            if isX(0) {
                return sIdx >= 2
            }

            // primary language
            let pStart = subStart(0)
            let pLen = subLen(0)
            guard subKind(0) == 0 && pLen >= 2 else { return false }
            if policy != .wellFormed {
                guard pLen <= 3 else { return false }
                for i in pStart ..< (pStart &+ pLen) where !SyntaxByte.isLower(bytes[i]) {
                    return false
                }
            }

            var pos = 1
            // extlang (0..3 of 3-alpha when primary <= 3)
            if pLen <= 3 {
                var extCount = 0
                while extCount < 3 && pos < sIdx && subKind(pos) == 0 && subLen(pos) == 3 {
                    extCount &+= 1
                    pos &+= 1
                }
            }

            // script (optional 4-alpha)
            if pos < sIdx && subKind(pos) == 0 && subLen(pos) == 4 {
                pos &+= 1
            }

            // region (optional 2-alpha or 3-digit)
            if pos < sIdx && ((subKind(pos) == 0 && subLen(pos) == 2) || (subKind(pos) == 1 && subLen(pos) == 3)) {
                pos &+= 1
            }

            // variants (5..8 alphanum, or 4 alphanum starting with digit)
            let variantStartPos = pos
            while pos < sIdx {
                let st = subStart(pos)
                let ln = subLen(pos)
                guard (ln >= 5 && ln <= 8) || (ln == 4 && SyntaxByte.isDigit(bytes[st])) else { break }
                if policy == .strict {
                    for prev in variantStartPos ..< pos {
                        if equalCaseInsensitive(bytes, subStart(prev), subLen(prev), st, ln) {
                            return false
                        }
                    }
                }
                pos &+= 1
            }

            // extensions: singleton (len 1, not x/X) followed by 1+ subtags of len 2..8
            var seenSingletons: UInt64 = 0
            while pos < sIdx && subLen(pos) == 1 && !isX(pos) {
                let singletonByte = bytes[subStart(pos)]
                var end = pos &+ 1
                while end < sIdx && subLen(end) >= 2 {
                    end &+= 1
                }
                guard end > pos &+ 1 else { return false }
                if policy == .strict {
                    let bit = singletonBit(singletonByte)
                    if (seenSingletons & bit) != 0 { return false }
                    seenSingletons |= bit
                }
                pos = end
            }

            // trailing privateuse
            if pos < sIdx && isX(pos) {
                guard pos &+ 1 < sIdx else { return false }
                pos = sIdx
            }

            return pos == sIdx
        }
    }

    @inline(__always)
    @inlinable
    internal static func _sliceString(_ bytes: Span<UInt8>, _ start: Int, _ len: Int) -> String {
        bytes.extracting(start ..< (start &+ len)).withUnsafeBufferPointer {
            String(decoding: $0, as: UTF8.self)
        }
    }

    @inlinable
    public static func parse(_ string: String) -> Result<Parsed, SyntaxFailure> {
        withSyntaxSpan(string) { bytes in
            let count = bytes.count
            guard count >= 2 else {
                return _parseGeneralRFC5646(string, bytes)
            }

            // Fast path 1: single primary language subtag (2..8 ASCII letters, no hyphens), e.g. "en", "ja", "eng".
            if count <= 8 {
                var allAlpha = true
                var allLower = true
                for i in 0 ..< count {
                    let b = bytes[i]
                    if SyntaxByte.isLower(b) {
                        continue
                    } else if SyntaxByte.isUpper(b) {
                        allLower = false
                    } else {
                        allAlpha = false
                        break
                    }
                }
                if allAlpha {
                    let strictErr: String? = (count <= 3 && allLower)
                        ? nil
                        : "primary language subtag must be two or three lowercase letters"
                    return .success(Parsed(
                        components: ParsedComponents(rawValue: string, language: string),
                        strictFailure: strictErr
                    ))
                }
            }

            // Fast path 2: common 2-subtag tags like "en-US", "pt-BR", "zh-Hans", "es-419".
            if count >= 5 && count <= 8 && (bytes[2] == 0x2D || bytes[3] == 0x2D) {
                let hyphenIdx = bytes[2] == 0x2D ? 2 : 3
                let restStart = hyphenIdx &+ 1
                let restLen = count &- restStart
                if restLen == 2 || restLen == 3 || restLen == 4 {
                    var primaryAlpha = true
                    var primaryLower = true
                    for i in 0 ..< hyphenIdx {
                        let b = bytes[i]
                        if SyntaxByte.isLower(b) {
                            continue
                        } else if SyntaxByte.isUpper(b) {
                            primaryLower = false
                        } else {
                            primaryAlpha = false
                            break
                        }
                    }
                    if primaryAlpha {
                        let strictErr: String? = primaryLower
                            ? nil
                            : "primary language subtag must be two or three lowercase letters"
                        if restLen == 2 {
                            if SyntaxByte.isAlpha(bytes[restStart]) && SyntaxByte.isAlpha(bytes[restStart &+ 1]) {
                                return .success(Parsed(
                                    components: ParsedComponents(
                                        rawValue: string,
                                        language: _sliceString(bytes, 0, hyphenIdx),
                                        region: _sliceString(bytes, restStart, 2)
                                    ),
                                    strictFailure: strictErr
                                ))
                            }
                        } else if restLen == 4 {
                            if SyntaxByte.isAlpha(bytes[restStart])
                                && SyntaxByte.isAlpha(bytes[restStart &+ 1])
                                && SyntaxByte.isAlpha(bytes[restStart &+ 2])
                                && SyntaxByte.isAlpha(bytes[restStart &+ 3])
                            {
                                return .success(Parsed(
                                    components: ParsedComponents(
                                        rawValue: string,
                                        language: _sliceString(bytes, 0, hyphenIdx),
                                        script: _sliceString(bytes, restStart, 4)
                                    ),
                                    strictFailure: strictErr
                                ))
                            }
                        } else {
                            // restLen == 3: 3-digit region ("es-419") or 3-alpha extlang (excluding grandfathered no-bok/no-nyn/zh-min)
                            let b0 = bytes[restStart], b1 = bytes[restStart &+ 1], b2 = bytes[restStart &+ 2]
                            if SyntaxByte.isDigit(b0) && SyntaxByte.isDigit(b1) && SyntaxByte.isDigit(b2) {
                                return .success(Parsed(
                                    components: ParsedComponents(
                                        rawValue: string,
                                        language: _sliceString(bytes, 0, hyphenIdx),
                                        region: _sliceString(bytes, restStart, 3)
                                    ),
                                    strictFailure: strictErr
                                ))
                            }
                        }
                    }
                }
            }

            return _parseGeneralRFC5646(string, bytes)
        }
    }

    @usableFromInline
    @inline(never)
    internal static func _parseGeneralRFC5646(_ string: String, _ bytes: Span<UInt8>) -> Result<Parsed, SyntaxFailure> {
        let count = bytes.count
        guard count > 0 else {
            return .failure("must contain only ASCII letters, digits and hyphens")
        }

        // Single-pass validation & subtag extraction into a fixed 32-slot stack buffer.
        // Packed UInt64: bits 16..63 = start, bits 8..15 = len, bits 0..7 = kind (0=alpha, 1=digit, 2=mixed).
        return withUnsafeTemporaryAllocation(of: UInt64.self, capacity: 32) { stackBuf in
            var overflow: [UInt64] = []
            var usingOverflow = false
            var sIdx = 0
            var segStart = 0
            var sawAlpha = false
            var sawDigit = false
            var badSubtagLen = false

            for i in 0 ... count {
                if i == count || bytes[i] == 0x2D {
                    let len = i &- segStart
                    if len < 1 || len > 8 {
                        badSubtagLen = true
                    } else {
                        let kind: UInt64 = (sawAlpha && sawDigit) ? 2 : (sawAlpha ? 0 : 1)
                        let packed = (UInt64(segStart) &<< 16) | (UInt64(len) &<< 8) | kind
                        if !usingOverflow {
                            if sIdx < 32 {
                                stackBuf[sIdx] = packed
                                sIdx &+= 1
                            } else {
                                overflow.reserveCapacity(64)
                                overflow.append(contentsOf: stackBuf)
                                overflow.append(packed)
                                usingOverflow = true
                            }
                        } else {
                            overflow.append(packed)
                        }
                    }
                    segStart = i &+ 1
                    sawAlpha = false
                    sawDigit = false
                } else {
                    let b = bytes[i]
                    if SyntaxByte.isAlpha(b) {
                        sawAlpha = true
                    } else if SyntaxByte.isDigit(b) {
                        sawDigit = true
                    } else {
                        return .failure("must contain only ASCII letters, digits and hyphens")
                    }
                }
            }

            if badSubtagLen {
                return .failure("every subtag must be 1 to 8 letters or digits")
            }

            if usingOverflow {
                return overflow.withUnsafeBufferPointer { buf in
                    _parsePackedSubtags(string, bytes, subtags: buf, count: buf.count)
                }
            }
            return _parsePackedSubtags(
                string,
                bytes,
                subtags: UnsafeBufferPointer(start: stackBuf.baseAddress, count: sIdx),
                count: sIdx
            )
        }
    }

    private static func _parsePackedSubtags(
        _ string: String,
        _ bytes: Span<UInt8>,
        subtags: UnsafeBufferPointer<UInt64>,
        count sIdx: Int
    ) -> Result<Parsed, SyntaxFailure> {
        let count = bytes.count
        if isGrandfatheredBytes(bytes) {
            return .success(Parsed(
                components: ParsedComponents(rawValue: string, isGrandfathered: true),
                strictFailure: nil
            ))
        }

        @inline(__always)
        func subStart(_ n: Int) -> Int { Int(subtags[n] &>> 16) }
        @inline(__always)
        func subLen(_ n: Int) -> Int { Int((subtags[n] &>> 8) & 0xFF) }
        @inline(__always)
        func subKind(_ n: Int) -> UInt64 { subtags[n] & 0xFF }
        @inline(__always)
        func isX(_ n: Int) -> Bool {
            let st = subStart(n)
            return subLen(n) == 1 && (bytes[st] == 0x78 || bytes[st] == 0x58)
        }

        // privateuse = "x" 1*("-" (1*8alphanum))
        if isX(0) {
            guard sIdx >= 2 else {
                return .failure("private-use prefix \"x\" must be followed by a subtag")
            }
            return .success(Parsed(
                components: ParsedComponents(rawValue: string, privateUse: string),
                strictFailure: nil
            ))
        }

        // langtag = language ["-" script] ["-" region] *("-" variant) *("-" extension) ["-" privateuse]
        let pStart = subStart(0)
        let pLen = subLen(0)
        guard subKind(0) == 0 && pLen >= 2 else {
            return .failure("primary language subtag must be 2 to 8 letters")
        }

        var pos = 1
        var extendedLanguages: [String] = []
        if pLen <= 3 {
            while extendedLanguages.count < 3 && pos < sIdx && subKind(pos) == 0 && subLen(pos) == 3 {
                extendedLanguages.append(_sliceString(bytes, subStart(pos), 3))
                pos &+= 1
            }
        }

        var script: String?
        if pos < sIdx && subKind(pos) == 0 && subLen(pos) == 4 {
            script = _sliceString(bytes, subStart(pos), 4)
            pos &+= 1
        }

        var region: String?
        if pos < sIdx && ((subKind(pos) == 0 && subLen(pos) == 2) || (subKind(pos) == 1 && subLen(pos) == 3)) {
            region = _sliceString(bytes, subStart(pos), subLen(pos))
            pos &+= 1
        }

        var variants: [String] = []
        let variantStartPos = pos
        var repeatedVariant = false
        while pos < sIdx {
            let st = subStart(pos)
            let ln = subLen(pos)
            guard (ln >= 5 && ln <= 8) || (ln == 4 && SyntaxByte.isDigit(bytes[st])) else { break }
            if !repeatedVariant {
                for prev in variantStartPos ..< pos {
                    if equalCaseInsensitive(bytes, subStart(prev), subLen(prev), st, ln) {
                        repeatedVariant = true
                        break
                    }
                }
            }
            variants.append(_sliceString(bytes, st, ln))
            pos &+= 1
        }

        var extensions: [String] = []
        var seenSingletons: UInt64 = 0
        var repeatedSingleton = false
        while pos < sIdx && subLen(pos) == 1 && !isX(pos) {
            let singletonStart = subStart(pos)
            let singletonByte = bytes[singletonStart]
            var end = pos &+ 1
            while end < sIdx && subLen(end) >= 2 {
                end &+= 1
            }
            guard end > pos &+ 1 else {
                let singletonStr = _sliceString(bytes, singletonStart, 1)
                return .failure("extension singleton \"\(singletonStr)\" must be followed by a subtag of 2 to 8 characters")
            }
            let lastIdx = end &- 1
            let extEnd = subStart(lastIdx) &+ subLen(lastIdx)
            extensions.append(_sliceString(bytes, singletonStart, extEnd &- singletonStart))
            let bit = singletonBit(singletonByte)
            if (seenSingletons & bit) != 0 {
                repeatedSingleton = true
            }
            seenSingletons |= bit
            pos = end
        }

        var privateUse: String?
        if pos < sIdx && isX(pos) {
            guard pos &+ 1 < sIdx else {
                return .failure("private-use prefix \"x\" must be followed by a subtag")
            }
            let privStart = subStart(pos)
            privateUse = _sliceString(bytes, privStart, count &- privStart)
            pos = sIdx
        }

        guard pos == sIdx else {
            let bad = _sliceString(bytes, subStart(pos), subLen(pos))
            return .failure("subtag \"\(bad)\" is not valid at this position")
        }

        var primaryAllLower = true
        for i in pStart ..< (pStart &+ pLen) where !SyntaxByte.isLower(bytes[i]) {
            primaryAllLower = false
            break
        }

        let strictFailure: String?
        if pLen < 2 || pLen > 3 || !primaryAllLower {
            strictFailure = "primary language subtag must be two or three lowercase letters"
        } else if repeatedVariant {
            strictFailure = "a variant subtag is repeated"
        } else if repeatedSingleton {
            strictFailure = "an extension singleton is repeated"
        } else {
            strictFailure = nil
        }

        let components = ParsedComponents(
            rawValue: string,
            language: _sliceString(bytes, pStart, pLen),
            extendedLanguages: extendedLanguages,
            script: script,
            region: region,
            variants: variants,
            extensions: extensions,
            privateUse: privateUse
        )
        return .success(Parsed(components: components, strictFailure: strictFailure))
    }
}
