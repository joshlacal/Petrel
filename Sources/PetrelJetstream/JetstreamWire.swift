import Foundation
import Petrel
import PetrelFirehose

/// One decoded xrpc.v1.json websocket frame.
enum JetstreamWireFrame {
    case message(JetstreamEvent)
    case error(name: String, message: String?)
    /// A structurally valid frame we don't understand (unknown payload `$type` or legacy
    /// `kind`); skipped for forward compatibility with additive lexicon changes.
    case skipped(type: String?, seq: Int64?)
    /// A known message type whose body is missing required fields or has invalid ones.
    case undecodable(type: String?, seq: Int64?, reason: String)
}

enum JetstreamWireError: Error, Equatable {
    case malformedFrame(String)
}

/// Decoder for proposal-0015 JSON frames:
/// `{"$type":"message","payload":{...}}` / `{"$type":"error","error":...,"message":...}`.
enum JetstreamWire {
    private static let payloadTypePrefix = "network.bsky.jetstream.subscribeEvents#"

    static func decodeFrame(_ data: Data) throws -> JetstreamWireFrame {
        try decodeFrame(data.bytes)
    }

    /// Zero-copy `RawSpan` frame decoder: scans JSON directly over UTF-8 bytes and slices
    /// nested `"record"` / `"identity"` / `"account"` / `"sync"` JSON payloads verbatim
    /// without building Objective-C `JSONSerialization` trees or re-serializing records.
    static func decodeFrame(_ raw: RawSpan) throws -> JetstreamWireFrame {
        try raw.withUnsafeBytes { buf in
            let bytes = Span<UInt8>(_unsafeElements: buf.bindMemory(to: UInt8.self))
            var scanner = JetstreamJSONScanner()
            return try scanner.decodeV2Frame(from: bytes)
        }
    }

    /// Decoder for the legacy `/subscribe` API, whose events are bare objects:
    /// `{"did":…,"time_us":…,"kind":"commit","commit":{…}}`.
    ///
    /// That API has no sequence numbers; its cursor is `time_us`. Events are therefore surfaced
    /// with `seq == timeUS`, so cursor handling is the same for both dialects. A separate integer
    /// `cursor` field, which some hosts add, is kept as `legacyCursor` and not used to resume.
    static func decodeLegacyFrame(_ data: Data) throws -> JetstreamWireFrame {
        try decodeLegacyFrame(data.bytes)
    }

    static func decodeLegacyFrame(_ raw: RawSpan) throws -> JetstreamWireFrame {
        try raw.withUnsafeBytes { buf in
            let bytes = Span<UInt8>(_unsafeElements: buf.bindMemory(to: UInt8.self))
            var scanner = JetstreamJSONScanner()
            return try scanner.decodeLegacyFrame(from: bytes)
        }
    }

    /// `value` as a sequence number or timestamp: a JSON integer in `1 ... 2^53 - 1`. Fractions,
    /// booleans, strings and out-of-range numbers give `nil`, so a malformed value can never move
    /// the cursor (`NSNumber.int64Value` would silently truncate `1000000.5`).
    static func positiveInteger(_ value: Any?) -> Int64? {
        guard let value, !String(describing: type(of: value)).contains("Bool"),
              let number = value as? NSNumber
        else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double >= 1, double <= 9_007_199_254_740_991, double.rounded(.towardZero) == double
        else { return nil }
        let integer = number.int64Value
        guard Double(integer) == double else { return nil }
        return integer
    }

    /// Zero-allocation ASCII RFC 3339 timestamp parser preserving microsecond precision.
    static func microseconds(fromRFC3339 string: String) -> Int64? {
        var mutable = string
        return mutable.withUTF8 { buf in
            microseconds(fromRFC3339: Span<UInt8>(_unsafeElements: buf))
        }
    }

    static func microseconds(fromRFC3339 bytes: Span<UInt8>) -> Int64? {
        // Minimum RFC 3339: YYYY-MM-DDTHH:MM:SSZ (20 bytes)
        let count = bytes.count
        guard count >= 20 else { return nil }

        @inline(__always)
        func digit(_ index: Int) -> Int? {
            let b = bytes[index]
            guard b >= 0x30, b <= 0x39 else { return nil }
            return Int(b - 0x30)
        }

        @inline(__always)
        func twoDigits(_ start: Int) -> Int? {
            guard let d0 = digit(start), let d1 = digit(start + 1) else { return nil }
            return d0 * 10 + d1
        }

        guard let y0 = digit(0), let y1 = digit(1), let y2 = digit(2), let y3 = digit(3),
              bytes[4] == 0x2D, // '-'
              let month = twoDigits(5),
              bytes[7] == 0x2D, // '-'
              let day = twoDigits(8),
              bytes[10] == 0x54 || bytes[10] == 0x74 || bytes[10] == 0x20, // 'T' | 't' | ' '
              let hour = twoDigits(11),
              bytes[13] == 0x3A, // ':'
              let minute = twoDigits(14),
              bytes[16] == 0x3A, // ':'
              let second = twoDigits(17)
        else { return nil }

        let year = y0 * 1000 + y1 * 100 + y2 * 10 + y3
        guard month >= 1 && month <= 12,
              hour >= 0 && hour <= 23,
              minute >= 0 && minute <= 59,
              second >= 0 && second <= 60
        else { return nil }

        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: maxDay = 31
        case 4, 6, 9, 11: maxDay = 30
        case 2: maxDay = isLeap ? 29 : 28
        default: return nil
        }
        guard day >= 1 && day <= maxDay else { return nil }

        var idx = 19
        var micros: Int64 = 0
        if idx < count && bytes[idx] == 0x2E { // '.'
            idx += 1
            let fracStart = idx
            var scale: Int64 = 100_000
            while idx < count, let d = digit(idx) {
                if scale > 0 {
                    micros += Int64(d) * scale
                    scale /= 10
                }
                idx += 1
            }
            guard idx > fracStart else { return nil }
        }

        guard idx < count else { return nil }
        let tzOffsetSeconds: Int64
        let tzByte = bytes[idx]
        if tzByte == 0x5A || tzByte == 0x7A { // 'Z' | 'z'
            guard idx + 1 == count else { return nil }
            tzOffsetSeconds = 0
        } else if tzByte == 0x2B || tzByte == 0x2D { // '+' | '-'
            guard idx + 6 == count,
                  let tzHour = twoDigits(idx + 1),
                  bytes[idx + 3] == 0x3A,
                  let tzMin = twoDigits(idx + 4),
                  tzHour <= 23, tzMin <= 59
            else { return nil }
            let absOffset = Int64(tzHour * 3600 + tzMin * 60)
            tzOffsetSeconds = tzByte == 0x2B ? absOffset : -absOffset
        } else {
            return nil
        }

        // Howard Hinnant's civil-to-days algorithm (days since 1970-01-01).
        let y = Int64(year) - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = Int64((153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1)
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468

        let totalSeconds = days * 86400 + Int64(hour) * 3600 + Int64(minute) * 60 + Int64(second) - tzOffsetSeconds
        let (baseMicros, mulOverflow) = totalSeconds.multipliedReportingOverflow(by: 1_000_000)
        guard !mulOverflow else { return nil }
        let (result, addOverflow) = baseMicros.addingReportingOverflow(micros)
        guard !addOverflow else { return nil }
        return result
    }

    fileprivate static func decodeDetail<T: Decodable>(_ type: T.Type, from slice: Span<UInt8>) -> T? {
        let data = slice.withUnsafeBytes { Data($0) }
        return try? JSONCoders.decode(type, from: data)
    }
}

// MARK: - Zero-Copy RFC 8259 Jetstream JSON Scanner

private struct JetstreamJSONScanner: ~Copyable, ~Sendable {
    private static let maxDepth = 128
    private static let payloadTypePrefixBytes: [UInt8] = Array("network.bsky.jetstream.subscribeEvents#".utf8)
    private static let maxSafeInteger: Int64 = 9_007_199_254_740_991

    private var offset = 0

    private enum ValueKind {
        case object
        case array
        case string
        case number
        case bool
        case null
    }

    mutating func decodeV2Frame(from bytes: Span<UInt8>) throws -> JetstreamWireFrame {
        skipWhitespace(bytes)
        guard offset < bytes.count else {
            throw JetstreamWireError.malformedFrame("empty JSON input")
        }
        guard bytes[offset] == 0x7B /* '{' */ else {
            // Validate that it is at least valid JSON or report malformed
            _ = try scanValue(bytes, depth: 0)
            skipWhitespace(bytes)
            guard offset == bytes.count else {
                throw JetstreamWireError.malformedFrame("trailing tokens after JSON value")
            }
            throw JetstreamWireError.malformedFrame("frame is not a JSON object")
        }

        var envelopeType: String?
        var errorName: String?
        var errorMessage: String?
        var payloadRange: Range<Int>?
        var payloadWasObject = false
        var seen: UInt32 = 0

        offset += 1 // '{'
        skipWhitespace(bytes)
        if offset < bytes.count && bytes[offset] == 0x7D {
            offset += 1
        } else {
            while true {
                skipWhitespace(bytes)
                guard offset < bytes.count && bytes[offset] == 0x22 else {
                    throw JetstreamWireError.malformedFrame("expected object key string")
                }
                let keySpan = try scanStringRange(bytes)
                skipWhitespace(bytes)
                guard offset < bytes.count && bytes[offset] == 0x3A else {
                    throw JetstreamWireError.malformedFrame("expected ':' after object key")
                }
                offset += 1
                skipWhitespace(bytes)

                if keyEquals(bytes, keySpan, "$type") {
                    try claimUniqueKey(&seen, bit: 1 << 0, name: "$type", context: "Jetstream frame")
                    let (range, kind) = try scanValue(bytes, depth: 1)
                    envelopeType = kind == .string ? try decodeString(bytes, range: range) : nil
                } else if keyEquals(bytes, keySpan, "payload") {
                    try claimUniqueKey(&seen, bit: 1 << 1, name: "payload", context: "Jetstream frame")
                    let (range, kind) = try scanValue(bytes, depth: 1)
                    payloadRange = range
                    payloadWasObject = (kind == .object)
                } else if keyEquals(bytes, keySpan, "error") {
                    try claimUniqueKey(&seen, bit: 1 << 2, name: "error", context: "Jetstream frame")
                    let (range, kind) = try scanValue(bytes, depth: 1)
                    errorName = kind == .string ? try decodeString(bytes, range: range) : nil
                } else if keyEquals(bytes, keySpan, "message") {
                    let (range, kind) = try scanValue(bytes, depth: 1)
                    if claimFirstKey(&seen, bit: 1 << 3) {
                        errorMessage = kind == .string ? try decodeString(bytes, range: range) : nil
                    }
                } else {
                    _ = try scanValue(bytes, depth: 1)
                }

                skipWhitespace(bytes)
                guard offset < bytes.count else {
                    throw JetstreamWireError.malformedFrame("unterminated JSON object")
                }
                if bytes[offset] == 0x2C {
                    offset += 1
                    continue
                } else if bytes[offset] == 0x7D {
                    offset += 1
                    break
                } else {
                    throw JetstreamWireError.malformedFrame("expected ',' or '}' in JSON object")
                }
            }
        }
        skipWhitespace(bytes)
        guard offset == bytes.count else {
            throw JetstreamWireError.malformedFrame("trailing bytes after JSON object")
        }

        switch envelopeType {
        case "message":
            guard payloadWasObject, let payloadRange else {
                throw JetstreamWireError.malformedFrame("message frame without payload object")
            }
            let payloadSlice = bytes.extracting(payloadRange)
            var sub = JetstreamJSONScanner()
            return try sub.decodeV2Payload(from: payloadSlice)
        case "error":
            guard let errorName else {
                throw JetstreamWireError.malformedFrame("error frame without error name")
            }
            return .error(name: errorName, message: errorMessage)
        default:
            return .skipped(type: envelopeType, seq: nil)
        }
    }

    private mutating func decodeV2Payload(from bytes: Span<UInt8>) throws -> JetstreamWireFrame {
        var payloadType: String?
        var seq: Int64?
        var did: String?
        var timeUS: Int64?
        var rev: String?
        var operationRaw: String?
        var collection: String?
        var rkey: String?
        var cid: String?
        var recordRange: Range<Int>?
        var identityRange: Range<Int>?
        var accountRange: Range<Int>?
        var syncRange: Range<Int>?
        var infoName: String?
        var infoMessage: String?
        var witnessedAtUS: Int64?
        var seen: UInt32 = 0

        offset = 1 // skip leading '{'
        skipWhitespace(bytes)
        if offset < bytes.count && bytes[offset] == 0x7D {
            offset += 1
        } else {
            while true {
                skipWhitespace(bytes)
                let keySpan = try scanStringRange(bytes)
                skipWhitespace(bytes)
                offset += 1 // ':'
                skipWhitespace(bytes)

                if keyEquals(bytes, keySpan, "$type") {
                    try claimUniqueKey(&seen, bit: 1 << 0, name: "$type", context: "Jetstream payload")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    payloadType = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "seq") {
                    try claimUniqueKey(&seen, bit: 1 << 1, name: "seq", context: "Jetstream payload")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    seq = k == .number ? parsePositiveSafeInt(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "did") {
                    try claimUniqueKey(&seen, bit: 1 << 2, name: "did", context: "Jetstream payload")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    did = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "time") {
                    try claimUniqueKey(&seen, bit: 1 << 3, name: "time", context: "Jetstream payload")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    if k == .string {
                        let s = try decodeString(bytes, range: r)
                        timeUS = JetstreamWire.microseconds(fromRFC3339: s)
                    } else {
                        timeUS = nil
                    }
                } else if keyEquals(bytes, keySpan, "rev") {
                    try claimUniqueKey(&seen, bit: 1 << 4, name: "rev", context: "Jetstream payload")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    rev = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "operation") {
                    try claimUniqueKey(&seen, bit: 1 << 5, name: "operation", context: "Jetstream payload")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    operationRaw = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "collection") {
                    try claimUniqueKey(&seen, bit: 1 << 6, name: "collection", context: "Jetstream payload")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    collection = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "rkey") {
                    try claimUniqueKey(&seen, bit: 1 << 7, name: "rkey", context: "Jetstream payload")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    rkey = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "cid") {
                    try claimUniqueKey(&seen, bit: 1 << 8, name: "cid", context: "Jetstream payload")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    cid = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "record") {
                    try claimUniqueKey(&seen, bit: 1 << 9, name: "record", context: "Jetstream payload")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    recordRange = (k == .object || k == .array) ? r : nil
                } else if keyEquals(bytes, keySpan, "identity") {
                    try claimUniqueKey(&seen, bit: 1 << 10, name: "identity", context: "Jetstream payload")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    identityRange = (k == .object || k == .array) ? r : nil
                } else if keyEquals(bytes, keySpan, "account") {
                    try claimUniqueKey(&seen, bit: 1 << 11, name: "account", context: "Jetstream payload")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    accountRange = (k == .object || k == .array) ? r : nil
                } else if keyEquals(bytes, keySpan, "sync") {
                    try claimUniqueKey(&seen, bit: 1 << 12, name: "sync", context: "Jetstream payload")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    syncRange = (k == .object || k == .array) ? r : nil
                } else if keyEquals(bytes, keySpan, "name") {
                    try claimUniqueKey(&seen, bit: 1 << 13, name: "name", context: "Jetstream payload")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    infoName = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "message") {
                    let (r, k) = try scanValue(bytes, depth: 1)
                    if claimFirstKey(&seen, bit: 1 << 14) {
                        infoMessage = k == .string ? try decodeString(bytes, range: r) : nil
                    }
                } else if keyEquals(bytes, keySpan, "witnessedAt") {
                    // Advisory and outside the lexicon: first occurrence wins, never a rejection.
                    let (r, k) = try scanValue(bytes, depth: 1)
                    if claimFirstKey(&seen, bit: 1 << 15), k == .string {
                        witnessedAtUS = (try? decodeString(bytes, range: r)).flatMap { JetstreamWire.microseconds(fromRFC3339: $0) }
                    }
                } else {
                    _ = try scanValue(bytes, depth: 1)
                }

                skipWhitespace(bytes)
                if bytes[offset] == 0x2C {
                    offset += 1
                } else {
                    offset += 1 // '}'
                    break
                }
            }
        }

        guard let payloadType else {
            return .undecodable(type: nil, seq: seq, reason: "payload without $type")
        }
        let prefix = "network.bsky.jetstream.subscribeEvents#"
        guard payloadType.hasPrefix(prefix) else {
            return .skipped(type: payloadType, seq: seq)
        }
        let name = String(payloadType.dropFirst(prefix.count))
        let envelopeFailure = "payload without a valid seq, did or time"

        switch name {
        case "commit":
            guard let seq, let did, let timeUS else {
                return .undecodable(type: name, seq: seq, reason: envelopeFailure)
            }
            guard let rev else {
                return .undecodable(type: name, seq: seq, reason: "commit without rev")
            }
            guard let operationRaw, let operation = RelayRepoAction(rawValue: operationRaw) else {
                return .undecodable(type: name, seq: seq, reason: "commit without a valid operation")
            }
            guard let collection else {
                return .undecodable(type: name, seq: seq, reason: "commit without collection")
            }
            guard let rkey else {
                return .undecodable(type: name, seq: seq, reason: "commit without rkey")
            }
            let recordJSON = recordRange.map { r in bytes.extracting(r).withUnsafeBytes { Data($0) } }
            return .message(.commit(JetstreamCommitEvent(
                seq: seq, did: did, timeUS: timeUS, rev: rev, operation: operation,
                collection: collection, rkey: rkey, cid: cid, recordJSON: recordJSON,
                witnessedAtUS: witnessedAtUS, legacyCursor: nil
            )))
        case "identity":
            guard let seq, let did, let timeUS else {
                return .undecodable(type: name, seq: seq, reason: envelopeFailure)
            }
            let detail = identityRange.flatMap { JetstreamWire.decodeDetail(ComAtprotoSyncSubscribeRepos.Identity.self, from: bytes.extracting($0)) }
            return .message(.identity(JetstreamIdentityEvent(
                seq: seq, did: did, timeUS: timeUS, identity: detail, witnessedAtUS: witnessedAtUS, legacyCursor: nil
            )))
        case "account":
            guard let seq, let did, let timeUS else {
                return .undecodable(type: name, seq: seq, reason: envelopeFailure)
            }
            let detail = accountRange.flatMap { JetstreamWire.decodeDetail(ComAtprotoSyncSubscribeRepos.Account.self, from: bytes.extracting($0)) }
            return .message(.account(JetstreamAccountEvent(
                seq: seq, did: did, timeUS: timeUS, account: detail, witnessedAtUS: witnessedAtUS, legacyCursor: nil
            )))
        case "sync":
            guard let seq, let did, let timeUS else {
                return .undecodable(type: name, seq: seq, reason: envelopeFailure)
            }
            let detail = syncRange.flatMap { JetstreamWire.decodeDetail(ComAtprotoSyncSubscribeRepos.Sync.self, from: bytes.extracting($0)) }
            return .message(.sync(JetstreamSyncEvent(
                seq: seq, did: did, timeUS: timeUS, sync: detail, witnessedAtUS: witnessedAtUS, legacyCursor: nil
            )))
        case "info":
            guard let infoName else {
                return .undecodable(type: name, seq: seq, reason: "info without name")
            }
            return .message(.info(JetstreamInfoEvent(name: infoName, message: infoMessage)))
        default:
            return .skipped(type: name, seq: seq)
        }
    }

    mutating func decodeLegacyFrame(from bytes: Span<UInt8>) throws -> JetstreamWireFrame {
        skipWhitespace(bytes)
        guard offset < bytes.count else {
            throw JetstreamWireError.malformedFrame("empty JSON input")
        }
        guard bytes[offset] == 0x7B /* '{' */ else {
            _ = try scanValue(bytes, depth: 0)
            skipWhitespace(bytes)
            guard offset == bytes.count else {
                throw JetstreamWireError.malformedFrame("trailing tokens after JSON value")
            }
            throw JetstreamWireError.malformedFrame("frame is not a JSON object")
        }

        var kind: String?
        var did: String?
        var timeUS: Int64?
        var commitRange: Range<Int>?
        var commitWasObject = false
        var identityRange: Range<Int>?
        var accountRange: Range<Int>?
        var cursor: Int64?
        var seen: UInt32 = 0

        offset += 1
        skipWhitespace(bytes)
        if offset < bytes.count && bytes[offset] == 0x7D {
            offset += 1
        } else {
            while true {
                skipWhitespace(bytes)
                guard offset < bytes.count && bytes[offset] == 0x22 else {
                    throw JetstreamWireError.malformedFrame("expected object key string")
                }
                let keySpan = try scanStringRange(bytes)
                skipWhitespace(bytes)
                guard offset < bytes.count && bytes[offset] == 0x3A else {
                    throw JetstreamWireError.malformedFrame("expected ':' after object key")
                }
                offset += 1
                skipWhitespace(bytes)

                if keyEquals(bytes, keySpan, "kind") {
                    try claimUniqueKey(&seen, bit: 1 << 0, name: "kind", context: "legacy Jetstream frame")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    kind = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "did") {
                    try claimUniqueKey(&seen, bit: 1 << 1, name: "did", context: "legacy Jetstream frame")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    did = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "time_us") {
                    try claimUniqueKey(&seen, bit: 1 << 2, name: "time_us", context: "legacy Jetstream frame")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    timeUS = k == .number ? parsePositiveSafeInt(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "commit") {
                    try claimUniqueKey(&seen, bit: 1 << 3, name: "commit", context: "legacy Jetstream frame")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    commitRange = r
                    commitWasObject = (k == .object)
                } else if keyEquals(bytes, keySpan, "identity") {
                    try claimUniqueKey(&seen, bit: 1 << 4, name: "identity", context: "legacy Jetstream frame")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    identityRange = (k == .object || k == .array) ? r : nil
                } else if keyEquals(bytes, keySpan, "account") {
                    try claimUniqueKey(&seen, bit: 1 << 5, name: "account", context: "legacy Jetstream frame")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    accountRange = (k == .object || k == .array) ? r : nil
                } else if keyEquals(bytes, keySpan, "cursor") {
                    // Informational (resume uses time_us): first occurrence wins, never a rejection.
                    let (r, k) = try scanValue(bytes, depth: 1)
                    if claimFirstKey(&seen, bit: 1 << 6), k == .number {
                        cursor = parsePositiveSafeInt(bytes, range: r)
                    }
                } else {
                    _ = try scanValue(bytes, depth: 1)
                }

                skipWhitespace(bytes)
                guard offset < bytes.count else {
                    throw JetstreamWireError.malformedFrame("unterminated JSON object")
                }
                if bytes[offset] == 0x2C {
                    offset += 1
                    continue
                } else if bytes[offset] == 0x7D {
                    offset += 1
                    break
                } else {
                    throw JetstreamWireError.malformedFrame("expected ',' or '}' in JSON object")
                }
            }
        }
        skipWhitespace(bytes)
        guard offset == bytes.count else {
            throw JetstreamWireError.malformedFrame("trailing bytes after JSON object")
        }

        guard let did, let timeUS, let kind else {
            return .undecodable(type: kind, seq: timeUS, reason: "event without did, time_us or kind")
        }

        switch kind {
        case "commit":
            guard commitWasObject, let commitRange else {
                return .undecodable(type: kind, seq: timeUS, reason: "commit event without a commit object")
            }
            var sub = JetstreamJSONScanner()
            return try sub.decodeLegacyCommitObject(
                from: bytes.extracting(commitRange), did: did, timeUS: timeUS, legacyCursor: cursor
            )
        case "identity":
            let detail = identityRange.flatMap { JetstreamWire.decodeDetail(ComAtprotoSyncSubscribeRepos.Identity.self, from: bytes.extracting($0)) }
            return .message(.identity(JetstreamIdentityEvent(
                seq: timeUS, did: did, timeUS: timeUS, identity: detail, witnessedAtUS: nil, legacyCursor: cursor
            )))
        case "account":
            let detail = accountRange.flatMap { JetstreamWire.decodeDetail(ComAtprotoSyncSubscribeRepos.Account.self, from: bytes.extracting($0)) }
            return .message(.account(JetstreamAccountEvent(
                seq: timeUS, did: did, timeUS: timeUS, account: detail, witnessedAtUS: nil, legacyCursor: cursor
            )))
        default:
            return .skipped(type: kind, seq: timeUS)
        }
    }

    private mutating func decodeLegacyCommitObject(
        from bytes: Span<UInt8>,
        did: String,
        timeUS: Int64,
        legacyCursor: Int64?
    ) throws -> JetstreamWireFrame {
        var rev: String?
        var operationRaw: String?
        var collection: String?
        var rkey: String?
        var cid: String?
        var recordRange: Range<Int>?
        var seen: UInt32 = 0

        offset = 1 // skip '{'
        skipWhitespace(bytes)
        if offset < bytes.count && bytes[offset] == 0x7D {
            offset += 1
        } else {
            while true {
                skipWhitespace(bytes)
                let keySpan = try scanStringRange(bytes)
                skipWhitespace(bytes)
                offset += 1 // ':'
                skipWhitespace(bytes)

                if keyEquals(bytes, keySpan, "rev") {
                    try claimUniqueKey(&seen, bit: 1 << 0, name: "rev", context: "legacy Jetstream commit")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    rev = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "operation") {
                    try claimUniqueKey(&seen, bit: 1 << 1, name: "operation", context: "legacy Jetstream commit")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    operationRaw = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "collection") {
                    try claimUniqueKey(&seen, bit: 1 << 2, name: "collection", context: "legacy Jetstream commit")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    collection = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "rkey") {
                    try claimUniqueKey(&seen, bit: 1 << 3, name: "rkey", context: "legacy Jetstream commit")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    rkey = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "cid") {
                    try claimUniqueKey(&seen, bit: 1 << 4, name: "cid", context: "legacy Jetstream commit")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    cid = k == .string ? try decodeString(bytes, range: r) : nil
                } else if keyEquals(bytes, keySpan, "record") {
                    try claimUniqueKey(&seen, bit: 1 << 5, name: "record", context: "legacy Jetstream commit")
                    let (r, k) = try scanValue(bytes, depth: 1)
                    recordRange = (k == .object || k == .array) ? r : nil
                } else {
                    _ = try scanValue(bytes, depth: 1)
                }

                skipWhitespace(bytes)
                if bytes[offset] == 0x2C {
                    offset += 1
                } else {
                    offset += 1
                    break
                }
            }
        }

        guard let rev else {
            return .undecodable(type: "commit", seq: timeUS, reason: "commit without rev")
        }
        guard let operationRaw, let operation = RelayRepoAction(rawValue: operationRaw) else {
            return .undecodable(type: "commit", seq: timeUS, reason: "commit without a valid operation")
        }
        guard let collection else {
            return .undecodable(type: "commit", seq: timeUS, reason: "commit without collection")
        }
        guard let rkey else {
            return .undecodable(type: "commit", seq: timeUS, reason: "commit without rkey")
        }
        let recordJSON = recordRange.map { r in bytes.extracting(r).withUnsafeBytes { Data($0) } }
        return .message(.commit(JetstreamCommitEvent(
            seq: timeUS, did: did, timeUS: timeUS, rev: rev, operation: operation,
            collection: collection, rkey: rkey, cid: cid, recordJSON: recordJSON,
            witnessedAtUS: nil, legacyCursor: legacyCursor
        )))
    }

    // MARK: - Primitives

    /// Rejects duplicate occurrences of security-relevant wire keys (routing, cursor, identity,
    /// mutation, integrity, and payload fields) to prevent parser-differential attacks between
    /// first-wins and last-wins JSON implementations across relays, filters, and clients.
    @inline(__always)
    private func claimUniqueKey(
        _ seen: inout UInt32,
        bit: UInt32,
        name: StaticString,
        context: StaticString
    ) throws {
        guard (seen & bit) == 0 else {
            throw JetstreamWireError.malformedFrame("duplicate key \"\(name)\" in \(context)")
        }
        seen |= bit
    }

    /// First-occurrence-wins guard for advisory diagnostic fields (such as `message`).
    @inline(__always)
    private func claimFirstKey(_ seen: inout UInt32, bit: UInt32) -> Bool {
        guard (seen & bit) == 0 else { return false }
        seen |= bit
        return true
    }

    @inline(__always)
    private mutating func skipWhitespace(_ bytes: Span<UInt8>) {
        while offset < bytes.count {
            let b = bytes[offset]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                offset += 1
            } else {
                break
            }
        }
    }

    private mutating func scanValue(_ bytes: Span<UInt8>, depth: Int) throws -> (Range<Int>, ValueKind) {
        guard depth <= Self.maxDepth else {
            throw JetstreamWireError.malformedFrame("JSON nesting depth exceeded")
        }
        guard offset < bytes.count else {
            throw JetstreamWireError.malformedFrame("unexpected end of JSON")
        }
        let start = offset
        let b = bytes[offset]
        switch b {
        case 0x7B: // '{'
            offset += 1
            skipWhitespace(bytes)
            if offset < bytes.count, bytes[offset] == 0x7D {
                offset += 1
                return (start ..< offset, .object)
            }
            while true {
                skipWhitespace(bytes)
                guard offset < bytes.count, bytes[offset] == 0x22 else {
                    throw JetstreamWireError.malformedFrame("expected object key string")
                }
                _ = try scanStringRange(bytes)
                skipWhitespace(bytes)
                guard offset < bytes.count, bytes[offset] == 0x3A else {
                    throw JetstreamWireError.malformedFrame("expected ':' in JSON object")
                }
                offset += 1
                skipWhitespace(bytes)
                _ = try scanValue(bytes, depth: depth + 1)
                skipWhitespace(bytes)
                guard offset < bytes.count else {
                    throw JetstreamWireError.malformedFrame("unterminated JSON object")
                }
                if bytes[offset] == 0x2C {
                    offset += 1
                } else if bytes[offset] == 0x7D {
                    offset += 1
                    return (start ..< offset, .object)
                } else {
                    throw JetstreamWireError.malformedFrame("expected ',' or '}' in JSON object")
                }
            }
        case 0x5B: // '['
            offset += 1
            skipWhitespace(bytes)
            if offset < bytes.count, bytes[offset] == 0x5D {
                offset += 1
                return (start ..< offset, .array)
            }
            while true {
                skipWhitespace(bytes)
                _ = try scanValue(bytes, depth: depth + 1)
                skipWhitespace(bytes)
                guard offset < bytes.count else {
                    throw JetstreamWireError.malformedFrame("unterminated JSON array")
                }
                if bytes[offset] == 0x2C {
                    offset += 1
                } else if bytes[offset] == 0x5D {
                    offset += 1
                    return (start ..< offset, .array)
                } else {
                    throw JetstreamWireError.malformedFrame("expected ',' or ']' in JSON array")
                }
            }
        case 0x22: // '"'
            let r = try scanStringRange(bytes)
            return (r, .string)
        case 0x74: // 't' -> true
            guard offset + 4 <= bytes.count,
                  bytes[offset + 1] == 0x72, bytes[offset + 2] == 0x75, bytes[offset + 3] == 0x65
            else {
                throw JetstreamWireError.malformedFrame("invalid literal")
            }
            offset += 4
            return (start ..< offset, .bool)
        case 0x66: // 'f' -> false
            guard offset + 5 <= bytes.count,
                  bytes[offset + 1] == 0x61, bytes[offset + 2] == 0x6C,
                  bytes[offset + 3] == 0x73, bytes[offset + 4] == 0x65
            else {
                throw JetstreamWireError.malformedFrame("invalid literal")
            }
            offset += 5
            return (start ..< offset, .bool)
        case 0x6E: // 'n' -> null
            guard offset + 4 <= bytes.count,
                  bytes[offset + 1] == 0x75, bytes[offset + 2] == 0x6C, bytes[offset + 3] == 0x6C
            else {
                throw JetstreamWireError.malformedFrame("invalid literal")
            }
            offset += 4
            return (start ..< offset, .null)
        case 0x2D, 0x30 ... 0x39:
            try scanNumber(bytes)
            return (start ..< offset, .number)
        default:
            throw JetstreamWireError.malformedFrame("unexpected byte \(b)")
        }
    }

    /// Scans a JSON string starting at `"`, validating escapes and UTF-8. Returns range including quotes.
    private mutating func scanStringRange(_ bytes: Span<UInt8>) throws -> Range<Int> {
        let start = offset
        guard offset < bytes.count && bytes[offset] == 0x22 else {
            throw JetstreamWireError.malformedFrame("expected '\"'")
        }
        offset += 1
        while offset < bytes.count {
            let b = bytes[offset]
            if b == 0x22 {
                offset += 1
                return start ..< offset
            }
            if b == 0x5C { // '\\'
                offset += 1
                guard offset < bytes.count else {
                    throw JetstreamWireError.malformedFrame("unterminated escape")
                }
                let esc = bytes[offset]
                offset += 1
                switch esc {
                case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                    continue
                case 0x75: // 'u'
                    guard offset + 4 <= bytes.count else {
                        throw JetstreamWireError.malformedFrame("truncated unicode escape")
                    }
                    for i in 0 ..< 4 {
                        let h = bytes[offset + i]
                        let isHex = (h >= 0x30 && h <= 0x39) || (h >= 0x41 && h <= 0x46) || (h >= 0x61 && h <= 0x66)
                        guard isHex else {
                            throw JetstreamWireError.malformedFrame("invalid hex digit in unicode escape")
                        }
                    }
                    offset += 4
                default:
                    throw JetstreamWireError.malformedFrame("invalid JSON escape")
                }
            } else if b < 0x20 {
                throw JetstreamWireError.malformedFrame("unescaped control character in JSON string")
            } else if b < 0x80 {
                offset += 1
            } else {
                // Validate multi-byte UTF-8 sequence inline.
                if b >= 0xC2 && b <= 0xDF {
                    guard offset + 1 < bytes.count, (bytes[offset + 1] & 0xC0) == 0x80 else {
                        throw JetstreamWireError.malformedFrame("invalid UTF-8")
                    }
                    offset += 2
                } else if b >= 0xE0 && b <= 0xEF {
                    guard offset + 2 < bytes.count else {
                        throw JetstreamWireError.malformedFrame("invalid UTF-8")
                    }
                    let b1 = bytes[offset + 1]
                    let b2 = bytes[offset + 2]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80,
                          !(b == 0xE0 && b1 < 0xA0), !(b == 0xED && b1 >= 0xA0)
                    else {
                        throw JetstreamWireError.malformedFrame("invalid UTF-8")
                    }
                    offset += 3
                } else if b >= 0xF0 && b <= 0xF4 {
                    guard offset + 3 < bytes.count else {
                        throw JetstreamWireError.malformedFrame("invalid UTF-8")
                    }
                    let b1 = bytes[offset + 1]
                    let b2 = bytes[offset + 2]
                    let b3 = bytes[offset + 3]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80,
                          !(b == 0xF0 && b1 < 0x90), !(b == 0xF4 && b1 >= 0x90)
                    else {
                        throw JetstreamWireError.malformedFrame("invalid UTF-8")
                    }
                    offset += 4
                } else {
                    throw JetstreamWireError.malformedFrame("invalid UTF-8")
                }
            }
        }
        throw JetstreamWireError.malformedFrame("unterminated JSON string")
    }

    private mutating func scanNumber(_ bytes: Span<UInt8>) throws {
        if offset < bytes.count, bytes[offset] == 0x2D {
            offset += 1
        }
        guard offset < bytes.count else {
            throw JetstreamWireError.malformedFrame("invalid number")
        }
        if bytes[offset] == 0x30 {
            offset += 1
        } else if bytes[offset] >= 0x31, bytes[offset] <= 0x39 {
            offset += 1
            while offset < bytes.count, bytes[offset] >= 0x30, bytes[offset] <= 0x39 {
                offset += 1
            }
        } else {
            throw JetstreamWireError.malformedFrame("invalid number")
        }
        if offset < bytes.count, bytes[offset] == 0x2E {
            offset += 1
            let fracStart = offset
            while offset < bytes.count, bytes[offset] >= 0x30, bytes[offset] <= 0x39 {
                offset += 1
            }
            guard offset > fracStart else {
                throw JetstreamWireError.malformedFrame("invalid number fraction")
            }
        }
        if offset < bytes.count, bytes[offset] == 0x65 || bytes[offset] == 0x45 {
            offset += 1
            if offset < bytes.count, bytes[offset] == 0x2B || bytes[offset] == 0x2D {
                offset += 1
            }
            let expStart = offset
            while offset < bytes.count, bytes[offset] >= 0x30, bytes[offset] <= 0x39 {
                offset += 1
            }
            guard offset > expStart else {
                throw JetstreamWireError.malformedFrame("invalid number exponent")
            }
        }
    }

    /// Fast unescaped ASCII key comparison with fallback for escaped keys (e.g. `\u0024type`).
    private func keyEquals(_ bytes: Span<UInt8>, _ quotedRange: Range<Int>, _ literal: StaticString) -> Bool {
        let innerStart = quotedRange.lowerBound + 1
        let innerEnd = quotedRange.upperBound - 1
        let innerLen = innerEnd - innerStart
        var hasEscape = false
        for i in innerStart ..< innerEnd {
            if bytes[i] == 0x5C {
                hasEscape = true
                break
            }
        }
        if !hasEscape {
            guard innerLen == literal.utf8CodeUnitCount else { return false }
            return literal.withUTF8Buffer { litBuf in
                for i in 0 ..< innerLen {
                    if bytes[innerStart + i] != litBuf[i] { return false }
                }
                return true
            }
        }
        guard let decoded = try? decodeString(bytes, range: quotedRange) else { return false }
        return literal.withUTF8Buffer { litBuf in
            decoded.utf8.elementsEqual(litBuf)
        }
    }

    private func decodeString(_ bytes: Span<UInt8>, range: Range<Int>) throws -> String {
        let innerStart = range.lowerBound + 1
        let innerEnd = range.upperBound - 1
        var hasEscape = false
        for i in innerStart ..< innerEnd {
            if bytes[i] == 0x5C {
                hasEscape = true
                break
            }
        }
        if !hasEscape {
            return bytes.extracting(innerStart ..< innerEnd).withUnsafeBytes {
                String(decoding: $0, as: UTF8.self)
            }
        }
        // Unescape JSON string with full surrogate-pair support.
        var out: [UInt8] = []
        out.reserveCapacity(innerEnd - innerStart)
        var i = innerStart
        while i < innerEnd {
            let b = bytes[i]
            if b != 0x5C {
                out.append(b)
                i += 1
                continue
            }
            i += 1
            let esc = bytes[i]
            i += 1
            switch esc {
            case 0x22: out.append(0x22)
            case 0x5C: out.append(0x5C)
            case 0x2F: out.append(0x2F)
            case 0x62: out.append(0x08)
            case 0x66: out.append(0x0C)
            case 0x6E: out.append(0x0A)
            case 0x72: out.append(0x0D)
            case 0x74: out.append(0x09)
            case 0x75:
                let codeUnit = parseHex4(bytes, at: i)
                i += 4
                if (0xD800 ... 0xDBFF).contains(codeUnit) {
                    guard i + 6 <= innerEnd, bytes[i] == 0x5C, bytes[i + 1] == 0x75 else {
                        throw JetstreamWireError.malformedFrame("unpaired high surrogate")
                    }
                    let low = parseHex4(bytes, at: i + 2)
                    guard (0xDC00 ... 0xDFFF).contains(low) else {
                        throw JetstreamWireError.malformedFrame("invalid low surrogate")
                    }
                    i += 6
                    let scalarValue = 0x10000 + ((UInt32(codeUnit) - 0xD800) << 10) + (UInt32(low) - 0xDC00)
                    if let scalar = UnicodeScalar(scalarValue) {
                        for u in scalar.utf8 {
                            out.append(u)
                        }
                    }
                } else if (0xDC00 ... 0xDFFF).contains(codeUnit) {
                    throw JetstreamWireError.malformedFrame("unpaired low surrogate")
                } else if let scalar = UnicodeScalar(UInt32(codeUnit)) {
                    for u in scalar.utf8 {
                        out.append(u)
                    }
                }
            default:
                throw JetstreamWireError.malformedFrame("invalid escape")
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func parseHex4(_ bytes: Span<UInt8>, at start: Int) -> UInt16 {
        var acc: UInt16 = 0
        for k in 0 ..< 4 {
            let b = bytes[start + k]
            let v: UInt16
            if b >= 0x30 && b <= 0x39 { v = UInt16(b - 0x30) }
            else if b >= 0x41 && b <= 0x46 { v = UInt16(b - 0x41 + 10) }
            else { v = UInt16(b - 0x61 + 10) }
            acc = (acc << 4) | v
        }
        return acc
    }

    private func parsePositiveSafeInt(_ bytes: Span<UInt8>, range: Range<Int>) -> Int64? {
        guard !range.isEmpty else { return nil }
        if bytes[range.lowerBound] == 0x2D { return nil } // negative
        var isPlainDigits = true
        var acc: Int64 = 0
        for i in range {
            let b = bytes[i]
            if b >= 0x30, b <= 0x39 {
                let digit = Int64(b - 0x30)
                if acc > (Self.maxSafeInteger - digit) / 10 {
                    isPlainDigits = false
                    break
                }
                acc = acc * 10 + digit
            } else {
                isPlainDigits = false
                break
            }
        }
        if isPlainDigits {
            return acc >= 1 ? acc : nil
        }
        // Fallback for valid JSON integer representations like `1.0` or `1e3`
        let str = bytes.extracting(range).withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
        guard let double = Double(str),
              double.isFinite, double >= 1, double <= 9_007_199_254_740_991,
              double.rounded(.towardZero) == double
        else { return nil }
        let integer = Int64(double)
        guard Double(integer) == double else { return nil }
        return integer
    }
}
