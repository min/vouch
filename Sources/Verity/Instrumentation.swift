import Foundation

#if canImport(os)
    import os
#endif

// MARK: - Higher-Order Debugging Wrapper (`printChanges`)

/// Higher-order `StateMachine` wrapper that logs every dispatched `Intent`, `Mirror` field-level
/// state diff, and spawned `Work` items. `@ProofIgnored` fields are always omitted from the diff
/// (they typically hold large payloads), even when they changed.
///
/// Mirrors TCA's `_printChanges()` while preserving full `StateMachine` composability and formal verification.
public struct LoggingStateMachine<Base: StateMachine>: StateMachine {
    public typealias State = Base.State
    public typealias ProofKey = Base.ProofKey
    public typealias Intent = Base.Intent
    public typealias Work = Base.Work

    private let base: Base
    private let prefix: String
    private let logger: @Sendable (String) -> Void

    public init(
        _ base: Base,
        prefix: String = "",
        logger: @escaping @Sendable (String) -> Void = { print($0) }
    ) {
        self.base = base
        self.prefix = prefix
        self.logger = logger
    }

    public var initialState: State {
        base.initialState
    }

    public func proofKey(for state: State) -> ProofKey {
        base.proofKey(for: state)
    }

    public func reduce(_ state: inout State, intent: Intent) -> [Work] {
        let before = reflectFields(state)
        let work = base.reduce(&state, intent: intent)
        let after = reflectFields(state)

        var lines: [String] = []
        let tag = prefix.isEmpty ? String(describing: Base.self) : prefix
        lines.append("[\(tag)] intent: \(intent)")

        if let before, let after {
            let beforeMap = Dictionary(uniqueKeysWithValues: before)
            var changed = false
            for (name, newVal) in after {
                if let oldVal = beforeMap[name], oldVal != newVal {
                    lines.append("  * \(name): \(oldVal) -> \(newVal)")
                    changed = true
                }
            }
            if !changed {
                lines.append("  (no state changes)")
            }
        } else {
            lines.append("  state: \(state)")
        }

        if !work.isEmpty {
            let workDesc = work.map { "\($0)" }.joined(separator: ", ")
            lines.append("  work: [\(workDesc)]")
        }

        logger(lines.joined(separator: "\n"))
        return work
    }

    public func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        base.shouldCancel(work, on: intent, state: state)
    }

    public func cancellationIntent(for intent: Intent) -> Intent? {
        base.cancellationIntent(for: intent)
    }

    public func executor(for work: Work) -> Executor {
        base.executor(for: work)
    }

    public func workMetadata(for work: Work) -> WorkMetadata {
        base.workMetadata(for: work)
    }

    public func userIntents(in state: State) -> [Intent] {
        base.userIntents(in: state)
    }

    public func outcomes(of work: Work) -> [Intent] {
        base.outcomes(of: work)
    }

    public func terminalOutcomes(of work: Work) -> [Intent] {
        base.terminalOutcomes(of: work)
    }

    public var invariants: [Invariant<State>] {
        base.invariants
    }

    public var liveness: [Liveness<State>] {
        base.liveness
    }

    private func reflectFields(_ value: State) -> [(String, String)]? {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .struct, !mirror.children.isEmpty else { return nil }
        var out: [(String, String)] = []
        for child in mirror.children {
            if child.value is ProofIgnoredProtocol { continue }
            guard let label = child.label else { continue }
            out.append((label, "\(child.value)"))
        }
        return out.isEmpty ? nil : out
    }
}

// MARK: - Higher-Order Instruments Signposting (`signpost`)

/// Higher-order `StateMachine` wrapper that emits `OSSignposter` intervals around every `reduce` call
/// for Instruments profiling on Apple platforms.
public struct SignpostStateMachine<Base: StateMachine>: StateMachine {
    public typealias State = Base.State
    public typealias ProofKey = Base.ProofKey
    public typealias Intent = Base.Intent
    public typealias Work = Base.Work

    private let base: Base
    private let subsystem: String
    private let category: String

    public init(_ base: Base, subsystem: String = "com.verity", category: String = "StateMachine") {
        self.base = base
        self.subsystem = subsystem
        self.category = category
    }

    public var initialState: State {
        base.initialState
    }

    public func proofKey(for state: State) -> ProofKey {
        base.proofKey(for: state)
    }

    public func reduce(_ state: inout State, intent: Intent) -> [Work] {
        #if canImport(os)
            let signposter = OSSignposter(subsystem: subsystem, category: category)
            let interval = signposter.beginInterval("reduce", "\(String(describing: intent), privacy: .public)")
            defer { signposter.endInterval("reduce", interval) }
            return base.reduce(&state, intent: intent)
        #else
            return base.reduce(&state, intent: intent)
        #endif
    }

    public func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        base.shouldCancel(work, on: intent, state: state)
    }

    public func cancellationIntent(for intent: Intent) -> Intent? {
        base.cancellationIntent(for: intent)
    }

    public func executor(for work: Work) -> Executor {
        base.executor(for: work)
    }

    public func workMetadata(for work: Work) -> WorkMetadata {
        base.workMetadata(for: work)
    }

    public func userIntents(in state: State) -> [Intent] {
        base.userIntents(in: state)
    }

    public func outcomes(of work: Work) -> [Intent] {
        base.outcomes(of: work)
    }

    public func terminalOutcomes(of work: Work) -> [Intent] {
        base.terminalOutcomes(of: work)
    }

    public var invariants: [Invariant<State>] {
        base.invariants
    }

    public var liveness: [Liveness<State>] {
        base.liveness
    }
}

// MARK: - Fluent Modifiers on StateMachine

public extension StateMachine {
    /// Wraps this `StateMachine` in a ``LoggingStateMachine`` that prints field-level state diffs on every `reduce`.
    func printChanges(
        _ prefix: String = "",
        logger: @escaping @Sendable (String) -> Void = { print($0) }
    ) -> LoggingStateMachine<Self> {
        LoggingStateMachine(self, prefix: prefix, logger: logger)
    }

    /// Wraps this `StateMachine` in a ``SignpostStateMachine`` emitting `OSSignposter` intervals for Instruments.
    func signpost(
        subsystem: String = "com.verity",
        category: String = "StateMachine"
    ) -> SignpostStateMachine<Self> {
        SignpostStateMachine(self, subsystem: subsystem, category: category)
    }
}
