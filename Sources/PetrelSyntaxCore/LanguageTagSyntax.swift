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

        public init(components: ParsedComponents, strictFailure: String?) {
            self.components = components
            self.strictFailure = strictFailure
        }
    }

    /// Zero-allocation `Span<UInt8>` check for RFC 5646 §2.1 well-formedness.
    @inline(__always)
    public static func isWellFormedBytes(_ bytes: Span<UInt8>) -> Bool {
        validateBytes(bytes, strict: false)
    }

    /// Zero-allocation `Span<UInt8>` check for strict ATProto BCP 47 validity.
    @inline(__always)
    public static func isValidBytes(_ bytes: Span<UInt8>) -> Bool {
        validateBytes(bytes, strict: true)
    }

    public static func isWellFormed(_ string: String) -> Bool {
        withSyntaxSpan(string, isWellFormedBytes)
    }

    public static func isValid(_ string: String) -> Bool {
        withSyntaxSpan(string, isValidBytes)
    }

    private static let grandfatheredBytes: [StaticString] = [
        "en-gb-oed", "i-ami", "i-bnn", "i-default", "i-enochian", "i-hak", "i-klingon", "i-lux",
        "i-mingo", "i-navajo", "i-pwn", "i-tao", "i-tay", "i-tsu", "sgn-be-fr", "sgn-be-nl",
        "sgn-ch-de", "art-lojban", "cel-gaulish", "no-bok", "no-nyn", "zh-guoyu", "zh-hakka",
        "zh-min", "zh-min-nan", "zh-xiang",
    ]

    /// RFC 5646 §2.1 `grandfathered` (irregular and regular), lowercased.
    private static let grandfathered: Set<String> = [
        "en-gb-oed", "i-ami", "i-bnn", "i-default", "i-enochian", "i-hak", "i-klingon", "i-lux",
        "i-mingo", "i-navajo", "i-pwn", "i-tao", "i-tay", "i-tsu", "sgn-be-fr", "sgn-be-nl",
        "sgn-ch-de", "art-lojban", "cel-gaulish", "no-bok", "no-nyn", "zh-guoyu", "zh-hakka",
        "zh-min", "zh-min-nan", "zh-xiang",
    ]

    @inline(__always)
    private static func isGrandfatheredBytes(_ bytes: Span<UInt8>) -> Bool {
        let count = bytes.count
        guard count >= 5 && count <= 11 else { return false }
        let firstLower = bytes[0] | 0x20
        // Quick first-letter filter: only a, c, e, i, n, s, z start any grandfathered tag.
        switch firstLower {
        case 0x61, 0x63, 0x65, 0x69, 0x6E, 0x73, 0x7A:
            break
        default:
            return false
        }
        for literal in grandfatheredBytes {
            if literal.utf8CodeUnitCount != count { continue }
            let ptr = literal.utf8Start
            var match = true
            for i in 0 ..< count {
                let b = bytes[i]
                let lb = ((b &- 0x41) <= 25) ? (b &+ 32) : b
                if lb != ptr[i] {
                    match = false
                    break
                }
            }
            if match { return true }
        }
        return false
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

    private static func validateBytes(_ bytes: Span<UInt8>, strict: Bool) -> Bool {
        let count = bytes.count
        guard count > 0 else { return false }

        // Fast path 1: single primary language subtag (no hyphens), e.g. "en", "ja", "pt".
        if count <= 8 {
            var sawHyphen = false
            var allValidSingle = true
            if strict {
                if count == 2 || count == 3 {
                    for i in 0 ..< count {
                        let b = bytes[i]
                        if b == SyntaxByte.hyphen {
                            sawHyphen = true
                            break
                        }
                        if !SyntaxByte.isLower(b) {
                            allValidSingle = false
                            break
                        }
                    }
                    if !sawHyphen && allValidSingle { return true }
                }
            } else if count >= 2 {
                for i in 0 ..< count {
                    let b = bytes[i]
                    if b == SyntaxByte.hyphen {
                        sawHyphen = true
                        break
                    }
                    if !SyntaxByte.isAlpha(b) {
                        allValidSingle = false
                        break
                    }
                }
                if !sawHyphen && allValidSingle { return true }
            }
        }

        // Fast path 2: common 2-subtag tags like "en-US", "pt-BR", "zh-Hans", "es-419".
        if count >= 5 && count <= 8 && (bytes[2] == SyntaxByte.hyphen || bytes[3] == SyntaxByte.hyphen) {
            let hyphenIdx = bytes[2] == SyntaxByte.hyphen ? 2 : 3
            let restStart = hyphenIdx + 1
            let restLen = count - restStart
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
    private static func validateFullRFC5646(_ bytes: Span<UInt8>, strict: Bool) -> Bool {
        let count = bytes.count
        // First pass: validate characters, split subtag ranges and kinds into a stack buffer.
        // At most 64 subtags (any valid tag with >64 subtags falls back to `parse`).
        var subtagCount = 0
        var idx = 0
        while idx < count {
            if bytes[idx] == SyntaxByte.hyphen { subtagCount += 1 }
            idx += 1
        }
        subtagCount += 1
        if subtagCount > 64 {
            let s = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
            switch parse(s) {
            case let .success(parsed): return !strict || parsed.strictFailure == nil
            case .failure: return false
            }
        }

        // Stack-allocated subtag metadata: (start, len, kind: 0=alpha, 1=digit, 2=mixed)
        return withUnsafeTemporaryAllocation(of: (Int, Int, UInt8).self, capacity: subtagCount) { subtags in
            var sIdx = 0
            var segStart = 0
            var sawAlpha = false
            var sawDigit = false
            for i in 0 ... count {
                if i == count || bytes[i] == SyntaxByte.hyphen {
                    let len = i - segStart
                    guard len >= 1 && len <= 8 else { return false }
                    let kind: UInt8 = (sawAlpha && sawDigit) ? 2 : (sawAlpha ? 0 : 1)
                    subtags[sIdx] = (segStart, len, kind)
                    sIdx += 1
                    segStart = i + 1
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
            func isX(_ n: Int) -> Bool {
                let (st, ln, _) = subtags[n]
                return ln == 1 && (bytes[st] == 0x78 || bytes[st] == 0x58)
            }

            // privateuse = "x" 1*("-" (1*8alphanum))
            if isX(0) {
                return sIdx >= 2
            }

            // primary language
            let (pStart, pLen, pKind) = subtags[0]
            guard pKind == 0 && pLen >= 2 else { return false }
            if strict {
                guard pLen <= 3 else { return false }
                for i in pStart ..< (pStart + pLen) where !SyntaxByte.isLower(bytes[i]) {
                    return false
                }
            }

            var pos = 1
            // extlang (0..3 of 3-alpha when primary <= 3)
            if pLen <= 3 {
                var extCount = 0
                while extCount < 3 && pos < sIdx && subtags[pos].2 == 0 && subtags[pos].1 == 3 {
                    extCount += 1
                    pos += 1
                }
            }

            // script (optional 4-alpha)
            if pos < sIdx && subtags[pos].2 == 0 && subtags[pos].1 == 4 {
                pos += 1
            }

            // region (optional 2-alpha or 3-digit)
            if pos < sIdx && ((subtags[pos].2 == 0 && subtags[pos].1 == 2) || (subtags[pos].2 == 1 && subtags[pos].1 == 3)) {
                pos += 1
            }

            // variants (5..8 alphanum, or 4 alphanum starting with digit)
            let variantStartPos = pos
            while pos < sIdx {
                let (st, ln, _) = subtags[pos]
                guard (ln >= 5 && ln <= 8) || (ln == 4 && SyntaxByte.isDigit(bytes[st])) else { break }
                if strict {
                    for prev in variantStartPos ..< pos {
                        if equalCaseInsensitive(bytes, subtags[prev].0, subtags[prev].1, st, ln) {
                            return false
                        }
                    }
                }
                pos += 1
            }

            // extensions: singleton (len 1, not x/X) followed by 1+ subtags of len 2..8
            var seenSingletons: UInt64 = 0
            while pos < sIdx && subtags[pos].1 == 1 && !isX(pos) {
                let singletonByte = bytes[subtags[pos].0]
                var end = pos + 1
                while end < sIdx && subtags[end].1 >= 2 {
                    end += 1
                }
                guard end > pos + 1 else { return false }
                if strict {
                    let bit = singletonBit(singletonByte)
                    if (seenSingletons & bit) != 0 { return false }
                    seenSingletons |= bit
                }
                pos = end
            }

            // trailing privateuse
            if pos < sIdx && isX(pos) {
                guard pos + 1 < sIdx else { return false }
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

    public static func parse(_ string: String) -> Result<Parsed, SyntaxFailure> {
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
