//
//  ATProtoTypes.swift
//
//
//  Created by Josh LaCalamito on 11/30/23.
//

import Foundation
import PetrelCore
import SwiftCBOR

public protocol ATProtocolCodable: Codable, DAGCBORCodable, Sendable {}

public protocol ATProtocolValue: ATProtocolCodable, Equatable, Hashable {
    /// The Lexicon wire discriminator used when this value is framed by an
    /// `ATProtocolValueContainer`. Standalone helper values leave this empty.
    static var typeIdentifier: String { get }

    func isEqual(to other: any ATProtocolValue) -> Bool
}

public extension ATProtocolValue {
    static var typeIdentifier: String {
        ""
    }
}

extension CIDCodec: ATProtocolValue {
    public func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let other = other as? CIDCodec else { return false }
        return self == other
    }
}

extension Multihash: ATProtocolValue {
    public func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let other = other as? Multihash else { return false }
        return algorithm == other.algorithm && length == other.length && digest == other.digest
    }
}

extension ATProtoLink: ATProtocolValue {
    public func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let otherLink = other as? ATProtoLink else { return false }
        return cid == otherLink.cid
    }

    public func isEqual(to other: any ATProtocolCodable) -> Bool {
        guard let otherLink = other as? ATProtoLink else { return false }
        return cid == otherLink.cid
    }
}

extension CID: ATProtocolValue {
    public func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let other = other as? CID else { return false }
        return self == other
    }
}

/// A string failed validation as an AT Protocol identifier or string format.
///
/// Each case names the format that was being parsed and carries a
/// human-readable reason. The associated message is for logs and diagnostics;
/// match on the case, not on its text.
public enum ATProtocolError: Error, Equatable, Sendable {
    /// Not a valid AT-URI (``ATProtocolURI``), space reference (``SpaceRef``) or
    /// generic URI (``URI``).
    case invalidURI(String)
    /// Not a valid timestamp identifier (``TID``).
    case invalidTID(String)
    /// Not a valid DID (``DID``).
    case invalidDID(String)
    /// Not a valid handle (``Handle``).
    case invalidHandle(String)
    /// Not a valid namespaced identifier (``NSID``).
    case invalidNSID(String)
    /// Not a valid record key (``RecordKey``).
    case invalidRecordKey(String)
    /// Not a valid datetime (``ATProtocolDate``).
    case invalidDatetime(String)
    /// Not a valid BCP 47 language tag (``LanguageTag``, ``LanguageCodeContainer``).
    case invalidLanguage(String)
    /// Not a valid CID string (``CIDSyntax``).
    case invalidCID(String)

    /// The reason carried by the error.
    public var message: String {
        switch self {
        case let .invalidURI(message), let .invalidTID(message), let .invalidDID(message),
             let .invalidHandle(message), let .invalidNSID(message), let .invalidRecordKey(message),
             let .invalidDatetime(message), let .invalidLanguage(message), let .invalidCID(message):
            return message
        }
    }
}

extension ATProtocolError: LocalizedError {
    public var errorDescription: String? {
        message
    }
}

// MARK: URIs

/// An AT-URI (`at://…` or, for space data, `at:space/…`), the Lexicon `at-uri`
/// string format.
///
/// Parsing is strict. The public grammar is the "Restricted AT URI Syntax" of
/// https://atproto.com/specs/at-uri-scheme:
///
///     at://AUTHORITY[/COLLECTION[/RKEY]]
///
/// where the authority is a ``DID`` or ``Handle``, the collection an ``NSID`` and
/// the record key a ``RecordKey``. Trailing slashes, empty path segments, query
/// strings, fragments, whitespace and anything over 8 KB are rejected.
///
/// A second, equally strict grammar addresses permissioned-data spaces and the
/// records inside them (see ``SpaceRef``):
///
///     at:space/SPACE-DID/SPACE-TYPE/SKEY[/AUTHOR-DID/COLLECTION/RKEY]
///
/// Both the space and the author must be DIDs; handles are rejected. It is not
/// part of the published AT-URI specification. ``init(uriString:)`` accepts
/// both; pass ``Grammar/restricted`` to ``init(uriString:grammar:)`` or
/// ``isValidATURI(_:grammar:)`` to accept the specification grammar only.
///
/// Accepting both by default follows the Spaces reference implementation:
/// `@atproto/syntax` `parseAtUriString` hands a URI that starts with
/// `at:space/` to a separate, equally strict space parser, and Lexicon `at-uri`
/// validation uses that same check, so a `format: at-uri` field may hold a space
/// URI. The Spaces endpoints rely on it: `com.atproto.space.createRecord` and its
/// siblings return the URI of a record inside a space in an `at-uri` field.
/// Decoding (``init(from:)``) therefore uses the default grammar too. To hold a
/// decoded value to the specification grammar, check ``isSpace``, or re-validate
/// with `ATProtocolURI.isValidATURI(uri.uriString(), grammar: .restricted)`.
///
/// The spaces alpha wrote space URIs as `at://SPACE-DID/space/…`. Parsing
/// (``init(uriString:)``, ``isValidATURI(_:grammar:)``) rejects that form.
/// Decoding (``init(from:)``) still accepts it, because records written during
/// the alpha may embed it and their CIDs cover those bytes: the decoded value
/// keeps the string as written, and ``normalized()`` returns the `at:space/`
/// form. See ``fromLegacySpaceURI(_:)``.
///
/// The string is kept exactly as written; ``normalized()`` returns the
/// normalized form the specification describes.
///
/// ```swift
/// let uri = try ATProtocolURI(uriString: "at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3jzfcijpj2z2a")
/// uri.authority   // "did:plc:ewvi7nxzyoun6zhxrhs64oiz"
/// uri.collection  // "app.bsky.feed.post"
/// uri.recordKey   // "3jzfcijpj2z2a"
/// ```
public struct ATProtocolURI: ATProtocolValue, CustomStringConvertible, QueryParameterConvertible {
    /// Which AT-URI grammars a parse accepts.
    public enum Grammar: Sendable {
        /// Only the "Restricted AT URI Syntax" of the AT-URI specification:
        /// `at://AUTHORITY[/COLLECTION[/RKEY]]`.
        case restricted
        /// The specification grammar, plus the permissioned-data space grammar
        /// `at:space/SPACE-DID/SPACE-TYPE/SKEY[/AUTHOR-DID/COLLECTION/RKEY]`.
        case restrictedOrSpace
    }

    /// The prefix of every space URI: `at:space/`.
    public static let spaceURIPrefix = "at:space/"

    /// Rewrites a space URI in its spaces alpha form,
    /// `at://{spaceDid}/space/{rest}`, as `at:space/{spaceDid}/{rest}`. Returns
    /// `nil` for any other input. The result is not validated.
    ///
    /// Only for record values read back from storage or the network, which may
    /// embed the old form; requests, space refs, credentials and MAC headers take
    /// the current form only.
    ///
    /// NOTE: Open question: when may the spaces-alpha URI form stop being read? Removing it
    /// drops support for records written during the alpha; decide the cutoff (beta?) upstream.
    @inline(__always)
    private static func isLegacyAuthorityExcluded(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x3F, 0x23, 0x20, 0x09, 0x0A, 0x0B, 0x0C, 0x0D:
            return true
        default:
            return false
        }
    }

    public static func fromLegacySpaceURI(_ string: String) -> String? {
        // Mirrors `^at:\/\/([^/?#\s]+)\/space\/` upstream.
        withSyntaxSpan(string) { bytes -> String? in
            let count = bytes.count
            // Minimum length for "at://x/space/" is 13 bytes.
            guard count >= 13,
                  bytes[0] == 0x61, bytes[1] == 0x74, bytes[2] == 0x3A,
                  bytes[3] == 0x2F, bytes[4] == 0x2F
            else { return nil }

            var slash = 5
            while slash < count, bytes[slash] != SyntaxByte.slash {
                slash += 1
            }
            // Bail out immediately unless "/space/" follows a non-empty authority.
            guard slash > 5,
                  count - slash >= 7,
                  bytes[slash + 1] == 0x73,
                  bytes[slash + 2] == 0x70,
                  bytes[slash + 3] == 0x61,
                  bytes[slash + 4] == 0x63,
                  bytes[slash + 5] == 0x65,
                  bytes[slash + 6] == 0x2F
            else { return nil }

            // "?", "#", " " and the ASCII whitespace controls end the authority.
            for i in 5 ..< slash where isLegacyAuthorityExcluded(bytes[i]) {
                return nil
            }

            let authLen = slash - 5
            let tailStart = slash + 7
            let tailLen = count - tailStart
            let outLen = 10 + authLen + tailLen
            return String(unsafeUninitializedCapacity: outLen) { out in
                out[0] = 0x61; out[1] = 0x74; out[2] = 0x3A
                out[3] = 0x73; out[4] = 0x70; out[5] = 0x61; out[6] = 0x63; out[7] = 0x65; out[8] = 0x2F
                for i in 0 ..< authLen {
                    out[9 + i] = bytes[5 + i]
                }
                out[9 + authLen] = 0x2F
                for i in 0 ..< tailLen {
                    out[10 + authLen + i] = bytes[tailStart + i]
                }
                return outLen
            }
        }
    }

    @usableFromInline
    internal final class SpaceStorage: Sendable {
        let authority: String
        let parsedAuthority: ATIdentifier
        let collection: String?
        let recordKey: String?
        let spaceDID: String
        let spaceType: String
        let skey: String
        let authorDID: String?

        init(
            authority: String,
            parsedAuthority: ATIdentifier,
            collection: String?,
            recordKey: String?,
            spaceDID: String,
            spaceType: String,
            skey: String,
            authorDID: String?
        ) {
            self.authority = authority
            self.parsedAuthority = parsedAuthority
            self.collection = collection
            self.recordKey = recordKey
            self.spaceDID = spaceDID
            self.spaceType = spaceType
            self.skey = skey
            self.authorDID = authorDID
        }
    }

    private static let flagHasCollection: UInt8 = 1 << 0
    private static let flagHasRecordKey: UInt8 = 1 << 1
    private static let flagAuthorityIsDID: UInt8 = 1 << 2
    private static let flagHandleHasUpper: UInt8 = 1 << 3

    /// Store the original string and compact UTF-8 offsets to avoid substring allocations on decode.
    private let originalString: String
    private let slash1: UInt16
    private let slash2: UInt16
    private let didMethodEnd: UInt16
    private let didSecondColon: Int16
    private let flags: UInt8
    private let spaceStorage: SpaceStorage?

    /// The authority exactly as written: a DID or a handle. On a space URI this
    /// is the DID that owns the space.
    public var authority: String {
        if let spaceStorage { return spaceStorage.authority }
        return withSyntaxSpan(originalString) { bytes in
            let s1 = Int(slash1)
            if s1 == bytes.count {
                return String(originalString.dropFirst(5))
            }
            return bytes.extracting(5 ..< s1).withUnsafeBufferPointer {
                String(decoding: $0, as: UTF8.self)
            }
        }
    }

    /// The record's collection NSID. On a space URI this names the collection of
    /// the record *within* the space — never the `space` marker itself.
    public var collection: String? {
        if let spaceStorage { return spaceStorage.collection }
        guard (flags & Self.flagHasCollection) != 0 else { return nil }
        return withSyntaxSpan(originalString) { bytes in
            let slice = bytes.extracting((Int(slash1) + 1) ..< Int(slash2))
            if let interned = Self.internedCollection(slice) {
                return interned
            }
            return slice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        }
    }

    /// The record's key. On a space URI this is the key of the record within the
    /// space, not the space's own `skey`.
    public var recordKey: String? {
        if let spaceStorage { return spaceStorage.recordKey }
        guard (flags & Self.flagHasRecordKey) != 0 else { return nil }
        return withSyntaxSpan(originalString) { bytes in
            bytes.extracting((Int(slash2) + 1) ..< bytes.count).withUnsafeBufferPointer {
                String(decoding: $0, as: UTF8.self)
            }
        }
    }

    /// Whether this URI addresses permissioned space data. Space URIs carry extra
    /// path segments the public grammar disallows, so they are parsed separately.
    public var isSpace: Bool {
        spaceStorage != nil
    }

    /// The DID of the space's authority. Non-nil exactly when ``isSpace`` is true.
    public var spaceDID: String? {
        spaceStorage?.spaceDID
    }

    /// The space's type NSID. Non-nil exactly when ``isSpace`` is true.
    public var spaceType: String? {
        spaceStorage?.spaceType
    }

    /// The space's own key — the third component of a space ref. Non-nil exactly
    /// when ``isSpace`` is true.
    public var skey: String? {
        spaceStorage?.skey
    }

    /// The DID of the account whose record this is. On a public URI that is the
    /// authority itself when it is a DID (`nil` for a handle authority); on a
    /// space URI the authority owns the space while the record belongs to one of
    /// its members, so this is the author segment, or `nil` when the URI names
    /// the space rather than a record in it.
    public var authorDID: String? {
        if let spaceStorage { return spaceStorage.authorDID }
        return (flags & Self.flagAuthorityIsDID) != 0 ? authority : nil
    }

    /// The authority, parsed.
    private var parsedAuthority: ATIdentifier {
        if let spaceStorage { return spaceStorage.parsedAuthority }
        let auth = authority
        if (flags & Self.flagAuthorityIsDID) != 0 {
            return .did(DID(
                validated: auth,
                methodEnd: didMethodEnd,
                secondColon: didSecondColon
            ))
        }
        return .handle(Handle(validated: auth, hasUppercase: (flags & Self.flagHandleHasUpper) != 0))
    }

    @inline(__always)
    private static func internedCollection(_ slice: Span<UInt8>) -> String? {
        switch slice.count {
        case 18:
            if matchesLiteral(slice, "app.bsky.feed.post") { return "app.bsky.feed.post" }
            if matchesLiteral(slice, "app.bsky.feed.like") { return "app.bsky.feed.like" }
        case 20:
            if matchesLiteral(slice, "app.bsky.feed.repost") { return "app.bsky.feed.repost" }
            if matchesLiteral(slice, "app.bsky.graph.block") { return "app.bsky.graph.block" }
        case 21:
            if matchesLiteral(slice, "app.bsky.graph.follow") { return "app.bsky.graph.follow" }
            if matchesLiteral(slice, "app.bsky.actor.status") { return "app.bsky.actor.status" }
        case 22:
            if matchesLiteral(slice, "app.bsky.actor.profile") { return "app.bsky.actor.profile" }
        default:
            break
        }
        return nil
    }

    @inline(__always)
    private static func matchesLiteral(_ slice: Span<UInt8>, _ literal: StaticString) -> Bool {
        guard slice.count == literal.utf8CodeUnitCount else { return false }
        let ptr = literal.utf8Start
        for i in 0 ..< slice.count where slice[i] != ptr[i] {
            return false
        }
        return true
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let uriString = try container.decode(String.self)
        // Decoded values may be record values written during the spaces alpha,
        // so the old space URI form is accepted here, and only here.
        // NOTE: Open question: drop the legacy form here together with fromLegacySpaceURI(_:)
        // once the spaces-alpha cutoff is decided (see isLegacyAuthorityExcluded).
        try self.init(uriString: uriString, grammar: .restrictedOrSpace, acceptingLegacySpaceForm: true)
    }

    /// Parses an AT-URI, accepting the specification grammar and the space
    /// grammar. Throws ``ATProtocolError/invalidURI(_:)`` with the reason.
    public init(uriString: String) throws {
        try self.init(uriString: uriString, grammar: .restrictedOrSpace)
    }

    /// Parses an AT-URI under the given grammar. Throws
    /// ``ATProtocolError/invalidURI(_:)`` with the reason.
    public init(uriString: String, grammar: Grammar) throws {
        try self.init(uriString: uriString, grammar: grammar, acceptingLegacySpaceForm: false)
    }

    @usableFromInline
    internal init(uriString: String, grammar: Grammar, acceptingLegacySpaceForm: Bool) throws {
        switch ATProtocolURI.parse(
            uriString,
            grammar: grammar,
            acceptingLegacySpaceForm: acceptingLegacySpaceForm
        ) {
        case let .success(parsed):
            originalString = uriString
            slash1 = parsed.slash1
            slash2 = parsed.slash2
            didMethodEnd = parsed.didMethodEnd
            didSecondColon = parsed.didSecondColon
            flags = parsed.flags
            spaceStorage = parsed.spaceStorage
        case let .failure(failure):
            throw ATProtocolError.invalidURI("Invalid AT-URI \(syntaxExcerpt(uriString)): \(failure.reason)")
        }
    }

    @usableFromInline
    internal init(
        validated originalString: String,
        slash1: UInt16,
        slash2: UInt16,
        didMethodEnd: UInt16,
        didSecondColon: Int16,
        flags: UInt8,
        spaceStorage: SpaceStorage?
    ) {
        self.originalString = originalString
        self.slash1 = slash1
        self.slash2 = slash2
        self.didMethodEnd = didMethodEnd
        self.didSecondColon = didSecondColon
        self.flags = flags
        self.spaceStorage = spaceStorage
    }

    @usableFromInline
    internal static func parseUTF8Bytes(
        _ bytes: Span<UInt8>,
        grammar: Grammar,
        acceptingLegacySpaceForm: Bool
    ) -> Result<ParsedURI, SyntaxFailure> {
        parseBytes(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
    }

    /// Builds a public AT-URI from typed parts. Throws
    /// ``ATProtocolError/invalidURI(_:)`` if a record key is given without a
    /// collection, or the result would exceed 8 KB.
    public init(authority: ATIdentifier, collection: NSID? = nil, recordKey: RecordKey? = nil) throws {
        var string = "at://\(authority.wireValue)"
        if let collection {
            string += "/\(collection.nsidString())"
            if let recordKey {
                string += "/\(recordKey.value)"
            }
        } else if recordKey != nil {
            throw ATProtocolError.invalidURI("Invalid AT-URI: a record key requires a collection")
        }
        try self.init(uriString: string, grammar: .restricted)
    }

    /// Whether `string` is a valid AT-URI under `grammar` (by default the
    /// specification grammar plus the space grammar, as ``init(uriString:)``).
    public static func isValidATURI(_ string: String, grammar: Grammar = .restrictedOrSpace) -> Bool {
        withSyntaxSpan(string) { bytes -> Bool in
            if case .success = parseBytes(bytes, grammar: grammar, acceptingLegacySpaceForm: false) {
                return true
            }
            return false
        }
    }

    @usableFromInline
    internal struct ParsedURI {
        @usableFromInline let slash1: UInt16
        @usableFromInline let slash2: UInt16
        @usableFromInline let didMethodEnd: UInt16
        @usableFromInline let didSecondColon: Int16
        @usableFromInline let flags: UInt8
        @usableFromInline let spaceStorage: SpaceStorage?
    }

    /// Splits and validates an AT-URI. Two grammars share the `at` scheme:
    ///
    ///     at://{authority}[/{collection}[/{rkey}]]                                    public
    ///     at:space/{spaceDid}/{spaceType}/{skey}[/{authorDid}/{collection}/{rkey}]    space
    ///
    /// The spaces alpha form `at://{spaceDid}/space/…` is rejected unless
    /// `acceptingLegacySpaceForm` is set (decoding only), in which case it is
    /// read as the `at:space/` form it maps to.
    private static func parse(
        _ uriString: String,
        grammar: Grammar,
        acceptingLegacySpaceForm: Bool = false
    ) -> Result<ParsedURI, SyntaxFailure> {
        withSyntaxSpan(uriString) { bytes in
            parseBytes(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
        }
    }

    private static func parseBytes(
        _ bytes: Span<UInt8>,
        grammar: Grammar,
        acceptingLegacySpaceForm: Bool
    ) -> Result<ParsedURI, SyntaxFailure> {
        let count = bytes.count
        guard count <= 8192 else { return .failure("longer than 8192 bytes") }
        guard count >= 5, bytes[0] == 0x61, bytes[1] == 0x74, bytes[2] == 0x3A else {
            return .failure(grammar == .restricted ? "must start with \"at://\"" : "must start with \"at://\" or \"at:space/\"")
        }

        if bytes[3] != SyntaxByte.slash || bytes[4] != SyntaxByte.slash {
            if grammar == .restrictedOrSpace, count >= 9,
               bytes[3] == 0x73, bytes[4] == 0x70, bytes[5] == 0x61,
               bytes[6] == 0x63, bytes[7] == 0x65, bytes[8] == 0x2F
            {
                return parseSpaceBytes(bytes.extracting(9 ..< count))
            }
            return .failure(grammar == .restricted ? "must start with \"at://\"" : "must start with \"at://\" or \"at:space/\"")
        }

        // Single-pass authority parse starting at byte 5, stopping at '/' or end.
        guard count > 5, bytes[5] != SyntaxByte.slash else {
            return .failure("authority is missing")
        }

        var flags: UInt8 = 0
        var didMethodEnd: UInt16 = 0
        var didSecondColon: Int16 = -1
        var slash1 = 5

        if count >= 9,
           bytes[5] == 0x64, bytes[6] == 0x69, bytes[7] == 0x64, bytes[8] == SyntaxByte.colon
        {
            // Inline DID parse until '/' or end.
            var pos = 9
            if count >= 13, bytes[12] == SyntaxByte.colon,
               SyntaxByte.isLower(bytes[9]), SyntaxByte.isLower(bytes[10]), SyntaxByte.isLower(bytes[11])
            {
                pos = 12
            } else {
                while pos < count, SyntaxByte.isLower(bytes[pos]) {
                    pos += 1
                }
                guard pos > 9, pos < count, bytes[pos] == SyntaxByte.colon else {
                    return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
                }
            }
            let methodEndPos = pos
            pos += 1
            let bodyStart = pos
            guard pos < count, bytes[pos] != SyntaxByte.slash else {
                return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
            }

            // Fast SIMD16 skip for lowercase/digit DID identifiers (did:plc:...).
            // '/' (0x2F) is outside [a-z0-9], so this never overshoots '/'.
            if count - pos >= 16 {
                let advanced = bytes.withUnsafeBufferPointer { buf -> Int in
                    guard let base = buf.baseAddress else { return pos }
                    var p = pos
                    let limit = count - 16
                    while p <= limit {
                        if !SyntaxByte.isLowerOrDigit16(SyntaxByte.loadSIMD16(base, at: p)) {
                            break
                        }
                        p += 16
                    }
                    return p
                }
                pos = advanced
            }

            var secondColonPos = -1
            while pos < count {
                let b = bytes[pos]
                if b == SyntaxByte.slash {
                    break
                }
                if b == SyntaxByte.colon {
                    if secondColonPos == -1 { secondColonPos = pos }
                } else if !SyntaxByte.matchesMask(b, lo: SyntaxByte.didBodyNoColLo, hi: SyntaxByte.didBodyNoColHi) {
                    return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
                }
                pos += 1
            }

            let authLen = pos - 5
            guard authLen <= 2048, pos > bodyStart else {
                return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
            }
            let lastAuth = bytes[pos - 1]
            guard lastAuth != SyntaxByte.colon, lastAuth != SyntaxByte.percent else {
                return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
            }

            slash1 = pos
            flags |= Self.flagAuthorityIsDID
            didMethodEnd = UInt16(methodEndPos - 5)
            didSecondColon = secondColonPos == -1 ? -1 : Int16(secondColonPos - 5)
        } else {
            // Inline Handle parse until '/' or end.
            var pos = 5
            var labelCount = 0
            var labelStart = 5
            var lastLabelStart = 5
            var hasUpper = false
            while pos < count {
                let b = bytes[pos]
                if b == SyntaxByte.slash {
                    break
                }
                if b == SyntaxByte.dot {
                    let len = pos - labelStart
                    guard len >= 1, len <= 63,
                          bytes[labelStart] != SyntaxByte.hyphen, bytes[pos - 1] != SyntaxByte.hyphen
                    else {
                        return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
                    }
                    labelCount += 1
                    lastLabelStart = labelStart
                    labelStart = pos + 1
                } else if SyntaxByte.matchesMask(b, lo: SyntaxByte.handleLowLo, hi: SyntaxByte.handleLowHi) {
                    // fast lowercase/digit/hyphen
                } else if SyntaxByte.isUpper(b) {
                    hasUpper = true
                } else {
                    return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
                }
                pos += 1
            }
            let authLen = pos - 5
            let finalLen = pos - labelStart
            guard authLen <= 253,
                  finalLen >= 1, finalLen <= 63,
                  bytes[labelStart] != SyntaxByte.hyphen, bytes[pos - 1] != SyntaxByte.hyphen
            else {
                return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
            }
            labelCount += 1
            lastLabelStart = labelStart
            guard labelCount >= 2, SyntaxByte.isAlpha(bytes[lastLabelStart]) else {
                return fallbackLegacySpaceOrAuthorityFailure(bytes, grammar: grammar, acceptingLegacySpaceForm: acceptingLegacySpaceForm)
            }
            slash1 = pos
            if hasUpper {
                flags |= Self.flagHandleHasUpper
            }
        }

        if slash1 == count {
            return .success(ParsedURI(
                slash1: UInt16(slash1),
                slash2: UInt16(count),
                didMethodEnd: didMethodEnd,
                didSecondColon: didSecondColon,
                flags: flags,
                spaceStorage: nil
            ))
        }

        // Fast legacy space check only when byte after '/' is 's' (0x73).
        if grammar == .restrictedOrSpace,
           count - slash1 >= 7,
           bytes[slash1 + 1] == 0x73,
           bytes[slash1 + 2] == 0x70,
           bytes[slash1 + 3] == 0x61,
           bytes[slash1 + 4] == 0x63,
           bytes[slash1 + 5] == 0x65,
           bytes[slash1 + 6] == 0x2F
        {
            guard acceptingLegacySpaceForm else {
                return .failure("a space URI must start with \"at:space/\"")
            }
            return parseLegacySpaceBytes(bytes, slash1: slash1)
        }

        // Single-pass NSID collection parse from `slash1 + 1` until next '/' or end.
        let colStart = slash1 + 1
        guard colStart < count, bytes[colStart] != SyntaxByte.slash else {
            return .failure("trailing slash or empty path segment")
        }

        var pos = colStart
        var segmentCount = 0
        var segmentStart = colStart
        var lastSegmentStart = colStart
        var sawHyphenInCurrent = false
        var nsidFailure: String?

        while pos < count {
            let b = bytes[pos]
            if b == SyntaxByte.slash {
                break
            }
            if nsidFailure == nil {
                if b == SyntaxByte.dot {
                    let len = pos - segmentStart
                    if len < 1 {
                        nsidFailure = "has an empty segment"
                    } else if len > 63 {
                        nsidFailure = "has a segment longer than 63 characters"
                    } else if bytes[segmentStart] == SyntaxByte.hyphen || bytes[pos - 1] == SyntaxByte.hyphen {
                        nsidFailure = "has a segment that starts or ends with a hyphen"
                    } else {
                        segmentCount += 1
                        lastSegmentStart = segmentStart
                        segmentStart = pos + 1
                        sawHyphenInCurrent = false
                    }
                } else if SyntaxByte.matchesMask(b, lo: SyntaxByte.nsidCharLo, hi: SyntaxByte.nsidCharHi) {
                    if b == SyntaxByte.hyphen { sawHyphenInCurrent = true }
                } else {
                    nsidFailure = "contains a character outside A-Z a-z 0-9 . -"
                }
            }
            pos += 1
        }

        let slash2 = pos
        if slash2 < count {
            // Validate slash structure on remainder before reporting NSID failure if needed.
            if slash2 + 1 == count || bytes[slash2 + 1] == SyntaxByte.slash {
                return .failure("trailing slash or empty path segment")
            }
        }

        if nsidFailure == nil {
            let colLen = slash2 - colStart
            let finalLen = slash2 - segmentStart
            if colLen > 317 {
                nsidFailure = "longer than 317 characters"
            } else if finalLen < 1 {
                nsidFailure = "has an empty segment"
            } else if finalLen > 63 {
                nsidFailure = "has a segment longer than 63 characters"
            } else if bytes[segmentStart] == SyntaxByte.hyphen || bytes[slash2 - 1] == SyntaxByte.hyphen {
                nsidFailure = "has a segment that starts or ends with a hyphen"
            } else {
                segmentCount += 1
                lastSegmentStart = segmentStart
                if segmentCount < 3 {
                    nsidFailure = "needs at least three segments"
                } else if !SyntaxByte.isAlpha(bytes[colStart]) {
                    nsidFailure = "first segment must start with a letter"
                } else if !SyntaxByte.isAlpha(bytes[lastSegmentStart]) {
                    nsidFailure = "name segment must start with a letter"
                } else if sawHyphenInCurrent {
                    nsidFailure = "name segment must contain only letters and digits"
                }
            }
        }

        if let reason = nsidFailure {
            return .failure("collection is not an NSID (\(reason))")
        }
        flags |= Self.flagHasCollection

        if slash2 < count {
            let rkeyStart = slash2 + 1
            let rkeyLen = count - rkeyStart
            // Fast SIMD16 path for >=16 byte alphanumeric rkeys (never matches '/').
            var rkeyPos = rkeyStart
            if rkeyLen <= 512, rkeyLen >= 16 {
                let simdOk = bytes.withUnsafeBufferPointer { buf -> Bool in
                    guard let base = buf.baseAddress else { return false }
                    var p = rkeyStart
                    let limit = count - 16
                    while p <= limit {
                        if !SyntaxByte.isAlnum16(SyntaxByte.loadSIMD16(base, at: p)) {
                            return false
                        }
                        p += 16
                    }
                    if p < count {
                        return SyntaxByte.isAlnum16(SyntaxByte.loadSIMD16(base, at: limit))
                    }
                    return true
                }
                if simdOk {
                    flags |= Self.flagHasRecordKey
                    return .success(ParsedURI(
                        slash1: UInt16(slash1),
                        slash2: UInt16(slash2),
                        didMethodEnd: didMethodEnd,
                        didSecondColon: didSecondColon,
                        flags: flags,
                        spaceStorage: nil
                    ))
                }
            }

            while rkeyPos < count {
                let b = bytes[rkeyPos]
                if b == SyntaxByte.slash {
                    if rkeyPos + 1 == count || bytes[rkeyPos + 1] == SyntaxByte.slash {
                        return .failure("trailing slash or empty path segment")
                    }
                    return .failure("too many path segments")
                }
                if !SyntaxByte.matchesMask(b, lo: SyntaxByte.rkeyCharLo, hi: SyntaxByte.rkeyCharHi) {
                    return .failure("record key is not valid (contains a character outside A-Z a-z 0-9 . - _ : ~)")
                }
                rkeyPos += 1
            }
            if rkeyLen > 512 {
                return .failure("record key is not valid (longer than 512 characters)")
            }
            if rkeyLen == 1 && bytes[rkeyStart] == SyntaxByte.dot {
                return .failure("record key is not valid (must not be \".\" or \"..\")")
            }
            if rkeyLen == 2 && bytes[rkeyStart] == SyntaxByte.dot && bytes[rkeyStart + 1] == SyntaxByte.dot {
                return .failure("record key is not valid (must not be \".\" or \"..\")")
            }
            flags |= Self.flagHasRecordKey
        }

        return .success(ParsedURI(
            slash1: UInt16(slash1),
            slash2: UInt16(slash2),
            didMethodEnd: didMethodEnd,
            didSecondColon: didSecondColon,
            flags: flags,
            spaceStorage: nil
        ))
    }

    @inline(never)
    private static func fallbackLegacySpaceOrAuthorityFailure(
        _ bytes: Span<UInt8>,
        grammar: Grammar,
        acceptingLegacySpaceForm: Bool
    ) -> Result<ParsedURI, SyntaxFailure> {
        if grammar == .restrictedOrSpace {
            let count = bytes.count
            var slash = 5
            while slash < count, bytes[slash] != SyntaxByte.slash {
                slash += 1
            }
            if slash > 5, count - slash >= 7,
               bytes[slash + 1] == 0x73, bytes[slash + 2] == 0x70, bytes[slash + 3] == 0x61,
               bytes[slash + 4] == 0x63, bytes[slash + 5] == 0x65, bytes[slash + 6] == 0x2F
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

    private static func parseLegacySpaceBytes(_ bytes: Span<UInt8>, slash1: Int) -> Result<ParsedURI, SyntaxFailure> {
        let authSlice = bytes.extracting(5 ..< slash1)
        let tailStart = slash1 + 7
        let tailSlice = bytes.extracting(tailStart ..< bytes.count)
        let body = String(unsafeUninitializedCapacity: authSlice.count + 1 + tailSlice.count) { out in
            for i in 0 ..< authSlice.count { out[i] = authSlice[i] }
            out[authSlice.count] = SyntaxByte.slash
            for i in 0 ..< tailSlice.count { out[authSlice.count + 1 + i] = tailSlice[i] }
            return authSlice.count + 1 + tailSlice.count
        }
        return parseSpace(body)
    }

    private static func parseSpaceBytes(_ bodyBytes: Span<UInt8>) -> Result<ParsedURI, SyntaxFailure> {
        let body = bodyBytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        return parseSpace(body)
    }

    /// Validates the part of a space URI after `at:space/`:
    /// `{spaceDid}/{spaceType}/{skey}[/{authorDid}/{collection}/{rkey}]`. Both the
    /// space and the author must be DIDs.
    private static func parseSpace(_ body: String) -> Result<ParsedURI, SyntaxFailure> {
        let segments = body.utf8
            .split(separator: SyntaxByte.slash, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }

        let authority = segments[0]
        guard !authority.isEmpty else { return .failure("authority is missing") }
        guard let did = try? DID(didString: authority) else {
            return .failure("the authority of a space URI must be a DID")
        }
        let path = Array(segments.dropFirst())
        guard !path.contains(where: \.isEmpty) else {
            return .failure("trailing slash or empty path segment")
        }
        guard path.count == 2 || path.count == 5 else {
            return .failure(
                "a space URI is at:space/{spaceDid}/{type}/{skey}, optionally followed by /{authorDid}/{collection}/{rkey}"
            )
        }
        if let reason = ATProtoSyntax.nsidFailure(path[0]) {
            return .failure("space type is not an NSID (\(reason))")
        }
        if let reason = ATProtoSyntax.recordKeyFailure(path[1]) {
            return .failure("space key is not a record key (\(reason))")
        }
        if path.count == 5 {
            if let reason = ATProtoSyntax.didFailure(path[2]) {
                return .failure("record author is not a DID (\(reason))")
            }
            if let reason = ATProtoSyntax.nsidFailure(path[3]) {
                return .failure("collection is not an NSID (\(reason))")
            }
            if let reason = ATProtoSyntax.recordKeyFailure(path[4]) {
                return .failure("record key is not valid (\(reason))")
            }
        }
        return .success(ParsedURI(
            slash1: 0,
            slash2: 0,
            didMethodEnd: 0,
            didSecondColon: -1,
            flags: 0,
            spaceStorage: SpaceStorage(
                authority: authority,
                parsedAuthority: .did(did),
                collection: path.count == 5 ? path[3] : nil,
                recordKey: path.count == 5 ? path[4] : nil,
                spaceDID: authority,
                spaceType: path[0],
                skey: path[1],
                authorDID: path.count == 5 ? path[2] : nil
            )
        ))
    }

    /// The authority as a typed identifier.
    public var authorityIdentifier: ATIdentifier {
        parsedAuthority
    }

    /// The collection as a typed ``NSID``, when the URI has one.
    public var collectionNSID: NSID? {
        collection.flatMap { try? NSID(nsidString: $0) }
    }

    /// The record key as a typed ``RecordKey``, when the URI has one.
    public var rkey: RecordKey? {
        recordKey.flatMap { try? RecordKey(keyString: $0) }
    }

    /// The space this URI belongs to, whether it names the space itself or a
    /// record within it. `nil` on a public URI.
    public var spaceRef: SpaceRef? {
        guard isSpace, let spaceDID, let spaceType, let skey else { return nil }
        return try? SpaceRef(spaceDID: spaceDID, spaceType: spaceType, skey: skey)
    }

    /// The normalized form described by the AT-URI specification: a handle
    /// authority in lower case and the domain-authority part of every NSID in
    /// lower case. DIDs, NSID names and record keys are case-sensitive and are
    /// left as written. Use this form for string equality and when writing a URI
    /// into a record.
    public func normalized() -> ATProtocolURI {
        func normalizedNSID(_ nsid: String) -> String {
            (try? NSID(nsidString: nsid).normalized.nsidString()) ?? nsid
        }

        var string: String
        if isSpace, let spaceType, let skey {
            // Always the `at:space/` form, also for a value decoded from the
            // spaces alpha form.
            string = "\(ATProtocolURI.spaceURIPrefix)\(parsedAuthority.stringValue())/\(normalizedNSID(spaceType))/\(skey)"
            if let authorDID, let collection, let recordKey {
                string += "/\(authorDID)/\(normalizedNSID(collection))/\(recordKey)"
            }
        } else {
            string = "at://\(parsedAuthority.stringValue())"
            if let collection {
                string += "/\(normalizedNSID(collection))"
                if let recordKey {
                    string += "/\(recordKey)"
                }
            }
        }
        // Lower-casing cannot invalidate a URI that has already parsed.
        return (try? ATProtocolURI(uriString: string)) ?? self
    }

    /// Whether the URI is already in the form ``normalized()`` returns.
    public var isNormalized: Bool {
        normalized().originalString == originalString
    }

    public var description: String {
        return uriString()
    }

    /// The URI exactly as it was written.
    public func uriString() -> String {
        // Return the original string if we have it
        return originalString
    }

    public static func == (lhs: ATProtocolURI, rhs: ATProtocolURI) -> Bool {
        lhs.originalString == rhs.originalString
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(originalString)
    }

    public func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let otherURI = other as? ATProtocolURI else {
            return false
        }

        return originalString == otherURI.originalString
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(uriString())
    }

    func asQueryItem(name: String) -> URLQueryItem? {
        // Request parameters take the current space URI form only, so a value
        // decoded from the spaces alpha form is sent as `at:space/…`.
        // NOTE: Open question: drop this rewrite together with fromLegacySpaceURI(_:) once the
        // spaces-alpha cutoff is decided (see isLegacyAuthorityExcluded).
        return URLQueryItem(name: name, value: ATProtocolURI.fromLegacySpaceURI(uriString()) ?? uriString())
    }

    public func toCBORValue() throws -> Any {
        return uriString()
    }
}

// MARK: - Space Reference

/// A reference to a permissioned-data space, as distinct from a record within one:
///
///     at:space/{spaceDid}/{spaceType}/{skey}
///
/// This is the lexicon string format `space-ref`. It is not a narrower `at-uri`:
/// it does not parse under the public AT-URI grammar, and its authority must be
/// a DID rather than any AT identifier — a space's identity and membership are
/// keyed on DIDs. Parsing is strict: the spaces alpha form
/// `at://{spaceDid}/space/…` is rejected, as by `SpaceRef.parse` upstream.
public struct SpaceRef: ATProtocolValue, CustomStringConvertible, QueryParameterConvertible {
    /// The DID of the account that is the space's authority.
    public let spaceDID: String

    /// The NSID naming the space's type.
    public let spaceType: String

    /// The space's key, unique within its authority and type.
    public let skey: String

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(uriString: container.decode(String.self))
    }

    public init(spaceDID: String, spaceType: String, skey: String) throws {
        try self.init(uriString: "\(ATProtocolURI.spaceURIPrefix)\(spaceDID)/\(spaceType)/\(skey)")
    }

    /// Parses the three-part form only. A URI naming a record *within* a space
    /// begins with a valid space ref but is not one, and is rejected — matching
    /// `SpaceRef.parse` upstream, which requires its input to equal its own
    /// canonical serialisation.
    public init(uriString: String) throws {
        self = try withSyntaxSpan(uriString) { bytes in
            try SpaceRef(utf8Bytes: bytes, originalString: uriString)
        }
    }

    @usableFromInline
    internal init(utf8Bytes bytes: Span<UInt8>, originalString: String? = nil) throws {
        let count = bytes.count
        guard count <= 8192, count >= 13,
              bytes[0] == 0x61, bytes[1] == 0x74, bytes[2] == 0x3A,
              bytes[3] == 0x73, bytes[4] == 0x70, bytes[5] == 0x61,
              bytes[6] == 0x63, bytes[7] == 0x65, bytes[8] == 0x2F
        else {
            throw ATProtocolError.invalidURI("Invalid space ref format or length")
        }

        var slash1 = -1
        var slash2 = -1
        var idx = 9
        while idx < count {
            if bytes[idx] == SyntaxByte.slash {
                if slash1 == -1 {
                    slash1 = idx
                } else if slash2 == -1 {
                    slash2 = idx
                } else {
                    let excerpt = originalString.map(syntaxExcerpt) ?? "\"<space-ref>\""
                    throw ATProtocolError.invalidURI("Invalid space ref: \(excerpt)")
                }
            }
            idx += 1
        }
        guard slash1 > 9, slash2 > slash1 + 1, slash2 + 1 < count else {
            let excerpt = originalString.map(syntaxExcerpt) ?? "\"<space-ref>\""
            throw ATProtocolError.invalidURI("Invalid space ref: \(excerpt)")
        }

        let didSlice = bytes.extracting(9 ..< slash1)
        let nsidSlice = bytes.extracting((slash1 + 1) ..< slash2)
        let rkeySlice = bytes.extracting((slash2 + 1) ..< count)

        if let reason = ATProtoSyntax.didFailureBytes(didSlice) {
            let s = didSlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
            throw ATProtocolError.invalidDID("Invalid DID \(syntaxExcerpt(s)): \(reason)")
        }
        if let reason = ATProtoSyntax.nsidFailureBytes(nsidSlice) {
            let s = nsidSlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
            throw ATProtocolError.invalidNSID("Invalid NSID \(syntaxExcerpt(s)): \(reason)")
        }
        if let reason = ATProtoSyntax.recordKeyFailureBytes(rkeySlice) {
            let s = rkeySlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
            throw ATProtocolError.invalidRecordKey("Invalid record key \(syntaxExcerpt(s)): \(reason)")
        }

        spaceDID = didSlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        spaceType = nsidSlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
        skey = rkeySlice.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
    }

    public var description: String {
        return uriString()
    }

    public func uriString() -> String {
        return "\(ATProtocolURI.spaceURIPrefix)\(spaceDID)/\(spaceType)/\(skey)"
    }

    /// The URI of a record published inside this space by one of its members.
    public func recordURI(
        authorDID: String,
        collection: String,
        recordKey: String
    ) throws -> ATProtocolURI {
        _ = try DID(didString: authorDID)
        _ = try NSID(nsidString: collection)
        _ = try RecordKey(keyString: recordKey)

        return try ATProtocolURI(
            uriString: "\(uriString())/\(authorDID)/\(collection)/\(recordKey)"
        )
    }

    public func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let otherRef = other as? SpaceRef else {
            return false
        }

        return spaceDID == otherRef.spaceDID && spaceType == otherRef.spaceType
            && skey == otherRef.skey
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(uriString())
    }

    public func asQueryItem(name: String) -> URLQueryItem? {
        return URLQueryItem(name: name, value: uriString())
    }

    public func toCBORValue() throws -> Any {
        return uriString()
    }
}

/// A generic URI, the Lexicon `uri` string format.
///
/// The format is "flexible to any URI schema, following the generic RFC-3986"
/// with a maximum length of 8 KB (https://atproto.com/specs/lexicon#uri). A
/// string is accepted when it has
///
/// - an RFC 3986 scheme (a letter, then letters, digits, `+`, `-` or `.`)
///   followed by `:`,
/// - something after the scheme (and after `//` if present), and
/// - no whitespace or control characters anywhere,
///
/// and is at most 8192 bytes. That covers `https:`, `at:`, `did:`, `dns:`,
/// `ipfs:` and any other scheme, and matches the official `uri_syntax_*` interop
/// vectors. Non-ASCII characters outside the scheme are tolerated, as they are
/// by the reference implementation, because such links exist in published
/// records.
///
/// The string is stored and re-encoded exactly as written: nothing is trimmed,
/// re-escaped or replaced.
///
/// ```swift
/// let link = try URI(validating: "https://example.com/path?q=1#top")
/// link.scheme       // "https"
/// link.authority    // "example.com"
/// link.uriString()  // "https://example.com/path?q=1#top"
/// URI.isValidURI("example.com")  // false: no scheme
/// ```
///
/// ``init(uriString:)``, ``init(url:)`` and string literals do not validate, so
/// that existing call sites keep compiling; a value built that way from a string
/// that is not a URI reports `isValid() == false` and throws when encoded.
public struct URI: ATProtocolValue, CustomStringConvertible, QueryParameterConvertible,
    ExpressibleByStringLiteral
{
    /// The string this value was created from, exactly as written.
    public let originalString: String?

    /// Whether `originalString` passed ``isValidURI(_:)`` when the value was created.
    private let hasValidSyntax: Bool

    /// The scheme as written (`https`, `at`, `did`), or empty when the string has none.
    public var scheme: String {
        parsedComponents.scheme
    }

    /// The host for hierarchical URIs, the DID method for `did:` URIs, the
    /// AT-URI authority for `at:` URIs; empty when there is none.
    public var authority: String {
        parsedComponents.authority
    }

    /// The path, when there is one. For a `did:` URI, everything after the method.
    public var path: String? {
        parsedComponents.path
    }

    /// The query, without the leading `?`.
    public var query: String? {
        parsedComponents.query
    }

    /// The fragment, without the leading `#`.
    public var fragment: String? {
        parsedComponents.fragment
    }

    /// Whether the scheme is `did`.
    public var isDID: Bool {
        (originalString ?? "").utf8.starts(with: "did:".utf8)
    }

    /// Maximum length of a Lexicon `uri`, in bytes.
    public static let maximumLength = 8192

    /// Whether `string` has valid Lexicon `uri` syntax (see the type documentation).
    public static func isValidURI(_ string: String) -> Bool {
        ATProtoSyntax.uriFailure(string) == nil
    }

    /// Creates a URI, throwing ``ATProtocolError/invalidURI(_:)`` with the reason
    /// if `uriString` does not have valid Lexicon `uri` syntax.
    public init(validating uriString: String) throws {
        if let reason = ATProtoSyntax.uriFailure(uriString) {
            throw ATProtocolError.invalidURI("Invalid URI \(syntaxExcerpt(uriString)): \(reason)")
        }
        self.init(unchecked: uriString, hasValidSyntax: true)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if let reason = ATProtoSyntax.uriFailure(raw) {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "Invalid URI \(syntaxExcerpt(raw)): \(reason)",
                    underlyingError: ATProtocolError.invalidURI("Invalid URI \(syntaxExcerpt(raw)): \(reason)")
                )
            )
        }
        self.init(unchecked: raw, hasValidSyntax: true)
    }

    /// Wraps `uriString` without validating it. The string is kept exactly as
    /// given. If it is not a valid URI, ``isValid()`` is `false`, ``url`` is `nil`
    /// and encoding the value throws. Prefer ``init(validating:)``.
    public init(uriString: String) {
        self.init(unchecked: uriString, hasValidSyntax: ATProtoSyntax.uriFailure(uriString) == nil)
    }

    @usableFromInline
    internal init(unchecked raw: String, hasValidSyntax: Bool) {
        originalString = raw
        self.hasValidSyntax = hasValidSyntax
    }

    private struct ParsedURIComponents: Equatable {
        let scheme: String
        let authority: String
        let path: String?
        let query: String?
        let fragment: String?
        let isDID: Bool
    }

    private var parsedComponents: ParsedURIComponents {
        let raw = originalString ?? ""
        if raw.utf8.starts(with: "did:".utf8) {
            let components = raw.split(separator: ":", omittingEmptySubsequences: false)
            return ParsedURIComponents(
                scheme: "did",
                authority: components.count > 1 ? String(components[1]) : "",
                path: components.count > 2 ? components.dropFirst(2).joined(separator: ":") : nil,
                query: nil,
                fragment: nil,
                isDID: true
            )
        } else if raw.utf8.starts(with: "at://".utf8) {
            let afterPrefix = raw.dropFirst(5)
            if let slashIndex = afterPrefix.firstIndex(of: "/") {
                let rem = String(afterPrefix[slashIndex...])
                return ParsedURIComponents(
                    scheme: "at",
                    authority: String(afterPrefix[..<slashIndex]),
                    path: rem.isEmpty ? nil : rem,
                    query: nil,
                    fragment: nil,
                    isDID: false
                )
            } else {
                return ParsedURIComponents(
                    scheme: "at",
                    authority: String(afterPrefix),
                    path: nil,
                    query: nil,
                    fragment: nil,
                    isDID: false
                )
            }
        } else if let parts = URI.splitComponents(raw) {
            return ParsedURIComponents(
                scheme: parts.scheme,
                authority: parts.host,
                path: parts.path,
                query: parts.query,
                fragment: parts.fragment,
                isDID: false
            )
        } else {
            return ParsedURIComponents(
                scheme: "",
                authority: "",
                path: nil,
                query: nil,
                fragment: nil,
                isDID: false
            )
        }
    }

    private struct Components {
        let scheme: String
        let host: String
        let path: String?
        let query: String?
        let fragment: String?
    }

    /// Splits a URI with a scheme into its RFC 3986 components (appendix B),
    /// reducing the authority to its host. Returns `nil` when there is no scheme.
    private static func splitComponents(_ raw: String) -> Components? {
        guard let colon = raw.firstIndex(of: ":"), colon != raw.startIndex else { return nil }
        let scheme = raw[..<colon]
        let schemeUTF8 = scheme.utf8
        guard let firstByte = schemeUTF8.first, SyntaxByte.isAlpha(firstByte),
              schemeUTF8.allSatisfy({ b in
                  SyntaxByte.isAlphanumeric(b) || b == SyntaxByte.plus || b == SyntaxByte.hyphen || b == SyntaxByte.dot
              })
        else {
            return nil
        }

        var rest = raw[raw.index(after: colon)...]
        var fragment: String?
        if let hash = rest.firstIndex(of: "#") {
            fragment = String(rest[rest.index(after: hash)...])
            rest = rest[..<hash]
        }
        var query: String?
        if let mark = rest.firstIndex(of: "?") {
            query = String(rest[rest.index(after: mark)...])
            rest = rest[..<mark]
        }

        var host = ""
        if rest.hasPrefix("//") {
            let afterSlashes = rest.dropFirst(2)
            let authorityEnd = afterSlashes.firstIndex(of: "/") ?? afterSlashes.endIndex
            var authority = afterSlashes[..<authorityEnd]
            rest = afterSlashes[authorityEnd...]
            if let at = authority.lastIndex(of: "@") {
                authority = authority[authority.index(after: at)...]
            }
            if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
                host = String(authority[...close])
            } else if let portColon = authority.lastIndex(of: ":") {
                host = String(authority[..<portColon])
            } else {
                host = String(authority)
            }
        }

        return Components(
            scheme: String(scheme),
            host: host,
            path: rest.isEmpty ? nil : String(rest),
            query: query,
            fragment: fragment
        )
    }

    /// Whether this value has valid Lexicon `uri` syntax. Always `true` for a
    /// decoded value and one created with ``init(validating:)``.
    public func isValid() -> Bool {
        hasValidSyntax
    }

    public func asQueryItem(name: String) -> URLQueryItem? {
        guard isValid() else {
            return nil
        }
        return URLQueryItem(name: name, value: uriString())
    }

    /// The URI exactly as it was written.
    public func uriString() -> String {
        originalString ?? ""
    }

    /// Initializer to create URI from URL
    public init(url: URL) {
        self.init(uriString: url.absoluteString)
    }

    /// The URI as a `URL`, or `nil` for a `did:` URI and for a value that is not
    /// a valid URI.
    public var url: URL? {
        guard !isDID, isValid() else { return nil }
        return URL(string: uriString())
    }

    public init(stringLiteral value: String) {
        self.init(uriString: value)
    }

    /// Creates a URI, or returns `nil` if `description` does not have valid
    /// Lexicon `uri` syntax.
    public init?(_ description: String) {
        guard ATProtoSyntax.uriFailure(description) == nil else { return nil }
        self.init(unchecked: description, hasValidSyntax: true)
    }

    public var description: String {
        return uriString()
    }

    public func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let otherURI = other as? URI else {
            return false
        }
        if originalString == otherURI.originalString {
            return true
        }
        return parsedComponents == otherURI.parsedComponents
    }

    /// The string to write, refusing to emit something that is not a URI.
    @usableFromInline
    internal func checkedString() throws -> String {
        let string = uriString()
        guard hasValidSyntax else {
            let reason = ATProtoSyntax.uriFailure(string) ?? "not a URI"
            throw ATProtocolError.invalidURI("Refusing to encode an invalid URI \(syntaxExcerpt(string)): \(reason)")
        }
        return string
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(checkedString())
    }

    public func toCBORValue() throws -> Any {
        return try checkedString()
    }
}

// MARK: Blob

public struct Blob: Codable, ATProtocolCodable, Hashable, Equatable, Sendable {
    public let type: String
    public let ref: ATProtoLink?
    public let mimeType: String
    public let size: Int
    public let cid: String?

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case ref
        case mimeType
        case size
        case cid
    }

    public init(
        type: String, ref: ATProtoLink? = nil, mimeType: String, size: Int, cid: String? = nil
    ) {
        self.type = type
        self.ref = ref
        self.mimeType = mimeType
        self.size = size
        self.cid = cid
    }

    /// Creates a blob reference in the current format: `{"$type": "blob", ref, mimeType, size}`.
    public init(ref: ATProtoLink, mimeType: String, size: Int) {
        self.init(type: "blob", ref: ref, mimeType: mimeType, size: size, cid: nil)
    }

    /// Whether this value was read from the deprecated `{"cid": ..., "mimeType": ...}` form.
    ///
    /// The data-model specification asks implementations to keep such a blob in the regular
    /// representation with a negative `size`, and to check that when re-serializing: a
    /// legacy blob is written back exactly as it was read, never as a `$type: blob` object
    /// with a made-up size.
    public var isLegacy: Bool {
        size < 0
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        // Check if this is the legacy format (has cid but no $type)
        if container.contains(.cid), !container.contains(.type) {
            _PetrelPureDecodeScope.markImpure()
            // Legacy blob format: { "cid": "...", "mimeType": "..." }
            type = "blob"
            ref = nil // Legacy format doesn't have ref
            mimeType = try container.decode(String.self, forKey: .mimeType)
            size = -1 // The legacy marker; the legacy format carries no size.
            cid = try container.decode(String.self, forKey: .cid)
        } else {
            // Modern blob format: { "$type": "blob", "ref": {...}, "mimeType": "...", "size": ... }
            type = try container.decode(String.self, forKey: .type)
            guard type == "blob" else {
                throw DecodingError.dataCorruptedError(
                    forKey: .type, in: container, debugDescription: "A blob must have $type \"blob\""
                )
            }
            ref = try container.decode(ATProtoLink.self, forKey: .ref)
            mimeType = try container.decode(String.self, forKey: .mimeType)
            guard !mimeType.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .mimeType, in: container, debugDescription: "A blob's mimeType must not be empty"
                )
            }
            size = try container.decode(Int.self, forKey: .size)
            guard size >= 0 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .size, in: container, debugDescription: "A blob's size must not be negative"
                )
            }
            cid = try container.decodeIfPresent(String.self, forKey: .cid)
            if let box = _PetrelPureDecodeScope.current, box.isPure {
                if cid != nil || (try? decoder.container(keyedBy: LexiconCodingKey.self).allKeys.count) != 4 {
                    box.isPure = false
                }
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        if isLegacy, let cid {
            // Written back exactly as read.
            try container.encode(cid, forKey: .cid)
            try container.encode(mimeType, forKey: .mimeType)
            return
        }
        guard size >= 0 else {
            throw EncodingError.invalidValue(
                size,
                EncodingError.Context(codingPath: encoder.codingPath, debugDescription: "A blob's size must not be negative")
            )
        }
        try container.encode(type, forKey: .type)
        try container.encodeIfPresent(ref, forKey: .ref)
        try container.encode(mimeType, forKey: .mimeType)
        try container.encode(size, forKey: .size)
        try container.encodeIfPresent(cid, forKey: .cid)
    }

    public func isEqual(to other: any ATProtocolCodable) -> Bool {
        guard let otherBlob = other as? Blob else { return false }
        return self == otherBlob
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(type)
        hasher.combine(ref)
        hasher.combine(mimeType)
        hasher.combine(size)
        hasher.combine(cid)
    }

    public func toCBORValue() throws -> Any {
        if isLegacy, let cid {
            var map = OrderedCBORMap(minimumCapacity: 2)
            // Written back exactly as read.
            map.append(key: "cid", value: cid)
            map.append(key: "mimeType", value: mimeType)
            return map
        }
        guard size >= 0 else {
            throw DAGCBORError.encodingFailed("A blob's size must not be negative")
        }
        var map = OrderedCBORMap(minimumCapacity: 5)
        map.append(key: "$type", value: type) // Assuming 'type' holds the lexicon identifier like "blob"

        if let refLink = ref {
            let refValue = try refLink.toCBORValue()
            map.append(key: "ref", value: refValue)
        }

        map.append(key: "mimeType", value: mimeType)
        map.append(key: "size", value: size)

        if let cidValue = cid {
            map.append(key: "cid", value: cidValue)
        }

        return map
    }
}

// MARK: $bytes

public struct Bytes: Codable, ATProtocolCodable, Hashable, Equatable, Sendable {
    public let data: Data

    enum CodingKeys: String, CodingKey {
        case data = "$bytes"
    }

    public init(data: Data) {
        self.data = data
    }

    public init?(string: String) {
        guard let data = string.data(using: .utf8) else {
            return nil
        }
        self.data = data
    }

    public init(from decoder: Decoder) throws {
        _PetrelPureDecodeScope.markImpure()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let base64String = try container.decode(String.self, forKey: .data)
        guard let data = Self.decodeRFC4648Base64(base64String) else {
            throw DecodingError.dataCorruptedError(
                forKey: .data,
                in: container,
                debugDescription: "String is not RFC 4648 base64"
            )
        }
        self.data = data
    }

    @usableFromInline
    static func decodeRFC4648Base64(_ value: String) -> Data? {
        withSyntaxSpan(value) { decodeRFC4648Base64($0) }
    }

    @usableFromInline
    static func decodeRFC4648Base64(_ encoded: Span<UInt8>) -> Data? {
        let totalCount = encoded.count
        var paddingStart = totalCount
        for i in 0 ..< totalCount where encoded[i] == 0x3D {
            paddingStart = i
            break
        }
        let paddingCount = totalCount - paddingStart
        guard paddingCount <= 2 else { return nil }
        for i in paddingStart ..< totalCount where encoded[i] != 0x3D {
            return nil
        }

        // Bits of the last character that do not complete a byte are ignored, as RFC 4648
        // §3.5 permits and every other atproto implementation does: the official interop
        // vector `lexicon/record-data-valid.json` carries `"$bytes": "123"`.
        let payloadCount = paddingStart
        let remainder = payloadCount % 4
        let canonicalPaddingCount: Int
        switch remainder {
        case 0:
            canonicalPaddingCount = 0
        case 2:
            canonicalPaddingCount = 2
        case 3:
            canonicalPaddingCount = 1
        default:
            return nil
        }

        if paddingCount > 0 {
            guard totalCount.isMultiple(of: 4), paddingCount == canonicalPaddingCount else {
                return nil
            }
        }

        if payloadCount == 0 {
            return Data()
        }

        let outCount = (payloadCount * 3) / 4
        var output = Data(count: outCount)
        let ok = output.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let dst = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return outCount == 0
            }
            var inIdx = 0
            var outIdx = 0
            let fullLimit = payloadCount - remainder
            while inIdx < fullLimit {
                let s0 = base64Sextet(encoded[inIdx])
                let s1 = base64Sextet(encoded[inIdx + 1])
                let s2 = base64Sextet(encoded[inIdx + 2])
                let s3 = base64Sextet(encoded[inIdx + 3])
                if (s0 | s1 | s2 | s3) & 0xC0 != 0 { return false }
                dst[outIdx] = (s0 << 2) | (s1 >> 4)
                dst[outIdx + 1] = (s1 << 4) | (s2 >> 2)
                dst[outIdx + 2] = (s2 << 6) | s3
                inIdx += 4
                outIdx += 3
            }
            if remainder == 2 {
                let s0 = base64Sextet(encoded[inIdx])
                let s1 = base64Sextet(encoded[inIdx + 1])
                if (s0 | s1) & 0xC0 != 0 { return false }
                dst[outIdx] = (s0 << 2) | (s1 >> 4)
            } else if remainder == 3 {
                let s0 = base64Sextet(encoded[inIdx])
                let s1 = base64Sextet(encoded[inIdx + 1])
                let s2 = base64Sextet(encoded[inIdx + 2])
                if (s0 | s1 | s2) & 0xC0 != 0 { return false }
                dst[outIdx] = (s0 << 2) | (s1 >> 4)
                dst[outIdx + 1] = (s1 << 4) | (s2 >> 2)
            }
            return true
        }
        return ok ? output : nil
    }

    @inline(__always)
    private static func base64Sextet(_ byte: UInt8) -> UInt8 {
        switch byte {
        case 65 ... 90:
            return byte &- 65
        case 97 ... 122:
            return byte &- 97 &+ 26
        case 48 ... 57:
            return byte &- 48 &+ 52
        case 43:
            return 62
        case 47:
            return 63
        default:
            return 0xFF
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        var base64String = data.base64EncodedString()
        while base64String.utf8.last == 0x3D {
            base64String.removeLast()
        }
        try container.encode(base64String, forKey: .data)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(data)
    }

    public func isEqual(to other: any ATProtocolCodable) -> Bool {
        guard let otherBytes = other as? Bytes else { return false }
        return self == otherBytes
    }

    public func toCBORValue() throws -> Any {
        return data
    }
}

// MARK: - DID Identifier

/// A decentralized identifier, the Lexicon `did` string format.
///
/// Validation follows "DID Identifier Syntax" in https://atproto.com/specs/did:
/// lowercase `did:`, a method of one or more lowercase letters, then an
/// identifier drawn from `A-Z a-z 0-9 . _ : % -` that does not end in `:` or
/// `%`; at most 2048 characters. The check is byte-exact — no whitespace, line
/// terminator or non-ASCII character is accepted anywhere — and DIDs are
/// case-sensitive, so nothing is normalized.
///
/// Any DID method passes this syntax check, as the Lexicon specification
/// requires. Use ``atprotoMethod`` or ``isAtprotoDID`` to ask whether a DID uses
/// one of the two methods AT Protocol supports (`did:plc`, `did:web`) and meets
/// the protocol's extra rules for it.
///
/// ```swift
/// let did = try DID(didString: "did:plc:ewvi7nxzyoun6zhxrhs64oiz")
/// did.method         // "plc"
/// did.atprotoMethod  // .plc
/// DID.isValidDID("did:plc:abc\n")  // false
/// ```
public struct DID: ATProtocolValue, CustomStringConvertible, QueryParameterConvertible {
    private let originalString: String
    private let methodEnd: UInt16
    private let secondColon: Int16

    /// The DID method (`plc`, `web`, `key`, …).
    public var method: String {
        withSyntaxSpan(originalString) { bytes in
            let end = Int(methodEnd)
            if end == 7 {
                if bytes[4] == 0x70 && bytes[5] == 0x6C && bytes[6] == 0x63 { return "plc" }
                if bytes[4] == 0x77 && bytes[5] == 0x65 && bytes[6] == 0x62 { return "web" }
                if bytes[4] == 0x6B && bytes[5] == 0x65 && bytes[6] == 0x79 { return "key" }
            }
            return bytes.extracting(4 ..< end).withUnsafeBufferPointer {
                String(decoding: $0, as: UTF8.self)
            }
        }
    }

    /// The first colon-separated segment of the method-specific identifier.
    public var authority: String {
        withSyntaxSpan(originalString) { bytes in
            let mEnd = Int(methodEnd)
            let sColon = Int(secondColon)
            if sColon == -1 {
                return bytes.extracting((mEnd + 1) ..< bytes.count).withUnsafeBufferPointer {
                    String(decoding: $0, as: UTF8.self)
                }
            }
            if sColon == mEnd + 1 {
                return ""
            }
            return bytes.extracting((mEnd + 1) ..< sColon).withUnsafeBufferPointer {
                String(decoding: $0, as: UTF8.self)
            }
        }
    }

    /// Any further colon-separated segments of the method-specific identifier.
    public var segments: [String] {
        let sColon = Int(secondColon)
        if sColon == -1 { return [] }
        return withSyntaxSpan(originalString) { bytes in
            let count = bytes.count
            var segs: [String] = []
            var segStart = sColon + 1
            var idx = segStart
            while idx <= count {
                if idx == count || bytes[idx] == SyntaxByte.colon {
                    let seg = bytes.extracting(segStart ..< idx).withUnsafeBufferPointer {
                        String(decoding: $0, as: UTF8.self)
                    }
                    segs.append(seg)
                    segStart = idx + 1
                }
                idx += 1
            }
            return segs
        }
    }

    /// The DID methods AT Protocol supports for account identity.
    public enum AtprotoMethod: String, Sendable, CaseIterable {
        /// `did:plc`, the self-authenticating method developed for atproto.
        case plc
        /// `did:web`, restricted in atproto to a bare hostname.
        case web
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let didString = try container.decode(String.self)
        try self.init(didString: didString)
    }

    /// Parses a DID, throwing ``ATProtocolError/invalidDID(_:)`` with the reason
    /// if the syntax is not valid.
    public init(didString: String) throws {
        let offsets: (methodEnd: Int, secondColon: Int) = try withSyntaxSpan(didString) { bytes in
            switch ATProtoSyntax.parseDIDOffsets(bytes) {
            case let .failure(failure):
                throw ATProtocolError.invalidDID("Invalid DID \(syntaxExcerpt(didString)): \(failure.reason)")
            case let .success(offsets):
                return offsets
            }
        }
        originalString = didString
        methodEnd = UInt16(offsets.methodEnd)
        secondColon = Int16(offsets.secondColon)
    }

    @usableFromInline
    internal init(validated didString: String, methodEnd: UInt16, secondColon: Int16) {
        originalString = didString
        self.methodEnd = methodEnd
        self.secondColon = secondColon
    }

    public static func == (lhs: DID, rhs: DID) -> Bool {
        lhs.originalString == rhs.originalString
    }

    /// Builds a DID from its method and method-specific identifier, throwing
    /// ``ATProtocolError/invalidDID(_:)`` if the result is not valid.
    public init(method: String, identifier: String) throws {
        try self.init(didString: "did:\(method):\(identifier)")
    }

    /// Whether `did` has valid DID syntax. Also gates a space URI's authority and
    /// author, which the space grammar requires to be well-formed DIDs.
    public static func isValidDID(_ did: String) -> Bool {
        ATProtoSyntax.didFailure(did) == nil
    }

    /// Everything after `did:<method>:` — for `did:plc:abc` this is `abc`.
    public var methodSpecificIdentifier: String {
        String(originalString.utf8.dropFirst(5 + method.utf8.count)) ?? ""
    }

    /// The atproto-supported method this DID uses, or `nil` if the method is not
    /// supported or the DID does not meet atproto's rules for that method:
    ///
    /// - `did:plc`: the identifier is exactly 24 base32 characters (`a-z`, `2-7`).
    /// - `did:web`: a bare hostname with no path segments and no port; the
    ///   hostname must be a valid handle-style domain outside the reserved
    ///   top-level domains (``Handle/disallowedTLDs``). `localhost`, with an
    ///   optional `%3A<port>` (1–65535), is accepted for development.
    ///
    /// See "Blessed DID Methods" in https://atproto.com/specs/did.
    public var atprotoMethod: AtprotoMethod? {
        DID.atprotoMethod(of: originalString, allowLocalhost: true)
    }

    /// Whether this DID can identify an atproto account; see ``atprotoMethod``.
    public var isAtprotoDID: Bool {
        atprotoMethod != nil
    }

    /// Whether `did` is a syntactically valid DID that uses a method atproto
    /// supports and meets atproto's rules for it; see ``atprotoMethod``.
    ///
    /// - Parameters:
    ///   - did: The string to check.
    ///   - allowLocalhost: Whether `did:web:localhost` (optionally with a port)
    ///     is accepted. The specification allows it only in testing and
    ///     development; pass `false` in production paths.
    public static func isValidAtprotoDID(_ did: String, allowLocalhost: Bool = true) -> Bool {
        atprotoMethod(of: did, allowLocalhost: allowLocalhost) != nil
    }

    private static func atprotoMethod(of did: String, allowLocalhost: Bool) -> AtprotoMethod? {
        guard ATProtoSyntax.didFailure(did) == nil else { return nil }

        if did.hasPrefix("did:plc:") {
            let identifier = did.utf8.dropFirst(8)
            let isBase32 = identifier.allSatisfy { SyntaxByte.isLower($0) || (0x32 ... 0x37).contains($0) }
            return identifier.count == 24 && isBase32 ? .plc : nil
        }

        guard did.hasPrefix("did:web:") else { return nil }
        let identifier = String(did.utf8.dropFirst(8)) ?? ""
        // A colon after the prefix separates path segments, which atproto does not allow.
        guard !identifier.contains(":") else { return nil }

        var host = identifier
        var hasPort = false
        if let escape = identifier.range(of: "%3A", options: .caseInsensitive) {
            let portText = identifier[escape.upperBound...]
            guard !portText.isEmpty, portText.utf8.allSatisfy(SyntaxByte.isDigit),
                  let port = Int(portText), (1 ... 65535).contains(port)
            else {
                return nil
            }
            host = String(identifier[..<escape.lowerBound])
            hasPort = true
        }

        if host.lowercased() == "localhost" {
            return allowLocalhost ? .web : nil
        }
        // A port is only allowed on localhost; the hostname itself follows the
        // handle rules, including the reserved top-level domains.
        guard !hasPort, ATProtoSyntax.handleFailure(host) == nil, Handle.isValidTLD(host.lowercased()) else {
            return nil
        }
        return .web
    }

    public var description: String {
        return originalString
    }

    /// The DID exactly as it was written.
    public func didString() -> String {
        return originalString
    }

    public func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let otherDID = other as? DID else {
            return false
        }

        return originalString == otherDID.originalString
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(didString())
    }

    public func asQueryItem(name: String) -> URLQueryItem? {
        return URLQueryItem(name: name, value: didString())
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(originalString)
    }

    public func toCBORValue() throws -> Any {
        return didString()
    }
}

// MARK: - Handle Identifier

/// A handle (a DNS hostname naming an account), the Lexicon `handle` string format.
///
/// Validation follows "Handle Identifier Syntax" in
/// https://atproto.com/specs/handle: ASCII letters, digits, hyphens and periods
/// only; at least two labels of 1–63 characters, none starting or ending with a
/// hyphen; a final label that starts with a letter; at most 253 characters. The
/// check is byte-exact, so whitespace, line terminators and Unicode look-alikes
/// are rejected.
///
/// Handles are case-insensitive and normalize to lower case: ``value`` is the
/// normalized form and is what equality, hashing and query parameters use.
/// ``wireValue`` keeps the handle as it was written, and is what is re-encoded,
/// so decoding and re-encoding a record never changes its bytes.
///
/// Syntax validity is separate from policy. The reserved top-level domains
/// (``disallowedTLDs``) are valid syntax but must not be registered or resolved;
/// check ``hasDisallowedTLD``.
///
/// ```swift
/// let handle = try Handle(handleString: "Alice.Example.COM")
/// handle.value      // "alice.example.com"
/// handle.wireValue  // "Alice.Example.COM"
/// try Handle(handleString: "laptop.local").hasDisallowedTLD  // true
/// ```
public struct Handle: ATProtocolValue, CustomStringConvertible, QueryParameterConvertible {
    /// The handle normalized to lower case.
    public let value: String

    /// The handle exactly as it was written, before normalization.
    public let wireValue: String

    /// Upstream sentinel for unverified / invalid handle in identity resolution (matches @atproto/syntax INVALID_HANDLE).
    public static let invalid = "handle.invalid"
    /// Same string as ``invalid``.
    @available(*, deprecated, renamed: "invalid")
    public static let invalidHandle = "handle.invalid"

    /// ``invalid`` as a typed handle: the placeholder shown when an account's
    /// handle does not resolve back to its DID.
    public static let invalidSentinel = Handle(validated: invalid)

    /// Whether this is the `handle.invalid` placeholder rather than a real handle.
    public var isInvalidSentinel: Bool {
        value == Handle.invalid
    }

    /// Registration-time restricted TLD suffixes (per upstream @atproto/syntax handle.ts: DISALLOWED_TLDS).
    /// Note: .test is explicitly allowed for testing/development.
    public static let disallowedTLDs: Set<String> = [
        ".alt", ".arpa", ".example", ".internal", ".invalid", ".local", ".localhost", ".onion",
    ]

    /// Registration-time policy check for TLD validity (mirrors upstream @atproto/syntax isValidTld exactly).
    ///
    /// Upstream implementation:
    /// ```ts
    /// export const isValidTld = (handle: string): boolean => {
    ///   for (const tld of DISALLOWED_TLDS) {
    ///     if (handle.endsWith(tld)) {
    ///       return false
    ///     }
    ///   }
    ///   return true
    /// }
    /// ```
    /// Note: Upstream is case-sensitive and checks `endsWith(suffix)` against lowercase
    /// DISALLOWED_TLDS without lowercasing the input (e.g. `isValidTld("SRI-NIC.ARPA")` returns `true`).
    /// This is an upstream quirk preserved for exact interop fidelity.
    public static func isValidTLD(_ handle: String) -> Bool {
        !disallowedTLDs.contains { suffix in
            handle.hasSuffix(suffix)
        }
    }

    /// Registration-time policy check for TLD validity (alias matching upstream naming).
    public static func isValidTld(_ handle: String) -> Bool {
        isValidTLD(handle)
    }

    /// Returns true if this handle's TLD is in the registration-time disallowed list.
    public var hasDisallowedTLD: Bool {
        !Self.isValidTLD(value)
    }

    /// Returns true if this handle's TLD is in the registration-time disallowed list.
    public var hasDisallowedTld: Bool {
        hasDisallowedTLD
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let handleString = try container.decode(String.self)
        try self.init(handleString: handleString)
    }

    /// Parses a handle, throwing ``ATProtocolError/invalidHandle(_:)`` with the
    /// reason if the syntax is not valid.
    public init(handleString: String) throws {
        let hasUpper = try withSyntaxSpan(handleString) { bytes -> Bool in
            switch ATProtoSyntax.validateHandleBytes(bytes) {
            case let .success(upper):
                return upper
            case let .failure(failure):
                throw ATProtocolError.invalidHandle("Invalid handle \(syntaxExcerpt(handleString)): \(failure.reason)")
            }
        }
        self.init(validated: handleString, hasUppercase: hasUpper)
    }

    /// Wraps a string already known to be a valid handle.
    private init(validated handleString: String) {
        let hasUpper = withSyntaxSpan(handleString) { bytes -> Bool in
            for idx in bytes.indices where SyntaxByte.isUpper(bytes[idx]) {
                return true
            }
            return false
        }
        self.init(validated: handleString, hasUppercase: hasUpper)
    }

    @usableFromInline
    internal init(validated handleString: String, hasUppercase: Bool) {
        wireValue = handleString
        if !hasUppercase {
            value = handleString
        } else {
            value = withSyntaxSpan(handleString) { bytes in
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
    }

    @usableFromInline
    internal init(validatedLowercased wire: String, utf8Bytes bytes: Span<UInt8>) {
        wireValue = wire
        let count = bytes.count
        value = String(unsafeUninitializedCapacity: count) { out in
            var dst = MutableSpan(_unsafeElements: out)
            for i in 0 ..< count {
                let b = bytes[i]
                dst[i] = ((b &- 0x41) <= 25) ? (b &+ 32) : b
            }
            return count
        }
    }

    /// Whether `handle` has valid handle syntax (in any letter case).
    public static func isValidHandle(_ handle: String) -> Bool {
        ATProtoSyntax.handleFailure(handle) == nil
    }

    public var description: String {
        return value
    }

    public static func == (lhs: Handle, rhs: Handle) -> Bool {
        lhs.value == rhs.value
    }

    public func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let otherHandle = other as? Handle else {
            return false
        }

        return value == otherHandle.value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireValue)
    }

    public func asQueryItem(name: String) -> URLQueryItem? {
        return URLQueryItem(name: name, value: value)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(value)
    }

    public func toCBORValue() throws -> Any {
        return wireValue
    }
}

// MARK: - AT Identifier (either Handle or DID)

/// Either a ``DID`` or a ``Handle``, the Lexicon `at-identifier` string format.
///
/// The two cannot be confused: a DID always starts with `did:` and a handle
/// cannot contain a colon. A string that starts with `did:` is parsed as a DID
/// and anything else as a handle, each under its own rules.
///
/// ```swift
/// let actor = try ATIdentifier(string: "atproto.com")   // .handle
/// let other = try ATIdentifier(string: "did:web:example.com")  // .did
/// ```
public enum ATIdentifier: ATProtocolValue, CustomStringConvertible, QueryParameterConvertible {
    func asQueryItem(name: String) -> URLQueryItem? {
        return URLQueryItem(name: name, value: stringValue())
    }

    case did(DID)
    case handle(Handle)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let string = try container.decode(String.self)
        try self.init(string: string)
    }

    /// Parses a DID or a handle, throwing ``ATProtocolError/invalidDID(_:)`` or
    /// ``ATProtocolError/invalidHandle(_:)`` accordingly.
    public init(string: String) throws {
        if string.utf8.starts(with: "did:".utf8) {
            self = try .did(DID(didString: string))
        } else {
            self = try .handle(Handle(handleString: string))
        }
    }

    public var description: String {
        switch self {
        case let .did(did):
            return did.description
        case let .handle(handle):
            return handle.description
        }
    }

    /// The identifier in normalized form: the DID as written, or the handle in
    /// lower case.
    public func stringValue() -> String {
        switch self {
        case let .did(did):
            return did.didString()
        case let .handle(handle):
            return handle.value
        }
    }

    /// The identifier exactly as it was written; this is what is re-encoded.
    public var wireValue: String {
        switch self {
        case let .did(did):
            return did.didString()
        case let .handle(handle):
            return handle.wireValue
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireValue)
    }

    public func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let otherIdentifier = other as? ATIdentifier else {
            return false
        }

        switch (self, otherIdentifier) {
        case let (.did(did1), .did(did2)):
            return did1 == did2
        case let (.handle(handle1), .handle(handle2)):
            return handle1 == handle2
        default:
            return false
        }
    }

    /// Add support for DAG-CBOR encoding
    public func toCBORValue() throws -> Any {
        return wireValue
    }
}

// MARK: - NSID (Namespaced Identifier)

/// A namespaced identifier naming a Lexicon schema, the Lexicon `nsid` string format.
///
/// Validation follows "NSID Syntax" in https://atproto.com/specs/nsid: at least
/// three period-separated segments of 1–63 characters; the leading segments (the
/// reversed domain authority) use letters, digits and
/// hyphens, never start or end with a hyphen, and the first starts with a
/// letter; the final name segment is letters and digits only and starts with a
/// letter; at most 317 characters in total. The check is byte-exact.
///
/// The domain authority is case-insensitive and normalizes to lower case; the
/// name is case-sensitive. The string is stored as written — see ``normalized``.
///
/// ```swift
/// let nsid = try NSID(nsidString: "app.bsky.feed.post")
/// nsid.authority  // "app.bsky.feed"
/// nsid.name       // "post"
/// ```
public struct NSID: ATProtocolValue, CustomStringConvertible, QueryParameterConvertible {
    /// The domain authority in the order written (`app.bsky.feed`).
    public let authority: String
    /// The final name segment (`post`).
    public let name: String
    private let originalString: String

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let nsidString = try container.decode(String.self)
        try self.init(nsidString: nsidString)
    }

    /// Parses an NSID, throwing ``ATProtocolError/invalidNSID(_:)`` with the
    /// reason if the syntax is not valid.
    public init(nsidString: String) throws {
        let parts: (String, String) = try withSyntaxSpan(nsidString) { bytes in
            switch ATProtoSyntax.validateNSIDBytes(bytes) {
            case let .failure(failure):
                throw ATProtocolError.invalidNSID("Invalid NSID \(syntaxExcerpt(nsidString)): \(failure.reason)")
            case let .success(lastDot):
                let auth = bytes.extracting(0 ..< lastDot).withUnsafeBufferPointer {
                    String(decoding: $0, as: UTF8.self)
                }
                let nm = bytes.extracting((lastDot + 1) ..< bytes.count).withUnsafeBufferPointer {
                    String(decoding: $0, as: UTF8.self)
                }
                return (auth, nm)
            }
        }
        originalString = nsidString
        authority = parts.0
        name = parts.1
    }

    @usableFromInline
    internal init(validated originalString: String, authority: String, name: String) {
        self.originalString = originalString
        self.authority = authority
        self.name = name
    }

    /// Builds an NSID from its domain authority (`app.bsky.feed`) and name
    /// (`post`), throwing ``ATProtocolError/invalidNSID(_:)`` if the result is
    /// not valid.
    public init(authority: String, name: String) throws {
        try self.init(nsidString: "\(authority).\(name)")
    }

    /// Whether `nsid` has valid NSID syntax. Also gates a space URI's type segment.
    public static func isValidNSID(_ nsid: String) -> Bool {
        ATProtoSyntax.nsidFailure(nsid) == nil
    }

    /// The normalized form: domain authority in lower case, name unchanged.
    public var normalized: NSID {
        let hasUpper = withSyntaxSpan(authority) { bytes -> Bool in
            for idx in bytes.indices where SyntaxByte.isUpper(bytes[idx]) {
                return true
            }
            return false
        }
        if !hasUpper { return self }
        // Lower-casing ASCII letters cannot invalidate a valid NSID.
        return (try? NSID(nsidString: "\(authority.lowercased()).\(name)")) ?? self
    }

    public var description: String {
        return originalString
    }

    public func nsidString() -> String {
        return originalString
    }

    public static func == (lhs: NSID, rhs: NSID) -> Bool {
        lhs.originalString == rhs.originalString
    }

    /// Protocol-level equality: the domain authority is compared without regard
    /// to case, the name exactly. (`==` compares the strings as written.)
    public func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let otherNSID = other as? NSID else {
            return false
        }

        return authority.lowercased() == otherNSID.authority.lowercased()
            && name == otherNSID.name
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(nsidString())
    }

    public func asQueryItem(name: String) -> URLQueryItem? {
        return URLQueryItem(name: name, value: nsidString())
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(authority.lowercased())
        hasher.combine(name)
    }

    public func toCBORValue() throws -> Any {
        return nsidString()
    }
}

// MARK: - Record Key

/// A record key, the Lexicon `record-key` string format.
///
/// Validation follows "Record Key Syntax" in
/// https://atproto.com/specs/record-key: 1–512 characters from
/// `A-Z a-z 0-9 . - _ : ~`, and not `.` or `..`. The check is byte-exact. Record
/// keys are case-sensitive and are never normalized.
///
/// ```swift
/// let key = try RecordKey(keyString: "3jzfcijpj2z2a")
/// RecordKey.isValidRecordKey("self\n")  // false
/// ```
public struct RecordKey: ATProtocolValue, CustomStringConvertible, QueryParameterConvertible {
    public let value: String

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let keyString = try container.decode(String.self)
        try self.init(keyString: keyString)
    }

    /// Parses a record key, throwing ``ATProtocolError/invalidRecordKey(_:)``
    /// with the reason if the syntax is not valid.
    public init(keyString: String) throws {
        if let reason = ATProtoSyntax.recordKeyFailure(keyString) {
            throw ATProtocolError.invalidRecordKey("Invalid record key \(syntaxExcerpt(keyString)): \(reason)")
        }

        value = keyString
    }

    @usableFromInline
    internal init(validatedKey keyString: String) {
        value = keyString
    }

    /// Whether `key` has valid record-key syntax.
    public static func isValidRecordKey(_ key: String) -> Bool {
        ATProtoSyntax.recordKeyFailure(key) == nil
    }

    public var description: String {
        return value
    }

    public func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let otherKey = other as? RecordKey else {
            return false
        }

        return value == otherKey.value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }

    public func asQueryItem(name: String) -> URLQueryItem? {
        return URLQueryItem(name: name, value: value)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(value)
    }

    public func toCBORValue() throws -> Any {
        return value
    }
}

// MARK: - TID (Timestamp Identifier)

/// A timestamp identifier, the Lexicon `tid` string format.
///
/// A TID is a 64-bit integer written as 13 characters of the base32-sortable
/// alphabet `234567abcdefghijklmnopqrstuvwxyz` (https://atproto.com/specs/tid).
/// Thirteen characters carry 65 bits, so the first character is limited to
/// `234567abcdefghij`. Within the integer, the top bit is reserved as zero, the
/// next 53 bits are microseconds since the UNIX epoch and the low 10 bits are a
/// clock identifier. TIDs sort the same way as strings and as integers, and
/// therefore by time.
///
/// The first-character rule is the whole of the syntax check, and it is slightly
/// wider than the layout: `c` through `j` set the reserved top bit. Such a
/// string is accepted, as the specification's syntax requires, and reports
/// ``hasHighBitSet``; ``TIDGenerator`` never produces one.
///
/// ```swift
/// let tid = try TID(tidString: "3jzfcijpj2z2a")
/// tid.timestampMicros  // microseconds since 1970
/// tid.clockID          // 0...1023
/// let next = await TIDGenerator.shared.nextTID()
/// ```
public struct TID: ATProtocolValue, CustomStringConvertible, QueryParameterConvertible, Comparable {
    /// The 64-bit integer the 13 characters encode.
    private let value: UInt64
    /// Original string representation
    private let originalString: String

    private static let timestampMask: UInt64 = 0x1F_FFFF_FFFF_FFFF

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let tidString = try container.decode(String.self)

        try self.init(tidString: tidString)
    }

    /// Parses a TID, throwing ``ATProtocolError/invalidTID(_:)`` with the reason
    /// if the syntax is not valid.
    public init(tidString: String) throws {
        switch ATProtoSyntax.tidValue(tidString) {
        case let .success(value):
            self.value = value
            originalString = tidString
        case let .failure(failure):
            throw ATProtocolError.invalidTID("Invalid TID \(syntaxExcerpt(tidString)): \(failure.reason)")
        }
    }

    @usableFromInline
    internal init(validatedValue value: UInt64, originalString: String) {
        self.value = value
        self.originalString = originalString
    }

    /// Builds a TID from its parts, throwing ``ATProtocolError/invalidTID(_:)``
    /// if the timestamp does not fit in 53 bits or the clock identifier in 10.
    public init(timestampMicros: UInt64, clockID: UInt16) throws {
        guard timestampMicros <= TID.timestampMask else {
            throw ATProtocolError.invalidTID("Invalid TID: timestamp \(timestampMicros) does not fit in 53 bits")
        }
        guard clockID < 1024 else {
            throw ATProtocolError.invalidTID("Invalid TID: clock identifier \(clockID) is not in 0...1023")
        }
        self.init(timestampBits: timestampMicros, clockBits: UInt64(clockID))
    }

    /// Builds a TID from parts the caller has already range-checked.
    init(timestampBits: UInt64, clockBits: UInt64) {
        value = (timestampBits & TID.timestampMask) << 10 | (clockBits & 0x3FF)
        originalString = ATProtoSyntax.tidString(value)
    }

    /// Microseconds since the UNIX epoch (the 53-bit timestamp field).
    public var timestampMicros: UInt64 {
        (value >> 10) & TID.timestampMask
    }

    /// Whether the top bit of the 64-bit value is set, which the TID layout
    /// reserves as zero. True exactly when the first character is one of
    /// `cdefghij`. Such a TID is valid syntax but cannot come from a conforming
    /// generator, sorts after every TID that can, and loses that bit if rebuilt
    /// from ``timestampMicros`` and ``clockID``.
    public var hasHighBitSet: Bool {
        value >> 63 == 1
    }

    /// The 10-bit clock identifier (0–1023) of the generator that made this TID.
    public var clockID: UInt16 {
        UInt16(value & 0x3FF)
    }

    public var description: String {
        return originalString
    }

    public func toString() -> String {
        return originalString
    }

    public func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let otherTID = other as? TID else {
            return false
        }

        return value == otherTID.value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(originalString)
    }

    public func asQueryItem(name: String) -> URLQueryItem? {
        return URLQueryItem(name: name, value: originalString)
    }

    /// The timestamp as a `Date`.
    public var date: Date {
        return Date(timeIntervalSince1970: TimeInterval(timestampMicros) / 1_000_000.0)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(value)
    }

    /// Orders TIDs by their integer value, which is also their string order.
    public static func < (lhs: TID, rhs: TID) -> Bool {
        lhs.value < rhs.value
    }

    /// Whether `str` has valid TID syntax.
    public static func isValid(_ str: String) -> Bool {
        if case .success = ATProtoSyntax.tidValue(str) { return true }
        return false
    }

    /// Whether `tid` has valid TID syntax; same as ``isValid(_:)``, named like the
    /// validators of the other identifier types.
    public static func isValidTID(_ tid: String) -> Bool {
        isValid(tid)
    }

    public func toCBORValue() throws -> Any {
        return originalString
    }
}

extension AppBskyFeedDefs.FeedViewPost: Identifiable {
    public var id: String {
        if case let .appBskyFeedDefsReasonRepost(reasonRepost) = reason {
            let reposterDID = reasonRepost.by.did
            return "\(post.uri)-repostedBy-\(reposterDID)"
        } else if let replyRef = reply {
            let rootId = extractIdentifierFrom(replyRef.root)
            let parentId = extractIdentifierFrom(replyRef.parent)
            return "\(post.uri)-reply-root-\(rootId)-parent-\(parentId)"
        } else {
            return post.uri.uriString()
        }
    }

    private func extractIdentifierFrom(_ union: AppBskyFeedDefs.ReplyRefRootUnion) -> String {
        switch union {
        case let .appBskyFeedDefsPostView(postView):
            return postView.uri.uriString()
        case let .appBskyFeedDefsNotFoundPost(notFoundPost):
            return notFoundPost.uri.uriString()
        case let .appBskyFeedDefsBlockedPost(blockedPost):
            return blockedPost.uri.uriString()
        case let .unexpected(unknown):
            return unknown.hashValue.description
        }
    }

    private func extractIdentifierFrom(_ union: AppBskyFeedDefs.ReplyRefParentUnion) -> String {
        switch union {
        case let .appBskyFeedDefsPostView(postView):
            return postView.uri.uriString()
        case let .appBskyFeedDefsNotFoundPost(notFoundPost):
            return notFoundPost.uri.uriString()
        case let .appBskyFeedDefsBlockedPost(blockedPost):
            return blockedPost.uri.uriString()
        case let .unexpected(unknown):
            return unknown.hashValue.description
        }
    }
}

// MARK: - Swift Standard Types DAGCBOREncodable Extensions

extension String: DAGCBOREncodable {
    public func toCBORValue() throws -> Any {
        return self
    }
}

extension Array: DAGCBOREncodable where Element: DAGCBOREncodable {
    public func toCBORValue() throws -> Any {
        return try map { try $0.toCBORValue() }
    }
}

extension Dictionary: DAGCBOREncodable where Key == String, Value: DAGCBOREncodable {
    public func toCBORValue() throws -> Any {
        let sortedKeys = keys.sorted { lhs, rhs in
            let lhsCount = lhs.utf8.count
            let rhsCount = rhs.utf8.count
            return lhsCount == rhsCount ? lhs < rhs : lhsCount < rhsCount
        }
        var map = OrderedCBORMap(minimumCapacity: count)
        for key in sortedKeys {
            try map.append(key: key, value: self[key]!.toCBORValue())
        }
        return map
    }
}

extension Int: DAGCBOREncodable {
    public func toCBORValue() throws -> Any {
        return self
    }
}

extension Bool: DAGCBOREncodable {
    public func toCBORValue() throws -> Any {
        return self
    }
}

extension Data: DAGCBOREncodable {
    public func toCBORValue() throws -> Any {
        return self
    }
}
