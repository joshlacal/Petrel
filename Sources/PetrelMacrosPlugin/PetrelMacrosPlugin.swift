import SwiftCompilerPlugin
import SwiftSyntaxMacros

@main
struct PetrelMacrosPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = PetrelLiteralMacroRegistry.macros + [
        // Attached macros (Sources/PetrelMacrosPlugin/Attached/)
        ATProtoRecordMacro.self,
        ATProtoObjectMacro.self,
        LexiconKeyMacro.self,
        IndirectMacro.self,
        ATProtoUnionMacro.self,
        UnionCaseMacro.self,
        ParametrizableMacro.self,
        QueryNameMacro.self,
        PetrelFastJSONMacro.self,
        PetrelWireCodableMacro.self,
    ]
}
