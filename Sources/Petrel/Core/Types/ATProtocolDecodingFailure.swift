import Foundation

/// Why Petrel stored a placeholder instead of a value it was asked to decode.
///
/// A record can be valid JSON and still be something Petrel refuses to build in memory, for
/// example because it nests containers deeper than ``ATProtoData/maxDecodingDepth``. Records are
/// written by arbitrary accounts, so one such record must not fail the response that carries
/// it (a whole timeline page). Lenient decoding therefore replaces the record with a small
/// placeholder and keeps decoding; ``ATProtocolUnknown/decodingFailure`` reports that it did.
///
/// The placeholder is ordinary shallow ``ATProtoData``: an object with the single key
/// ``placeholderKey`` and no `$type`, for example
/// `{"petrelDecodingFailure":{"reason":"nestingDepthExceeded","originalType":"app.bsky.feed.post"}}`.
/// It is a Petrel-local value, not an AT Protocol lexicon: no server produces or expects it,
/// and without a `$type` it can never hydrate as a typed record. It is plain data so that it
/// survives any encoder, including an app's own `JSONEncoder`-based cache, and reads back as
/// the same failure.
///
/// Strict decoding (``ATProtoDecoding/decodeStrict(_:from:)-me3x``) never substitutes a placeholder;
/// it throws.
public struct ATProtocolDecodingFailure: Sendable, Hashable {
    public enum Reason: String, Sendable, Hashable {
        /// The value nested containers deeper than ``ATProtoData/maxDecodingDepth``.
        case nestingDepthExceeded
    }

    public let reason: Reason

    /// The `$type` the original value declared, when it was an object with a string `$type`.
    public let originalTypeIdentifier: String?

    /// The only key of a placeholder object.
    public static let placeholderKey = "petrelDecodingFailure"

    public init(reason: Reason, originalTypeIdentifier: String? = nil) {
        self.reason = reason
        self.originalTypeIdentifier = originalTypeIdentifier
    }

    /// The data stored in place of the value that could not be decoded.
    public var placeholder: ATProtoData {
        var fields: [String: ATProtoData] = ["reason": .string(reason.rawValue)]
        if let originalTypeIdentifier {
            fields["originalType"] = .string(originalTypeIdentifier)
        }
        return .object([Self.placeholderKey: .object(fields)])
    }

    /// Reads a failure back from a placeholder; `nil` for any other data.
    public init?(placeholder data: ATProtoData) {
        guard case let .object(wrapper) = data,
              wrapper.count == 1,
              case let .object(fields)? = wrapper[Self.placeholderKey],
              case let .string(rawReason)? = fields["reason"],
              let reason = Reason(rawValue: rawReason)
        else {
            return nil
        }
        self.reason = reason
        if case let .string(original)? = fields["originalType"] {
            originalTypeIdentifier = original
        } else {
            originalTypeIdentifier = nil
        }
    }

    /// Upper bound on the JSON size of a placeholder (an NSID is at most 317 bytes, plus an
    /// optional `#fragment`); lets a lazily captured slot rule itself out without parsing.
    static let _maxPlaceholderJSONBytes = 1024

    /// Builds the placeholder for a slot that hit the nesting limit and logs that it happened.
    @inline(never)
    static func _nestingDepthPlaceholder(originalTypeIdentifier: String?) -> ATProtoData {
        LogManager.logWarning(
            "Record of type '\(originalTypeIdentifier ?? "unknown")' nests deeper than "
                + "\(ATProtoData.maxDecodingDepth) levels; storing a decoding-failure placeholder"
        )
        return ATProtocolDecodingFailure(
            reason: .nestingDepthExceeded,
            originalTypeIdentifier: originalTypeIdentifier
        ).placeholder
    }
}

public extension ATProtoData {
    /// The failure this value stands in for, when it is a decoding-failure placeholder.
    var decodingFailure: ATProtocolDecodingFailure? {
        ATProtocolDecodingFailure(placeholder: self)
    }
}

public extension ATProtocolUnknown {
    /// Why this slot could not be decoded, or `nil` when it holds the value it was decoded from.
    ///
    /// A non-`nil` result means the original value was dropped: ``decoded(_:)`` returns `nil`
    /// and the slot holds a placeholder (or, for a lazily captured slot, bytes that
    /// ``toData()`` refuses). Render it as unsupported content.
    var decodingFailure: ATProtocolDecodingFailure? {
        switch _storage {
        case .typed:
            return nil
        case let .data(raw):
            return raw.decodingFailure
        case let .rawJSON(bytes):
            if ATProtoData._rawJSONNestingExceedsLimit(bytes) {
                return ATProtocolDecodingFailure(
                    reason: .nestingDepthExceeded,
                    originalTypeIdentifier: Self._peekRawJSONTypeIdentifier(bytes)
                )
            }
            // A placeholder that was re-encoded and then captured lazily is a tiny object.
            guard bytes.count <= ATProtocolDecodingFailure._maxPlaceholderJSONBytes else {
                return nil
            }
            return (try? Self._decodeRawJSONToData(bytes))?.decodingFailure
        case let .rawDAGCBOR(data):
            guard data.count <= ATProtocolDecodingFailure._maxPlaceholderJSONBytes else {
                return nil
            }
            return (try? Self._decodeRawDAGCBORToData(data))?.decodingFailure
        }
    }
}

extension ATProtoData {
    /// Marks a `DecodingError` raised because untyped data nested past ``maxDecodingDepth``.
    struct _NestingDepthExceeded: Error {}

    static func _isNestingDepthExceeded(_ error: any Error) -> Bool {
        if case let DecodingError.dataCorrupted(context) = error {
            return context.underlyingError is _NestingDepthExceeded
        }
        return false
    }

    /// Whether well-formed JSON `bytes` open more than ``maxDecodingDepth`` containers at once.
    ///
    /// Counts the same way the decoders do (the outermost container is level 1) with a flat
    /// byte scan, so it is safe on input of any depth.
    static func _rawJSONNestingExceedsLimit(_ bytes: [UInt8]) -> Bool {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in bytes {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C { // '\'
                    escaped = true
                } else if byte == 0x22 { // '"'
                    inString = false
                }
                continue
            }
            switch byte {
            case 0x22: // '"'
                inString = true
            case 0x5B, 0x7B: // '[' '{'
                depth += 1
                if depth > maxDecodingDepth {
                    return true
                }
            case 0x5D, 0x7D: // ']' '}'
                depth -= 1
            default:
                break
            }
        }
        return false
    }
}
