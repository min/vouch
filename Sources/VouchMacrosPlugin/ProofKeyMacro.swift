import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

enum ProofKeyMacroError: Error, CustomStringConvertible {
    case onlyApplicableToStruct
    case cannotInferPropertyType(String)
    case invalidProofProjectedAttribute(String)
    case invalidProjectedName(String)
    case unsupportedConditionalMember
    case unsupportedPatternBinding(String)

    var description: String {
        switch self {
        case .onlyApplicableToStruct:
            "@ProofKey can only be applied to a struct declaration."
        case .cannotInferPropertyType(let name):
            "@ProofKey cannot infer the type of '\(name)'; add an explicit type annotation, "
                + "@ProofProjected(...), or @ProofExcluded."
        case .invalidProofProjectedAttribute(let name):
            "@ProofProjected on '\(name)' must use .isNonEmpty, .isPresent, .count, .proofKey, "
                + "or provide an explicit type: and closure."
        case .invalidProjectedName(let name):
            "@ProofProjected 'as:' argument on '\(name)' must be a non-empty string literal."
        case .unsupportedConditionalMember:
            "@ProofKey does not support '#if' conditional compilation blocks inside the struct; "
                + "move the '#if' outside the type or implement 'ProofKey' manually so stored fields are not silently omitted."
        case .unsupportedPatternBinding(let pattern):
            "@ProofKey does not support stored property pattern '\(pattern)'; "
                + "declare each stored property as a separate named binding."
        }
    }
}

/// Empty peer macro for `@ProofProjected` and `@ProofExcluded` marker attributes read by `@ProofKey`.
public struct ProofProjectionMarkerMacro: PeerMacro {
    public static func expansion(
        of _: AttributeSyntax,
        providingPeersOf _: some DeclSyntaxProtocol,
        in _: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        []
    }
}

/// Synthesizes a nested `ProofKey: Hashable, Sendable` struct, `var proofKey: ProofKey`, and
/// `Vouch.ProofKeyProjectable` conformance on a `State` struct so data-heavy `StateMachine`s
/// do not have to hand-write mechanical 1-to-1 `ProofKey` projections.
public struct ProofKeyMacro: MemberMacro, ExtensionMacro {
    private struct ProjectedField {
        let keyName: String
        let keyType: String
        let valueExpr: String
    }

    public static func expansion(
        of _: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo _: [TypeSyntax],
        in _: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let structDecl = declaration.as(StructDeclSyntax.self) else {
            throw ProofKeyMacroError.onlyApplicableToStruct
        }

        let access = accessModifier(for: structDecl)
        let fields = try extractFields(from: structDecl)

        let storedDecls = fields.map { field in
            "\(access)let \(field.keyName): \(field.keyType)"
        }.joined(separator: "\n")

        let initParams = fields.map { field in
            "\(field.keyName): \(field.keyType)"
        }.joined(separator: ",\n        ")

        let initBody = fields.map { field in
            "self.\(field.keyName) = \(field.keyName)"
        }.joined(separator: "\n        ")

        let proofKeyArgs = fields.map { field in
            "\(field.keyName): \(field.valueExpr)"
        }.joined(separator: ",\n            ")

        let proofKeyStruct: DeclSyntax = if fields.isEmpty {
            """
            \(raw: access)struct ProofKey: Hashable, Sendable {
                \(raw: access)init() {}
            }
            """
        } else {
            """
            \(raw: access)struct ProofKey: Hashable, Sendable {
                \(raw: storedDecls)

                \(raw: access)init(
                    \(raw: initParams)
                ) {
                    \(raw: initBody)
                }
            }
            """
        }

        let proofKeyGetter: DeclSyntax = if fields.isEmpty {
            """
            \(raw: access)var proofKey: ProofKey {
                ProofKey()
            }
            """
        } else {
            """
            \(raw: access)var proofKey: ProofKey {
                ProofKey(
                    \(raw: proofKeyArgs)
                )
            }
            """
        }

        return [proofKeyStruct, proofKeyGetter]
    }

    public static func expansion(
        of _: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo _: [TypeSyntax],
        in _: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        guard declaration.is(StructDeclSyntax.self) else {
            return []
        }
        let extDecl: DeclSyntax = """
        extension \(type.trimmed): Vouch.ProofKeyProjectable {}
        """
        guard let extensionDecl = extDecl.as(ExtensionDeclSyntax.self) else {
            return []
        }
        return [extensionDecl]
    }

    private static func extractFields(from structDecl: StructDeclSyntax) throws -> [ProjectedField] {
        var fields: [ProjectedField] = []

        for member in structDecl.memberBlock.members {
            if member.decl.is(IfConfigDeclSyntax.self) {
                throw ProofKeyMacroError.unsupportedConditionalMember
            }
            guard let varDecl = member.decl.as(VariableDeclSyntax.self) else { continue }
            if varDecl.modifiers.contains(where: { $0.name.text == "static" || $0.name.text == "class" }) {
                continue
            }

            let isExcluded = varDecl.attributes.contains { attr in
                let name = attr.as(AttributeSyntax.self)?.attributeName.trimmedDescription
                return name == "ProofExcluded" || name == "ProofIgnored"
            }
            if isExcluded { continue }

            let projectedAttr = varDecl.attributes.compactMap { $0.as(AttributeSyntax.self) }
                .first { $0.attributeName.trimmedDescription == "ProofProjected" }

            for binding in varDecl.bindings {
                if isComputed(binding) { continue }
                guard let ident = binding.pattern.as(IdentifierPatternSyntax.self) else {
                    throw ProofKeyMacroError.unsupportedPatternBinding(binding.pattern.trimmedDescription)
                }
                let propName = ident.identifier.text

                if let projectedAttr {
                    let field = try parseProjectedField(
                        attr: projectedAttr,
                        propName: propName,
                        binding: binding
                    )
                    fields.append(field)
                } else {
                    guard let inferredType = inferType(from: binding) else {
                        throw ProofKeyMacroError.cannotInferPropertyType(propName)
                    }
                    fields.append(
                        ProjectedField(
                            keyName: propName,
                            keyType: inferredType,
                            valueExpr: "self.\(propName)"
                        )
                    )
                }
            }
        }

        return fields
    }

    private static func parseProjectedField(
        attr: AttributeSyntax,
        propName: String,
        binding: PatternBindingSyntax
    ) throws -> ProjectedField {
        guard case .argumentList(let args) = attr.arguments, !args.isEmpty else {
            throw ProofKeyMacroError.invalidProofProjectedAttribute(propName)
        }

        // Optional `as: "customName"`
        var keyName = propName
        if let asArg = args.first(where: { $0.label?.text == "as" }) {
            guard let strLiteral = asArg.expression.as(StringLiteralExprSyntax.self),
                  let segment = strLiteral.segments.first?.as(StringSegmentSyntax.self),
                  !segment.content.text.isEmpty else {
                throw ProofKeyMacroError.invalidProjectedName(propName)
            }
            keyName = segment.content.text
        }

        // Custom closure form: `@ProofProjected(as: ..., type: SomeType.self, { ... })`
        if let typeArg = args.first(where: { $0.label?.text == "type" }),
           let closureArg = args.last,
           closureArg.label == nil {
            let typeText = stripDotSelf(typeArg.expression.trimmedDescription)
            let closureExpr = closureArg.expression.trimmedDescription
            return ProjectedField(
                keyName: keyName,
                keyType: typeText,
                valueExpr: "(\(closureExpr))(self.\(propName))"
            )
        }

        // Built-in projection kind: `.isNonEmpty`, `.isPresent`, `.count`, `.proofKey`
        guard let firstArg = args.first, firstArg.label == nil else {
            throw ProofKeyMacroError.invalidProofProjectedAttribute(propName)
        }
        let kindText = firstArg.expression.trimmedDescription
        switch kindText {
        case ".isNonEmpty", "ProofProjectionKind.isNonEmpty":
            return ProjectedField(
                keyName: keyName,
                keyType: "Bool",
                valueExpr: "!self.\(propName).isEmpty"
            )
        case ".isPresent", "ProofProjectionKind.isPresent":
            return ProjectedField(
                keyName: keyName,
                keyType: "Bool",
                valueExpr: "self.\(propName) != nil"
            )
        case ".count", "ProofProjectionKind.count":
            return ProjectedField(
                keyName: keyName,
                keyType: "Int",
                valueExpr: "self.\(propName).count"
            )
        case ".proofKey", "ProofProjectionKind.proofKey":
            guard let propType = inferType(from: binding) else {
                throw ProofKeyMacroError.cannotInferPropertyType(propName)
            }
            if let unwrapped = unwrapOptionalType(propType) {
                return ProjectedField(
                    keyName: keyName,
                    keyType: "\(unwrapped).ProofKey?",
                    valueExpr: "self.\(propName)?.proofKey"
                )
            }
            return ProjectedField(
                keyName: keyName,
                keyType: "\(propType).ProofKey",
                valueExpr: "self.\(propName).proofKey"
            )
        default:
            throw ProofKeyMacroError.invalidProofProjectedAttribute(propName)
        }
    }

    private static func isComputed(_ binding: PatternBindingSyntax) -> Bool {
        guard let accessor = binding.accessorBlock else { return false }
        switch accessor.accessors {
        case .getter:
            return true
        case .accessors(let list):
            return list.contains { $0.accessorSpecifier.text == "get" }
        }
    }

    private static func inferType(from binding: PatternBindingSyntax) -> String? {
        if let explicit = binding.typeAnnotation?.type.trimmedDescription {
            return explicit
        }
        guard let expr = binding.initializer?.value else { return nil }
        if expr.is(BooleanLiteralExprSyntax.self) { return "Bool" }
        if expr.is(IntegerLiteralExprSyntax.self) { return "Int" }
        if expr.is(FloatLiteralExprSyntax.self) { return "Double" }
        if expr.is(StringLiteralExprSyntax.self) { return "String" }
        if let prefix = expr.as(PrefixOperatorExprSyntax.self) {
            if prefix.expression.is(IntegerLiteralExprSyntax.self) { return "Int" }
            if prefix.expression.is(FloatLiteralExprSyntax.self) { return "Double" }
        }
        if let call = expr.as(FunctionCallExprSyntax.self) {
            let callee = call.calledExpression.trimmedDescription
            if let first = callee.split(separator: ".").last?.first, first.isUppercase {
                return callee
            }
        }
        return nil
    }

    private static func unwrapOptionalType(_ typeText: String) -> String? {
        if typeText.hasSuffix("?") {
            return String(typeText.dropLast())
        }
        if typeText.hasPrefix("Optional<"), typeText.hasSuffix(">") {
            return String(typeText.dropFirst("Optional<".count).dropLast())
        }
        return nil
    }

    private static func stripDotSelf(_ expr: String) -> String {
        if expr.hasSuffix(".self") {
            return String(expr.dropLast(".self".count))
        }
        return expr
    }

    private static func accessModifier(for decl: StructDeclSyntax) -> String {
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
