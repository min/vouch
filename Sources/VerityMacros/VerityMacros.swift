@_exported import Verity

/// Automatically synthesizes:
/// - `static var <caseName>Lens: CaseLens<Self, Payload>` for every enum case with associated values
///   (plugging directly into `Scope`, `IfPresent`, `IfCase`, `ForEachChild`, and `ForEachStack`), and
/// - `var is<CaseName>: Bool` computed properties for every case (enabling zero-`$0` KeyPath predicates
///   like `\.destination.isEditor` in `VerityTesting` proofs).
///
/// Requirements and naming:
/// - Payload types must be `Sendable` (``Verity/CaseLens`` requires it), which holds for any `Sendable`
///   enum — the intended use for `Intent`, `Work`, and destination `State` enums.
/// - Case names must be distinct. Cases that differ only by argument labels (`case load(id: Int)` /
///   `case load(name: String)`) are diagnosed, because Swift cannot pattern-match them.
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
///
/// Computed properties and `@ProofIgnored` / `@SharedValue` fields are observed through the whole state
/// (they re-evaluate on every dispatch), because their value cannot be compared field by field.
@attached(
    extension,
    conformances: FieldObservableState,
    names: named(withChangedFieldNotifications), named(observableFieldKeyPaths)
)
public macro ObservableState() = #externalMacro(
    module: "VerityMacrosPlugin",
    type: "ObservableStateMacro"
)

/// Built-in field projections recognized by ``ProofProjected(_:as:)`` inside a ``ProofKey()`` struct.
public enum ProofProjectionKind: Sendable {
    /// Projects a collection or `String` to `Bool` via `!value.isEmpty`.
    case isNonEmpty
    /// Projects an `Optional` to `Bool` via `value != nil`.
    case isPresent
    /// Projects a collection or `String` to `Int` via `value.count`.
    case count
    /// Projects a nested `@ProofKey` / `ProofKeyProjectable` value (or optional value) via `.proofKey` / `?.proofKey`.
    case proofKey
}

/// Synthesizes a nested `ProofKey: Hashable, Sendable` struct, `var proofKey: ProofKey`, and
/// ``Verity/ProofKeyProjectable`` conformance on a `State` struct so data-heavy `StateMachine`s
/// do not have to hand-write mechanical 1-to-1 `ProofKey` boilerplate.
///
/// Annotate unbounded or non-`Hashable` fields with ``ProofProjected(_:as:)`` or ``ProofExcluded()``.
/// In the enclosing `StateMachine`, add `typealias ProofKey = State.ProofKey` and `proofKey(for:)`
/// is provided automatically.
///
/// ```swift
/// @ProofKey
/// struct State: Equatable, Sendable {
///     var isLoading = false
///     @ProofProjected(.isNonEmpty, as: "hasMessages") var messages: [ChatMessage] = []
///     @ProofProjected(.isPresent, as: "isWorking") var workingLine: String?
///     @ProofExcluded var conversationId = ""
/// }
/// ```
@attached(member, names: named(ProofKey), named(proofKey))
@attached(extension, conformances: ProofKeyProjectable)
public macro ProofKey() = #externalMacro(
    module: "VerityMacrosPlugin",
    type: "ProofKeyMacro"
)

/// Marks a stored property inside a ``ProofKey()`` struct to be projected using a built-in
/// ``ProofProjectionKind`` (`.isNonEmpty`, `.isPresent`, `.count`, `.proofKey`).
@attached(peer)
public macro ProofProjected(_ kind: ProofProjectionKind, as name: String? = nil) = #externalMacro(
    module: "VerityMacrosPlugin",
    type: "ProofProjectionMarkerMacro"
)

/// Marks a stored property inside a ``ProofKey()`` struct to be projected using a custom closure
/// returning an explicit `Hashable & Sendable` type.
@attached(peer)
public macro ProofProjected<Value, Projected: Hashable & Sendable>(
    as name: String? = nil,
    type projectedType: Projected.Type,
    _ transform: @Sendable (Value) -> Projected
) = #externalMacro(
    module: "VerityMacrosPlugin",
    type: "ProofProjectionMarkerMacro"
)

/// Marks a runtime-only stored property inside a ``ProofKey()`` struct to be omitted from `ProofKey`.
@attached(peer)
public macro ProofExcluded() = #externalMacro(
    module: "VerityMacrosPlugin",
    type: "ProofProjectionMarkerMacro"
)
