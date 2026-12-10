//
//  Languages.swift
//
//
//  Created by Josh LaCalamito on 11/29/23.
//

import Foundation
import PetrelSyntaxCore

public extension Locale.Language {
    init(bcp47LanguageTag: String) {
        self.init(identifier: bcp47LanguageTag)
    }
}

// MARK: - BCP 47 language tag

/// A parsed IETF BCP 47 language tag (RFC 5646), the Lexicon `language` string format.
///
/// Two levels of checking are offered, matching the two the specification and the
/// reference implementation distinguish:
///
/// - ``isWellFormed(_:)`` checks the RFC 5646 §2.1 grammar only. This is what the
///   Lexicon specification requires of a `language` string, and what record
///   decoding enforces.
/// - ``init(_:)`` / ``isValid(_:)`` additionally require a lowercase two- or
///   three-letter primary language subtag and reject repeated variant or
///   extension-singleton subtags (RFC 5646 §4.1). This is the level the official
///   `language_syntax_*` and `language_parse_invalid` interop vectors test.
///
/// ```swift
/// let tag = try LanguageTag("hy-Latn-IT-arevela")
/// tag.language  // "hy"
/// tag.script    // "Latn"
/// tag.region    // "IT"
/// tag.variants  // ["arevela"]
/// ```
public struct LanguageTag: Hashable, Sendable, CustomStringConvertible {
    /// The tag exactly as it was written.
    public let rawValue: String

    /// The primary language subtag (`ja`, `ban`). `nil` for an irregular
    /// grandfathered tag and for a tag made only of private-use subtags.
    public let language: String?

    /// Extended language subtags, at most three (`zh-cmn-Hans` → `["cmn"]`).
    public let extendedLanguages: [String]

    /// The four-letter script subtag (`Latn`), if present.
    public let script: String?

    /// The two-letter or three-digit region subtag (`BR`, `419`), if present.
    public let region: String?

    /// Variant subtags in order (`["rozaj", "biske"]`).
    public let variants: [String]

    /// Extension sequences, each beginning with its singleton (`["u-co-phonebk"]`).
    public let extensions: [String]

    /// The private-use sequence including its `x` prefix (`"x-private"`), if present.
    public let privateUse: String?

    /// Whether the whole tag is one of the grandfathered registrations
    /// (`i-default`, `zh-hakka`, `sgn-BE-NL`, …).
    public let isGrandfathered: Bool

    /// Parses `string`, throwing ``ATProtocolError/invalidLanguage(_:)`` unless it
    /// is a well-formed tag with a lowercase 2–3 letter primary subtag and no
    /// repeated variant or extension singleton.
    public init(_ string: String) throws {
        switch LanguageTagSyntax.parse(string) {
        case let .success(parsed):
            if let reason = parsed.strictFailure {
                throw Self._invalidLanguageError(string, reason)
            }
            let c = parsed.components
            self.init(
                _petrelMacroValidated: c.rawValue,
                language: c.language,
                extendedLanguages: c.extendedLanguages,
                script: c.script,
                region: c.region,
                variants: c.variants,
                extensions: c.extensions,
                privateUse: c.privateUse,
                isGrandfathered: c.isGrandfathered
            )
        case let .failure(failure):
            throw Self._invalidLanguageError(string, failure.reason)
        }
    }

    @inline(never)
    private static func _invalidLanguageError(_ string: String, _ reason: String) -> ATProtocolError {
        .invalidLanguage("Invalid language tag \(syntaxExcerpt(string)): \(reason)")
    }

    @_documentation(visibility: internal)
    public init(
        _petrelMacroValidated rawValue: String,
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

    /// Whether `string` matches the RFC 5646 §2.1 grammar ("well-formed").
    /// Case is not significant, and repeated subtags are not checked.
    @inlinable
    public static func isWellFormed(_ string: String) -> Bool {
        LanguageTagSyntax.isWellFormed(string)
    }

    /// Whether `string` parses with ``init(_:)``: well-formed, lowercase 2–3
    /// letter primary subtag, no repeated variant or extension singleton.
    @inlinable
    public static func isValid(_ string: String) -> Bool {
        LanguageTagSyntax.isValid(string)
    }

    /// Zero-allocation `Span<UInt8>` check for RFC 5646 §2.1 well-formedness.
    @inline(__always)
    @inlinable
    internal static func isWellFormedBytes(_ bytes: Span<UInt8>) -> Bool {
        LanguageTagSyntax.isWellFormedBytes(bytes)
    }

    /// Zero-allocation `Span<UInt8>` check for strict ATProto BCP 47 validity.
    @inline(__always)
    @inlinable
    internal static func isValidBytes(_ bytes: Span<UInt8>) -> Bool {
        LanguageTagSyntax.isValidBytes(bytes)
    }

    public var description: String {
        rawValue
    }
}

// MARK: - Lexicon `language` value

/// The Lexicon `language` string format: a BCP 47 language tag that keeps the
/// exact string it was created from.
///
/// Decoding requires a well-formed tag (``LanguageTag/isWellFormed(_:)``) and
/// throws otherwise, as the Lexicon specification requires. A tag that is
/// well-formed but not valid — for example one that repeats a variant — still
/// decodes, because the specification tells clients to ignore such tags rather
/// than reject the record that carries them; ``tag`` is `nil` for those.
///
/// ```swift
/// let language = try LanguageCodeContainer(validating: "pt-BR")
/// language.languageTag   // "pt-BR"
/// language.tag?.region   // "BR"
/// ```
public struct LanguageCodeContainer: Codable, ATProtocolCodable, Hashable, Sendable, CustomReflectable {
    public func toCBORValue() throws -> Any {
        try checkedLanguageTag()
    }

    private final class _LanguageBox: Sendable {
        let value: Locale.Language
        init(_ value: Locale.Language) { self.value = value }
    }

    /// Held by reference: Locale.Language is a resilient Foundation type, and storing
    /// it inline makes every copy of this struct go through runtime value witnesses.
    private var explicitLangBox: _LanguageBox?

    private var explicitLang: Locale.Language? {
        explicitLangBox?.value
    }

    public var lang: Locale.Language {
        get {
            explicitLang ?? Locale.Language(bcp47LanguageTag: wireTag ?? "")
        }
        set {
            explicitLangBox = _LanguageBox(newValue)
            wireTag = nil
            wireValidated = false
        }
    }

    /// The BCP-47 tag exactly as it was written, when this container came from a
    /// string (wire record or caller-supplied code).
    ///
    /// `Locale.Language` normalizes region and script subtags away as soon as you
    /// ask it for `languageCode` (`en-US` → `en`, `pt-BR` → `pt`, `zh-Hans` → `zh`),
    /// so re-deriving the tag from `lang` is lossy. Records are immutable bytes in
    /// atproto — mutating `langs` on re-encode breaks CID fidelity and trips
    /// `ATProtocolValueContainer`'s lossless-decode guard, which then demotes the
    /// whole record to `.unknownType` and makes renderers tombstone it.
    private var wireTag: String?
    private var wireValidated: Bool

    /// The BCP-47 tag for this language, preserving region/script subtags when known.
    public var languageTag: String {
        if let wireTag {
            return wireTag
        }
        let resolved = lang
        return resolved.languageCode?.identifier ?? resolved.minimalIdentifier
    }

    /// The parsed tag, or `nil` when ``languageTag`` is not a valid BCP 47 tag
    /// (see ``LanguageTag/init(_:)`` for what "valid" requires).
    public var tag: LanguageTag? {
        try? LanguageTag(languageTag)
    }

    /// Whether ``languageTag`` is a well-formed BCP 47 tag. Always `true` for a
    /// decoded value; can be `false` for one built with ``init(languageCode:)``
    /// or ``init(lang:)``, in which case encoding it throws.
    public var isWellFormed: Bool {
        if wireValidated { return true }
        return LanguageTag.isWellFormed(languageTag)
    }

    /// Whether `string` is a valid BCP 47 language tag; shorthand for
    /// ``LanguageTag/isValid(_:)``.
    @inlinable
    public static func isValidLanguageTag(_ string: String) -> Bool {
        LanguageTag.isValid(string)
    }

    /// Standard initializer
    public init(lang: Locale.Language) {
        explicitLangBox = _LanguageBox(lang)
        wireTag = nil
        wireValidated = false
    }

    /// Wraps `languageCode` without checking it. A value that is not a
    /// well-formed BCP 47 tag is kept as written and fails when it is encoded;
    /// use ``init(validating:)`` to find out at the point of construction.
    public init(languageCode: String) {
        explicitLangBox = nil
        wireTag = languageCode
        wireValidated = LanguageTag.isWellFormed(languageCode)
    }

    /// Wraps `languageTag` after checking it with ``LanguageTag/init(_:)``,
    /// throwing ``ATProtocolError/invalidLanguage(_:)`` if it is not a valid tag.
    public init(validating languageTag: String) throws {
        _ = try LanguageTag(languageTag)
        explicitLangBox = nil
        wireTag = languageTag
        wireValidated = true
    }

    @usableFromInline
    internal init(uncheckedWellFormed wireTag: String) {
        explicitLangBox = nil
        self.wireTag = wireTag
        wireValidated = true
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let languageTag = try container.decode(String.self)
        guard LanguageTag.isWellFormed(languageTag) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "Not a well-formed BCP 47 language tag: \(syntaxExcerpt(languageTag))",
                    underlyingError: ATProtocolError.invalidLanguage(
                        "Not a well-formed BCP 47 language tag: \(syntaxExcerpt(languageTag))"
                    )
                )
            )
        }
        explicitLangBox = nil
        wireTag = languageTag
        wireValidated = true
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(checkedLanguageTag())
    }

    /// The tag to write, refusing to emit a string that is not a language tag.
    @usableFromInline
    @inline(__always)
    internal func checkedLanguageTag() throws -> String {
        if wireValidated, let wireTag {
            return wireTag
        }
        let tag = languageTag
        guard LanguageTag.isWellFormed(tag) else {
            throw ATProtocolError.invalidLanguage(
                "Refusing to encode a value that is not a well-formed BCP 47 language tag: \(syntaxExcerpt(tag))"
            )
        }
        return tag
    }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "lang": lang,
            "wireTag": wireTag as Any,
        ])
    }

    public static func == (lhs: LanguageCodeContainer, rhs: LanguageCodeContainer) -> Bool {
        lhs.languageTag == rhs.languageTag
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(languageTag)
    }
}

extension LanguageCodeContainer: QueryParameterConvertible {
    public func asQueryItem(name: String) -> URLQueryItem? {
        URLQueryItem(name: name, value: languageTag)
    }
}
