import Foundation
import PetrelSyntaxCore

/// A Lexicon string `format`.
///
/// The eleven formats of Lexicon version 1 are available as static members.
/// Any other name can still be represented (so a schema that uses a newer or
/// experimental format can be loaded when the caller opts in through
/// ``LexiconSchemaOptions/allowUnknownStringFormats``); ``isStandard`` tells
/// the two apart.
public struct LexStringFormat: RawRepresentable, Sendable, Hashable, CustomStringConvertible {
    /// The format name as written in a Lexicon document.
    public let rawValue: String

    /// Creates a format from its name.
    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// `at-identifier`: a DID or a handle.
    public static let atIdentifier = LexStringFormat(rawValue: "at-identifier")
    /// `at-uri`: an AT-URI.
    public static let atURI = LexStringFormat(rawValue: "at-uri")
    /// `cid`: a CID in string form.
    public static let cid = LexStringFormat(rawValue: "cid")
    /// `datetime`: an RFC 3339 / ISO 8601 / WHATWG intersecting timestamp.
    public static let datetime = LexStringFormat(rawValue: "datetime")
    /// `did`: a DID.
    public static let did = LexStringFormat(rawValue: "did")
    /// `handle`: a handle.
    public static let handle = LexStringFormat(rawValue: "handle")
    /// `nsid`: a Namespaced Identifier.
    public static let nsid = LexStringFormat(rawValue: "nsid")
    /// `tid`: a Timestamp Identifier.
    public static let tid = LexStringFormat(rawValue: "tid")
    /// `record-key`: a record key of the general ("any") syntax.
    public static let recordKey = LexStringFormat(rawValue: "record-key")
    /// `uri`: a generic RFC 3986 URI of at most 8 KiB.
    public static let uri = LexStringFormat(rawValue: "uri")
    /// `language`: a well-formed BCP 47 language tag.
    public static let language = LexStringFormat(rawValue: "language")

    /// The formats defined by Lexicon version 1.
    public static let standard: [LexStringFormat] = [
        .atIdentifier, .atURI, .cid, .datetime, .did, .handle, .nsid, .tid, .recordKey, .uri, .language,
    ]

    /// `true` for one of the formats defined by Lexicon version 1.
    public var isStandard: Bool {
        LexStringFormat.standard.contains(self)
    }

    /// A single-line, human-readable rendering.
    public var description: String {
        rawValue
    }

    /// Checks a string against this format.
    ///
    /// Per the specification the check is syntactic and as permissive as the
    /// identifier syntax allows: any DID method passes `did`, any well-formed
    /// tag passes `language`. A format that is not ``isStandard`` places no
    /// constraint on the string and always returns `true`.
    public func isValid(_ string: String) -> Bool {
        switch self {
        case .atIdentifier:
            return ATProtoSyntax.isValidATIdentifier(string)
        case .atURI:
            return ATURISyntax.isValidATURI(string, grammar: .restricted)
        case .cid:
            return ATProtoSyntax.isValidCID(string, policy: .lexicon)
        case .datetime:
            return DatetimeSyntax.isValidDatetime(string, policy: .lexicon)
        case .did:
            return ATProtoSyntax.isValidDID(string)
        case .handle:
            return ATProtoSyntax.isValidHandle(string)
        case .nsid:
            return ATProtoSyntax.isValidNSID(string)
        case .tid:
            return ATProtoSyntax.isValidTID(string)
        case .recordKey:
            return ATProtoSyntax.isValidRecordKey(string)
        case .uri:
            return ATProtoSyntax.isValidURI(string, policy: .lexicon)
        case .language:
            return LanguageTagSyntax.isValid(string, policy: .lexicon)
        default:
            return true
        }
    }
}
