import Foundation

/// A repository revision (`rev`): a TID, 13 characters of sortable base32.
///
/// A TID packs a 53-bit microsecond timestamp and a 10-bit clock identifier
/// into 64 bits, so string order is time order. ``next(after:now:clockID:)``
/// allocates revisions that never repeat or go backwards.
public struct PublicRepositoryTID: Hashable, Sendable, Comparable, CustomStringConvertible {
    public let value: String

    public init(_ value: String) throws {
        var mutable = value
        let valid = mutable.withUTF8 { buf -> Bool in
            let span = Span<UInt8>(_unsafeElements: buf)
            guard span.count == 13, Self.isValidLeadingByte(span[0]) else {
                return false
            }
            for i in 1 ..< 13 {
                if !Self.isValidByte(span[i]) {
                    return false
                }
            }
            return true
        }
        guard valid else {
            throw PublicRepositoryDomainError.invalidRevision
        }
        self.value = mutable
    }

    internal init(uncheckedValue value: consuming String) {
        self.value = value
    }

    @inline(__always)
    internal static func isValidLeadingByte(_ byte: UInt8) -> Bool {
        (byte >= 0x32 && byte <= 0x37) || (byte >= 0x61 && byte <= 0x62)
    }

    @inline(__always)
    internal static func isValidByte(_ byte: UInt8) -> Bool {
        (byte >= 0x32 && byte <= 0x37) || (byte >= 0x61 && byte <= 0x7a)
    }

    @inline(__always)
    private static func alphabetValue(_ byte: UInt8) -> UInt64 {
        if byte >= 0x61 {
            return UInt64(byte - 0x61 + 6)
        }
        return UInt64(byte - 0x32)
    }

    public var description: String { value }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.value < rhs.value
    }
}

public extension PublicRepositoryTID {
    private static let alphabet: [UInt8] = Array("234567abcdefghijklmnopqrstuvwxyz".utf8)

    /// Builds a TID from its two fields.
    ///
    /// - Parameters:
    ///   - microsecondsSinceEpoch: The timestamp; must fit in 53 bits.
    ///   - clockID: The clock identifier; must fit in 10 bits.
    /// - Throws: ``PublicRepositoryDomainError/invalidRevision`` if either
    ///   field is out of range.
    init(microsecondsSinceEpoch: UInt64, clockID: UInt16) throws {
        guard microsecondsSinceEpoch < (1 << 53), clockID < (1 << 10) else {
            throw PublicRepositoryDomainError.invalidRevision
        }
        var raw = (microsecondsSinceEpoch << 10) | UInt64(clockID)
        let encoded = String(unsafeUninitializedCapacity: 13) { buf in
            let table = Self.alphabet
            var out = MutableSpan<UInt8>(_unsafeElements: buf)
            var index = 12
            while index >= 0 {
                out[index] = table[Int(raw & 0x1f)]
                raw >>= 5
                index -= 1
            }
            return 13
        }
        self.init(uncheckedValue: encoded)
    }

    private var rawValue: UInt64 {
        var acc: UInt64 = 0
        for byte in value.utf8 {
            acc = (acc << 5) | Self.alphabetValue(byte)
        }
        return acc
    }

    /// The timestamp field, in microseconds since the Unix epoch.
    var microsecondsSinceEpoch: UInt64 { rawValue >> 10 }

    /// The clock identifier field.
    var clockID: UInt16 { UInt16(rawValue & 0x3ff) }

    /// The timestamp as a date.
    var date: Date {
        Date(timeIntervalSince1970: Double(microsecondsSinceEpoch) / 1_000_000)
    }

    /// Whether this revision is further in the future than `tolerance`
    /// allows.
    ///
    /// The repository specification says revisions "in the future (beyond a
    /// fudge factor) should be ignored and not processed".
    ///
    /// - Parameters:
    ///   - now: The reference time.
    ///   - tolerance: Allowed clock drift, in seconds. Defaults to five
    ///     minutes.
    func isInFuture(comparedTo now: Date = Date(), tolerance: TimeInterval = 300) -> Bool {
        date.timeIntervalSince(now) > tolerance
    }

    /// A revision for the current time that is strictly greater than
    /// `previous`.
    ///
    /// If the clock reads later than `previous`, the result carries the
    /// current time. If it does not (two commits in one microsecond, or a
    /// clock that stepped backwards), the result is `previous`'s timestamp
    /// plus one microsecond. Either way revisions only ever increase, which
    /// is the monotonicity the specification requires.
    ///
    /// - Parameters:
    ///   - previous: The repository's current revision, if it has one.
    ///   - now: The current time.
    ///   - clockID: Clock identifier for the new TID; a random value by
    ///     default.
    /// - Throws: ``PublicRepositoryDomainError/invalidRevision`` only if the
    ///   timestamp no longer fits in 53 bits.
    static func next(
        after previous: PublicRepositoryTID?,
        now: Date = Date(),
        clockID: UInt16 = UInt16.random(in: 0 ..< 1_024)
    ) throws -> PublicRepositoryTID {
        let nowMicroseconds = UInt64(max(0, now.timeIntervalSince1970) * 1_000_000)
        let candidate = try PublicRepositoryTID(
            microsecondsSinceEpoch: nowMicroseconds,
            clockID: clockID
        )
        guard let previous, !(previous < candidate) else { return candidate }
        return try PublicRepositoryTID(
            microsecondsSinceEpoch: previous.microsecondsSinceEpoch + 1,
            clockID: clockID
        )
    }
}
