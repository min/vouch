import Foundation

// MARK: - Core StateMachine Protocol

/// Where a `StateMachine`'s `Work` should execute at runtime in `ViewModel`.
public enum Executor: Sendable, Hashable {
    /// Runs off `@MainActor` on Swift's cooperative background thread pool via `Task.detached`,
    /// keeping expensive CPU or I/O work from blocking SwiftUI / UIKit rendering.
    case background(priority: TaskPriority? = nil)
    /// Runs on `@MainActor` (for lightweight UI-bound work such as focus, haptics, or animations).
    case mainActor

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .background(let p):
            hasher.combine(0)
            hasher.combine(p?.rawValue)
        case .mainActor:
            hasher.combine(1)
        }
    }
}

/// A pure, deterministic MVI state machine that drives a SwiftUI / UIKit `ViewModel` at runtime
/// and can be exhaustively model-checked with `.verify()` in test targets via `VerityTesting`.
public protocol StateMachine: Sendable {
    associatedtype State: Hashable & Sendable
    associatedtype Intent: Hashable & Sendable
    associatedtype Work: Hashable & Sendable = Never

    /// Starting state of the machine.
    var initialState: State { get }

    /// Pure state transition function returning any async work items to spawn.
    func reduce(_ state: inout State, intent: Intent) -> [Work]

    /// Optional cooperative cancellation predicate evaluated by both `ViewModel` and `.verify()`.
    /// Return `true` to cancel an in-flight `work` item when `intent` is processed.
    func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool

    /// Optional intent automatically dispatched when an in-flight `intent` is cancelled externally
    /// (via `IntentHandle.cancel()` or `ViewModel.cancel(_:)`), keeping `State` consistent.
    func cancellationIntent(for intent: Intent) -> Intent?

    /// Execution context for `work` at runtime. Defaults to `.background(priority: nil)` so
    /// expensive work always runs off `@MainActor`.
    func executor(for work: Work) -> Executor

    // MARK: Optional Verification Hooks (or declare rules in `machine.verify { ... }` in tests)

    /// User-initiated intents that may occur from `state` during exhaustive verification.
    func userIntents(in state: State) -> [Intent]

    /// Possible completion intents that an in-flight `work` item may deliver asynchronously.
    func outcomes(of work: Work) -> [Intent]

    /// Safety invariants that must hold in every reachable state.
    var invariants: [Invariant<State>] { get }

    /// Temporal liveness properties checked across all reachable behaviors under weak fairness.
    var liveness: [Liveness<State>] { get }
}

public extension StateMachine {
    func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        false
    }

    func cancellationIntent(for intent: Intent) -> Intent? {
        nil
    }

    func executor(for work: Work) -> Executor {
        .background(priority: nil)
    }

    func userIntents(in state: State) -> [Intent] {
        []
    }

    var invariants: [Invariant<State>] {
        []
    }

    var liveness: [Liveness<State>] {
        []
    }
}

public extension StateMachine where Work == Never {
    func outcomes(of work: Never) -> [Intent] {}
}

// MARK: - Invariants & Liveness Properties

/// A safety property that must hold in every reachable state of a `StateMachine`.
public struct Invariant<State: Sendable>: Sendable {
    public let name: String
    public let check: @Sendable (State) -> Bool

    public init(_ name: String, _ check: @escaping @Sendable (State) -> Bool) {
        self.name = name
        self.check = check
    }
}

/// A temporal liveness property checked over the complete reachable state graph.
public enum Liveness<State: Sendable>: Sendable {
    /// `<>P` — every fair execution eventually visits a state satisfying `predicate`.
    case eventually(_ name: String, _ predicate: @Sendable (State) -> Bool)
    /// `P ~> Q` — whenever `from` holds, every fair execution eventually reaches a state where `to` holds.
    case leadsTo(_ name: String, from: @Sendable (State) -> Bool, to: @Sendable (State) -> Bool)
    /// `[]<>P` — every fair execution visits `predicate` infinitely often.
    case alwaysEventually(_ name: String, _ predicate: @Sendable (State) -> Bool)

    public var name: String {
        switch self {
        case .eventually(let n, _): n
        case .leadsTo(let n, _, _): n
        case .alwaysEventually(let n, _): n
        }
    }
}
