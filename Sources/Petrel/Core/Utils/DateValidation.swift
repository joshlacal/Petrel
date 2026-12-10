import Foundation
import PetrelSyntaxCore

/// The Lexicon `datetime` string format: a timestamp that keeps the exact string
/// it was decoded from.
///
/// Validation follows https://atproto.com/specs/lexicon#datetime — the
/// intersection of RFC 3339, ISO 8601 and WHATWG HTML datetimes:
///
/// - `YYYY-MM-DDTHH:MM:SS` with an upper-case `T`, exactly four year digits and
///   two digits in every other field; whole seconds are required
/// - optional fractional seconds of any length
/// - a mandatory timezone: upper-case `Z` or `±HH:MM`; `-00:00` is not allowed
/// - no surrounding whitespace, at most 64 characters
/// - the fields must name a real instant (no month 13, no 30 February, no hour
///   24, no second 60), and the instant must fall in years 0000–9999 once
///   converted to UTC
///
/// Parsing does not use Foundation's ISO 8601 parser, so results are identical on
/// every platform.
///
/// ```swift
/// let created = try ATProtocolDate(datetimeString: "1985-04-12T23:20:50.123Z")
/// created.iso8601String                     // "1985-04-12T23:20:50.123Z", verbatim
/// ATProtocolDate.isValidDatetime("1985-04-12T23:20:50.123")   // false: no timezone
/// try ATProtocolDate.normalizeDatetime("1985-04-12 23:20:50") // "1985-04-12T23:20:50.000Z"
/// ```
public struct ATProtocolDate: Codable, Hashable, Equatable, Sendable, ATProtocolValue {
    public func toCBORValue() throws -> Any {
        try checkedString()
    }

    /// Seconds since the Foundation reference date. A plain Double keeps this type's
    /// layout fixed; a stored Foundation.Date is resilient, so every copy and destroy
    /// of a record holding one goes through runtime value witnesses.
    @usableFromInline
    internal let _referenceInterval: Double

    @inlinable
    public var date: Date {
        Date(timeIntervalSinceReferenceDate: _referenceInterval)
    }

    /// Compact wire-spelling storage. Canonical UTC millisecond (`YYYY-MM-DDTHH:MM:SS.sssZ`)
    /// and whole-second (`YYYY-MM-DDTHH:MM:SSZ`) spellings round-trip losslessly from `date`
    /// with zero heap allocation; all other wire spellings are kept verbatim.
    @usableFromInline
    internal enum RawStorage: Sendable {
        case none
        case canonicalMillisZ
        case canonicalSecondsZ
        case verbatim(String)
    }

    @usableFromInline
    internal let rawStorage: RawStorage

    public var toDate: Date {
        date
    }

    /// Wraps a `Date`. Any `Date` is accepted here; one outside years 0000–9999
    /// cannot be written as an atproto datetime and throws when it is encoded.
    /// Use ``init(validating:)`` to find out at the point of construction.
    public init(date: Date) {
        _referenceInterval = date.timeIntervalSinceReferenceDate
        rawStorage = .none
    }

    @usableFromInline
    internal init(date: Date, rawStorage: RawStorage) {
        _referenceInterval = date.timeIntervalSinceReferenceDate
        self.rawStorage = rawStorage
    }

    @usableFromInline
    @inline(__always)
    internal init(_referenceInterval: Double, rawStorage: RawStorage) {
        self._referenceInterval = _referenceInterval
        self.rawStorage = rawStorage
    }

    init(date: Date, rawString: String) {
        _referenceInterval = date.timeIntervalSinceReferenceDate
        rawStorage = .verbatim(rawString)
    }

    @_documentation(visibility: internal)
    public init(_petrelMacroValidatedCanonicalMillisZ timeIntervalSince1970: Double) {
        _referenceInterval = timeIntervalSince1970 - 978_307_200.0
        rawStorage = .canonicalMillisZ
    }

    @_documentation(visibility: internal)
    public init(_petrelMacroValidatedCanonicalSecondsZ timeIntervalSince1970: Double) {
        _referenceInterval = timeIntervalSince1970 - 978_307_200.0
        rawStorage = .canonicalSecondsZ
    }

    @_documentation(visibility: internal)
    public init(_petrelMacroValidatedVerbatim rawString: String, timeIntervalSince1970: Double) {
        _referenceInterval = timeIntervalSince1970 - 978_307_200.0
        rawStorage = .verbatim(rawString)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let dateString = try container.decode(String.self)

        switch DatetimeSyntax.parseClassified(dateString) {
        case let .success(parsed):
            _referenceInterval = parsed.referenceInterval
            switch parsed.kind {
            case .canonicalMillisZ:
                rawStorage = .canonicalMillisZ
            case .canonicalSecondsZ:
                rawStorage = .canonicalSecondsZ
            case .other:
                rawStorage = .verbatim(dateString)
            }
        case let .failure(failure):
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "Invalid AT Protocol datetime \(syntaxExcerpt(dateString)): \(failure.reason)",
                    underlyingError: ATProtocolError.invalidDatetime(
                        "Invalid datetime \(syntaxExcerpt(dateString)): \(failure.reason)"
                    )
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(checkedString())
    }

    public static func == (lhs: ATProtocolDate, rhs: ATProtocolDate) -> Bool {
        lhs._referenceInterval == rhs._referenceInterval
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(date)
    }

    /// The string to write: the wire string when there is one, otherwise the
    /// formatted date — refusing a date that has no valid datetime form.
    @usableFromInline
    internal func checkedString() throws -> String {
        switch rawStorage {
        case let .verbatim(rawString):
            return rawString
        case .canonicalMillisZ:
            return DatetimeSyntax.formatCanonicalMillisZ(date)
        case .canonicalSecondsZ:
            return DatetimeSyntax.formatCanonicalSecondsZ(date)
        case .none:
            return try normalizedString()
        }
    }
}

// MARK: - Validation, parsing and formatting

public extension ATProtocolDate {
    /// Parses a datetime string, returning `nil` if it is not a valid atproto
    /// datetime. The string is kept verbatim for re-encoding.
    init?(iso8601String: String) {
        guard case let .success(parsed) = PetrelSyntaxCore.DatetimeSyntax.parseClassified(iso8601String) else {
            return nil
        }
        switch parsed.kind {
        case .canonicalMillisZ:
            self.init(_referenceInterval: parsed.referenceInterval, rawStorage: .canonicalMillisZ)
        case .canonicalSecondsZ:
            self.init(_referenceInterval: parsed.referenceInterval, rawStorage: .canonicalSecondsZ)
        case .other:
            self.init(_referenceInterval: parsed.referenceInterval, rawStorage: .verbatim(iso8601String))
        }
    }

    /// Parses a datetime string, throwing ``ATProtocolError/invalidDatetime(_:)``
    /// with the reason when it is not a valid atproto datetime. The string is kept
    /// verbatim for re-encoding.
    init(datetimeString: String) throws {
        switch PetrelSyntaxCore.DatetimeSyntax.parseClassified(datetimeString) {
        case let .success(parsed):
            switch parsed.kind {
            case .canonicalMillisZ:
                self.init(_referenceInterval: parsed.referenceInterval, rawStorage: .canonicalMillisZ)
            case .canonicalSecondsZ:
                self.init(_referenceInterval: parsed.referenceInterval, rawStorage: .canonicalSecondsZ)
            case .other:
                self.init(_referenceInterval: parsed.referenceInterval, rawStorage: .verbatim(datetimeString))
            }
        case let .failure(failure):
            throw Self._invalidDatetimeError(datetimeString, failure.reason)
        }
    }

    @inline(never)
    private static func _invalidDatetimeError(_ datetimeString: String, _ reason: String) -> ATProtocolError {
        .invalidDatetime("Invalid datetime \(syntaxExcerpt(datetimeString)): \(reason)")
    }

    /// Wraps a `Date`, throwing ``ATProtocolError/invalidDatetime(_:)`` if it
    /// falls outside years 0000–9999 and so has no atproto datetime form.
    init(validating date: Date) throws {
        _ = try DatetimeSyntax.format(date).mapError { ATProtocolError.invalidDatetime($0.reason) }.get()
        self.init(date: date)
    }

    /// Whether `string` is a valid atproto datetime: correct syntax, a real
    /// calendar instant, and a UTC year in 0000–9999.
    @inlinable
    static func isValidDatetime(_ string: String) -> Bool {
        DatetimeSyntax.isValidDatetime(string)
    }

    /// The datetime string: the exact wire string for a decoded value, otherwise
    /// the date at millisecond precision in UTC (`YYYY-MM-DDTHH:MM:SS.sssZ`).
    ///
    /// For a value created from a `Date` outside years 0000–9999 this is an
    /// ISO 8601 expanded-year string, which is not a valid atproto datetime;
    /// encoding such a value throws. See ``isRepresentable``.
    var iso8601String: String {
        switch rawStorage {
        case let .verbatim(rawString):
            return rawString
        case .canonicalMillisZ:
            return DatetimeSyntax.formatCanonicalMillisZ(date)
        case .canonicalSecondsZ:
            return DatetimeSyntax.formatCanonicalSecondsZ(date)
        case .none:
            return DatetimeSyntax.formatUnchecked(date)
        }
    }

    /// Whether this value can be written as an atproto datetime. `false` only for
    /// a value created from a `Date` outside years 0000–9999.
    var isRepresentable: Bool {
        switch rawStorage {
        case .verbatim, .canonicalMillisZ, .canonicalSecondsZ:
            return true
        case .none:
            if case .success = DatetimeSyntax.format(date) { return true }
            return false
        }
    }

    /// The canonical form: millisecond precision, UTC, `Z` suffix
    /// (`YYYY-MM-DDTHH:MM:SS.sssZ`), rounded to the nearest millisecond. Unlike
    /// ``iso8601String`` this never returns the wire string, so two values for the
    /// same instant give the same result. Throws
    /// ``ATProtocolError/invalidDatetime(_:)`` outside years 0000–9999.
    func normalizedString() throws -> String {
        try DatetimeSyntax.format(date).mapError { ATProtocolError.invalidDatetime($0.reason) }.get()
    }

    /// Converts a loosely formatted timestamp into the canonical atproto form
    /// (`YYYY-MM-DDTHH:MM:SS.sssZ`).
    ///
    /// Besides every valid datetime, this accepts the near-misses that occur in
    /// older records: a missing timezone (read as UTC), lower-case `t` / `z`, a
    /// space or underscore between date and time, offsets written `+HHMM` or
    /// `+HH`, `-00:00`, a missing seconds field, a date with no time, and
    /// surrounding whitespace. Field ranges are still enforced. Throws
    /// ``ATProtocolError/invalidDatetime(_:)`` when the input cannot be read.
    static func normalizeDatetime(_ string: String) throws -> String {
        switch DatetimeSyntax.parse(string, lenient: true) {
        case let .success(date):
            return try DatetimeSyntax.format(date).mapError { ATProtocolError.invalidDatetime($0.reason) }.get()
        case let .failure(failure):
            throw ATProtocolError.invalidDatetime(
                "Cannot normalize datetime \(syntaxExcerpt(string)): \(failure.reason)"
            )
        }
    }

    /// As ``normalizeDatetime(_:)``, but returns the UNIX epoch
    /// (`1970-01-01T00:00:00.000Z`) for input that cannot be read, matching
    /// `normalizeDatetimeAlways` in `@atproto/syntax`. Only for display or sort
    /// keys where a placeholder is acceptable; never for data that is written back.
    static func normalizeDatetimeAlways(_ string: String) -> String {
        (try? normalizeDatetime(string)) ?? "1970-01-01T00:00:00.000Z"
    }
}

// MARK: - Comparable Conformance

extension ATProtocolDate: Comparable {
    public static func < (lhs: ATProtocolDate, rhs: ATProtocolDate) -> Bool {
        lhs.date < rhs.date
    }
}

// MARK: - Forwarding wrapper to PetrelSyntaxCore.DatetimeSyntax

@usableFromInline
internal enum DatetimeSyntax {
    @usableFromInline
    internal enum WireKind {
        case canonicalMillisZ
        case canonicalSecondsZ
        case other
    }

    @usableFromInline
    internal struct ParsedStrict {
        @usableFromInline let referenceInterval: Double
        @usableFromInline let kind: WireKind

        @inlinable
        var date: Date {
            Date(timeIntervalSinceReferenceDate: referenceInterval)
        }

        @inlinable
        init(date: Date, kind: WireKind) {
            referenceInterval = date.timeIntervalSinceReferenceDate
            self.kind = kind
        }

        @inline(__always)
        @inlinable
        init(_ parsed: PetrelSyntaxCore.DatetimeSyntax.ParsedStrict) {
            referenceInterval = parsed.referenceInterval
            switch parsed.kind {
            case .canonicalMillisZ:
                kind = .canonicalMillisZ
            case .canonicalSecondsZ:
                kind = .canonicalSecondsZ
            case .other:
                kind = .other
            }
        }
    }

    @inlinable
    static func isValidDatetimeBytes(_ bytes: Span<UInt8>) -> Bool {
        PetrelSyntaxCore.DatetimeSyntax.isValidDatetimeBytes(bytes)
    }

    @inlinable
    static func isValidDatetime(_ string: String) -> Bool {
        PetrelSyntaxCore.DatetimeSyntax.isValidDatetime(string)
    }

    static func parse(_ string: String, lenient: Bool = false) -> Result<Date, SyntaxFailure> {
        PetrelSyntaxCore.DatetimeSyntax.parse(string, lenient: lenient).mapError(SyntaxFailure.init)
    }

    @inlinable
    static func parseClassified(_ string: String) -> Result<ParsedStrict, SyntaxFailure> {
        switch PetrelSyntaxCore.DatetimeSyntax.parseClassified(string) {
        case let .success(parsed): return .success(ParsedStrict(parsed))
        case let .failure(failure): return .failure(SyntaxFailure(failure))
        }
    }

    @inlinable
    static func parseStrictBytes(_ bytes: Span<UInt8>) -> Result<ParsedStrict, SyntaxFailure> {
        switch PetrelSyntaxCore.DatetimeSyntax.parseStrictBytes(bytes) {
        case let .success(parsed): return .success(ParsedStrict(parsed))
        case let .failure(failure): return .failure(SyntaxFailure(failure))
        }
    }

    static func format(_ date: Date) -> Result<String, PetrelSyntaxCore.SyntaxFailure> {
        PetrelSyntaxCore.DatetimeSyntax.format(date)
    }

    @inlinable
    static func formatCanonicalMillisZ(_ date: Date) -> String {
        PetrelSyntaxCore.DatetimeSyntax.formatCanonicalMillisZ(date)
    }

    @inlinable
    static func formatCanonicalSecondsZ(_ date: Date) -> String {
        PetrelSyntaxCore.DatetimeSyntax.formatCanonicalSecondsZ(date)
    }

    @inlinable
    static func writeCanonicalUTF8(
        _ date: Date,
        includeMillis: Bool,
        to dst: UnsafeMutablePointer<UInt8>
    ) -> Int {
        PetrelSyntaxCore.DatetimeSyntax.writeCanonicalUTF8(date, includeMillis: includeMillis, to: dst)
    }

    static func formatUnchecked(_ date: Date) -> String {
        PetrelSyntaxCore.DatetimeSyntax.formatUnchecked(date)
    }
}
