import SwiftCompilerPlugin
import SwiftSyntaxMacros

@main
struct ChamMacrosPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [
        CaseLensesMacro.self,
        ObservableStateMacro.self,
        ProofKeyMacro.self,
        ProofProjectionMarkerMacro.self,
    ]
}
