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

    /// Zero-allocation `Span<UInt8>` check for RFC 5646 §2.1 well-formedness.
    @inline(__always)
    @inlinable
    public static func isWellFormedBytes(_ bytes: Span<UInt8>) -> Bool {
        validateBytes(bytes, strict: false)
    }

    /// Zero-allocation `Span<UInt8>` check for strict ATProto BCP 47 validity.
    @inline(__always)
    @inlinable
    public static func isValidBytes(_ bytes: Span<UInt8>) -> Bool {
        validateBytes(bytes, strict: true)
    }

    @inline(__always)
    @inlinable
    public static func isWellFormed(_ string: String) -> Bool {
        withSyntaxSpan(string, isWellFormedBytes)
    }

    @inline(__always)
    @inlinable
    public static func isValid(_ string: String) -> Bool {
        withSyntaxSpan(string, isValidBytes)
    }

    /// RFC 5646 §2.1 `grandfathered` (irregular and regular), lowercased.
    private static let grandfathered: Set<String> = [
        "en-gb-oed", "i-ami", "i-bnn", "i-default", "i-enochian", "i-hak", "i-klingon", "i-lux",
        "i-mingo", "i-navajo", "i-pwn", "i-tao", "i-tay", "i-tsu", "sgn-be-fr", "sgn-be-nl",
        "sgn-ch-de", "art-lojban", "cel-gaulish", "no-bok", "no-nyn", "zh-guoyu", "zh-hakka",
        "zh-min", "zh-min-nan", "zh-xiang",
    ]

    @inline(__always)
    private static func matchesLowerASCII(_ bytes: Span<UInt8>, _ literal: StaticString) -> Bool {
        let count = bytes.count
        guard count == literal.utf8CodeUnitCount else { return false }
        let ptr = literal.utf8Start
        for i in 0 ..< count {
            let b = bytes[i]
            let lb = ((b &- 0x41) <= 25) ? (b &+ 32) : b
            if lb != ptr[i] { return false }
        }
        return true
    }

    @inline(__always)
    private static func isGrandfatheredBytes(_ bytes: Span<UInt8>) -> Bool {
        let count = bytes.count
        guard count >= 5 && count <= 11 else { return false }
        let firstLower = bytes[0] | 0x20
        switch firstLower {
        case 0x61: // 'a'
            return count == 10 && matchesLowerASCII(bytes, "art-lojban")
        case 0x63: // 'c'
            return count == 11 && matchesLowerASCII(bytes, "cel-gaulish")
        case 0x65: // 'e'
            return count == 9 && matchesLowerASCII(bytes, "en-gb-oed")
        case 0x69: // 'i'
            switch count {
            case 5:
                return matchesLowerASCII(bytes, "i-ami")
                    || matchesLowerASCII(bytes, "i-bnn")
                    || matchesLowerASCII(bytes, "i-hak")
                    || matchesLowerASCII(bytes, "i-lux")
                    || matchesLowerASCII(bytes, "i-pwn")
                    || matchesLowerASCII(bytes, "i-tao")
                    || matchesLowerASCII(bytes, "i-tay")
                    || matchesLowerASCII(bytes, "i-tsu")
            case 7:
                return matchesLowerASCII(bytes, "i-mingo")
            case 8:
                return matchesLowerASCII(bytes, "i-navajo")
            case 9:
                return matchesLowerASCII(bytes, "i-default")
                    || matchesLowerASCII(bytes, "i-klingon")
            case 10:
                return matchesLowerASCII(bytes, "i-enochian")
            default:
                return false
            }
        case 0x6E: // 'n'
            return count == 6 && (matchesLowerASCII(bytes, "no-bok") || matchesLowerASCII(bytes, "no-nyn"))
        case 0x73: // 's'
            return count == 9 && (
                matchesLowerASCII(bytes, "sgn-be-fr")
                    || matchesLowerASCII(bytes, "sgn-be-nl")
                    || matchesLowerASCII(bytes, "sgn-ch-de")
            )
        case 0x7A: // 'z'
            switch count {
            case 6:
                return matchesLowerASCII(bytes, "zh-min")
            case 8:
                return matchesLowerASCII(bytes, "zh-guoyu")
                    || matchesLowerASCII(bytes, "zh-hakka")
                    || matchesLowerASCII(bytes, "zh-xiang")
            case 10:
                return matchesLowerASCII(bytes, "zh-min-nan")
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

    @inline(__always)
    @inlinable
    internal static func validateBytes(_ bytes: Span<UInt8>, strict: Bool) -> Bool {
        let count = bytes.count
        guard count >= 2 else { return false }

        // Fast path 1: single primary language subtag (no hyphens), e.g. "en", "ja", "pt".
        if count <= 8 {
            if strict {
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
                    if strict ? !SyntaxByte.isLower(bytes[i]) : !SyntaxByte.isAlpha(bytes[i]) {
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

        return validateFullRFC5646(bytes, strict: strict)
    }

    /// Zero-allocation full RFC 5646 §2.1 (+ optional §4.1 strict) validator on `Span<UInt8>`.
    @usableFromInline
    @inline(never)
    internal static func validateFullRFC5646(_ bytes: Span<UInt8>, strict: Bool) -> Bool {
        let count = bytes.count
        if count > 65535 {
            let s = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
            switch parse(s) {
            case let .success(parsed): return !strict || parsed.strictFailure == nil
            case .failure: return false
            }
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
                        let s = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
                        switch parse(s) {
                        case let .success(parsed): return !strict || parsed.strictFailure == nil
                        case .failure: return false
                        }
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

            if isGrandfatheredBytes(bytes) {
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
            if strict {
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
                if strict {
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
                if strict {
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

    private enum SubtagKind {
        case alpha, digit, mixed
    }

    /// Classifies one subtag, or returns `nil` when it is empty, longer than eight
    /// characters, or contains anything other than ASCII letters and digits.
    private static func kind(of subtag: Substring) -> SubtagKind? {
        let bytes = subtag.utf8
        guard (1 ... 8).contains(bytes.count) else { return nil }
        var sawAlpha = false
        var sawDigit = false
        for byte in bytes {
            if SyntaxByte.isAlpha(byte) {
                sawAlpha = true
            } else if SyntaxByte.isDigit(byte) {
                sawDigit = true
            } else {
                return nil
            }
        }
        if sawAlpha, sawDigit { return .mixed }
        return sawAlpha ? .alpha : .digit
    }

    @inline(__always)
    @usableFromInline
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
        if count > 65535 {
            return _parseSlowFallback(string)
        }

        // Single-pass validation & subtag extraction into a fixed 32-slot stack buffer.
        // Packed UInt32: bits 16..31 = start, bits 8..15 = len, bits 0..7 = kind (0=alpha, 1=digit, 2=mixed).
        return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 32) { subtags in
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
                    } else if sIdx == 32 {
                        return _parseSlowFallback(string)
                    } else {
                        let kind: UInt32 = (sawAlpha && sawDigit) ? 2 : (sawAlpha ? 0 : 1)
                        subtags[sIdx] = (UInt32(segStart) &<< 16) | (UInt32(len) &<< 8) | kind
                        sIdx &+= 1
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
            func subKind(_ n: Int) -> UInt32 { subtags[n] & 0xFF }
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

    @inline(never)
    private static func _parseSlowFallback(_ string: String) -> Result<Parsed, SyntaxFailure> {
        // Every subtag is ASCII, so anything else (including a trailing line
        // terminator) fails here before the grammar is consulted.
        guard !string.isEmpty, string.utf8.allSatisfy({ SyntaxByte.isAlphanumeric($0) || $0 == SyntaxByte.hyphen })
        else {
            return .failure("must contain only ASCII letters, digits and hyphens")
        }

        let subtags = string.split(separator: "-", omittingEmptySubsequences: false)
        var kinds: [SubtagKind] = []
        kinds.reserveCapacity(subtags.count)
        for subtag in subtags {
            guard let kind = kind(of: subtag) else {
                return .failure("every subtag must be 1 to 8 letters or digits")
            }
            kinds.append(kind)
        }

        if grandfathered.contains(string.lowercased()) {
            return .success(Parsed(
                components: ParsedComponents(rawValue: string, isGrandfathered: true),
                strictFailure: nil
            ))
        }

        func isSingletonX(_ index: Int) -> Bool {
            subtags[index] == "x" || subtags[index] == "X"
        }

        func privateUseSequence(from index: Int) -> Result<String, SyntaxFailure> {
            guard index + 1 < subtags.count else {
                return .failure("private-use prefix \"x\" must be followed by a subtag")
            }
            return .success(subtags[index...].joined(separator: "-"))
        }

        // privateuse = "x" 1*("-" (1*8alphanum))
        if isSingletonX(0) {
            switch privateUseSequence(from: 0) {
            case let .success(sequence):
                return .success(Parsed(
                    components: ParsedComponents(rawValue: string, privateUse: sequence),
                    strictFailure: nil
                ))
            case let .failure(failure):
                return .failure(failure)
            }
        }

        // langtag = language ["-" script] ["-" region] *("-" variant) *("-" extension) ["-" privateuse]
        let primary = subtags[0]
        let primaryLength = primary.utf8.count
        guard kinds[0] == .alpha, primaryLength >= 2 else {
            return .failure("primary language subtag must be 2 to 8 letters")
        }

        var index = 1
        var extendedLanguages: [String] = []
        if primaryLength <= 3 {
            while extendedLanguages.count < 3, index < subtags.count,
                  kinds[index] == .alpha, subtags[index].utf8.count == 3
            {
                extendedLanguages.append(String(subtags[index]))
                index += 1
            }
        }

        var script: String?
        if index < subtags.count, kinds[index] == .alpha, subtags[index].utf8.count == 4 {
            script = String(subtags[index])
            index += 1
        }

        var region: String?
        if index < subtags.count,
           (kinds[index] == .alpha && subtags[index].utf8.count == 2)
           || (kinds[index] == .digit && subtags[index].utf8.count == 3)
        {
            region = String(subtags[index])
            index += 1
        }

        var variants: [String] = []
        while index < subtags.count {
            let length = subtags[index].utf8.count
            let startsWithDigit = subtags[index].utf8.first.map(SyntaxByte.isDigit) ?? false
            guard (5 ... 8).contains(length) || (length == 4 && startsWithDigit) else { break }
            variants.append(String(subtags[index]))
            index += 1
        }

        var extensions: [String] = []
        var singletons: [String] = []
        while index < subtags.count, subtags[index].utf8.count == 1, !isSingletonX(index) {
            let singleton = subtags[index]
            var end = index + 1
            while end < subtags.count, subtags[end].utf8.count >= 2 {
                end += 1
            }
            guard end > index + 1 else {
                return .failure("extension singleton \"\(singleton)\" must be followed by a subtag of 2 to 8 characters")
            }
            extensions.append(subtags[index ..< end].joined(separator: "-"))
            singletons.append(singleton.lowercased())
            index = end
        }

        var privateUse: String?
        if index < subtags.count, isSingletonX(index) {
            switch privateUseSequence(from: index) {
            case let .success(sequence):
                privateUse = sequence
                index = subtags.count
            case let .failure(failure):
                return .failure(failure)
            }
        }

        guard index == subtags.count else {
            return .failure("subtag \"\(subtags[index])\" is not valid at this position")
        }

        var strictFailure: String?
        if !(2 ... 3).contains(primaryLength) || !primary.utf8.allSatisfy(SyntaxByte.isLower) {
            strictFailure = "primary language subtag must be two or three lowercase letters"
        } else if Set(variants.map { $0.lowercased() }).count != variants.count {
            strictFailure = "a variant subtag is repeated"
        } else if Set(singletons).count != singletons.count {
            strictFailure = "an extension singleton is repeated"
        }

        let components = ParsedComponents(
            rawValue: string,
            language: String(primary),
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
