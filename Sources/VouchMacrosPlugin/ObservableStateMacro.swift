import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

enum ObservableStateMacroError: Error, CustomStringConvertible {
    case onlyApplicableToStruct

    var description: String {
        switch self {
        case .onlyApplicableToStruct:
            "@ObservableState can only be applied to a struct declaration."
        }
    }
}

/// Synthesizes `FieldObservableState` conformance comparing each stored `var` property so `ViewModel`
/// emits fine-grained per-field `Observation` notifications. Computed properties and `@ProofIgnored` /
/// `@SharedValue` fields are left out of `observableFieldKeyPaths`, so `ViewModel` observes them through
/// the whole state.
public struct ObservableStateMacro: ExtensionMacro {
    public static func expansion(
        of _: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo _: [TypeSyntax],
        in _: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        guard let structDecl = declaration.as(StructDeclSyntax.self) else {
            throw ObservableStateMacroError.onlyApplicableToStruct
        }

        let access = accessModifier(for: structDecl)
        var storedProps: [String] = []

        for member in structDecl.memberBlock.members {
            guard let varDecl = member.decl.as(VariableDeclSyntax.self) else { continue }
            // Skip static/class vars
            if varDecl.modifiers.contains(where: { $0.name.text == "static" || $0.name.text == "class" }) {
                continue
            }
            // Skip `@ProofIgnored` / `@SharedValue` fields: their `==` is proof identity, not a change
            // signal, so `ViewModel` observes them through the whole state instead.
            let hasProofOnlyEquality = varDecl.attributes.contains { attr in
                let name = attr.as(AttributeSyntax.self)?.attributeName.trimmedDescription
                return name == "ProofIgnored" || name == "SharedValue"
            }
            if hasProofOnlyEquality { continue }

            for binding in varDecl.bindings {
                // Skip computed properties
                if let accessor = binding.accessorBlock {
                    switch accessor.accessors {
                    case .getter:
                        continue
                    case .accessors(let list):
                        let hasGet = list.contains { $0.accessorSpecifier.text == "get" }
                        if hasGet { continue }
                    }
                }
                guard let ident = binding.pattern.as(IdentifierPatternSyntax.self) else { continue }
                storedProps.append(ident.identifier.text)
            }
        }

        let changeDecls = storedProps.map { name in
            "let changed_\(name) = !Vouch.PresentationContext.isUnchanged(old.\(name), new.\(name))"
        }.joined(separator: "\n")

        let willSetCalls = storedProps.map { name in
            "if changed_\(name) { registrar.willSet(subject, keyPath: statePath.appending(path: \\.\(name))) }"
        }.joined(separator: "\n")

        let didSetCalls = storedProps.map { name in
            "if changed_\(name) { registrar.didSet(subject, keyPath: statePath.appending(path: \\.\(name))) }"
        }.joined(separator: "\n")

        let keyPathList = storedProps.map { "\\Self.\($0)" }.joined(separator: ", ")

        let extDecl: DeclSyntax = """
        extension \(type.trimmed): Vouch.FieldObservableState {
            \(raw: access)static var observableFieldKeyPaths: [PartialKeyPath<Self>] {
                [\(raw: keyPathList)]
            }

            @MainActor
            \(raw: access)static func withChangedFieldNotifications<Subject: Observation.Observable>(
                from old: Self,
                to new: Self,
                on subject: Subject,
                statePath: KeyPath<Subject, Self>,
                registrar: Observation.ObservationRegistrar,
                mutate: () -> Void
            ) {
                \(raw: changeDecls)
                registrar.willSet(subject, keyPath: statePath)
                \(raw: willSetCalls)
                mutate()
                \(raw: didSetCalls)
                registrar.didSet(subject, keyPath: statePath)
            }
        }
        """

        guard let extensionDecl = extDecl.as(ExtensionDeclSyntax.self) else {
            return []
        }
        return [extensionDecl]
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
