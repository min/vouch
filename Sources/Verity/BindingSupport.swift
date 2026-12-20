import Foundation
import Observation

#if canImport(SwiftUI)
    import SwiftUI
#endif

// MARK: - Per-Field Observation Protocol (Powered by Optional `@ObservableState` Macro)

/// Conforming `State` structs (typically synthesized via `@ObservableState` from `VerityMacros`)
/// notify `ViewModel`'s `ObservationRegistrar` **only** for fields whose value actually changed,
/// giving SwiftUI views reading `viewModel.someField` automatic per-property invalidation.
///
/// Only the key paths listed in ``observableFieldKeyPaths`` are tracked per field. `ViewModel` observes
/// every other key path — computed properties, `@ProofIgnored` and `@SharedValue` fields — through the
/// whole state, so those reads are invalidated on every dispatch rather than going stale.
public protocol FieldObservableState {
    /// Stored fields for which ``withChangedFieldNotifications(from:to:on:statePath:registrar:mutate:)``
    /// emits a notification exactly when the field changes. Defaults to none (whole-state observation).
    static var observableFieldKeyPaths: [PartialKeyPath<Self>] { get }

    @MainActor
    static func withChangedFieldNotifications<Subject: Observable>(
        from old: Self,
        to new: Self,
        on subject: Subject,
        statePath: KeyPath<Subject, Self>,
        registrar: ObservationRegistrar,
        mutate: () -> Void
    )
}

public extension FieldObservableState {
    static var observableFieldKeyPaths: [PartialKeyPath<Self>] {
        []
    }
}

extension FieldObservableState {
    static var erasedObservableFieldKeyPaths: Set<AnyKeyPath> {
        Set(observableFieldKeyPaths.map { $0 as AnyKeyPath })
    }
}

// MARK: - Type-Safe Sendable Value Box (Zero @unchecked Sendable)

private protocol AnySendableHashableBox: Sendable {
    var valueDescription: String { get }
    func hashValue(into hasher: inout Hasher)
    func isEqual(to other: any AnySendableHashableBox) -> Bool
}

private struct SendableHashableBox<Value: Hashable & Sendable>: AnySendableHashableBox {
    let value: Value

    var valueDescription: String {
        "\(value)"
    }

    func hashValue(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(Value.self))
        hasher.combine(value)
    }

    func isEqual(to other: any AnySendableHashableBox) -> Bool {
        guard let typed = other as? Self else { return false }
        return typed.value == value
    }
}

// MARK: - BindingUpdate

/// A `Hashable & Sendable` value describing a single field update on `State`, letting a feature
/// support any number of two-way form bindings with a single `case binding(BindingUpdate<State>)` intent
/// while remaining 100% formally verifiable in `VerityTesting`.
///
/// ```swift
/// enum Intent: Hashable, Sendable {
///     case binding(BindingUpdate<State>)
/// }
///
/// func reduce(_ state: inout State, intent: Intent) -> [Work] {
///     switch intent {
///     case .binding(let update):
///         update.apply(to: &state)
///         return []
///     }
/// }
/// ```
public struct BindingUpdate<State: Equatable & Sendable>: Hashable, Sendable, CustomStringConvertible {
    private let keyPath: PartialKeyPath<State> & Sendable
    private let box: any AnySendableHashableBox
    private let applier: @Sendable (inout State) -> Void

    private init<Value: Hashable & Sendable>(
        keyPath: WritableKeyPath<State, Value> & Sendable,
        value: Value
    ) {
        self.keyPath = keyPath
        box = SendableHashableBox(value: value)
        applier = { state in
            state[keyPath: keyPath] = value
        }
    }

    /// Creates a `BindingUpdate` that assigns `value` to `keyPath`.
    public static func set<Value: Hashable & Sendable>(
        _ keyPath: WritableKeyPath<State, Value> & Sendable,
        to value: Value
    ) -> Self {
        Self(keyPath: keyPath, value: value)
    }

    /// Applies this binding update to `state`.
    public func apply(to state: inout State) {
        applier(&state)
    }

    /// Returns `true` if this update targets `keyPath`.
    public func targets(_ keyPath: KeyPath<State, some Any>) -> Bool {
        self.keyPath == keyPath
    }

    public var description: String {
        "set(\(keyPath) = \(box.valueDescription))"
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.keyPath == rhs.keyPath && lhs.box.isEqual(to: rhs.box)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(keyPath)
        box.hashValue(into: &hasher)
    }
}

// MARK: - Granular @Observable StateSlice (Zero-Dependency Per-Field SwiftUI Observation)

/// A deduplicated `@Observable @MainActor` projection of a single `Equatable` slice of a `ViewModel`'s state.
///
/// SwiftUI views reading `slice.value` only re-render when the projected slice actually changes (`!=`),
/// avoiding unnecessary body evaluations when unrelated fields on `State` mutate.
@Observable
@MainActor
public final class StateSlice<Value: Equatable> {
    public private(set) var value: Value
    @ObservationIgnored private var token: ObservationToken?

    init(
        initial: Value,
        subscribe: (@escaping @MainActor (Value) -> Void) -> ObservationToken
    ) {
        value = initial
        token = subscribe { [weak self] newValue in
            // The source already deduplicates (including `@ProofIgnored` / shared-box changes that plain
            // `==` cannot see), so every value delivered here is a real change.
            self?.value = newValue
        }
    }

    deinit {
        token?.cancel()
    }
}

public extension ViewModel {
    /// Creates a deduplicated `@Observable` ``StateSlice`` that only emits Observation changes when
    /// `state[keyPath: keyPath]` changes (`!=`).
    func slice<Value: Equatable>(_ keyPath: KeyPath<M.State, Value>) -> StateSlice<Value> {
        StateSlice(initial: state[keyPath: keyPath]) { handler in
            self.observe(keyPath, deliverInitial: false, handler)
        }
    }

    #if canImport(SwiftUI)
        /// Creates a two-way SwiftUI `Binding` backed by a single `case binding(BindingUpdate<M.State>)` intent.
        func binding<Value: Hashable & Sendable>(
            _ keyPath: WritableKeyPath<M.State, Value> & Sendable,
            via embed: @escaping @MainActor (BindingUpdate<M.State>) -> M.Intent
        ) -> Binding<Value> {
            Binding(
                get: { self.state[keyPath: keyPath] },
                set: { newValue in
                    self.send(embed(.set(keyPath, to: newValue)))
                }
            )
        }
    #endif
}

public extension ScopedViewModel {
    /// Creates a deduplicated `@Observable` ``StateSlice`` from this child `ScopedViewModel`.
    func slice<Value: Equatable>(_ keyPath: KeyPath<State, Value>) -> StateSlice<Value> {
        StateSlice(initial: state[keyPath: keyPath]) { handler in
            self.observe(keyPath, deliverInitial: false, handler)
        }
    }

    #if canImport(SwiftUI)
        /// Creates a two-way SwiftUI `Binding` backed by a single `case binding(BindingUpdate<State>)` intent.
        func binding<Value: Hashable & Sendable>(
            _ keyPath: WritableKeyPath<State, Value> & Sendable,
            via embed: @escaping @MainActor (BindingUpdate<State>) -> Intent
        ) -> Binding<Value> {
            Binding(
                get: { self.state[keyPath: keyPath] },
                set: { newValue in
                    self.send(embed(.set(keyPath, to: newValue)))
                }
            )
        }
    #endif
}
