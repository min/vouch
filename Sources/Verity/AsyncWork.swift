import Foundation

// MARK: - @ProofIgnored

/// Marker protocol for `@ProofIgnored` values, used by `VerityTesting` to omit ignored fields from diff reports.
public protocol ProofIgnoredProtocol {}

/// Property wrapper for production `State` fields (e.g., `[Order]`, `Date`, `Error` strings)
/// that should be preserved at runtime in `ViewModel` but excluded from equality & hashing
/// during exhaustive `.verify()` model checking to prevent state-space explosion.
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
}

/// A self-describing async work item that declares its own completion outcomes, execution thread
/// (`Executor`), and optional cancellation group — eliminating hand-written `outcomes(of:)`,
/// `executor(for:)`, and `do/catch` wiring in `ViewModel`.
public struct AsyncWork<Operation: Hashable & Sendable, Intent: Hashable & Sendable>: SelfDescribingWork {
    public enum Kind: Hashable, Sendable {
        /// Non-failable async work that always finishes by delivering `onComplete`.
        case run(onComplete: Intent)
        /// Throwing async work (network/DB) that delivers `onSuccess` on normal return or `onFailure` on throw.
        case throwing(onSuccess: Intent, onFailure: Intent)
        /// Multi-outcome async work that can finish with any of the listed `outcomes`.
        case branching(outcomes: [Intent])
    }

    public let operation: Operation
    public let kind: Kind
    public let executor: Executor
    public let cancelGroup: String?
    public let cancelsPreviousInGroup: Bool

    public init(
        operation: Operation,
        kind: Kind,
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPreviousInGroup: Bool = false
    ) {
        self.operation = operation
        self.kind = kind
        self.executor = executor
        self.cancelGroup = cancelGroup
        self.cancelsPreviousInGroup = cancelsPreviousInGroup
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

    public var autoOutcomes: [Intent] {
        switch kind {
        case .run(let complete): [complete]
        case .throwing(let ok, let err): [ok, err]
        case .branching(let list): list
        }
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
