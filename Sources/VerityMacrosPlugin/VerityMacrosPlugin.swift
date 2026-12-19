import SwiftCompilerPlugin
import SwiftSyntaxMacros

@main
struct VerityMacrosPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [
        CaseLensesMacro.self,
        ObservableStateMacro.self,
    ]
}
