import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

public enum CaseLensesMacroError: Error, CustomStringConvertible {
    case onlyApplicableToEnum

    public var description: String {
        switch self {
        case .onlyApplicableToEnum:
            "@CaseLenses can only be applied to an enum declaration."
        }
    }
}

/// Synthesizes `CaseLens` static properties for enum cases with associated values and `is<Case>`
/// boolean properties for all enum cases.
public struct CaseLensesMacro: MemberMacro {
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
        var decls: [DeclSyntax] = []

        for member in enumDecl.memberBlock.members {
            guard let caseDecl = member.decl.as(EnumCaseDeclSyntax.self) else { continue }
            for element in caseDecl.elements {
                let caseName = element.name.text
                let capitalized = caseName.prefix(1).uppercased() + caseName.dropFirst()

                // 1. Synthesize `var is<CaseName>: Bool` for zero-$0 KeyPath predicates
                let isProp: DeclSyntax = """
                \(raw: access)var is\(raw: capitalized): Bool {
                    if case .\(raw: caseName) = self { return true }
                    return false
                }
                """
                decls.append(isProp)

                // 2. Synthesize `static var <caseName>Lens: CaseLens<Self, Payload>` for cases with payloads
                guard let params = element.parameterClause?.parameters, !params.isEmpty else {
                    continue
                }

                let paramArray = Array(params)
                if paramArray.count == 1 {
                    let param = paramArray[0]
                    let typeStr = param.type.trimmedDescription
                    let embedCall = if let label = param.firstName, label.text != "_" {
                        "Self.\(caseName)(\(label.text): value)"
                    } else {
                        "Self.\(caseName)(value)"
                    }
                    let lensDecl: DeclSyntax = """
                    \(raw: access)static var \(raw: caseName)Lens: CaseLens<Self, \(raw: typeStr)> {
                        CaseLens(
                            embed: { value in \(raw: embedCall) },
                            extract: { root in
                                if case .\(raw: caseName)(let value) = root { return value }
                                return nil
                            }
                        )
                    }
                    """
                    decls.append(lensDecl)
                } else {
                    let typeTuple = "(" + paramArray.map(\.type.trimmedDescription).joined(separator: ", ") + ")"
                    let embedArgs = paramArray.enumerated().map { idx, param -> String in
                        if let label = param.firstName, label.text != "_" {
                            return "\(label.text): values.\(idx)"
                        }
                        return "values.\(idx)"
                    }.joined(separator: ", ")
                    let patternBindings = paramArray.indices.map { "let v\($0)" }.joined(separator: ", ")
                    let tupleReturn = "(" + paramArray.indices.map { "v\($0)" }.joined(separator: ", ") + ")"

                    let lensDecl: DeclSyntax = """
                    \(raw: access)static var \(raw: caseName)Lens: CaseLens<Self, \(raw: typeTuple)> {
                        CaseLens(
                            embed: { values in Self.\(raw: caseName)(\(raw: embedArgs)) },
                            extract: { root in
                                if case .\(raw: caseName)(\(raw: patternBindings)) = root {
                                    return \(raw: tupleReturn)
                                }
                                return nil
                            }
                        )
                    }
                    """
                    decls.append(lensDecl)
                }
            }
        }

        return decls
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
