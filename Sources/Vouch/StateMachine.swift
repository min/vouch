import Foundation

// MARK: - Core StateMachine Protocol

/// Where a `StateMachine`'s `Work` should execute at runtime in `ViewModel`.
public enum Executor: Sendable, Hashable {
    /// Runs off `@MainActor` on Swift's cooperative background thread pool while preserving caller `@TaskLocal`s,
    /// keeping expensive CPU or I/O work from blocking SwiftUI / UIKit rendering.
    case background(priority: TaskPriority? = nil)
    /// Runs on `@MainActor` (for lightweight UI-bound work such as focus, haptics, or animations).
    ///
    /// Requires the `ViewModel` to be created with an `onMainActor:` handler: only a `@MainActor`
    /// closure can actually run there. Without one the runtime reports a ``RuntimeIssueReporter`` issue
    /// and falls back to the background handler.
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

/// Scheduling metadata `ViewModel` (and the verifier) need about a `Work` item: its cancellation group,
/// whether spawning it supersedes earlier work in that group, an optional debounce delay, and whether it
/// is a long-lived stream.
///
/// Self-describing ``AsyncWork`` supplies this automatically, and `Scope` / `IfPresent` / `IfCase` /
/// `ForEachChild` / `ForEachStack` lift it through their work lens, so a child's `.debounced(...)` or
/// `cancelsPrevious` keeps working after its work is wrapped in a parent `Work` enum.
public struct WorkMetadata: Hashable, Sendable {
    public var cancelGroup: String?
    public var cancelsPreviousInGroup: Bool
    public var debounce: Duration?
    public var isStreaming: Bool
    /// `true` when this work item intentionally omits finite declared outcomes (`.dynamic` / `.dynamicStream`).
    /// `.verify()` refuses to treat unverified work as fire-and-forget unless the proof explicitly supplies
    /// outcomes via `sliceWork`, `ignoreWork`, or `onWork`.
    public var hasUnverifiedOutcomes: Bool

    public init(
        cancelGroup: String? = nil,
        cancelsPreviousInGroup: Bool = false,
        debounce: Duration? = nil,
        isStreaming: Bool = false,
        hasUnverifiedOutcomes: Bool = false
    ) {
        self.cancelGroup = cancelGroup
        self.cancelsPreviousInGroup = cancelsPreviousInGroup
        self.debounce = debounce
        self.isStreaming = isStreaming
        self.hasUnverifiedOutcomes = hasUnverifiedOutcomes
    }

    /// Metadata for work that declares none.
    public static let none = Self()

    /// Reads metadata from `work` when it is ``SelfDescribingWork``; otherwise returns ``none``.
    public init(describing work: some Any) {
        if let described = work as? any SelfDescribingWork {
            self.init(
                cancelGroup: described.autoCancelGroup,
                cancelsPreviousInGroup: described.cancelsSameGroupOnSpawn,
                debounce: described.debounceDuration,
                isStreaming: described.isStreaming,
                hasUnverifiedOutcomes: described.hasUnverifiedOutcomes
            )
        } else {
            self.init()
        }
    }

    /// Returns this metadata with its cancellation group qualified by `namespace`, so identically named
    /// groups in different composed children (or different list elements) never cancel each other.
    public func namespaced(_ namespace: String) -> Self {
        guard let cancelGroup else { return self }
        var copy = self
        copy.cancelGroup = "\(namespace)/\(cancelGroup)"
        return copy
    }
}

/// Type-erased `Hashable & Sendable` proof-state key used by ``AnyStateMachine`` and ``Compose``
/// when lifting `StateMachine`s with custom ``StateMachine/ProofKey`` projections.
public struct AnyProofKey: Hashable, Sendable, CustomStringConvertible {
    private protocol Box: Sendable {
        var valueDescription: String { get }
        var underlyingValue: Any { get }
        func hashValue(into hasher: inout Hasher)
        func isEqual(to other: any Box) -> Bool
    }

    private struct ConcreteBox<Value: Hashable & Sendable>: Box {
        let value: Value

        var valueDescription: String {
            "\(value)"
        }

        var underlyingValue: Any {
            value
        }

        func hashValue(into hasher: inout Hasher) {
            hasher.combine(ObjectIdentifier(Value.self))
            hasher.combine(value)
        }

        func isEqual(to other: any Box) -> Bool {
            guard let typed = other as? Self else { return false }
            return typed.value == value
        }
    }

    private let box: any Box

    public init(_ key: some Hashable & Sendable) {
        if let already = key as? Self {
            box = already.box
        } else {
            box = ConcreteBox(value: key)
        }
    }

    package var underlyingValue: Any {
        box.underlyingValue
    }

    public var description: String {
        box.valueDescription
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.box.isEqual(to: rhs.box)
    }

    public func hash(into hasher: inout Hasher) {
        box.hashValue(into: &hasher)
    }
}

/// A pure, deterministic MVI state machine that drives a SwiftUI / UIKit `ViewModel` at runtime
/// and can be exhaustively model-checked with `.verify()` in test targets via `VouchTesting`.
///
/// `State` only needs `Equatable & Sendable`. When `State` is also `Hashable`, `ProofKey` defaults
/// to `State` automatically. For data-heavy features holding non-`Hashable` or unbounded runtime
/// payloads (such as `[ChatMessage]` or arbitrary `String` drafts), define a compact `ProofKey`
/// and implement ``proofKey(for:)`` so the reducer operates directly on real `State` without shadow
/// booleans or `@ProofIgnored` mirrors.
public protocol StateMachine: Sendable {
    associatedtype State: Equatable & Sendable
    associatedtype ProofKey: Hashable & Sendable = State
    associatedtype Intent: Hashable & Sendable
    associatedtype Work: Hashable & Sendable = Never

    /// Starting state of the machine.
    var initialState: State { get }

    /// Projects `state` onto the finite, `Hashable` key used for state-space deduplication in proofs.
    /// Defaults to returning `state` unchanged when `ProofKey == State`.
    func proofKey(for state: State) -> ProofKey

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

    /// Cancellation-group, debounce, and streaming metadata for `work`. Defaults to what the work item
    /// describes about itself (``WorkMetadata/init(describing:)``); composition operators lift it from
    /// child machines automatically.
    func workMetadata(for work: Work) -> WorkMetadata

    /// Possible completion intents that an in-flight `work` item may deliver asynchronously.
    ///
    /// Required for a custom `Work` type (the verifier explores exactly these completions). It is
    /// provided automatically when `Work` is ``AsyncWork`` (or any ``SelfDescribingWork``) or `Never`.
    func outcomes(of work: Work) -> [Intent]

    /// Terminal completion intents for finite streaming work (such as SSE or chunked uploads).
    ///
    /// Delivering one of these intents finishes and removes the stream from in-flight work.
    /// Defaults to `[]` (unbounded streams and non-streaming work). Provided automatically for ``AsyncWork``.
    func terminalOutcomes(of work: Work) -> [Intent]

    // MARK: Optional Verification Hooks (or declare rules in `machine.verify { ... }` in tests)

    /// User-initiated intents that may occur from `state` during exhaustive verification.
    func userIntents(in state: State) -> [Intent]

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

    func workMetadata(for work: Work) -> WorkMetadata {
        WorkMetadata(describing: work)
    }

    func terminalOutcomes(of work: Work) -> [Intent] {
        []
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

public extension StateMachine where ProofKey == State {
    func proofKey(for state: State) -> State {
        state
    }
}

/// Opt-in protocol conformed to by `State` structs (typically via `@ProofKey` in `VouchMacros`)
/// that know how to project themselves onto a compact `Hashable` `ProofKey`.
public protocol ProofKeyProjectable: Equatable, Sendable {
    associatedtype ProofKey: Hashable & Sendable
    var proofKey: ProofKey { get }
}

public extension StateMachine where State: ProofKeyProjectable, ProofKey == State.ProofKey {
    func proofKey(for state: State) -> State.ProofKey {
        state.proofKey
    }
}

/// A `StateMachine` that also provides its own live runtime execution handlers (`execute`, `stream`,
/// `executeOnMainActor`), allowing `ViewModel(machine)` and `TestDriver(machine)` to launch with zero
/// external runtime-factory boilerplate while `.verify()` remains 100% pure (never calling these hooks).
///
/// Dependencies can be read directly via `@Service(\.myClient)` inside the execution methods, and
/// overridden per test with `withServices { $0.myClient = mock }`.
public protocol ExecutableStateMachine: StateMachine where Work == AsyncWork<Operation, Intent> {
    associatedtype Operation: Hashable & Sendable

    /// Executes a single-shot background `AsyncWork` operation and returns its completion `Intent`
    /// (or `nil` to deliver nothing). Defaults to returning `nil`.
    func execute(_ operation: Operation) async -> Intent?

    /// Executes a streaming `AsyncWork` operation, emitting zero or more intents via `send`
    /// (and optionally calling `send.finish(with:)` for finite streams). Defaults to a no-op.
    func stream(_ operation: Operation, send: IntentSink<Intent>) async throws

    /// Executes an `AsyncWork` operation whose `executor` is `.mainActor`. Defaults to returning `nil`.
    @MainActor
    func executeOnMainActor(_ operation: Operation) async -> Intent?
}

public extension ExecutableStateMachine {
    func outcomes(of work: AsyncWork<Operation, Intent>) -> [Intent] {
        work.autoOutcomes
    }

    func execute(_ operation: Operation) async -> Intent? {
        nil
    }

    func stream(_ operation: Operation, send: IntentSink<Intent>) async throws {}

    @MainActor
    func executeOnMainActor(_ operation: Operation) async -> Intent? {
        nil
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
