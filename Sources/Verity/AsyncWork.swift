import Foundation

// MARK: - @ProofIgnored

/// Marker protocol for `@ProofIgnored` values, used by `VerityTesting` to omit ignored fields from diff reports.
package protocol ProofIgnoredProtocol {}

/// Property wrapper for production `State` fields (e.g., `[Order]`, `Date`, `Error` strings)
/// that should be preserved at runtime in `ViewModel` but excluded from equality & hashing
/// during exhaustive `.verify()` model checking to prevent state-space explosion.
///
/// `==` on the enclosing `State` therefore ignores the field, but the live `ViewModel` does not: a
/// dispatch that changes only a `@ProofIgnored` payload still notifies `observe`, `states`, slices and
/// SwiftUI. Payloads are compared with their own `==` when `Equatable`; a non-`Equatable` payload is
/// treated as changed on every dispatch.
@propertyWrapper
public struct ProofIgnored<Value: Sendable>: Hashable, Sendable, CustomStringConvertible, ProofIgnoredProtocol {
    public var wrappedValue: Value

    public init(wrappedValue: Value) {
        self.wrappedValue = wrappedValue
    }

    public static func == (lhs: ProofIgnored<Value>, rhs: ProofIgnored<Value>) -> Bool {
        true
    }

    public func hash(into hasher: inout Hasher) {}

    public var description: String {
        "\(wrappedValue)"
    }
}

// MARK: - Self-Describing AsyncWork

/// Protocol recognized by `StateMachine` extensions, `ViewModel`, and `VerityTesting`
/// for self-describing async work items.
public protocol SelfDescribingWork: Hashable, Sendable {
    associatedtype AssociatedIntent: Hashable & Sendable
    var autoOutcomes: [AssociatedIntent] { get }
    var autoExecutor: Executor { get }
    var autoCancelGroup: String? { get }
    var cancelsSameGroupOnSpawn: Bool { get }
    /// `true` for long-lived streaming subscriptions that emit multiple intents until cancelled.
    var isStreaming: Bool { get }
    /// Optional debounce delay applied before running this work in `ViewModel`.
    var debounceDuration: Duration? { get }
}

public extension SelfDescribingWork {
    var isStreaming: Bool {
        false
    }

    var debounceDuration: Duration? {
        nil
    }
}

/// A self-describing async work item that declares its own completion outcomes, execution thread
/// (`Executor`), and optional cancellation group — eliminating hand-written `outcomes(of:)`,
/// `executor(for:)`, and `do/catch` wiring in `ViewModel`.
public struct AsyncWork<Operation: Hashable & Sendable, Intent: Hashable & Sendable>:
    SelfDescribingWork, CustomStringConvertible {
    public var description: String {
        "\(operation)"
    }

    public enum Kind: Hashable, Sendable {
        /// Non-failable async work that always finishes by delivering `onComplete`.
        case run(onComplete: Intent)
        /// Throwing async work (network/DB) that delivers `onSuccess` on normal return or `onFailure` on throw.
        case throwing(onSuccess: Intent, onFailure: Intent)
        /// Multi-outcome async work that can finish with any of the listed `outcomes`.
        case branching(outcomes: [Intent])
        /// Long-lived streaming subscription (WebSocket, timer, notifications) that may emit
        /// any of `emits` repeatedly until cancelled.
        case stream(emits: [Intent])
    }

    public let operation: Operation
    public let kind: Kind
    public let executor: Executor
    public let cancelGroup: String?
    public let cancelsPreviousInGroup: Bool
    public let debounceDuration: Duration?

    public init(
        operation: Operation,
        kind: Kind,
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPreviousInGroup: Bool = false,
        debounceDuration: Duration? = nil
    ) {
        self.operation = operation
        self.kind = kind
        self.executor = executor
        self.cancelGroup = cancelGroup
        self.cancelsPreviousInGroup = cancelsPreviousInGroup
        self.debounceDuration = debounceDuration
    }

    /// Creates a non-failable background work item (e.g. heavy filtering/parsing) that delivers `onComplete`.
    public static func run(
        _ operation: Operation,
        onComplete: Intent,
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = false
    ) -> Self {
        Self(
            operation: operation,
            kind: .run(onComplete: onComplete),
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious
        )
    }

    /// Creates a lightweight `@MainActor` UI work item (e.g. haptics, focus, scroll) that delivers `onComplete`.
    /// The `ViewModel` must be created with an `onMainActor:` handler to run it (see ``Executor/mainActor``).
    public static func mainActor(
        _ operation: Operation,
        onComplete: Intent,
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = false
    ) -> Self {
        Self(
            operation: operation,
            kind: .run(onComplete: onComplete),
            executor: .mainActor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious
        )
    }

    /// Creates a failable work item (e.g. network/DB request) whose outcomes are automatically `[onSuccess,
    /// onFailure]`.
    public static func throwing(
        _ operation: Operation,
        onSuccess: Intent,
        onFailure: Intent,
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = false
    ) -> Self {
        Self(
            operation: operation,
            kind: .throwing(onSuccess: onSuccess, onFailure: onFailure),
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious
        )
    }

    /// Creates a multi-outcome work item from any `CaseIterable` outcome enum (zero manual `outcomes(of:)` needed).
    ///
    /// Proofs explore every outcome. At runtime the `ViewModel`'s `onBranch:` handler performs the
    /// operation and returns the outcome that actually happened; without it, work declaring more than
    /// one outcome delivers nothing and reports a ``RuntimeIssueReporter`` issue.
    public static func branching<Outcome: CaseIterable>(
        _ operation: Operation,
        outcomes outcomeType: Outcome.Type,
        map: (Outcome) -> Intent,
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = false
    ) -> Self {
        Self(
            operation: operation,
            kind: .branching(outcomes: outcomeType.allCases.map(map)),
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious
        )
    }

    /// Creates a long-lived streaming subscription that emits any of `emits` repeatedly until cancelled.
    public static func stream(
        _ operation: Operation,
        emits: [Intent],
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = true
    ) -> Self {
        Self(
            operation: operation,
            kind: .stream(emits: emits),
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious
        )
    }

    /// Creates a long-lived streaming subscription emitting every case of a `CaseIterable` event enum.
    public static func stream<Event: CaseIterable>(
        _ operation: Operation,
        emits eventType: Event.Type,
        map: (Event) -> Intent,
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = true
    ) -> Self {
        Self(
            operation: operation,
            kind: .stream(emits: eventType.allCases.map(map)),
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious
        )
    }

    /// Creates a debounced non-failable work item: waits `duration` on `ViewModel`'s `VerityClock`
    /// and automatically cancels any previous pending work in `cancelGroup`.
    public static func debounced(
        _ operation: Operation,
        for duration: Duration,
        onComplete: Intent,
        executor: Executor = .background(priority: nil),
        cancelGroup: String
    ) -> Self {
        Self(
            operation: operation,
            kind: .run(onComplete: onComplete),
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: true,
            debounceDuration: duration
        )
    }

    /// Creates a debounced throwing work item: waits `duration` on `ViewModel`'s `VerityClock`
    /// and automatically cancels any previous pending work in `cancelGroup`.
    public static func debounced(
        _ operation: Operation,
        for duration: Duration,
        onSuccess: Intent,
        onFailure: Intent,
        executor: Executor = .background(priority: nil),
        cancelGroup: String
    ) -> Self {
        Self(
            operation: operation,
            kind: .throwing(onSuccess: onSuccess, onFailure: onFailure),
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: true,
            debounceDuration: duration
        )
    }

    public var autoOutcomes: [Intent] {
        switch kind {
        case .run(let complete): [complete]
        case .throwing(let ok, let err): [ok, err]
        case .branching(let list): list
        case .stream(let emits): emits
        }
    }

    public var isStreaming: Bool {
        if case .stream = kind { return true }
        return false
    }

    public var autoExecutor: Executor {
        executor
    }

    public var autoCancelGroup: String? {
        cancelGroup
    }

    public var cancelsSameGroupOnSpawn: Bool {
        cancelsPreviousInGroup
    }
}

// MARK: - Automatic StateMachine Defaults for AsyncWork

public extension StateMachine where Work: SelfDescribingWork, Work.AssociatedIntent == Intent {
    func outcomes(of work: Work) -> [Intent] {
        work.autoOutcomes
    }

    func executor(for work: Work) -> Executor {
        work.autoExecutor
    }
}
