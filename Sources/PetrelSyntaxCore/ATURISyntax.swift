//
//  ATURISyntax.swift
//
//  Byte-level validators and offset parsers for AT-URIs (both public and
//  permissioned-data space forms) and SpaceRef values, shared between Petrel
//  runtime types and PetrelMacrosPlugin compile-time literal validators.
//

import Foundation

public enum ATURISyntax {
    public enum Grammar: Sendable, Equatable {
        /// Only the "Restricted AT URI Syntax" of the AT-URI specification:
        /// `at://AUTHORITY[/COLLECTION[/RKEY]]`.
        case restricted
        /// The specification grammar, plus the permissioned-data space grammar
        /// `at:space/SPACE-DID/SPACE-TYPE/SKEY[/AUTHOR-DID/COLLECTION/RKEY]`.
        case restrictedOrSpace
    }

    public static let flagHasCollection: UInt8 = 1 << 0
    public static let flagHasRecordKey: UInt8 = 1 << 1
    public static let flagAuthorityIsDID: UInt8 = 1 << 2
    public static let flagHandleHasUpper: UInt8 = 1 << 3

    public struct ParsedSpaceURI: Sendable, Equatable {
        public let spaceDID: String
        public let spaceDIDMethodEnd: UInt16
        public let spaceDIDSecondColon: Int16
        public let spaceType: String
        public let skey: String
        public let authorDID: String?
        public let collection: String?
        public let recordKey: String?

        @inlinable
        public init(
            spaceDID: String,
            spaceDIDMethodEnd: UInt16,
            spaceDIDSecondColon: Int16,
            spaceType: String,
            skey: String,
            authorDID: String?,
            collection: String?,
            recordKey: String?
        ) {
            self.spaceDID = spaceDID
            self.spaceDIDMethodEnd = spaceDIDMethodEnd
            self.spaceDIDSecondColon = spaceDIDSecondColon
            self.spaceType = spaceType
            self.skey = skey
            self.authorDID = authorDID
            self.collection = collection
            self.recordKey = recordKey
        }
    }

    public struct ParsedATURI: Sendable, Equatable {
        public let slash1: UInt16
        public let slash2: UInt16
        public let didMethodEnd: UInt16
        public let didSecondColon: Int16
        public let flags: UInt8
        public let space: ParsedSpaceURI?

        @inlinable
        public init(
            slash1: UInt16,
            slash2: UInt16,
            didMethodEnd: UInt16,
            didSecondColon: Int16,
            flags: UInt8,
            space: ParsedSpaceURI?
        ) {
            self.slash1 = slash1
            self.slash2 = slash2
            self.didMethodEnd = didMethodEnd
            self.didSecondColon = didSecondColon
            self.flags = flags
            self.space = space
        }
    }

    public struct ParsedSpaceRef: Sendable, Equatable {
        public let spaceDID: String
        public let spaceType: String
        public let skey: String

        @inlinable
        public init(spaceDID: String, spaceType: String, skey: String) {
            self.spaceDID = spaceDID
            self.spaceType = spaceType
            self.skey = skey
        }
    }

    public enum SpaceRefFailure: Error, Sendable, Equatable {
        case invalidFormatOrLength
        case invalidStructure
        case invalidDID(value: String, reason: String)
        case invalidNSID(value: String, reason: String)
        case invalidRecordKey(value: String, reason: String)

        public var reason: String {
            switch self {
            case .invalidFormatOrLength:
                return "must start with \"at:space/\" and be between 13 and 8192 bytes"
            case .invalidStructure:
                return "must have format at:space/{spaceDid}/{spaceType}/{skey}"
            case let .invalidDID(_, reason):
                return "space DID is not valid (\(reason))"
            case let .invalidNSID(_, reason):
                return "space type is not an NSID (\(reason))"
            case let .invalidRecordKey(_, reason):
                return "space key is not a record key (\(reason))"
            }
        }
    }

    @inline(__always)
    @usableFromInline
    internal static func isLegacyAuthorityExcluded(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x3F, 0x23, 0x20, 0x09, 0x0A, 0x0B, 0x0C, 0x0D:
            return true
        default:
            return false
        }
    }

    /// Finds the first `'/'` byte at or after `start`, or returns `bytes.count` if absent.
    @inline(__always)
    @inlinable
    internal static func findSlash(_ bytes: Span<UInt8>, from start: Int) -> Int {
        let count = bytes.count
        var pos = start
        if count &- pos >= 16 {
            let found = bytes.withUnsafeBufferPointer { buf -> Int in
                guard let base = buf.baseAddress else { return start }
                var p = start
                let limit = count &- 16
                let slashVec = SIMD16<UInt8>(repeating: 0x2F)
                while p <= limit {
                    let mask = SyntaxByte.bitmask16(SyntaxByte.loadSIMD16(base, at: p) .== slashVec)
                    if mask != 0 {
                        return p &+ mask.trailingZeroBitCount
                    }
                    p &+= 16
                }
                return p
            }
            if found < count && bytes[found] == 0x2F {
                return found
            }
            pos = found
        }
        while pos < count {
            if bytes[pos] == 0x2F { return pos }
            pos &+= 1
        }
        return count
    }

    @inlinable
    public static func fromLegacySpaceURI(_ string: String) -> String? {
        // Mirrors `^at:\/\/([^/?#\s]+)\/space\/` upstream.
        withSyntaxSpan(string) { bytes -> String? in
            let count = bytes.count
            // Minimum length for "at://x/space/" is 13 bytes.
            guard count >= 13,
                  bytes[0] == 0x61, bytes[1] == 0x74, bytes[2] == 0x3A,
                  bytes[3] == 0x2F, bytes[4] == 0x2F
            else { return nil }

            let slash = findSlash(bytes, from: 5)
            // Bail out immediately unless "/space/" follows a non-empty authority.
            guard slash > 5,
                  count &- slash >= 7,
                  bytes[slash &+ 1] == 0x73,
                  bytes[slash &+ 2] == 0x70,
                  bytes[slash &+ 3] == 0x61,
                  bytes[slash &+ 4] == 0x63,
                  bytes[slash &+ 5] == 0x65,
                  bytes[slash &+ 6] == 0x2F
            else { return nil }

            // "?", "#", " " and the ASCII whitespace controls end the authority.
            for i in 5 ..< slash where isLegacyAuthorityExcluded(bytes[i]) {
                return nil
            }

            let authLen = slash &- 5
            let tailStart = slash &+ 7
            let tailLen = count &- tailStart
            let outLen = 10 &+ authLen &+ tailLen
            return String(unsafeUninitializedCapacity: outLen) { out in
                out[0] = 0x61; out[1] = 0x74; out[2] = 0x3A
                out[3] = 0x73; out[4] = 0x70; out[5] = 0x61; out[6] = 0x63; out[7] = 0x65; out[8] = 0x2F
                for i in 0 ..< authLen {
                    out[9 &+ i] = bytes[5 &+ i]
                }
                out[9 &+ authLen] = 0x2F
                for i in 0 ..< tailLen {
                    out[10 &+ authLen &+ i] = bytes[tailStart &+ i]
                }
                return outLen
            }
        }
    }

    // MARK: Allocation-free Bool AT-URI validator

    /// Zero-allocation validator for the body after `at:space/`:
    /// `{spaceDid}/{spaceType}/{skey}[/{authorDid}/{collection}/{rkey}]`.
    @usableFromInline
    @inline(never)
    internal static func _isValidSpaceBodyBytes(_ body: Span<UInt8>) -> Bool {
        let count = body.count
        guard count > 0 else { return false }

        // Segment 0: spaceDid (DID)
        let s1 = findSlash(body, from: 0)
        guard s1 > 0 && s1 < count else { return false }
        guard ATProtoSyntax.isValidDIDBytes(body.extracting(0 ..< s1)) else { return false }

        // Segment 1: spaceType (NSID)
        let seg1Start = s1 &+ 1
        let s2 = findSlash(body, from: seg1Start)
        guard s2 > seg1Start && s2 < count else { return false }
        guard ATProtoSyntax.isValidNSIDBytes(body.extracting(seg1Start ..< s2)) else { return false }

        // Segment 2: skey (RecordKey)
        let seg2Start = s2 &+ 1
        let s3 = findSlash(body, from: seg2Start)
        guard s3 > seg2Start else { return false }
        guard ATProtoSyntax.isValidRecordKeyBytes(body.extracting(seg2Start ..< s3)) else { return false }

        if s3 == count {
            return true
        }

        // Optional 3 more segments: /{authorDid}/{collection}/{rkey}
        let seg3Start = s3 &+ 1
        let s4 = findSlash(body, from: seg3Start)
        guard s4 > seg3Start && s4 < count else { return false }
        guard ATProtoSyntax.isValidDIDBytes(body.extracting(seg3Start ..< s4)) else { return false }

        let seg4Start = s4 &+ 1
        let s5 = findSlash(body, from: seg4Start)
        guard s5 > seg4Start && s5 < count else { return false }
        guard ATProtoSyntax.isValidNSIDBytes(body.extracting(seg4Start ..< s5)) else { return false }

        let seg5Start = s5 &+ 1
        guard seg5Start < count else { return false }
        // isValidRecordKeyBytes rejects '/' so any extra segment or trailing slash fails automatically.
        return ATProtoSyntax.isValidRecordKeyBytes(body.extracting(seg5Start ..< count))
    }

    /// Zero-allocation validator for legacy `at://{spaceDid}/space/{spaceType}/{skey}[/{authorDid}/{collection}/{rkey}]`.
    @usableFromInline
    @inline(never)
    internal static func _isValidLegacySpaceBytes(_ bytes: Span<UInt8>, slash1: Int) -> Bool {
        guard ATProtoSyntax.isValidDIDBytes(bytes.extracting(5 ..< slash1)) else { return false }
        let tail = bytes.extracting((slash1 &+ 7) ..< bytes.count)
        let count = tail.count
        guard count > 0 else { return false }

        // Segment 1: spaceType (NSID)
        let s2 = findSlash(tail, from: 0)
        guard s2 > 0 && s2 < count else { return false }
        guard ATProtoSyntax.isValidNSIDBytes(tail.extracting(0 ..< s2)) else { return false }

        // Segment 2: skey (RecordKey)
        let seg2Start = s2 &+ 1
        let s3 = findSlash(tail, from: seg2Start)
        guard s3 > seg2Start else { return false }
        guard ATProtoSyntax.isValidRecordKeyBytes(tail.extracting(seg2Start ..< s3)) else { return false }

        if s3 == count {
            return true
        }

        // Optional /{authorDid}/{collection}/{rkey}
        let seg3Start = s3 &+ 1
        let s4 = findSlash(tail, from: seg3Start)
        guard s4 > seg3Start && s4 < count else { return false }
        guard ATProtoSyntax.isValidDIDBytes(tail.extracting(seg3Start ..< s4)) else { return false }

        let seg4Start = s4 &+ 1
        let s5 = findSlash(tail, from: seg4Start)
        guard s5 > seg4Start && s5 < count else { return false }
        guard ATProtoSyntax.isValidNSIDBytes(tail.extracting(seg4Start ..< s5)) else { return false }

        let seg5Start = s5 &+ 1
        guard seg5Start < count else { return false }
        return ATProtoSyntax.isValidRecordKeyBytes(tail.extracting(seg5Start ..< count))
    }

    /// Allocation-free `Bool` validator for AT-URIs directly over `Span<UInt8>`.
    @inlinable
    public static func isValidATURIBytes(
        _ bytes: Span<UInt8>,
        grammar: Grammar = .restrictedOrSpace,
        acceptingLegacySpaceForm: Bool = false
    ) -> Bool {
        let count = bytes.count
        // Minimum valid AT-URI is "at://a.b" (8 bytes); maximum is 8192 bytes.
        guard count >= 8 && count <= 8192 else { return false }
        guard bytes[0] == 0x61, bytes[1] == 0x74, bytes[2] == 0x3A else { return false }

        if bytes[3] != 0x2F || bytes[4] != 0x2F {
            if grammar == .restrictedOrSpace, count >= 9,
               bytes[3] == 0x73, bytes[4] == 0x70, bytes[5] == 0x61,
               bytes[6] == 0x63, bytes[7] == 0x65, bytes[8] == 0x2F
            {
                return _isValidSpaceBodyBytes(bytes.extracting(9 ..< count))
            }
            return false
        }

        var slash1 = 0
        // Fast path for 24-char did:plc:... authority (vast majority of AT-URIs).
        if count >= 37,
           bytes[5] == 0x64, bytes[6] == 0x69, bytes[7] == 0x64, bytes[8] == 0x3A,
           bytes[9] == 0x70, bytes[10] == 0x6C, bytes[11] == 0x63, bytes[12] == 0x3A,
           count == 37 || bytes[37] == 0x2F
        {
            let plcOk = bytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                return SyntaxByte.isLowerOrDigit16(SyntaxByte.loadSIMD16(base, at: 13))
                    && SyntaxByte.isLowerOrDigit16(SyntaxByte.loadSIMD16(base, at: 21))
            }
            if plcOk {
                slash1 = 37
            }
        }

        if slash1 == 0 {
            slash1 = findSlash(bytes, from: 5)
            guard slash1 > 5 else { return false }

            if acceptingLegacySpaceForm && grammar == .restrictedOrSpace,
               count &- slash1 >= 7,
               bytes[slash1 &+ 1] == 0x73, bytes[slash1 &+ 2] == 0x70, bytes[slash1 &+ 3] == 0x61,
               bytes[slash1 &+ 4] == 0x63, bytes[slash1 &+ 5] == 0x65, bytes[slash1 &+ 6] == 0x2F
            {
                var excluded = false
                for i in 5 ..< slash1 where isLegacyAuthorityExcluded(bytes[i]) {
                    excluded = true
                    break
                }
                if !excluded {
                    return _isValidLegacySpaceBytes(bytes, slash1: slash1)
                }
            }

            let authSlice = bytes.extracting(5 ..< slash1)
            if authSlice.count >= 4,
               authSlice[0] == 0x64, authSlice[1] == 0x69, authSlice[2] == 0x64, authSlice[3] == 0x3A
            {
                guard ATProtoSyntax.isValidDIDBytes(authSlice) else { return false }
            } else {
                guard ATProtoSyntax.isValidHandleBytes(authSlice) else { return false }
            }
        } else if acceptingLegacySpaceForm && grammar == .restrictedOrSpace,
                  count &- slash1 >= 7,
                  bytes[slash1 &+ 1] == 0x73, bytes[slash1 &+ 2] == 0x70, bytes[slash1 &+ 3] == 0x61,
                  bytes[slash1 &+ 4] == 0x63, bytes[slash1 &+ 5] == 0x65, bytes[slash1 &+ 6] == 0x2F
        {
            return _isValidLegacySpaceBytes(bytes, slash1: slash1)
        }

        if slash1 == count {
            return true
        }

        let colStart = slash1 &+ 1
        let slash2 = findSlash(bytes, from: colStart)
        guard ATProtoSyntax.isValidNSIDBytes(bytes.extracting(colStart ..< slash2)) else {
            return false
        }

        if slash2 == count {
            return true
        }

        // isValidRecordKeyBytes rejects empty, >512, ".", "..", and any '/' (extra segments / trailing slash).
        return ATProtoSyntax.isValidRecordKeyBytes(bytes.extracting((slash2 &+ 1) ..< count))
    }

    @inlinable
    public static func isValidATURI(
        _ uriString: String,
        grammar: Grammar = .restrictedOrSpace,
        acceptingLegacySpaceForm: Bool = false
    ) -> Bool {
        withSyntaxSpan(uriString) { bytes in
            isValidATURIBytes(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
        }
    }

    // MARK: Offset-parsing AT-URI validator

    @inlinable
    public static func parseATURI(
        _ uriString: String,
        grammar: Grammar = .restrictedOrSpace,
        acceptingLegacySpaceForm: Bool = false
    ) -> Result<ParsedATURI, SyntaxFailure> {
        withSyntaxSpan(uriString) { bytes in
            parseATURIBytes(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
        }
    }

    @inlinable
    public static func parseATURIBytes(
        _ bytes: Span<UInt8>,
        grammar: Grammar,
        acceptingLegacySpaceForm: Bool
    ) -> Result<ParsedATURI, SyntaxFailure> {
        let count = bytes.count
        guard count <= 8192 else { return .failure("longer than 8192 bytes") }
        guard count >= 5, bytes[0] == 0x61, bytes[1] == 0x74, bytes[2] == 0x3A else {
            return .failure(grammar == .restricted ? "must start with \"at://\"" : "must start with \"at://\" or \"at:space/\"")
        }

        if bytes[3] != 0x2F || bytes[4] != 0x2F {
            if grammar == .restrictedOrSpace, count >= 9,
               bytes[3] == 0x73, bytes[4] == 0x70, bytes[5] == 0x61,
               bytes[6] == 0x63, bytes[7] == 0x65, bytes[8] == 0x2F
            {
                return parseSpaceBytes(bytes.extracting(9 ..< count))
            }
            return .failure(grammar == .restricted ? "must start with \"at://\"" : "must start with \"at://\" or \"at:space/\"")
        }

        // Single-pass authority parse starting at byte 5, stopping at '/' or end.
        guard count > 5, bytes[5] != 0x2F else {
            return .failure("authority is missing")
        }

        var flags: UInt8 = 0
        var didMethodEnd: UInt16 = 0
        var didSecondColon: Int16 = -1
        var slash1 = 5

        if count >= 37,
           bytes[5] == 0x64, bytes[6] == 0x69, bytes[7] == 0x64, bytes[8] == 0x3A,
           bytes[9] == 0x70, bytes[10] == 0x6C, bytes[11] == 0x63, bytes[12] == 0x3A,
           count == 37 || bytes[37] == 0x2F,
           bytes.withUnsafeBufferPointer({ buf -> Bool in
               guard let base = buf.baseAddress else { return false }
               return SyntaxByte.isLowerOrDigit16(SyntaxByte.loadSIMD16(base, at: 13))
                   && SyntaxByte.isLowerOrDigit16(SyntaxByte.loadSIMD16(base, at: 21))
           })
        {
            slash1 = 37
            flags |= 1 << 2
            didMethodEnd = 7
            didSecondColon = -1
        } else if count >= 9,
                  bytes[5] == 0x64, bytes[6] == 0x69, bytes[7] == 0x64, bytes[8] == 0x3A
        {
            // Inline DID parse until '/' or end.
            var pos = 9
            if count >= 13, bytes[12] == 0x3A,
               SyntaxByte.isLower(bytes[9]), SyntaxByte.isLower(bytes[10]), SyntaxByte.isLower(bytes[11])
            {
                pos = 12
            } else {
                while pos < count, SyntaxByte.isLower(bytes[pos]) {
                    pos &+= 1
                }
                guard pos > 9, pos < count, bytes[pos] == 0x3A else {
                    return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
                }
            }
            let methodEndPos = pos
            pos &+= 1
            let bodyStart = pos
            guard pos < count, bytes[pos] != 0x2F else {
                return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
            }

            // Fast SIMD16 skip for lowercase/digit DID identifiers (did:plc:...).
            // '/' (0x2F) is outside [a-z0-9], so this never overshoots '/'.
            if count &- pos >= 16 {
                let advanced = bytes.withUnsafeBufferPointer { buf -> Int in
                    guard let base = buf.baseAddress else { return pos }
                    var p = pos
                    let limit = count &- 16
                    while p <= limit {
                        if !SyntaxByte.isLowerOrDigit16(SyntaxByte.loadSIMD16(base, at: p)) {
                            break
                        }
                        p &+= 16
                    }
                    return p
                }
                pos = advanced
            }

            var secondColonPos = -1
            while pos < count {
                let b = bytes[pos]
                if b == 0x2F {
                    break
                }
                if b == 0x3A {
                    if secondColonPos == -1 { secondColonPos = pos }
                } else if !SyntaxByte.isDIDBodyNoCol(b) {
                    return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
                }
                pos &+= 1
            }

            let authLen = pos &- 5
            guard authLen <= 2048, pos > bodyStart else {
                return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
            }
            let lastAuth = bytes[pos &- 1]
            guard lastAuth != 0x3A, lastAuth != 0x25 else {
                return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
            }

            slash1 = pos
            flags |= 1 << 2
            didMethodEnd = UInt16(methodEndPos &- 5)
            didSecondColon = secondColonPos == -1 ? -1 : Int16(secondColonPos &- 5)
        } else {
            // Inline Handle parse until '/' or end.
            var pos = 5
            var labelCount = 0
            var labelStart = 5
            var hasUpper = false
            while pos < count {
                let b = bytes[pos]
                if b == 0x2F {
                    break
                }
                if b == 0x2E {
                    let len = pos &- labelStart
                    guard len >= 1, len <= 63,
                          bytes[labelStart] != 0x2D, bytes[pos &- 1] != 0x2D
                    else {
                        return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
                    }
                    labelCount &+= 1
                    labelStart = pos &+ 1
                } else if SyntaxByte.isHandleLow(b) {
                    // fast lowercase/digit/hyphen
                } else if SyntaxByte.isUpper(b) {
                    hasUpper = true
                } else {
                    return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
                }
                pos &+= 1
            }
            let authLen = pos &- 5
            let finalLen = pos &- labelStart
            guard authLen <= 253,
                  finalLen >= 1, finalLen <= 63,
                  bytes[labelStart] != 0x2D, bytes[pos &- 1] != 0x2D
            else {
                return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
            }
            labelCount &+= 1
            guard labelCount >= 2, SyntaxByte.isAlpha(bytes[labelStart]) else {
                return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
            }
            slash1 = pos
            if hasUpper {
                flags |= 1 << 3
            }
        }

        if slash1 == count {
            return .success(ParsedATURI(
                slash1: UInt16(slash1),
                slash2: UInt16(count),
                didMethodEnd: didMethodEnd,
                didSecondColon: didSecondColon,
                flags: flags,
                space: nil
            ))
        }

        // Fast legacy space check only when byte after '/' is 's' (0x73).
        if grammar == .restrictedOrSpace,
           count &- slash1 >= 7,
           bytes[slash1 &+ 1] == 0x73,
           bytes[slash1 &+ 2] == 0x70,
           bytes[slash1 &+ 3] == 0x61,
           bytes[slash1 &+ 4] == 0x63,
           bytes[slash1 &+ 5] == 0x65,
           bytes[slash1 &+ 6] == 0x2F
        {
            guard acceptingLegacySpaceForm else {
                return .failure("a space URI must start with \"at:space/\"")
            }
            return parseLegacySpaceBytes(bytes, slash1: slash1)
        }

        // Single-pass NSID collection parse from `slash1 + 1` until next '/' or end.
        let colStart = slash1 &+ 1
        guard colStart < count, bytes[colStart] != 0x2F else {
            return .failure("trailing slash or empty path segment")
        }

        var pos = colStart
        var segmentCount = 0
        var segmentStart = colStart
        var sawHyphenInCurrent = false
        var nsidFailure: String?

        // Fast SIMD16 prefix over [A-Za-z0-9.] (never matches '/').
        if count &- pos >= 16 {
            let (newPos, newStart, newCount, simdErr) = bytes.withUnsafeBufferPointer { buf -> (Int, Int, Int, Int) in
                guard let base = buf.baseAddress else { return (pos, segmentStart, 0, 0) }
                var p = pos
                var sStart = segmentStart
                var sCount = 0
                let limit = count &- 16
                let dotVec = SIMD16<UInt8>(repeating: 0x2E)
                while p <= limit {
                    let vec = SyntaxByte.loadSIMD16(base, at: p)
                    guard SyntaxByte.isAlnumOrDot16(vec) else { return (p, sStart, sCount, 0) }
                    var dotMask = SyntaxByte.bitmask16(vec .== dotVec)
                    while dotMask != 0 {
                        let dotPos = p &+ dotMask.trailingZeroBitCount
                        let len = dotPos &- sStart
                        if len < 1 { return (p, sStart, sCount, 1) }
                        if len > 63 { return (p, sStart, sCount, 2) }
                        sCount &+= 1
                        sStart = dotPos &+ 1
                        dotMask &= dotMask &- 1
                    }
                    p &+= 16
                }
                return (p, sStart, sCount, 0)
            }
            pos = newPos
            segmentStart = newStart
            segmentCount = newCount
            if simdErr == 1 {
                nsidFailure = "has an empty segment"
            } else if simdErr == 2 {
                nsidFailure = "has a segment longer than 63 characters"
            }
        }

        while pos < count {
            let b = bytes[pos]
            if b == 0x2F {
                break
            }
            if nsidFailure == nil {
                if b == 0x2E {
                    let len = pos &- segmentStart
                    if len < 1 {
                        nsidFailure = "has an empty segment"
                    } else if len > 63 {
                        nsidFailure = "has a segment longer than 63 characters"
                    } else if bytes[segmentStart] == 0x2D || bytes[pos &- 1] == 0x2D {
                        nsidFailure = "has a segment that starts or ends with a hyphen"
                    } else {
                        segmentCount &+= 1
                        segmentStart = pos &+ 1
                        sawHyphenInCurrent = false
                    }
                } else if SyntaxByte.isNSIDChar(b) {
                    if b == 0x2D { sawHyphenInCurrent = true }
                } else {
                    nsidFailure = "contains a character outside A-Z a-z 0-9 . -"
                }
            }
            pos &+= 1
        }

        let slash2 = pos
        if slash2 < count {
            // Validate slash structure on remainder before reporting NSID failure if needed.
            if slash2 &+ 1 == count || bytes[slash2 &+ 1] == 0x2F {
                return .failure("trailing slash or empty path segment")
            }
        }

        if nsidFailure == nil {
            let colLen = slash2 &- colStart
            let finalLen = slash2 &- segmentStart
            if colLen > 317 {
                nsidFailure = "longer than 317 characters"
            } else if finalLen < 1 {
                nsidFailure = "has an empty segment"
            } else if finalLen > 63 {
                nsidFailure = "has a segment longer than 63 characters"
            } else if bytes[segmentStart] == 0x2D || bytes[slash2 &- 1] == 0x2D {
                nsidFailure = "has a segment that starts or ends with a hyphen"
            } else {
                segmentCount &+= 1
                if segmentCount < 3 {
                    nsidFailure = "needs at least three segments"
                } else if !SyntaxByte.isAlpha(bytes[colStart]) {
                    nsidFailure = "first segment must start with a letter"
                } else if !SyntaxByte.isAlpha(bytes[segmentStart]) {
                    nsidFailure = "name segment must start with a letter"
                } else if sawHyphenInCurrent {
                    nsidFailure = "name segment must contain only letters and digits"
                }
            }
        }

        if let reason = nsidFailure {
            return .failure("collection is not an NSID (\(reason))")
        }
        flags |= 1 << 0

        if slash2 < count {
            let rkeyStart = slash2 &+ 1
            let rkeyLen = count &- rkeyStart
            // Fast SIMD16 / SIMD8 path for >=8 byte valid rkeys (isRkeyChar* never matches '/').
            var rkeyPos = rkeyStart
            if rkeyLen <= 512, rkeyLen >= 16 {
                let simdOk = bytes.withUnsafeBufferPointer { buf -> Bool in
                    guard let base = buf.baseAddress else { return false }
                    var p = rkeyStart
                    let limit = count &- 16
                    while p <= limit {
                        if !SyntaxByte.isRkeyChar16(SyntaxByte.loadSIMD16(base, at: p)) {
                            return false
                        }
                        p &+= 16
                    }
                    if p < count {
                        return SyntaxByte.isRkeyChar16(SyntaxByte.loadSIMD16(base, at: limit))
                    }
                    return true
                }
                if simdOk {
                    flags |= 1 << 1
                    return .success(ParsedATURI(
                        slash1: UInt16(slash1),
                        slash2: UInt16(slash2),
                        didMethodEnd: didMethodEnd,
                        didSecondColon: didSecondColon,
                        flags: flags,
                        space: nil
                    ))
                }
            } else if rkeyLen >= 8, rkeyLen < 16 {
                let simdOk = bytes.withUnsafeBufferPointer { buf -> Bool in
                    guard let base = buf.baseAddress else { return false }
                    return SyntaxByte.isRkeyChar8(SyntaxByte.loadSIMD8(base, at: rkeyStart))
                        && SyntaxByte.isRkeyChar8(SyntaxByte.loadSIMD8(base, at: count &- 8))
                }
                if simdOk {
                    flags |= 1 << 1
                    return .success(ParsedATURI(
                        slash1: UInt16(slash1),
                        slash2: UInt16(slash2),
                        didMethodEnd: didMethodEnd,
                        didSecondColon: didSecondColon,
                        flags: flags,
                        space: nil
                    ))
                }
            }

            while rkeyPos < count {
                let b = bytes[rkeyPos]
                if b == 0x2F {
                    if rkeyPos &+ 1 == count || bytes[rkeyPos &+ 1] == 0x2F {
                        return .failure("trailing slash or empty path segment")
                    }
                    return .failure("too many path segments")
                }
                if !SyntaxByte.isRkeyChar(b) {
                    return .failure("record key is not valid (contains a character outside A-Z a-z 0-9 . - _ : ~)")
                }
                rkeyPos &+= 1
            }
            if rkeyLen > 512 {
                return .failure("record key is not valid (longer than 512 characters)")
            }
            if rkeyLen == 1 && bytes[rkeyStart] == 0x2E {
                return .failure("record key is not valid (must not be \".\" or \"..\")")
            }
            if rkeyLen == 2 && bytes[rkeyStart] == 0x2E && bytes[rkeyStart &+ 1] == 0x2E {
                return .failure("record key is not valid (must not be \".\" or \"..\")")
            }
            flags |= 1 << 1
        }

        return .success(ParsedATURI(
            slash1: UInt16(slash1),
            slash2: UInt16(slash2),
            didMethodEnd: didMethodEnd,
            didSecondColon: didSecondColon,
            flags: flags,
            space: nil
        ))
    }

    @usableFromInline
    @inline(never)
    internal static func fallbackLegacySpaceOrAuthorityFailure(
        _ bytes: Span<UInt8>,
        grammar: Grammar,
        acceptingLegacySpaceForm: Bool
    ) -> Result<ParsedATURI, SyntaxFailure> {
        if grammar == .restrictedOrSpace {
            let count = bytes.count
            let slash = findSlash(bytes, from: 5)
            if slash > 5, count &- slash >= 7,
               bytes[slash &+ 1] == 0x73, bytes[slash &+ 2] == 0x70, bytes[slash &+ 3] == 0x61,
               bytes[slash &+ 4] == 0x63, bytes[slash &+ 5] == 0x65, bytes[slash &+ 6] == 0x2F
            {
                var excluded = false
                for i in 5 ..< slash where isLegacyAuthorityExcluded(bytes[i]) {
                    excluded = true
                    break
                }
                if !excluded {
                    guard acceptingLegacySpaceForm else {
                        return .failure("a space URI must start with \"at:space/\"")
                    }
                    return parseLegacySpaceBytes(bytes, slash1: slash)
                }
            }
        }
        return .failure("authority is neither a DID nor a handle")
    }

    @usableFromInline
    @inline(never)
    internal static func parseLegacySpaceBytes(_ bytes: Span<UInt8>, slash1: Int) -> Result<ParsedATURI, SyntaxFailure> {
        let authSlice = bytes.extracting(5 ..< slash1)
        let tailSlice = bytes.extracting((slash1 &+ 7) ..< bytes.count)
        return _parseSpaceAuthAndTail(authSlice: authSlice, tail: tailSlice)
    }

    @usableFromInline
    @inline(never)
    internal static func parseSpaceBytes(_ bodyBytes: Span<UInt8>) -> Result<ParsedATURI, SyntaxFailure> {
        let count = bodyBytes.count
        guard count > 0 else { return .failure("authority is missing") }
        let s1 = findSlash(bodyBytes, from: 0)
        guard s1 > 0 else { return .failure("authority is missing") }
        let authSlice = bodyBytes.extracting(0 ..< s1)
        if s1 == count {
            // No '/' after authority: validate DID first, then fail path count check.
            guard case .success = ATProtoSyntax.parseDIDOffsets(authSlice) else {
                return .failure("the authority of a space URI must be a DID")
            }
            return .failure(
                "a space URI is at:space/{spaceDid}/{type}/{skey}, optionally followed by /{authorDid}/{collection}/{rkey}"
            )
        }
        return _parseSpaceAuthAndTail(authSlice: authSlice, tail: bodyBytes.extracting((s1 &+ 1) ..< count))
    }

    /// Zero-copy `Span<UInt8>` parser for space URI parts:
    /// `authSlice` = `{spaceDid}`, `tail` = `{spaceType}/{skey}[/{authorDid}/{collection}/{rkey}]`.
    private static func _parseSpaceAuthAndTail(
        authSlice: Span<UInt8>,
        tail: Span<UInt8>
    ) -> Result<ParsedATURI, SyntaxFailure> {
        guard authSlice.count > 0 else { return .failure("authority is missing") }
        guard case let .success(didOffsets) = ATProtoSyntax.parseDIDOffsets(authSlice) else {
            return .failure("the authority of a space URI must be a DID")
        }

        let tailCount = tail.count
        // Extract up to 5 path segment boundaries in a single pass, rejecting empty segments
        // before checking segment count to preserve exact diagnostic ordering.
        var p0Start = 0; var p0End = 0
        var p1Start = 0; var p1End = 0
        var p2Start = 0; var p2End = 0
        var p3Start = 0; var p3End = 0
        var p4Start = 0; var p4End = 0
        var pathCount = 0
        var segStart = 0

        while true {
            let slash = findSlash(tail, from: segStart)
            if slash == segStart {
                return .failure("trailing slash or empty path segment")
            }
            switch pathCount {
            case 0: p0Start = segStart; p0End = slash
            case 1: p1Start = segStart; p1End = slash
            case 2: p2Start = segStart; p2End = slash
            case 3: p3Start = segStart; p3End = slash
            case 4: p4Start = segStart; p4End = slash
            default: break
            }
            pathCount &+= 1
            if slash == tailCount {
                break
            }
            segStart = slash &+ 1
        }

        guard pathCount == 2 || pathCount == 5 else {
            return .failure(
                "a space URI is at:space/{spaceDid}/{type}/{skey}, optionally followed by /{authorDid}/{collection}/{rkey}"
            )
        }

        let typeSlice = tail.extracting(p0Start ..< p0End)
        let skeySlice = tail.extracting(p1Start ..< p1End)
        if let reason = ATProtoSyntax.nsidFailureBytes(typeSlice) {
            return .failure("space type is not an NSID (\(reason))")
        }
        if let reason = ATProtoSyntax.recordKeyFailureBytes(skeySlice) {
            return .failure("space key is not a record key (\(reason))")
        }

        var authorDIDStr: String?
        var collectionStr: String?
        var recordKeyStr: String?
        if pathCount == 5 {
            let authorSlice = tail.extracting(p2Start ..< p2End)
            let colSlice = tail.extracting(p3Start ..< p3End)
            let rkeySlice = tail.extracting(p4Start ..< p4End)
            if let reason = ATProtoSyntax.didFailureBytes(authorSlice) {
                return .failure("record author is not a DID (\(reason))")
            }
            if let reason = ATProtoSyntax.nsidFailureBytes(colSlice) {
                return .failure("collection is not an NSID (\(reason))")
            }
            if let reason = ATProtoSyntax.recordKeyFailureBytes(rkeySlice) {
                return .failure("record key is not valid (\(reason))")
            }
            authorDIDStr = authorSlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
            collectionStr = colSlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
            recordKeyStr = rkeySlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        }

        let spaceDIDStr = authSlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        let spaceTypeStr = typeSlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        let skeyStr = skeySlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        return .success(ParsedATURI(
            slash1: 0,
            slash2: 0,
            didMethodEnd: 0,
            didSecondColon: -1,
            flags: 0,
            space: ParsedSpaceURI(
                spaceDID: spaceDIDStr,
                spaceDIDMethodEnd: UInt16(didOffsets.methodEnd),
                spaceDIDSecondColon: Int16(didOffsets.secondColon),
                spaceType: spaceTypeStr,
                skey: skeyStr,
                authorDID: authorDIDStr,
                collection: collectionStr,
                recordKey: recordKeyStr
            )
        ))
    }

    // MARK: SpaceRef

    @inlinable
    public static func parseSpaceRef(_ uriString: String) -> Result<ParsedSpaceRef, SpaceRefFailure> {
        withSyntaxSpan(uriString, parseSpaceRefBytes)
    }

    @inlinable
    public static func parseSpaceRefBytes(_ bytes: Span<UInt8>) -> Result<ParsedSpaceRef, SpaceRefFailure> {
        let count = bytes.count
        guard count <= 8192, count >= 13,
              bytes[0] == 0x61, bytes[1] == 0x74, bytes[2] == 0x3A,
              bytes[3] == 0x73, bytes[4] == 0x70, bytes[5] == 0x61,
              bytes[6] == 0x63, bytes[7] == 0x65, bytes[8] == 0x2F
        else {
            return .failure(.invalidFormatOrLength)
        }

        var slash1 = -1
        var slash2 = -1
        var idx = 9
        while idx < count {
            if bytes[idx] == 0x2F {
                if slash1 == -1 {
                    slash1 = idx
                } else if slash2 == -1 {
                    slash2 = idx
                } else {
                    return .failure(.invalidStructure)
                }
            }
            idx &+= 1
        }
        guard slash1 > 9, slash2 > slash1 &+ 1, slash2 &+ 1 < count else {
            return .failure(.invalidStructure)
        }

        let didSlice = bytes.extracting(9 ..< slash1)
        let nsidSlice = bytes.extracting((slash1 &+ 1) ..< slash2)
        let rkeySlice = bytes.extracting((slash2 &+ 1) ..< count)

        if let reason = ATProtoSyntax.didFailureBytes(didSlice) {
            let s = didSlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
            return .failure(.invalidDID(value: s, reason: reason))
        }
        if let reason = ATProtoSyntax.nsidFailureBytes(nsidSlice) {
            let s = nsidSlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
            return .failure(.invalidNSID(value: s, reason: reason))
        }
        if let reason = ATProtoSyntax.recordKeyFailureBytes(rkeySlice) {
            let s = rkeySlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
            return .failure(.invalidRecordKey(value: s, reason: reason))
        }

        let spaceDID = didSlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        let spaceType = nsidSlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        let skey = rkeySlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        return .success(ParsedSpaceRef(spaceDID: spaceDID, spaceType: spaceType, skey: skey))
    }
}
