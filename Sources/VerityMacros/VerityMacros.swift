@_exported import Verity

/// Automatically synthesizes:
/// - `static var <caseName>Lens: CaseLens<Self, Payload>` for every enum case with associated values
///   (plugging directly into `Scope`, `IfPresent`, `IfCase`, `ForEachChild`, and `ForEachStack`), and
/// - `var is<CaseName>: Bool` computed properties for every case (enabling zero-`$0` KeyPath predicates
///   like `\.destination.isEditor` in `VerityTesting` proofs).
///
/// ```swift
/// @CaseLenses
/// enum Destination: Hashable, Sendable {
///     case none
///     case editor(EditorChild.State)
/// }
/// // Synthesizes:
/// //   static var editorLens: CaseLens<Self, EditorChild.State>
/// //   var isNone: Bool
/// //   var isEditor: Bool
/// ```
@attached(member, names: arbitrary)
public macro CaseLenses() = #externalMacro(
    module: "VerityMacrosPlugin",
    type: "CaseLensesMacro"
)

/// Synthesizes ``Verity/FieldObservableState`` conformance on a `State` struct so SwiftUI views
/// reading `viewModel.someField` only re-evaluate when `someField` actually changes (`!=`),
/// skipping unrelated state mutations while keeping `State` a pure `Hashable & Sendable` value type.
///
/// ```swift
/// @ObservableState
/// struct State: Hashable, Sendable {
///     var title = ""
///     var count = 0
/// }
/// ```
@attached(extension, conformances: FieldObservableState, names: named(withChangedFieldNotifications))
public macro ObservableState() = #externalMacro(
    module: "VerityMacrosPlugin",
    type: "ObservableStateMacro"
)
