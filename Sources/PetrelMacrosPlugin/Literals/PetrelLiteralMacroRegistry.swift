import SwiftSyntaxMacros

enum PetrelLiteralMacroRegistry {
    static let macros: [Macro.Type] = [
        DIDLiteralMacro.self,
        HandleLiteralMacro.self,
        ATIdentifierLiteralMacro.self,
        NSIDLiteralMacro.self,
        RecordKeyLiteralMacro.self,
        TIDLiteralMacro.self,
        ATURILiteralMacro.self,
        SpaceRefLiteralMacro.self,
        URILiteralMacro.self,
        CIDLiteralMacro.self,
        ATDateLiteralMacro.self,
        LanguageTagLiteralMacro.self,
        ScopeLiteralMacro.self,
        ScopeSetLiteralMacro.self,
        ServiceRefLiteralMacro.self,
        URLLiteralMacro.self,
    ]
}
