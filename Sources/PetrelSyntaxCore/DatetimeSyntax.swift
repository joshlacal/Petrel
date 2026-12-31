//
//  DatetimeSyntax.swift
//
//  Hand-written AT Protocol datetime scanner and formatter using proleptic
//  Gregorian arithmetic, shared between Petrel runtime types and
//  PetrelMacrosPlugin compile-time literal validators.
//

import Foundation

/// Hand-written datetime scanner and formatter using proleptic Gregorian
/// arithmetic, so behaviour does not depend on Foundation's parser or the host
/// platform.
public enum DatetimeSyntax {
    public enum WireKind: Sendable, Equatable {
        case canonicalMillisZ
        case canonicalSecondsZ
        case other
    }

    public struct ParsedStrict: Sendable, Equatable {
        public let referenceInterval: Double
        public let kind: WireKind

        @inlinable
        public var date: Date {
            Date(timeIntervalSinceReferenceDate: referenceInterval)
        }

        @inlinable
        public init(date: Date, kind: WireKind) {
            referenceInterval = date.timeIntervalSinceReferenceDate
            self.kind = kind
        }

        @inlinable
        public init(referenceInterval: Double, kind: WireKind) {
            self.referenceInterval = referenceInterval
            self.kind = kind
        }
    }

    private struct Cursor: ~Copyable, ~Sendable {
        var index = 0

        @inline(__always)
        func atEnd(in bytes: Span<UInt8>) -> Bool {
            index >= bytes.count
        }

        /// Consumes exactly `count` ASCII digits and returns their value.
        @inline(__always)
        mutating func digits(_ count: Int, in bytes: Span<UInt8>) -> Int? {
            guard index + count <= bytes.count else { return nil }
            var value = 0
            for offset in 0 ..< count {
                let byte = bytes[index + offset]
                guard SyntaxByte.isDigit(byte) else { return nil }
                value = value * 10 + Int(byte - 0x30)
            }
            index += count
            return value
        }

        @inline(__always)
        mutating func eat(_ byte: UInt8, in bytes: Span<UInt8>) -> Bool {
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        @inline(__always)
        mutating func eatSign(in bytes: Span<UInt8>) -> UInt8? {
            guard index < bytes.count else { return nil }
            let b = bytes[index]
            guard b == DatetimeSyntax.plus || b == DatetimeSyntax.minus else { return nil }
            index += 1
            return b
        }

        @inline(__always)
        mutating func eatLenientSeparator(in bytes: Span<UInt8>) -> Bool {
            guard index < bytes.count else { return false }
            let b = bytes[index]
            guard b == DatetimeSyntax.letterT || b == 0x74 || b == 0x20 || b == 0x5F else { return false }
            index += 1
            return true
        }

        @inline(__always)
        mutating func eatLenientZ(in bytes: Span<UInt8>) -> Bool {
            guard index < bytes.count else { return false }
            let b = bytes[index]
            guard b == DatetimeSyntax.letterZ || b == 0x7A else { return false }
            index += 1
            return true
        }

        /// Consumes a run of digits (possibly empty) as a decimal fraction.
        mutating func fraction(in bytes: Span<UInt8>) -> (value: Double, digitCount: Int) {
            var acc: UInt64 = 0
            var usedDigits = 0
            var count = 0
            while index < bytes.count {
                let d = bytes[index] &- 0x30
                guard d <= 9 else { break }
                if usedDigits < 17 {
                    acc = acc &* 10 &+ UInt64(d)
                    usedDigits += 1
                }
                count += 1
                index += 1
            }
            if usedDigits == 0 { return (0.0, 0) }
            return (Double(acc) / DatetimeSyntax.pow10Table(usedDigits), count)
        }
    }

    @usableFromInline internal static let letterT: UInt8 = 0x54
    @usableFromInline internal static let letterZ: UInt8 = 0x5A
    @usableFromInline internal static let minus: UInt8 = 0x2D
    @usableFromInline internal static let plus: UInt8 = 0x2B
    @usableFromInline internal static let colon: UInt8 = 0x3A
    @usableFromInline internal static let dot: UInt8 = 0x2E

    @usableFromInline internal static let twoDigitTable: StaticString =
        "00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899"

    @inline(__always)
    @inlinable
    internal static func pow10Table(_ digits: Int) -> Double {
        switch digits {
        case 1: return 1e1
        case 2: return 1e2
        case 3: return 1e3
        case 4: return 1e4
        case 5: return 1e5
        case 6: return 1e6
        case 7: return 1e7
        case 8: return 1e8
        case 9: return 1e9
        case 10: return 1e10
        case 11: return 1e11
        case 12: return 1e12
        case 13: return 1e13
        case 14: return 1e14
        case 15: return 1e15
        case 16: return 1e16
        default: return 1e17
        }
    }

    public enum Policy: Sendable, Equatable {
        /// Strict consumer policy (`ATProtocolDate`): rejects leap seconds (`:60`)
        /// and checks UTC year `0000...9999` at second resolution.
        case strict
        /// Existing Lexicon `datetime` format compatibility mode: accepts leap
        /// seconds (`second <= 60`) and checks UTC year `0000...9999` at minute
        /// resolution (`localMinutes - offsetMinutes`).
        case lexicon
    }

    // MARK: Allocation-free Bool validator

    /// Allocation-free strict RFC 3339 / ATProto datetime validator directly over `Span<UInt8>`.
    /// Skips Gregorian epoch conversion and `Date` construction except for the rare year 0000/9999
    /// non-zero timezone boundary check.
    @inlinable
    public static func isValidDatetimeBytes(_ bytes: Span<UInt8>) -> Bool {
        isValidDatetimeBytes(bytes, policy: .strict)
    }

    /// Allocation-free ATProto datetime validator directly over `Span<UInt8>` under an explicit policy.
    @inlinable
    public static func isValidDatetimeBytes(_ bytes: Span<UInt8>, policy: Policy) -> Bool {
        let count = bytes.count
        guard count >= 20 && count <= 64 else { return false }

        // Branchless check of all 5 fixed separators: YYYY-MM-DDTHH:MM:SS
        let sepCheck = (bytes[4] ^ 0x2D) | (bytes[7] ^ 0x2D)
            | (bytes[10] ^ 0x54) | (bytes[13] ^ 0x3A) | (bytes[16] ^ 0x3A)
        guard sepCheck == 0 else { return false }

        // Branchless check of all 14 fixed ASCII digits: ((d &+ 6) | d) & 0xF0 == 0 iff d <= 9.
        let y0 = bytes[0] &- 0x30; let y1 = bytes[1] &- 0x30; let y2 = bytes[2] &- 0x30; let y3 = bytes[3] &- 0x30
        let m0 = bytes[5] &- 0x30; let m1 = bytes[6] &- 0x30
        let d0 = bytes[8] &- 0x30; let d1 = bytes[9] &- 0x30
        let h0 = bytes[11] &- 0x30; let h1 = bytes[12] &- 0x30
        let n0 = bytes[14] &- 0x30; let n1 = bytes[15] &- 0x30
        let s0 = bytes[17] &- 0x30; let s1 = bytes[18] &- 0x30

        let badDigits = (
            ((y0 &+ 6) | y0) | ((y1 &+ 6) | y1) | ((y2 &+ 6) | y2) | ((y3 &+ 6) | y3)
                | ((m0 &+ 6) | m0) | ((m1 &+ 6) | m1)
                | ((d0 &+ 6) | d0) | ((d1 &+ 6) | d1)
                | ((h0 &+ 6) | h0) | ((h1 &+ 6) | h1)
                | ((n0 &+ 6) | n0) | ((n1 &+ 6) | n1)
                | ((s0 &+ 6) | s0) | ((s1 &+ 6) | s1)
        ) & 0xF0
        guard badDigits == 0 else { return false }

        let year = Int(y0) &* 1000 &+ Int(y1) &* 100 &+ Int(y2) &* 10 &+ Int(y3)
        let month = Int(m0) &* 10 &+ Int(m1)
        let day = Int(d0) &* 10 &+ Int(d1)
        let hour = Int(h0) &* 10 &+ Int(h1)
        let minute = Int(n0) &* 10 &+ Int(n1)
        let second = Int(s0) &* 10 &+ Int(s1)

        let maxSecond = policy == .lexicon ? 60 : 59
        guard month >= 1 && month <= 12 else { return false }
        guard day >= 1 && (day <= 28 || day <= daysInMonth(year: year, month: month)) else { return false }
        guard hour <= 23 && minute <= 59 && second <= maxSecond else { return false }

        // Fast path A: canonical 24-byte `YYYY-MM-DDTHH:MM:SS.sssZ`
        if count == 24 && bytes[19] == 0x2E && bytes[23] == 0x5A {
            let f0 = bytes[20] &- 0x30
            let f1 = bytes[21] &- 0x30
            let f2 = bytes[22] &- 0x30
            return ((((f0 &+ 6) | f0) | ((f1 &+ 6) | f1) | ((f2 &+ 6) | f2)) & 0xF0) == 0
        }

        // Fast path B: canonical 20-byte `YYYY-MM-DDTHH:MM:SSZ`
        if count == 20 && bytes[19] == 0x5A {
            return true
        }

        // General strict tail: optional fractional digits + mandatory 'Z' or ±HH:MM
        var pos = 19
        if bytes[pos] == 0x2E {
            pos &+= 1
            let fracStart = pos
            while pos < count && (bytes[pos] &- 0x30) <= 9 {
                pos &+= 1
            }
            guard pos > fracStart else { return false }
        }

        guard pos < count else { return false }
        let tzByte = bytes[pos]
        if tzByte == 0x5A {
            return pos &+ 1 == count
        }
        guard tzByte == 0x2B || tzByte == 0x2D else { return false }
        pos &+= 1
        guard count &- pos == 5 && bytes[pos &+ 2] == 0x3A else { return false }

        let oh0 = bytes[pos] &- 0x30; let oh1 = bytes[pos &+ 1] &- 0x30
        let om0 = bytes[pos &+ 3] &- 0x30; let om1 = bytes[pos &+ 4] &- 0x30
        guard ((((oh0 &+ 6) | oh0) | ((oh1 &+ 6) | oh1) | ((om0 &+ 6) | om0) | ((om1 &+ 6) | om1)) & 0xF0) == 0 else {
            return false
        }
        let offsetHour = Int(oh0) &* 10 &+ Int(oh1)
        let offsetMinute = Int(om0) &* 10 &+ Int(om1)
        guard offsetHour <= 23 && offsetMinute <= 59 else { return false }
        guard !(tzByte == 0x2D && offsetHour == 0 && offsetMinute == 0) else { return false }

        if (year == 0 || year == 9999) && (offsetHour != 0 || offsetMinute != 0) {
            let sign: Int64 = tzByte == 0x2D ? -1 : 1
            return isBoundaryUTCInRange(
                days: daysFromCivil(year: year, month: month, day: day),
                localMinutes: Int64(hour &* 60 &+ minute),
                localSeconds: Int64(hour &* 3600 &+ minute &* 60 &+ second),
                offsetMinutes: Int64(offsetHour &* 60 &+ offsetMinute) &* sign,
                policy: policy
            )
        }
        return true
    }

    @inlinable
    internal static func isBoundaryUTCInRange(
        days: Int64,
        localMinutes: Int64,
        localSeconds: Int64,
        offsetMinutes: Int64,
        policy: Policy
    ) -> Bool {
        switch policy {
        case .strict:
            let seconds = days &* 86400 &+ localSeconds &- (offsetMinutes &* 60)
            let utcYear = civilFromDays(floorDivide(seconds, 86400)).year
            return utcYear >= 0 && utcYear <= 9999
        case .lexicon:
            let utcMinutes = days &* 1440 &+ localMinutes &- offsetMinutes
            let lowerBound = daysFromCivil(year: 0, month: 1, day: 1) &* 1440
            let upperBound = daysFromCivil(year: 10000, month: 1, day: 1) &* 1440
            return utcMinutes >= lowerBound && utcMinutes < upperBound
        }
    }

    @inlinable
    public static func isValidDatetime(_ string: String) -> Bool {
        withSyntaxSpan(string) { isValidDatetimeBytes($0, policy: .strict) }
    }

    @inlinable
    public static func isValidDatetime(_ string: String, policy: Policy) -> Bool {
        withSyntaxSpan(string) { isValidDatetimeBytes($0, policy: policy) }
    }

    // MARK: Parsing

    /// Parses a datetime. `lenient` is the tolerant grammar used only by
    /// `normalizeDatetime`; validation always uses the strict one.
    public static func parse(_ string: String, lenient: Bool = false) -> Result<Date, SyntaxFailure> {
        if !lenient {
            return parseClassified(string).map(\.date)
        }
        let input = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return withSyntaxSpan(input) { bytes -> Result<Date, SyntaxFailure> in
            guard bytes.count <= 64 else { return .failure("longer than 64 characters") }
            var cursor = Cursor()
            return scanLenient(&cursor, in: bytes)
        }
    }

    @inlinable
    public static func parseClassified(_ string: String) -> Result<ParsedStrict, SyntaxFailure> {
        withSyntaxSpan(string) { parseStrictBytes($0) }
    }

    /// Single-pass branchless/SWAR strict RFC 3339 parser directly over `Span<UInt8>`.
    @inlinable
    public static func parseStrictBytes(_ bytes: Span<UInt8>) -> Result<ParsedStrict, SyntaxFailure> {
        let count = bytes.count
        guard count <= 64 else { return .failure("longer than 64 characters") }
        guard count >= 20 else {
            return scanStrictSlow(bytes)
        }

        // Branchless check of all 5 fixed separators: YYYY-MM-DDTHH:MM:SS
        let sepCheck = (bytes[4] ^ 0x2D) | (bytes[7] ^ 0x2D)
            | (bytes[10] ^ 0x54) | (bytes[13] ^ 0x3A) | (bytes[16] ^ 0x3A)
        guard sepCheck == 0 else {
            return scanStrictSlow(bytes)
        }

        // Branchless check of all 14 fixed ASCII digits: ((d &+ 6) | d) & 0xF0 == 0 iff d <= 9.
        let y0 = bytes[0] &- 0x30; let y1 = bytes[1] &- 0x30; let y2 = bytes[2] &- 0x30; let y3 = bytes[3] &- 0x30
        let m0 = bytes[5] &- 0x30; let m1 = bytes[6] &- 0x30
        let d0 = bytes[8] &- 0x30; let d1 = bytes[9] &- 0x30
        let h0 = bytes[11] &- 0x30; let h1 = bytes[12] &- 0x30
        let n0 = bytes[14] &- 0x30; let n1 = bytes[15] &- 0x30
        let s0 = bytes[17] &- 0x30; let s1 = bytes[18] &- 0x30

        let badDigits = (
            ((y0 &+ 6) | y0) | ((y1 &+ 6) | y1) | ((y2 &+ 6) | y2) | ((y3 &+ 6) | y3)
                | ((m0 &+ 6) | m0) | ((m1 &+ 6) | m1)
                | ((d0 &+ 6) | d0) | ((d1 &+ 6) | d1)
                | ((h0 &+ 6) | h0) | ((h1 &+ 6) | h1)
                | ((n0 &+ 6) | n0) | ((n1 &+ 6) | n1)
                | ((s0 &+ 6) | s0) | ((s1 &+ 6) | s1)
        ) & 0xF0
        guard badDigits == 0 else {
            return scanStrictSlow(bytes)
        }

        let year = Int(y0) &* 1000 &+ Int(y1) &* 100 &+ Int(y2) &* 10 &+ Int(y3)
        let month = Int(m0) &* 10 &+ Int(m1)
        let day = Int(d0) &* 10 &+ Int(d1)
        let hour = Int(h0) &* 10 &+ Int(h1)
        let minute = Int(n0) &* 10 &+ Int(n1)
        let second = Int(s0) &* 10 &+ Int(s1)

        // Fast path A: canonical 24-byte `YYYY-MM-DDTHH:MM:SS.sssZ` (99.8% of ATProto datetimes)
        if count == 24 && bytes[19] == 0x2E && bytes[23] == 0x5A {
            let f0 = bytes[20] &- 0x30
            let f1 = bytes[21] &- 0x30
            let f2 = bytes[22] &- 0x30
            if ((((f0 &+ 6) | f0) | ((f1 &+ 6) | f1) | ((f2 &+ 6) | f2)) & 0xF0) == 0 {
                guard month >= 1 && month <= 12 else { return .failure("month must be 01 to 12") }
                guard day >= 1 && (day <= 28 || day <= daysInMonth(year: year, month: month)) else {
                    return .failure("day is not valid for the month")
                }
                guard hour <= 23 else { return .failure("hour must be 00 to 23") }
                guard minute <= 59 else { return .failure("minute must be 00 to 59") }
                guard second <= 59 else { return .failure("second must be 00 to 59") }

                let ms = Int(f0) &* 100 &+ Int(f1) &* 10 &+ Int(f2)
                let days = daysFromCivil(year: year, month: month, day: day)
                let seconds = days &* 86400 &+ Int64(hour &* 3600 &+ minute &* 60 &+ second)
                let unix = Double(seconds) + Double(ms) / 1000.0
                return .success(ParsedStrict(referenceInterval: unix - 978_307_200.0, kind: .canonicalMillisZ))
            }
            return scanStrictSlow(bytes)
        }

        // Fast path B: canonical 20-byte `YYYY-MM-DDTHH:MM:SSZ`
        if count == 20 && bytes[19] == 0x5A {
            guard month >= 1 && month <= 12 else { return .failure("month must be 01 to 12") }
            guard day >= 1 && (day <= 28 || day <= daysInMonth(year: year, month: month)) else {
                return .failure("day is not valid for the month")
            }
            guard hour <= 23 else { return .failure("hour must be 00 to 23") }
            guard minute <= 59 else { return .failure("minute must be 00 to 59") }
            guard second <= 59 else { return .failure("second must be 00 to 59") }

            let days = daysFromCivil(year: year, month: month, day: day)
            let seconds = days &* 86400 &+ Int64(hour &* 3600 &+ minute &* 60 &+ second)
            return .success(ParsedStrict(referenceInterval: Double(seconds) - 978_307_200.0, kind: .canonicalSecondsZ))
        }

        // General strict path (arbitrary fractional precision and/or ±HH:MM offset).
        var pos = 19
        var fraction = 0.0
        if bytes[pos] == 0x2E {
            pos &+= 1
            let fracStart = pos
            var acc: UInt64 = 0
            var used = 0
            while pos < count {
                let d = bytes[pos] &- 0x30
                guard d <= 9 else { break }
                if used < 17 {
                    acc = acc &* 10 &+ UInt64(d)
                    used &+= 1
                }
                pos &+= 1
            }
            guard pos > fracStart else {
                return .failure("fractional seconds need at least one digit")
            }
            fraction = Double(acc) / pow10Table(used)
        }

        guard pos < count else {
            return .failure("timezone is required: upper-case \"Z\" or ±HH:MM")
        }

        var offsetSeconds = 0
        let tzByte = bytes[pos]
        if tzByte == 0x5A {
            pos &+= 1
        } else if tzByte == 0x2B || tzByte == 0x2D {
            pos &+= 1
            guard count &- pos == 5, bytes[pos &+ 2] == 0x3A else {
                if count &- pos >= 5, bytes[pos &+ 2] == 0x3A {
                    return scanStrictSlow(bytes)
                }
                return .failure("timezone offset must be ±HH:MM")
            }
            let oh0 = bytes[pos] &- 0x30; let oh1 = bytes[pos &+ 1] &- 0x30
            let om0 = bytes[pos &+ 3] &- 0x30; let om1 = bytes[pos &+ 4] &- 0x30
            guard ((((oh0 &+ 6) | oh0) | ((oh1 &+ 6) | oh1) | ((om0 &+ 6) | om0) | ((om1 &+ 6) | om1)) & 0xF0) == 0 else {
                return .failure("timezone offset must be ±HH:MM")
            }
            let offsetHour = Int(oh0) &* 10 &+ Int(oh1)
            let offsetMinute = Int(om0) &* 10 &+ Int(om1)
            guard offsetHour <= 23, offsetMinute <= 59 else {
                return .failure("timezone offset is out of range")
            }
            guard !(tzByte == 0x2D && offsetHour == 0 && offsetMinute == 0) else {
                return .failure("\"-00:00\" is not allowed; use \"Z\" or \"+00:00\"")
            }
            offsetSeconds = (offsetHour &* 3600 &+ offsetMinute &* 60) &* (tzByte == 0x2D ? -1 : 1)
            pos &+= 5
        } else {
            return .failure("timezone is required: upper-case \"Z\" or ±HH:MM")
        }

        guard pos == count else { return .failure("unexpected characters after the timezone") }

        switch instant(
            year: year, month: month, day: day, hour: hour, minute: minute, second: second,
            fraction: fraction, offsetSeconds: offsetSeconds
        ) {
        case let .success(date):
            return .success(ParsedStrict(date: date, kind: .other))
        case let .failure(failure):
            return .failure(failure)
        }
    }

    @usableFromInline
    @inline(never)
    internal static func scanStrictSlow(_ bytes: Span<UInt8>) -> Result<ParsedStrict, SyntaxFailure> {
        var cursor = Cursor()
        switch scanStrict(&cursor, in: bytes) {
        case let .success(date):
            return .success(ParsedStrict(date: date, kind: .other))
        case let .failure(failure):
            return .failure(failure)
        }
    }

    private static func scanStrict(_ cursor: inout Cursor, in bytes: Span<UInt8>) -> Result<Date, SyntaxFailure> {
        guard let year = cursor.digits(4, in: bytes), cursor.eat(minus, in: bytes),
              let month = cursor.digits(2, in: bytes), cursor.eat(minus, in: bytes),
              let day = cursor.digits(2, in: bytes)
        else {
            return .failure("date must be YYYY-MM-DD")
        }
        guard cursor.eat(letterT, in: bytes) else {
            return .failure("date and time must be separated by an upper-case \"T\"")
        }
        guard let hour = cursor.digits(2, in: bytes), cursor.eat(colon, in: bytes),
              let minute = cursor.digits(2, in: bytes), cursor.eat(colon, in: bytes),
              let second = cursor.digits(2, in: bytes)
        else {
            return .failure("time must be HH:MM:SS with whole seconds")
        }

        var fraction = 0.0
        if cursor.eat(dot, in: bytes) {
            let parsed = cursor.fraction(in: bytes)
            guard parsed.digitCount > 0 else {
                return .failure("fractional seconds need at least one digit")
            }
            fraction = parsed.value
        }

        var offsetSeconds = 0
        if cursor.eat(letterZ, in: bytes) {
            offsetSeconds = 0
        } else if let sign = cursor.eatSign(in: bytes) {
            guard let offsetHour = cursor.digits(2, in: bytes),
                  cursor.eat(colon, in: bytes),
                  let offsetMinute = cursor.digits(2, in: bytes)
            else {
                return .failure("timezone offset must be ±HH:MM")
            }
            guard offsetHour <= 23, offsetMinute <= 59 else {
                return .failure("timezone offset is out of range")
            }
            guard !(sign == minus && offsetHour == 0 && offsetMinute == 0) else {
                return .failure("\"-00:00\" is not allowed; use \"Z\" or \"+00:00\"")
            }
            offsetSeconds = (offsetHour * 3600 + offsetMinute * 60) * (sign == minus ? -1 : 1)
        } else {
            return .failure("timezone is required: upper-case \"Z\" or ±HH:MM")
        }

        guard cursor.atEnd(in: bytes) else { return .failure("unexpected characters after the timezone") }

        return instant(
            year: year, month: month, day: day, hour: hour, minute: minute, second: second,
            fraction: fraction, offsetSeconds: offsetSeconds
        )
    }

    private static func scanLenient(_ cursor: inout Cursor, in bytes: Span<UInt8>) -> Result<Date, SyntaxFailure> {
        guard let year = cursor.digits(4, in: bytes), cursor.eat(minus, in: bytes),
              let month = cursor.digits(2, in: bytes), cursor.eat(minus, in: bytes),
              let day = cursor.digits(2, in: bytes)
        else {
            return .failure("date must be YYYY-MM-DD")
        }

        var hour = 0
        var minute = 0
        var second = 0
        var fraction = 0.0
        var offsetSeconds = 0

        if !cursor.atEnd(in: bytes) {
            // "T", "t", space or underscore between date and time.
            guard cursor.eatLenientSeparator(in: bytes) else {
                return .failure("unexpected characters after the date")
            }
            guard let parsedHour = cursor.digits(2, in: bytes),
                  cursor.eat(colon, in: bytes),
                  let parsedMinute = cursor.digits(2, in: bytes)
            else {
                return .failure("time must be HH:MM or HH:MM:SS")
            }
            hour = parsedHour
            minute = parsedMinute
            if cursor.eat(colon, in: bytes) {
                guard let parsedSecond = cursor.digits(2, in: bytes) else {
                    return .failure("seconds must be two digits")
                }
                second = parsedSecond
                if cursor.eat(dot, in: bytes) {
                    fraction = cursor.fraction(in: bytes).value
                }
            }

            if cursor.eatLenientZ(in: bytes) {
                offsetSeconds = 0
            } else if let sign = cursor.eatSign(in: bytes) {
                guard let offsetHour = cursor.digits(2, in: bytes) else {
                    return .failure("timezone offset must be ±HH:MM, ±HHMM or ±HH")
                }
                var offsetMinute = 0
                if !cursor.atEnd(in: bytes) {
                    _ = cursor.eat(colon, in: bytes)
                    guard let parsedMinute = cursor.digits(2, in: bytes) else {
                        return .failure("timezone offset must be ±HH:MM, ±HHMM or ±HH")
                    }
                    offsetMinute = parsedMinute
                }
                guard offsetHour <= 23, offsetMinute <= 59 else {
                    return .failure("timezone offset is out of range")
                }
                offsetSeconds = (offsetHour * 3600 + offsetMinute * 60) * (sign == minus ? -1 : 1)
            }
            guard cursor.atEnd(in: bytes) else { return .failure("unexpected trailing characters") }
        }

        return instant(
            year: year, month: month, day: day, hour: hour, minute: minute, second: second,
            fraction: fraction, offsetSeconds: offsetSeconds
        )
    }

    /// Range-checks the fields and converts them to an instant.
    @inlinable
    internal static func instant(
        year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int,
        fraction: Double, offsetSeconds: Int
    ) -> Result<Date, SyntaxFailure> {
        guard (1 ... 12).contains(month) else { return .failure("month must be 01 to 12") }
        guard day >= 1, (day <= 28 || day <= daysInMonth(year: year, month: month)) else {
            return .failure("day is not valid for the month")
        }
        guard hour <= 23 else { return .failure("hour must be 00 to 23") }
        guard minute <= 59 else { return .failure("minute must be 00 to 59") }
        // RFC 3339 permits a leap second (":60"), but neither reference
        // implementation accepts one and `Date` cannot represent it.
        guard second <= 59 else { return .failure("second must be 00 to 59") }

        let days = daysFromCivil(year: year, month: month, day: day)
        let seconds = days * 86400 + Int64(hour * 3600 + minute * 60 + second) - Int64(offsetSeconds)
        if offsetSeconds != 0 && (year == 0 || year == 9999) {
            let utcYear = civilFromDays(floorDivide(seconds, 86400)).year
            guard utcYear >= 0 else { return .failure("normalizes to a year before 0000 in UTC") }
            guard utcYear <= 9999 else { return .failure("normalizes to a year after 9999 in UTC") }
        }

        return .success(Date(timeIntervalSince1970: Double(seconds) + fraction))
    }

    // MARK: Formatting

    /// `YYYY-MM-DDTHH:MM:SS.sssZ`, or a failure outside years 0000–9999.
    public static func format(_ date: Date) -> Result<String, SyntaxFailure> {
        guard let fields = utcFields(date), (0 ... 9999).contains(fields.year) else {
            return .failure(
                SyntaxFailure("Date \(date.timeIntervalSince1970) is outside years 0000-9999 and has no atproto datetime form")
            )
        }
        return .success(renderCanonical(fields))
    }

    @inlinable
    public static func formatCanonicalMillisZ(_ date: Date) -> String {
        guard let fields = utcFields(date), (0 ... 9999).contains(fields.year) else {
            return formatUnchecked(date)
        }
        return renderCanonical(fields)
    }

    @inlinable
    public static func formatCanonicalSecondsZ(_ date: Date) -> String {
        guard let fields = utcFields(date), (0 ... 9999).contains(fields.year) else {
            return formatUnchecked(date)
        }
        return String(unsafeUninitializedCapacity: 20) { raw in
            writeSecondsZ(fields, to: raw.baseAddress!)
            return 20
        }
    }

    /// Writes canonical 24-byte `YYYY-MM-DDTHH:MM:SS.sssZ` or 20-byte `YYYY-MM-DDTHH:MM:SSZ`
    /// directly into caller-provided stack storage. Returns byte count written (24 or 20),
    /// or `0` if `date` is outside years 0000–9999.
    @inlinable
    public static func writeCanonicalUTF8(
        _ date: Date,
        includeMillis: Bool,
        to dst: UnsafeMutablePointer<UInt8>
    ) -> Int {
        guard let fields = utcFields(date), fields.year >= 0 && fields.year <= 9999 else {
            return 0
        }
        if includeMillis {
            writeMillisZ(fields, to: dst)
            return 24
        } else {
            writeSecondsZ(fields, to: dst)
            return 20
        }
    }

    /// As `format`, but falls back to the ISO 8601 expanded-year form
    /// (`+YYYYYY-…` / `-YYYYYY-…`) outside years 0000–9999. Not a valid atproto
    /// datetime in that case; used only for display of an unencodable value.
    @inline(never)
    public static func formatUnchecked(_ date: Date) -> String {
        guard let fields = utcFields(date) else {
            return String(describing: date.timeIntervalSince1970)
        }
        if (0 ... 9999).contains(fields.year) {
            return renderCanonical(fields)
        }
        return render(fields, year: (fields.year < 0 ? "-" : "+") + pad(abs(fields.year), 6))
    }

    @usableFromInline
    internal struct Fields {
        @usableFromInline let year: Int
        @usableFromInline let month: Int
        @usableFromInline let day: Int
        @usableFromInline let hour: Int
        @usableFromInline let minute: Int
        @usableFromInline let second: Int
        @usableFromInline let millisecond: Int

        @inlinable
        internal init(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int, millisecond: Int) {
            self.year = year
            self.month = month
            self.day = day
            self.hour = hour
            self.minute = minute
            self.second = second
            self.millisecond = millisecond
        }
    }

    @inlinable
    internal static func utcFields(_ date: Date) -> Fields? {
        let milliseconds = (date.timeIntervalSince1970 * 1000).rounded()
        // Keep well inside Int64 so the arithmetic below cannot overflow.
        guard milliseconds.isFinite, abs(milliseconds) < 8.0e18 else { return nil }
        let total = Int64(milliseconds)
        let millisecond: Int
        let days: Int64
        let secondOfDay: Int
        if total >= 0 {
            let uTotal = UInt64(bitPattern: total)
            let uSec = uTotal / 1000
            millisecond = Int(uTotal &- uSec &* 1000)
            let uDays = uSec / 86400
            secondOfDay = Int(uSec &- uDays &* 86400)
            days = Int64(bitPattern: uDays)
        } else {
            let seconds = floorDivide(total, 1000)
            millisecond = Int(total &- seconds &* 1000)
            days = floorDivide(seconds, 86400)
            secondOfDay = Int(seconds &- days &* 86400)
        }
        let civil = civilFromDays(days)
        let hour = secondOfDay / 3600
        let rem = secondOfDay &- hour &* 3600
        let minute = rem / 60
        let second = rem &- minute &* 60
        return Fields(
            year: civil.year, month: civil.month, day: civil.day,
            hour: hour, minute: minute, second: second,
            millisecond: millisecond
        )
    }

    @inline(__always)
    @inlinable
    internal static func writeTwoDigits(_ value: Int, to dst: UnsafeMutablePointer<UInt8>, at offset: Int) {
        let pair = UnsafeRawPointer(twoDigitTable.utf8Start)
            .loadUnaligned(fromByteOffset: value &* 2, as: UInt16.self)
        UnsafeMutableRawPointer(dst).storeBytes(of: pair, toByteOffset: offset, as: UInt16.self)
    }

    @inline(__always)
    @inlinable
    internal static func writeSecondsZ(_ fields: Fields, to dst: UnsafeMutablePointer<UInt8>) {
        let y = fields.year
        writeTwoDigits(y / 100, to: dst, at: 0)
        writeTwoDigits(y % 100, to: dst, at: 2)
        dst[4] = 0x2D
        writeTwoDigits(fields.month, to: dst, at: 5)
        dst[7] = 0x2D
        writeTwoDigits(fields.day, to: dst, at: 8)
        dst[10] = 0x54
        writeTwoDigits(fields.hour, to: dst, at: 11)
        dst[13] = 0x3A
        writeTwoDigits(fields.minute, to: dst, at: 14)
        dst[16] = 0x3A
        writeTwoDigits(fields.second, to: dst, at: 17)
        dst[19] = 0x5A
    }

    @inline(__always)
    @inlinable
    internal static func writeMillisZ(_ fields: Fields, to dst: UnsafeMutablePointer<UInt8>) {
        let y = fields.year
        writeTwoDigits(y / 100, to: dst, at: 0)
        writeTwoDigits(y % 100, to: dst, at: 2)
        dst[4] = 0x2D
        writeTwoDigits(fields.month, to: dst, at: 5)
        dst[7] = 0x2D
        writeTwoDigits(fields.day, to: dst, at: 8)
        dst[10] = 0x54
        writeTwoDigits(fields.hour, to: dst, at: 11)
        dst[13] = 0x3A
        writeTwoDigits(fields.minute, to: dst, at: 14)
        dst[16] = 0x3A
        writeTwoDigits(fields.second, to: dst, at: 17)
        dst[19] = 0x2E
        let ms = fields.millisecond
        dst[20] = UInt8(0x30 &+ (ms / 100))
        writeTwoDigits(ms % 100, to: dst, at: 21)
        dst[23] = 0x5A
    }

    /// Formats a 4-digit-year UTC timestamp directly into a single 24-byte ASCII buffer.
    @inline(__always)
    @inlinable
    internal static func renderCanonical(_ fields: Fields) -> String {
        String(unsafeUninitializedCapacity: 24) { raw in
            writeMillisZ(fields, to: raw.baseAddress!)
            return 24
        }
    }

    private static func render(_ fields: Fields, year: String) -> String {
        "\(year)-\(pad(fields.month, 2))-\(pad(fields.day, 2))T\(pad(fields.hour, 2)):\(pad(fields.minute, 2)):\(pad(fields.second, 2)).\(pad(fields.millisecond, 3))Z"
    }

    private static func pad(_ value: Int, _ width: Int) -> String {
        let digits = String(value)
        return digits.count >= width ? digits : String(repeating: "0", count: width - digits.count) + digits
    }

    // MARK: Proleptic Gregorian calendar arithmetic

    @inline(__always)
    @inlinable
    internal static func floorDivide(_ value: Int64, _ divisor: Int64) -> Int64 {
        let quotient = value / divisor
        return (value % divisor != 0 && (value < 0) != (divisor < 0)) ? quotient - 1 : quotient
    }

    @inline(__always)
    @inlinable
    internal static func isLeapYear(_ year: Int) -> Bool {
        (year & 3 == 0 && year % 100 != 0) || year % 400 == 0
    }

    @inline(__always)
    @inlinable
    internal static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 2: return isLeapYear(year) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    /// Days since 1970-01-01 for a proleptic Gregorian date.
    @inline(__always)
    @inlinable
    internal static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let adjustedYear = Int64(month <= 2 ? year - 1 : year)
        let era = adjustedYear >= 0 ? adjustedYear / 400 : (adjustedYear - 399) / 400
        let yearOfEra = adjustedYear - era * 400
        let dayOfYear = Int64((153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1)
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    /// The proleptic Gregorian date for a count of days since 1970-01-01.
    @inline(__always)
    @inlinable
    internal static func civilFromDays(_ days: Int64) -> (year: Int, month: Int, day: Int) {
        let shifted = days + 719_468
        let era = shifted >= 0 ? shifted / 146_097 : (shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthIndex = (5 * dayOfYear + 2) / 153
        let day = Int(dayOfYear - (153 * monthIndex + 2) / 5 + 1)
        let month = Int(monthIndex < 10 ? monthIndex + 3 : monthIndex - 9)
        let year = Int(yearOfEra + era * 400) + (month <= 2 ? 1 : 0)
        return (year, month, day)
    }
}
