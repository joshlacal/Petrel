//
//  PetrelLiteralMacros.swift
//
//  Compile-time validated, zero-parse freestanding literal macros for
//  AT Protocol identifiers, URIs, dates, language tags, OAuth scopes,
//  service references, and URLs.
//

import Foundation

/// Creates a compile-time validated ``DID`` from a static string literal with zero runtime parsing.
@freestanding(expression)
public macro did(_ literal: String) -> DID = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "DIDLiteralMacro"
)

/// Creates a compile-time validated ``Handle`` from a static string literal with zero runtime parsing.
@freestanding(expression)
public macro handle(_ literal: String) -> Handle = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "HandleLiteralMacro"
)

/// Creates a compile-time validated ``ATIdentifier`` (DID or handle) from a static string literal
/// with zero runtime parsing.
@freestanding(expression)
public macro atIdentifier(_ literal: String) -> ATIdentifier = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "ATIdentifierLiteralMacro"
)

/// Creates a compile-time validated ``NSID`` from a static string literal with zero runtime parsing.
@freestanding(expression)
public macro nsid(_ literal: String) -> NSID = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "NSIDLiteralMacro"
)

/// Creates a compile-time validated ``RecordKey`` from a static string literal with zero runtime parsing.
@freestanding(expression)
public macro rkey(_ literal: String) -> RecordKey = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "RecordKeyLiteralMacro"
)

/// Creates a compile-time validated ``TID`` from a static string literal with its 64-bit integer
/// pre-decoded at compile time.
@freestanding(expression)
public macro tid(_ literal: String) -> TID = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "TIDLiteralMacro"
)

/// Creates a compile-time validated ``ATProtocolURI`` (public `at://` or permissioned-data `at:space/`)
/// from a static string literal with zero runtime parsing.
@freestanding(expression)
public macro atURI(_ literal: String) -> ATProtocolURI = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "ATURILiteralMacro"
)

/// Creates a compile-time validated ``SpaceRef`` (`at:space/{spaceDid}/{spaceType}/{skey}`)
/// from a static string literal with zero runtime parsing.
@freestanding(expression)
public macro spaceRef(_ literal: String) -> SpaceRef = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "SpaceRefLiteralMacro"
)

/// Creates a compile-time validated Lexicon ``URI`` from a static string literal with zero runtime parsing.
@freestanding(expression)
public macro uri(_ literal: String) -> URI = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "URILiteralMacro"
)

/// Creates a compile-time validated ``CIDString`` from a static string literal with zero runtime parsing.
@freestanding(expression)
public macro cid(_ literal: String) -> CIDString = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "CIDLiteralMacro"
)

/// Creates a compile-time validated ``ATProtocolDate`` from a static RFC 3339 / AT Protocol datetime
/// string literal with its timestamp and wire-spelling storage pre-computed at compile time.
@freestanding(expression)
public macro atDate(_ literal: String) -> ATProtocolDate = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "ATDateLiteralMacro"
)

/// Creates a compile-time validated BCP 47 ``LanguageTag`` from a static string literal with all
/// subtags pre-parsed at compile time.
@freestanding(expression)
public macro languageTag(_ literal: String) -> LanguageTag = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "LanguageTagLiteralMacro"
)

/// Creates a compile-time validated `PetrelOAuthScopes.ATProtoScope` from a static OAuth scope token literal
/// with zero runtime parsing.
@freestanding(expression)
public macro scope(_ literal: String) -> ATProtoScope = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "ScopeLiteralMacro"
)

/// Creates a compile-time validated `PetrelOAuthScopes.ATProtoScopeSet` from a static space-delimited OAuth scope
/// literal with every grant pre-parsed at compile time.
@freestanding(expression)
public macro scopeSet(_ literal: String) -> ATProtoScopeSet = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "ScopeSetLiteralMacro"
)

/// Creates a compile-time validated `PetrelCrypto.ATProtoServiceReference` (`did` or `did#service`)
/// from a static string literal with zero runtime parsing.
@freestanding(expression)
public macro serviceRef(_ literal: String) -> ATProtoServiceReference = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "ServiceRefLiteralMacro"
)

/// Creates a compile-time validated `Foundation.URL` from a static string literal.
@freestanding(expression)
public macro url(_ literal: String) -> URL = #externalMacro(
    module: "PetrelMacrosPlugin",
    type: "URLLiteralMacro"
)

@_documentation(visibility: internal)
public func _petrelMacroValidatedURL(_ string: String) -> URL {
    guard let url = URL(string: string, encodingInvalidCharacters: false) else {
        preconditionFailure("Invalid compile-time validated URL literal: \(string)")
    }
    return url
}
