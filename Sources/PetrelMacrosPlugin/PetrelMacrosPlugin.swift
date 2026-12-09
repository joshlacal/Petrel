import SwiftCompilerPlugin
import SwiftSyntaxMacros

@main
struct PetrelMacrosPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = PetrelLiteralMacroRegistry.macros
}
