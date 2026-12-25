import Foundation

// MARK: - @ProofIgnored

/// Marker protocol for `@ProofIgnored` values, used by `VouchTesting` to omit ignored fields from diff reports
/// and detect states merged due to `@ProofIgnored`.
package protocol ProofIgnoredProtocol {
    func proofIgnoredPayloadDiffers(from other: Any, orCannotTell: Bool) -> Bool
}

/// Property wrapper for production `State` fields (e.g., `[Order]`, `Date`, `Error` strings)
/// that should be preserved at runtime in `ViewModel` but excluded from equality & hashing
/// during exhaustive `.verify()` model checking to prevent state-space explosion.
///
/// `==` on the enclosing `State` therefore ignores the field, but the live `ViewModel` does not: a
/// dispatch that changes only a `@ProofIgnored` payload still notifies `observe`, `states`, slices and
/// SwiftUI. Payloads are compared with their own `==` when `Equatable`; a non-`Equatable` payload is
/// treated as changed on every dispatch.
@dynamicMemberLookup
@propertyWrapper
public struct ProofIgnored<Value: Sendable>: Hashable, Sendable, CustomStringConvertible, ProofIgnoredProtocol {
    public var wrappedValue: Value

    public init(wrappedValue: Value) {
        self.wrappedValue = wrappedValue
    }

    /// Unlabeled convenience initializer for passing runtime payloads into `Intent` cases
    /// (e.g. `.historyLoaded(.init(messages))` or `.historyLoaded(ProofIgnored(messages))`).
    public init(_ value: Value) {
        wrappedValue = value
    }

    /// Convenience constructor for wrapping a non-optional payload where an optional ``ProofIgnored``
    /// is expected (e.g. `.some(error.localizedDescription)` for `ProofIgnored<String?>`).
    public static func some<Wrapped: Sendable>(_ value: Wrapped) -> Self where Value == Wrapped? {
        Self(wrappedValue: value)
    }

    public subscript<T>(dynamicMember keyPath: KeyPath<Value, T>) -> T {
        wrappedValue[keyPath: keyPath]
    }

    public subscript<T>(dynamicMember keyPath: WritableKeyPath<Value, T>) -> T {
        get { wrappedValue[keyPath: keyPath] }
        set { wrappedValue[keyPath: keyPath] = newValue }
    }

    package func proofIgnoredPayloadDiffers(from other: Any, orCannotTell: Bool) -> Bool {
        guard let other = other as? Self else { return true }
        guard let lhs = wrappedValue as? any Equatable,
              let rhs = other.wrappedValue as? any Equatable else {
            return orCannotTell || String(describing: wrappedValue) != String(describing: other.wrappedValue)
        }
        return !erasedEquatableEquals(lhs, rhs)
    }
}

private func erasedEquatableEquals<T: Equatable>(_ lhs: T, _ rhs: Any) -> Bool {
    guard let typed = rhs as? T else { return false }
    return lhs == typed
}

public extension ProofIgnored {
    static func == (lhs: ProofIgnored<Value>, rhs: ProofIgnored<Value>) -> Bool {
        true
    }

    func hash(into hasher: inout Hasher) {}

    var description: String {
        "\(wrappedValue)"
    }
}

extension ProofIgnored: ExpressibleByNilLiteral where Value: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) {
        self.init(wrappedValue: nil)
    }
}

extension ProofIgnored: ExpressibleByUnicodeScalarLiteral where Value == String {
    public init(unicodeScalarLiteral value: String) {
        self.init(wrappedValue: value)
    }
}

extension ProofIgnored: ExpressibleByExtendedGraphemeClusterLiteral where Value == String {
    public init(extendedGraphemeClusterLiteral value: String) {
        self.init(wrappedValue: value)
    }
}

extension ProofIgnored: ExpressibleByStringLiteral where Value == String {
    public init(stringLiteral value: String) {
        self.init(wrappedValue: value)
    }
}

extension ProofIgnored: ExpressibleByArrayLiteral where Value: RangeReplaceableCollection {
    public init(arrayLiteral elements: Value.Element...) {
        self.init(wrappedValue: Value(elements))
    }
}

extension ProofIgnored: ExpressibleByBooleanLiteral where Value == Bool {
    public init(booleanLiteral value: Bool) {
        self.init(wrappedValue: value)
    }
}

extension ProofIgnored: ExpressibleByIntegerLiteral where Value == Int {
    public init(integerLiteral value: Int) {
        self.init(wrappedValue: value)
    }
}

// MARK: - Self-Describing AsyncWork

/// Protocol recognized by `StateMachine` extensions, `ViewModel`, and `VouchTesting`
/// for self-describing async work items.
public protocol SelfDescribingWork: Hashable, Sendable {
    associatedtype AssociatedIntent: Hashable & Sendable
    var autoOutcomes: [AssociatedIntent] { get }
    /// Terminal completion intents for finite streaming work (empty for unbounded streams and single-shot work).
    var autoTerminalOutcomes: [AssociatedIntent] { get }
    var autoExecutor: Executor { get }
    var autoCancelGroup: String? { get }
    var cancelsSameGroupOnSpawn: Bool { get }
    /// `true` for long-lived streaming subscriptions that emit multiple intents until cancelled.
    var isStreaming: Bool { get }
    /// `true` when this work intentionally omits finite declared outcomes (`.dynamic` / `.dynamicStream`).
    var hasUnverifiedOutcomes: Bool { get }
    /// Optional debounce delay applied before running this work in `ViewModel`.
    var debounceDuration: Duration? { get }
}

extension SelfDescribingWork {
    /// ``autoOutcomes``, if they are intents of this type.
    func outcomes<Intent>(as _: Intent.Type) -> [Intent] {
        autoOutcomes as? [Intent] ?? []
    }

    /// ``autoTerminalOutcomes``, if they are intents of this type.
    func terminalOutcomes<Intent>(as _: Intent.Type) -> [Intent] {
        autoTerminalOutcomes as? [Intent] ?? []
    }
}

public extension SelfDescribingWork {
    var autoTerminalOutcomes: [AssociatedIntent] {
        []
    }

    var isStreaming: Bool {
        false
    }

    var hasUnverifiedOutcomes: Bool {
        false
    }

    var debounceDuration: Duration? {
        nil
    }
}

/// Terminal completion strategy for a finite streaming ``AsyncWork`` item (such as SSE or chunked uploads).
public enum StreamCompletion<Intent: Hashable & Sendable>: Hashable, Sendable {
    /// Non-failable stream that finishes by delivering `Intent`.
    case complete(Intent)
    /// Failable stream that finishes by delivering `onSuccess` on normal return or `onFailure` on throw.
    case throwing(onSuccess: Intent, onFailure: Intent)
    /// Multi-outcome stream that finishes by delivering one of the listed intents via `IntentSink.finish(with:)`.
    case branching([Intent])

    public var outcomes: [Intent] {
        switch self {
        case .complete(let intent): [intent]
        case .throwing(let ok, let err): [ok, err]
        case .branching(let list): list
        }
    }

    /// Maps every terminal completion intent into a parent `Intent` domain.
    public func map<ParentIntent: Hashable & Sendable>(
        _ transform: (Intent) -> ParentIntent
    ) -> StreamCompletion<ParentIntent> {
        switch self {
        case .complete(let intent): .complete(transform(intent))
        case .throwing(let ok, let err): .throwing(onSuccess: transform(ok), onFailure: transform(err))
        case .branching(let list): .branching(list.map(transform))
        }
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
        /// Finite streaming operation (SSE reply, chunked upload) that may emit any of `emits`
        /// zero or more times and eventually terminates with one of `completion.outcomes`.
        case finiteStream(emits: [Intent], completion: StreamCompletion<Intent>)
        /// Side-effect-only work (haptics, pasteboard, draft saves, metrics) that delivers no completion intent.
        case fireAndForget
        /// Single-shot work whose completion intent is returned dynamically at runtime by `execute`
        /// without declaring dummy outcomes up front. Proofs require `sliceWork` / `ignoreWork` if encountered.
        case dynamic
        /// Streaming work whose emissions and optional terminal completion are sent dynamically via `IntentSink`
        /// without declaring dummy outcomes up front. Proofs require `sliceWork` / `ignoreWork` if encountered.
        case dynamicStream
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

    /// Creates a multi-outcome work item from an explicit list of possible completion intents
    /// without needing to define a separate `CaseIterable` outcome enum.
    public static func branching(
        _ operation: Operation,
        outcomes: [Intent],
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = false
    ) -> Self {
        Self(
            operation: operation,
            kind: .branching(outcomes: outcomes),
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

    /// Creates a finite stream (e.g. SSE reply, upload progress) that emits `emits` zero or more
    /// times and finishes with `onComplete`.
    public static func stream(
        _ operation: Operation,
        emits: [Intent],
        onComplete: Intent,
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = true
    ) -> Self {
        Self(
            operation: operation,
            kind: .finiteStream(emits: emits, completion: .complete(onComplete)),
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious
        )
    }

    /// Creates a finite stream whose intermediate emissions come from a `CaseIterable` event enum
    /// and that finishes with `onComplete`.
    public static func stream<Event: CaseIterable>(
        _ operation: Operation,
        emits eventType: Event.Type,
        map: (Event) -> Intent,
        onComplete: Intent,
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = true
    ) -> Self {
        Self(
            operation: operation,
            kind: .finiteStream(emits: eventType.allCases.map(map), completion: .complete(onComplete)),
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious
        )
    }

    /// Creates a failable finite stream (e.g. SSE reply) that emits `emits` zero or more times and
    /// terminates with `onSuccess` on normal completion or `onFailure` on error.
    public static func stream(
        _ operation: Operation,
        emits: [Intent],
        onSuccess: Intent,
        onFailure: Intent,
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = true
    ) -> Self {
        Self(
            operation: operation,
            kind: .finiteStream(emits: emits, completion: .throwing(onSuccess: onSuccess, onFailure: onFailure)),
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious
        )
    }

    /// Creates a failable finite stream whose intermediate emissions come from a `CaseIterable`
    /// event enum and that terminates with `onSuccess` or `onFailure`.
    public static func stream<Event: CaseIterable>(
        _ operation: Operation,
        emits eventType: Event.Type,
        map: (Event) -> Intent,
        onSuccess: Intent,
        onFailure: Intent,
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = true
    ) -> Self {
        Self(
            operation: operation,
            kind: .finiteStream(
                emits: eventType.allCases.map(map),
                completion: .throwing(onSuccess: onSuccess, onFailure: onFailure)
            ),
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious
        )
    }

    /// Creates a finite stream that emits `emits` zero or more times and terminates with any of `onFinish`.
    public static func stream(
        _ operation: Operation,
        emits: [Intent],
        onFinish: [Intent],
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = true
    ) -> Self {
        Self(
            operation: operation,
            kind: .finiteStream(emits: emits, completion: .branching(onFinish)),
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious
        )
    }

    /// Creates a finite stream whose intermediate emissions come from a `CaseIterable` event enum
    /// and that terminates with any of `onFinish`.
    public static func stream<Event: CaseIterable>(
        _ operation: Operation,
        emits eventType: Event.Type,
        map: (Event) -> Intent,
        onFinish: [Intent],
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = true
    ) -> Self {
        Self(
            operation: operation,
            kind: .finiteStream(emits: eventType.allCases.map(map), completion: .branching(onFinish)),
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious
        )
    }

    /// Creates a debounced non-failable work item: waits `duration` on `ViewModel`'s `VouchClock`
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

    /// Creates a debounced throwing work item: waits `duration` on `ViewModel`'s `VouchClock`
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

    /// Creates a side-effect-only work item (haptics, pasteboard, draft persistence, analytics)
    /// that performs `operation` and delivers no completion intent.
    public static func fireAndForget(
        _ operation: Operation,
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = false,
        debounce: Duration? = nil
    ) -> Self {
        Self(
            operation: operation,
            kind: .fireAndForget,
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious,
            debounceDuration: debounce
        )
    }

    /// Creates a `@MainActor` side-effect-only work item (e.g. haptics, clipboard, focus) that delivers no intent.
    public static func fireAndForgetMainActor(
        _ operation: Operation,
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = false
    ) -> Self {
        Self(
            operation: operation,
            kind: .fireAndForget,
            executor: .mainActor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious
        )
    }

    /// Creates a single-shot work item whose completion intent is chosen dynamically at runtime by
    /// `execute` (or `onBranch`) without pre-declaring dummy outcomes.
    ///
    /// Intended for non-verified or payload-heavy features where exhaustive model checking is not run.
    /// If `.verify()` encounters `.dynamic` work without a `sliceWork` / `ignoreWork` rule, verification
    /// fails with an actionable diagnostic rather than silently skipping outcomes.
    public static func dynamic(
        _ operation: Operation,
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = false,
        debounce: Duration? = nil
    ) -> Self {
        Self(
            operation: operation,
            kind: .dynamic,
            executor: executor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious,
            debounceDuration: debounce
        )
    }

    /// Creates a `@MainActor` dynamic work item whose completion intent is returned by `executeOnMainActor`.
    public static func dynamicMainActor(
        _ operation: Operation,
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = false
    ) -> Self {
        Self(
            operation: operation,
            kind: .dynamic,
            executor: .mainActor,
            cancelGroup: cancelGroup,
            cancelsPreviousInGroup: cancelsPrevious
        )
    }

    /// Creates a streaming work item whose emissions and optional terminal completion are sent dynamically
    /// via `IntentSink` without pre-declaring dummy `emits` / `completion` lists.
    ///
    /// If `.verify()` encounters `.dynamicStream` work without a `sliceWork` / `ignoreWork` rule,
    /// verification fails with an actionable diagnostic rather than silently skipping outcomes.
    public static func dynamicStream(
        _ operation: Operation,
        executor: Executor = .background(priority: nil),
        cancelGroup: String? = nil,
        cancelsPrevious: Bool = true
    ) -> Self {
        Self(
            operation: operation,
            kind: .dynamicStream,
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
        case .stream(let emits): emits
        case .finiteStream(let emits, _): emits
        case .fireAndForget, .dynamic, .dynamicStream: []
        }
    }

    public var autoTerminalOutcomes: [Intent] {
        if case .finiteStream(_, let completion) = kind {
            return completion.outcomes
        }
        return []
    }

    public var isStreaming: Bool {
        switch kind {
        case .stream, .finiteStream, .dynamicStream: true
        case .run, .throwing, .branching, .fireAndForget, .dynamic: false
        }
    }

    public var hasUnverifiedOutcomes: Bool {
        switch kind {
        case .dynamic, .dynamicStream: true
        case .run, .throwing, .branching, .stream, .finiteStream, .fireAndForget: false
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

    /// Lifts a child `AsyncWork` into a parent `Operation` and `Intent` domain while preserving
    /// its `Kind`, `Executor`, cancellation group (optionally prefixed), and debounce duration.
    public func map<ParentOperation: Hashable & Sendable, ParentIntent: Hashable & Sendable>(
        operation transformOperation: (Operation) -> ParentOperation,
        intent transformIntent: (Intent) -> ParentIntent,
        cancelGroupPrefix: String? = nil
    ) -> AsyncWork<ParentOperation, ParentIntent> {
        let mappedKind: AsyncWork<ParentOperation, ParentIntent>.Kind = switch kind {
        case .run(let onComplete):
            .run(onComplete: transformIntent(onComplete))
        case .throwing(let onSuccess, let onFailure):
            .throwing(onSuccess: transformIntent(onSuccess), onFailure: transformIntent(onFailure))
        case .branching(let outcomes):
            .branching(outcomes: outcomes.map(transformIntent))
        case .stream(let emits):
            .stream(emits: emits.map(transformIntent))
        case .finiteStream(let emits, let completion):
            .finiteStream(emits: emits.map(transformIntent), completion: completion.map(transformIntent))
        case .fireAndForget:
            .fireAndForget
        case .dynamic:
            .dynamic
        case .dynamicStream:
            .dynamicStream
        }
        let mappedGroup: String? = switch (cancelGroupPrefix, cancelGroup) {
        case (let prefix?, let group?): "\(prefix).\(group)"
        case (nil, let group?): group
        case (_, nil): nil
        }
        return AsyncWork<ParentOperation, ParentIntent>(
            operation: transformOperation(operation),
            kind: mappedKind,
            executor: executor,
            cancelGroup: mappedGroup,
            cancelsPreviousInGroup: cancelsPreviousInGroup,
            debounceDuration: debounceDuration
        )
    }
}

// MARK: - Automatic StateMachine Defaults for AsyncWork

public extension StateMachine where Work: SelfDescribingWork, Work.AssociatedIntent == Intent {
    func outcomes(of work: Work) -> [Intent] {
        work.autoOutcomes
    }

    func terminalOutcomes(of work: Work) -> [Intent] {
        work.autoTerminalOutcomes
    }

    func executor(for work: Work) -> Executor {
        work.autoExecutor
    }
}
