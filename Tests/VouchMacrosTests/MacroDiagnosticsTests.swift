import SwiftParser
import SwiftSyntax
import SwiftSyntaxMacroExpansion
import Testing
@testable import VouchMacrosPlugin

@Suite("Macro diagnostics")
struct MacroDiagnosticsTests {
    private func firstDecl(_ source: String) throws -> DeclSyntax {
        let file = Parser.parse(source: source)
        return try #require(file.statements.first?.item.as(DeclSyntax.self))
    }

    private func expandCaseLenses(_ source: String) throws -> [DeclSyntax] {
        let decl = try firstDecl(source)
        let group = try #require(decl.asProtocol(DeclGroupSyntax.self))
        let attribute: AttributeSyntax = "@CaseLenses"
        return try CaseLensesMacro.expansion(
            of: attribute,
            providingMembersOf: group,
            conformingTo: [],
            in: BasicMacroExpansionContext()
        )
    }

    @Test("@CaseLenses diagnoses cases that differ only by argument labels")
    func caseLensesRejectsOverloadedCaseNames() throws {
        #expect(throws: CaseLensesMacroError.self) {
            _ = try expandCaseLenses("enum Intent { case load(id: Int); case load(name: String) }")
        }
        do {
            _ = try expandCaseLenses("enum Intent { case load(id: Int); case load(name: String) }")
        } catch {
            #expect("\(error)".contains("several cases named 'load'"))
        }
    }

    @Test("@CaseLenses diagnoses non-enum declarations and accepts distinct, backticked case names")
    func caseLensesAppliesOnlyToEnums() throws {
        #expect(throws: CaseLensesMacroError.self) {
            _ = try expandCaseLenses("struct NotAnEnum {}")
        }
        let members = try expandCaseLenses("enum Role { case `default`; case custom(String) }")
        let generated = members.map(\.description).joined(separator: "\n")
        #expect(generated.contains("isDefault"))
        #expect(generated.contains("customLens"))
    }

    private func expandProofKey(_ source: String) throws -> [DeclSyntax] {
        let decl = try firstDecl(source)
        let group = try #require(decl.asProtocol(DeclGroupSyntax.self))
        let attribute: AttributeSyntax = "@ProofKey"
        return try ProofKeyMacro.expansion(
            of: attribute,
            providingMembersOf: group,
            conformingTo: [],
            in: BasicMacroExpansionContext()
        )
    }

    @Test("@ProofKey diagnoses non-structs and uninferable property types")
    func proofKeyDiagnostics() {
        #expect(throws: ProofKeyMacroError.self) {
            _ = try expandProofKey("enum NotAStruct { case a }")
        }
        #expect(throws: ProofKeyMacroError.self) {
            _ = try expandProofKey("struct S { var weird = computeValue() }")
        }
        #expect(throws: ProofKeyMacroError.self) {
            _ = try expandProofKey(#"struct S { @ProofProjected(.isNonEmpty, as: "") var items: [Int] = [] }"#)
        }
        #expect(throws: ProofKeyMacroError.self) {
            _ = try expandProofKey("struct S {\n#if DEBUG\nvar flag: Bool = false\n#endif\n}")
        }
        #expect(throws: ProofKeyMacroError.self) {
            _ = try expandProofKey("struct S { var (a, b): (Int, Int) = (0, 0) }")
        }
    }
}
