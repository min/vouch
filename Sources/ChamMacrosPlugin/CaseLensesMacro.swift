import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

enum CaseLensesMacroError: Error, CustomStringConvertible {
    case onlyApplicableToEnum
    case overloadedCase(String)

    var description: String {
        switch self {
        case .onlyApplicableToEnum:
            "@CaseLenses can only be applied to an enum declaration."
        case .overloadedCase(let name):
            "@CaseLenses does not support several cases named '\(name)': Swift cannot pattern-match cases "
                + "that differ only by argument labels. Give each case a distinct name."
        }
    }
}

/// Synthesizes `CaseLens` static properties for enum cases with associated values and `is<Case>`
/// boolean properties for all enum cases.
public struct CaseLensesMacro: MemberMacro {
    /// One enum case, reduced to what code generation needs.
    private struct CaseInfo {
        /// Case name exactly as written (may carry backticks, e.g. `` `default` ``).
        let sourceName: String
        /// Case name without backticks, safe to splice into a longer identifier.
        let bareName: String
        let parameters: [EnumCaseParameterSyntax]

        var labels: [String?] {
            parameters.map { param in
                guard let label = param.firstName?.text, label != "_" else { return nil }
                return label
            }
        }
    }

    public static func expansion(
        of _: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo _: [TypeSyntax],
        in _: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let enumDecl = declaration.as(EnumDeclSyntax.self) else {
            throw CaseLensesMacroError.onlyApplicableToEnum
        }

        let access = accessModifier(for: enumDecl)
        let cases: [CaseInfo] = enumDecl.memberBlock.members.flatMap { member -> [CaseInfo] in
            guard let caseDecl = member.decl.as(EnumCaseDeclSyntax.self) else { return [] }
            return caseDecl.elements.map { element in
                let sourceName = element.name.text
                return CaseInfo(
                    sourceName: sourceName,
                    bareName: sourceName.filter { $0 != "`" },
                    parameters: element.parameterClause.map { Array($0.parameters) } ?? []
                )
            }
        }

        var seenNames: Set<String> = []
        var decls: [DeclSyntax] = []

        for info in cases {
            // `case load(id:)` + `case load(name:)` would yield duplicate members, and Swift itself
            // rejects `if case .load(id: _)` as ambiguous, so diagnose instead of emitting broken code.
            guard seenNames.insert(info.bareName).inserted else {
                throw CaseLensesMacroError.overloadedCase(info.bareName)
            }
            decls.append(predicate(for: info, access: access))
            if let lens = lens(for: info, access: access) {
                decls.append(lens)
            }
        }

        return decls
    }

    /// `var is<CaseName>: Bool` for zero-`$0` KeyPath predicates.
    private static func predicate(for info: CaseInfo, access: String) -> DeclSyntax {
        """
        \(raw: access)var is\(raw: capitalized(info.bareName)): Bool {
            if case .\(raw: info.sourceName) = self { return true }
            return false
        }
        """
    }

    /// `static var <caseName>Lens: CaseLens<Self, Payload>` for cases with associated values.
    private static func lens(for info: CaseInfo, access: String) -> DeclSyntax? {
        guard !info.parameters.isEmpty else { return nil }
        let labels = info.labels
        let types = info.parameters.map(\.type.trimmedDescription)
        let lensName = "\(info.bareName)Lens"

        if info.parameters.count == 1 {
            let embedArgument = labels[0].map { "\($0): value" } ?? "value"
            let binding = labels[0].map { "\($0): let value" } ?? "let value"
            return """
            \(raw: access)static var \(raw: lensName): CaseLens<Self, \(raw: types[0])> {
                CaseLens(
                    embed: { value in Self.\(raw: info.sourceName)(\(raw: embedArgument)) },
                    extract: { root in
                        if case .\(raw: info.sourceName)(\(raw: binding)) = root { return value }
                        return nil
                    }
                )
            }
            """
        }

        let typeTuple = "(" + types.joined(separator: ", ") + ")"
        let embedArguments = labels.enumerated().map { index, label in
            label.map { "\($0): values.\(index)" } ?? "values.\(index)"
        }.joined(separator: ", ")
        let bindings = labels.enumerated().map { index, label in
            label.map { "\($0): let v\(index)" } ?? "let v\(index)"
        }.joined(separator: ", ")
        let tupleReturn = "(" + info.parameters.indices.map { "v\($0)" }.joined(separator: ", ") + ")"

        return """
        \(raw: access)static var \(raw: lensName): CaseLens<Self, \(raw: typeTuple)> {
            CaseLens(
                embed: { values in Self.\(raw: info.sourceName)(\(raw: embedArguments)) },
                extract: { root in
                    if case .\(raw: info.sourceName)(\(raw: bindings)) = root {
                        return \(raw: tupleReturn)
                    }
                    return nil
                }
            )
        }
        """
    }

    private static func capitalized(_ name: String) -> String {
        name.prefix(1).uppercased() + name.dropFirst()
    }

    private static func accessModifier(for decl: EnumDeclSyntax) -> String {
        for modifier in decl.modifiers {
            switch modifier.name.text {
            case "public":
                return "public "
            case "package":
                return "package "
            default:
                continue
            }
        }
        return ""
    }
}
