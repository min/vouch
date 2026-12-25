import Foundation
@_exported import Vouch
@_exported import VouchCore

// MARK: - Declarative Proof Specification Elements

/// A single rule inside a `machine.verify { ... }` declarative proof block.
public enum ProofRule<M: StateMachine>: Sendable {
    case action(
        declaredIntents: [M.Intent],
        intents: @Sendable (M.State) -> [M.Intent],
        condition: (@Sendable (M.State) -> Bool)?,
        maxTimes: Int?
    )
    case onWork(@Sendable (M.Work) -> [M.Intent])
    case sliceWork(@Sendable (M.Work) -> [M.Intent]?)
    case sliceTerminalWork(@Sendable (M.Work) -> [M.Intent]?)
    case invariant(Invariant<M.State>)
    case transitionInvariant(TransitionInvariant<M>)
    case liveness(Liveness<M.State>)
    case reachability(ReachabilityExpectation<M.State>)
    case options(VerificationOptions)
    case configureOptions(@Sendable (inout VerificationOptions) -> Void)
}

// MARK: - Reusable Proof Groups

/// A reusable collection of proof rules that can be composed inside any `machine.verify { ... }` block.
public struct ProofGroup<M: StateMachine>: Sendable {
    public let rules: [ProofRule<M>]

    public init(@ProofBuilder<M> _ build: () -> [ProofRule<M>]) {
        rules = build()
    }
}

// MARK: - Fluent Action Builder (`allow(...)`)

/// Fluent builder for declaring intents that Vouch may fire during verification:
/// ```swift
/// allow(.refresh)
///     .unless(\.phase == .loading)
///     .upTo(2)
/// ```
public struct AllowedAction<M: StateMachine>: Sendable {
    let declaredIntents: [M.Intent]
    let intents: @Sendable (M.State) -> [M.Intent]
    let condition: (@Sendable (M.State) -> Bool)?
    let maxTimes: Int?

    /// Restricts this intent to fire only when `predicate` holds (composable with additional `.when`/`.unless` calls).
    public func when(_ predicate: StatePredicate<M.State>) -> Self {
        combiningCondition(predicate.evaluate)
    }

    public func when(_ keyPath: KeyPath<M.State, Bool> & Sendable) -> Self {
        combiningCondition { state in state[keyPath: keyPath] }
    }

    public func when(_ predicate: @escaping @Sendable (M.State) -> Bool) -> Self {
        combiningCondition(predicate)
    }

    /// Prevents this intent from firing whenever `predicate` holds.
    public func unless(_ predicate: StatePredicate<M.State>) -> Self {
        combiningCondition { state in !predicate.evaluate(state) }
    }

    public func unless(_ keyPath: KeyPath<M.State, Bool> & Sendable) -> Self {
        combiningCondition { state in !state[keyPath: keyPath] }
    }

    public func unless(_ predicate: @escaping @Sendable (M.State) -> Bool) -> Self {
        combiningCondition { state in !predicate(state) }
    }

    /// Limits how many times this action rule can fire along any single execution path.
    public func upTo(_ count: Int) -> Self {
        Self(declaredIntents: declaredIntents, intents: intents, condition: condition, maxTimes: count)
    }

    var rule: ProofRule<M> {
        .action(declaredIntents: declaredIntents, intents: intents, condition: condition, maxTimes: maxTimes)
    }

    private func combiningCondition(_ extra: @escaping @Sendable (M.State) -> Bool) -> Self {
        let merged: @Sendable (M.State) -> Bool = if let existing = condition {
            { state in existing(state) && extra(state) }
        } else {
            extra
        }
        return Self(declaredIntents: declaredIntents, intents: intents, condition: merged, maxTimes: maxTimes)
    }
}

/// Declares a single `Intent` that Vouch may fire (chain `.when(...)`, `.unless(...)`, `.upTo(...)`).
public func allow<M: StateMachine>(_ intent: M.Intent) -> AllowedAction<M> {
    AllowedAction(declaredIntents: [intent], intents: { _ in [intent] }, condition: nil, maxTimes: nil)
}

/// Declares multiple `Intent`s sharing optional preconditions and a combined `.upTo(...)` budget.
public func allow<M: StateMachine>(anyOf intents: M.Intent...) -> AllowedAction<M> {
    AllowedAction(declaredIntents: intents, intents: { _ in intents }, condition: nil, maxTimes: nil)
}

/// Declares an array of `Intent`s sharing optional preconditions and a combined `.upTo(...)` budget.
public func allow<M: StateMachine>(anyOf intents: [M.Intent]) -> AllowedAction<M> {
    AllowedAction(declaredIntents: intents, intents: { _ in intents }, condition: nil, maxTimes: nil)
}

/// Auto-expands every case of a `CaseIterable` enum into declared `Intent`s
/// (e.g. `allow(each: Filter.self, via: Intent.selectFilter).upTo(2)`).
public func allow<M: StateMachine, Value: CaseIterable>(
    each _: Value.Type,
    via makeIntent: (Value) -> M.Intent
) -> AllowedAction<M> {
    let intents = Value.allCases.map(makeIntent)
    return AllowedAction(declaredIntents: intents, intents: { _ in intents }, condition: nil, maxTimes: nil)
}

/// Declares dynamic `Intent`s computed from the current state.
public func allowIntents<M: StateMachine>(
    _ provider: @escaping @Sendable (M.State) -> [M.Intent]
) -> AllowedAction<M> {
    AllowedAction(declaredIntents: [], intents: provider, condition: nil, maxTimes: nil)
}

// MARK: - Fluent Conditional Rules (`whenever(...)`)

/// Fluent conditional rule root unifying safety implications (`.mustHold`, `.mustNotHold`)
/// and liveness progress (`.mustEventually`) with zero nested closures:
/// ```swift
/// whenever(\.phase == .failed)
///     .mustHold("no filter shown during failure", \.displayedFilter == nil)
///
/// whenever(\.phase == .loading)
///     .mustEventually("loading settles", \.phase != .loading)
/// ```
public struct ConditionalRule<M: StateMachine>: Sendable {
    let condition: StatePredicate<M.State>

    /// Asserts that whenever the `whenever(...)` condition holds, `requirement` must also hold.
    public func mustHold(
        _ name: String,
        _ requirement: StatePredicate<M.State>
    ) -> ProofRule<M> {
        let cond = condition
        return .invariant(Invariant(name) { state in !cond.evaluate(state) || requirement.evaluate(state) })
    }

    public func mustHold(
        _ requirement: StatePredicate<M.State>,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) -> ProofRule<M> {
        let label = defaultRuleLabel("whenever(\(condition.label)) -> \(requirement.label)", fileID: fileID, line: line)
        return mustHold(label, requirement)
    }

    public func mustHold(
        _ name: String,
        _ keyPath: KeyPath<M.State, Bool> & Sendable
    ) -> ProofRule<M> {
        mustHold(name, StatePredicate(keyPath))
    }

    public func mustHold(
        _ keyPath: KeyPath<M.State, Bool> & Sendable,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) -> ProofRule<M> {
        mustHold(StatePredicate(keyPath), fileID: fileID, line: line)
    }

    public func mustHold(
        _ name: String,
        _ requirement: @escaping @Sendable (M.State) -> Bool
    ) -> ProofRule<M> {
        let cond = condition
        return .invariant(Invariant(name) { state in !cond.evaluate(state) || requirement(state) })
    }

    public func mustHold(
        _ requirement: @escaping @Sendable (M.State) -> Bool,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) -> ProofRule<M> {
        mustHold(defaultRuleLabel("mustHold", fileID: fileID, line: line), requirement)
    }

    /// Asserts that whenever the `whenever(...)` condition holds, `forbidden` must NEVER hold.
    public func mustNotHold(
        _ name: String,
        _ forbidden: StatePredicate<M.State>
    ) -> ProofRule<M> {
        let cond = condition
        return .invariant(Invariant(name) { state in !cond.evaluate(state) || !forbidden.evaluate(state) })
    }

    public func mustNotHold(
        _ forbidden: StatePredicate<M.State>,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) -> ProofRule<M> {
        let label = defaultRuleLabel(
            "whenever(\(condition.label)) -> !(\(forbidden.label))",
            fileID: fileID,
            line: line
        )
        return mustNotHold(label, forbidden)
    }

    public func mustNotHold(
        _ name: String,
        _ keyPath: KeyPath<M.State, Bool> & Sendable
    ) -> ProofRule<M> {
        mustNotHold(name, StatePredicate(keyPath))
    }

    public func mustNotHold(
        _ keyPath: KeyPath<M.State, Bool> & Sendable,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) -> ProofRule<M> {
        mustNotHold(StatePredicate(keyPath), fileID: fileID, line: line)
    }

    public func mustNotHold(
        _ name: String,
        _ forbidden: @escaping @Sendable (M.State) -> Bool
    ) -> ProofRule<M> {
        let cond = condition
        return .invariant(Invariant(name) { state in !cond.evaluate(state) || !forbidden(state) })
    }

    public func mustNotHold(
        _ forbidden: @escaping @Sendable (M.State) -> Bool,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) -> ProofRule<M> {
        mustNotHold(defaultRuleLabel("mustNotHold", fileID: fileID, line: line), forbidden)
    }

    /// Liveness (`P ~> Q`): whenever the `whenever(...)` condition holds, every fair execution
    /// must eventually reach a state satisfying `target`.
    public func mustEventually(
        _ name: String,
        _ target: StatePredicate<M.State>
    ) -> ProofRule<M> {
        let cond = condition
        return .liveness(.leadsTo(name, from: cond.evaluate, to: target.evaluate))
    }

    public func mustEventually(
        _ target: StatePredicate<M.State>,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) -> ProofRule<M> {
        let label = defaultRuleLabel("\(condition.label) ~> \(target.label)", fileID: fileID, line: line)
        return mustEventually(label, target)
    }

    public func mustEventually(
        _ name: String,
        _ keyPath: KeyPath<M.State, Bool> & Sendable
    ) -> ProofRule<M> {
        mustEventually(name, StatePredicate(keyPath))
    }

    public func mustEventually(
        _ keyPath: KeyPath<M.State, Bool> & Sendable,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) -> ProofRule<M> {
        mustEventually(StatePredicate(keyPath), fileID: fileID, line: line)
    }

    public func mustEventually(
        _ name: String,
        _ target: @escaping @Sendable (M.State) -> Bool
    ) -> ProofRule<M> {
        let cond = condition
        return .liveness(.leadsTo(name, from: cond.evaluate, to: target))
    }

    public func mustEventually(
        _ target: @escaping @Sendable (M.State) -> Bool,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) -> ProofRule<M> {
        mustEventually(defaultRuleLabel("mustEventually", fileID: fileID, line: line), target)
    }
}

/// Starts a fluent conditional safety or liveness rule (`whenever(...).mustHold / .mustNotHold / .mustEventually`).
public func whenever<M: StateMachine>(_ condition: StatePredicate<M.State>) -> ConditionalRule<M> {
    ConditionalRule(condition: condition)
}

public func whenever<M: StateMachine>(_ keyPath: KeyPath<M.State, Bool> & Sendable) -> ConditionalRule<M> {
    ConditionalRule(condition: StatePredicate(keyPath))
}

public func whenever<M: StateMachine>(
    _ condition: @escaping @Sendable (M.State) -> Bool
) -> ConditionalRule<M> {
    ConditionalRule(condition: StatePredicate("condition", condition))
}

// MARK: - Unconditional Safety, Liveness, Transition & Reachability Rules

/// Safety invariant (`[]P`): `predicate` must hold in every reachable state.
public func always<M: StateMachine>(
    _ name: String,
    _ predicate: StatePredicate<M.State>
) -> ProofRule<M> {
    .invariant(Invariant(name, predicate.evaluate))
}

public func always<M: StateMachine>(
    _ predicate: StatePredicate<M.State>,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    always(defaultRuleLabel(predicate.label, fileID: fileID, line: line), predicate)
}

public func always<M: StateMachine>(
    _ name: String,
    _ keyPath: KeyPath<M.State, Bool> & Sendable
) -> ProofRule<M> {
    always(name, StatePredicate(keyPath))
}

public func always<M: StateMachine>(
    _ keyPath: KeyPath<M.State, Bool> & Sendable,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    always(StatePredicate(keyPath), fileID: fileID, line: line)
}

public func always<M: StateMachine>(
    _ name: String,
    _ predicate: @escaping @Sendable (M.State) -> Bool
) -> ProofRule<M> {
    .invariant(Invariant(name, predicate))
}

public func always<M: StateMachine>(
    _ predicate: @escaping @Sendable (M.State) -> Bool,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    always(defaultRuleLabel("always", fileID: fileID, line: line), predicate)
}

/// Negated safety invariant (`[]~P`): `forbidden` must NEVER hold in any reachable state.
public func never<M: StateMachine>(
    _ name: String,
    _ forbidden: StatePredicate<M.State>
) -> ProofRule<M> {
    .invariant(Invariant(name) { state in !forbidden.evaluate(state) })
}

public func never<M: StateMachine>(
    _ forbidden: StatePredicate<M.State>,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    never(defaultRuleLabel("never(\(forbidden.label))", fileID: fileID, line: line), forbidden)
}

public func never<M: StateMachine>(
    _ name: String,
    _ keyPath: KeyPath<M.State, Bool> & Sendable
) -> ProofRule<M> {
    never(name, StatePredicate(keyPath))
}

public func never<M: StateMachine>(
    _ keyPath: KeyPath<M.State, Bool> & Sendable,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    never(StatePredicate(keyPath), fileID: fileID, line: line)
}

public func never<M: StateMachine>(
    _ name: String,
    _ forbidden: @escaping @Sendable (M.State) -> Bool
) -> ProofRule<M> {
    .invariant(Invariant(name) { state in !forbidden(state) })
}

public func never<M: StateMachine>(
    _ forbidden: @escaping @Sendable (M.State) -> Bool,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    never(defaultRuleLabel("never", fileID: fileID, line: line), forbidden)
}

/// Liveness (`<>P`): every fair execution eventually satisfies `predicate`.
public func eventually<M: StateMachine>(
    _ name: String,
    _ predicate: StatePredicate<M.State>
) -> ProofRule<M> {
    .liveness(.eventually(name, predicate.evaluate))
}

public func eventually<M: StateMachine>(
    _ predicate: StatePredicate<M.State>,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    eventually(defaultRuleLabel("eventually(\(predicate.label))", fileID: fileID, line: line), predicate)
}

public func eventually<M: StateMachine>(
    _ name: String,
    _ keyPath: KeyPath<M.State, Bool> & Sendable
) -> ProofRule<M> {
    eventually(name, StatePredicate(keyPath))
}

public func eventually<M: StateMachine>(
    _ keyPath: KeyPath<M.State, Bool> & Sendable,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    eventually(StatePredicate(keyPath), fileID: fileID, line: line)
}

public func eventually<M: StateMachine>(
    _ name: String,
    _ predicate: @escaping @Sendable (M.State) -> Bool
) -> ProofRule<M> {
    .liveness(.eventually(name, predicate))
}

public func eventually<M: StateMachine>(
    _ predicate: @escaping @Sendable (M.State) -> Bool,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    eventually(defaultRuleLabel("eventually", fileID: fileID, line: line), predicate)
}

/// Liveness shorthand: whenever `inProgress` becomes true, it must eventually become false
/// (e.g. `eventuallyFinishes("filtering", \.isFiltering)` or `eventuallyFinishes("loading", \.phase == .loading)`).
public func eventuallyFinishes<M: StateMachine>(
    _ name: String,
    _ inProgress: StatePredicate<M.State>
) -> ProofRule<M> {
    .liveness(.leadsTo(name, from: inProgress.evaluate, to: { state in !inProgress.evaluate(state) }))
}

public func eventuallyFinishes<M: StateMachine>(
    _ inProgress: StatePredicate<M.State>,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    eventuallyFinishes(
        defaultRuleLabel("eventuallyFinishes(\(inProgress.label))", fileID: fileID, line: line),
        inProgress
    )
}

public func eventuallyFinishes<M: StateMachine>(
    _ name: String,
    _ keyPath: KeyPath<M.State, Bool> & Sendable
) -> ProofRule<M> {
    eventuallyFinishes(name, StatePredicate(keyPath))
}

public func eventuallyFinishes<M: StateMachine>(
    _ keyPath: KeyPath<M.State, Bool> & Sendable,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    eventuallyFinishes(StatePredicate(keyPath), fileID: fileID, line: line)
}

public func eventuallyFinishes<M: StateMachine>(
    _ name: String,
    _ inProgress: @escaping @Sendable (M.State) -> Bool
) -> ProofRule<M> {
    .liveness(.leadsTo(name, from: inProgress, to: { state in !inProgress(state) }))
}

public func eventuallyFinishes<M: StateMachine>(
    _ inProgress: @escaping @Sendable (M.State) -> Bool,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    eventuallyFinishes(defaultRuleLabel("eventuallyFinishes", fileID: fileID, line: line), inProgress)
}

/// Liveness (`[]<>P`): every fair execution visits `predicate` infinitely often.
public func alwaysEventually<M: StateMachine>(
    _ name: String,
    _ predicate: StatePredicate<M.State>
) -> ProofRule<M> {
    .liveness(.alwaysEventually(name, predicate.evaluate))
}

public func alwaysEventually<M: StateMachine>(
    _ predicate: StatePredicate<M.State>,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    alwaysEventually(defaultRuleLabel("alwaysEventually(\(predicate.label))", fileID: fileID, line: line), predicate)
}

public func alwaysEventually<M: StateMachine>(
    _ name: String,
    _ keyPath: KeyPath<M.State, Bool> & Sendable
) -> ProofRule<M> {
    alwaysEventually(name, StatePredicate(keyPath))
}

public func alwaysEventually<M: StateMachine>(
    _ keyPath: KeyPath<M.State, Bool> & Sendable,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    alwaysEventually(StatePredicate(keyPath), fileID: fileID, line: line)
}

public func alwaysEventually<M: StateMachine>(
    _ name: String,
    _ predicate: @escaping @Sendable (M.State) -> Bool
) -> ProofRule<M> {
    .liveness(.alwaysEventually(name, predicate))
}

public func alwaysEventually<M: StateMachine>(
    _ predicate: @escaping @Sendable (M.State) -> Bool,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    alwaysEventually(defaultRuleLabel("alwaysEventually", fileID: fileID, line: line), predicate)
}

/// Two-state transition invariant asserting `keyPath` never decreases across any step (`after >= before`).
public func neverDecreases<M: StateMachine>(
    _ name: String,
    _ keyPath: KeyPath<M.State, some Comparable & Sendable> & Sendable
) -> ProofRule<M> {
    .transitionInvariant(
        TransitionInvariant(states: name) { before, after in
            after[keyPath: keyPath] >= before[keyPath: keyPath]
        }
    )
}

public func neverDecreases<M: StateMachine>(
    _ keyPath: KeyPath<M.State, some Comparable & Sendable> & Sendable,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    neverDecreases(defaultRuleLabel("neverDecreases(\(keyPath))", fileID: fileID, line: line), keyPath)
}

/// Two-state transition invariant asserting `keyPath` never increases across any step (`after <= before`).
public func neverIncreases<M: StateMachine>(
    _ name: String,
    _ keyPath: KeyPath<M.State, some Comparable & Sendable> & Sendable
) -> ProofRule<M> {
    .transitionInvariant(
        TransitionInvariant(states: name) { before, after in
            after[keyPath: keyPath] <= before[keyPath: keyPath]
        }
    )
}

public func neverIncreases<M: StateMachine>(
    _ keyPath: KeyPath<M.State, some Comparable & Sendable> & Sendable,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    neverIncreases(defaultRuleLabel("neverIncreases(\(keyPath))", fileID: fileID, line: line), keyPath)
}

/// Custom two-state transition invariant checked on every `(before, event, after)` edge.
public func onEveryTransition<M: StateMachine>(
    _ name: String,
    _ check: @escaping @Sendable (_ before: M.State, _ event: VerificationEvent<M.Intent, M.Work>, _ after: M.State)
        -> Bool
) -> ProofRule<M> {
    .transitionInvariant(TransitionInvariant(name, check: check))
}

public func onEveryTransition<M: StateMachine>(
    _ check: @escaping @Sendable (_ before: M.State, _ event: VerificationEvent<M.Intent, M.Work>, _ after: M.State)
        -> Bool,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    onEveryTransition(defaultRuleLabel("onEveryTransition", fileID: fileID, line: line), check)
}

/// Anti-vacuity reachability check: fails the proof if NO reachable state satisfies `predicate`.
public func mustReach<M: StateMachine>(
    _ name: String,
    _ predicate: StatePredicate<M.State>
) -> ProofRule<M> {
    .reachability(ReachabilityExpectation(name, predicate: predicate.evaluate))
}

public func mustReach<M: StateMachine>(
    _ predicate: StatePredicate<M.State>,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    mustReach(defaultRuleLabel("mustReach(\(predicate.label))", fileID: fileID, line: line), predicate)
}

public func mustReach<M: StateMachine>(
    _ name: String,
    _ keyPath: KeyPath<M.State, Bool> & Sendable
) -> ProofRule<M> {
    mustReach(name, StatePredicate(keyPath))
}

public func mustReach<M: StateMachine>(
    _ keyPath: KeyPath<M.State, Bool> & Sendable,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    mustReach(StatePredicate(keyPath), fileID: fileID, line: line)
}

public func mustReach<M: StateMachine>(
    _ name: String,
    _ predicate: @escaping @Sendable (M.State) -> Bool
) -> ProofRule<M> {
    .reachability(ReachabilityExpectation(name, predicate: predicate))
}

public func mustReach<M: StateMachine>(
    _ predicate: @escaping @Sendable (M.State) -> Bool,
    fileID: StaticString = #fileID,
    line: UInt = #line
) -> ProofRule<M> {
    mustReach(defaultRuleLabel("mustReach", fileID: fileID, line: line), predicate)
}

/// Overrides or supplements `StateMachine.outcomes(of:)` inside a proof block.
public func onWork<M: StateMachine>(
    _ handler: @escaping @Sendable (M.Work) -> [M.Intent]
) -> ProofRule<M> {
    .onWork(handler)
}

/// Partially overrides `StateMachine.outcomes(of:)` for selected work items inside a proof block.
///
/// Return `nil` to keep the machine's default outcomes (or an earlier `sliceWork` rule). Multiple
/// `sliceWork` and `ignoreWork` rules compose cleanly so large `StateMachine`s can be sliced into
/// focused sub-proofs without boilerplate `default:` branches.
public func sliceWork<M: StateMachine>(
    _ handler: @escaping @Sendable (M.Work) -> [M.Intent]?
) -> ProofRule<M> {
    .sliceWork(handler)
}

/// Partially overrides `StateMachine.outcomes(of:)` for `AsyncWork` operations inside a proof block.
/// Return `nil` to keep the work item's declared outcomes.
public func sliceWork<M: StateMachine, Operation: Hashable & Sendable>(
    _ handler: @escaping @Sendable (Operation) -> [M.Intent]?
) -> ProofRule<M> where M.Work == AsyncWork<Operation, M.Intent> {
    .sliceWork { work in handler(work.operation) }
}

/// Partially overrides `StateMachine.terminalOutcomes(of:)` for finite streams inside a proof block.
/// Return `nil` to keep the stream's default terminal outcomes.
public func sliceTerminalWork<M: StateMachine>(
    _ handler: @escaping @Sendable (M.Work) -> [M.Intent]?
) -> ProofRule<M> {
    .sliceTerminalWork(handler)
}

/// Silences matching work items inside a proof block (sets both their outcomes and terminal outcomes
/// to `[]`), letting focused proofs omit orthogonal background timers or unrelated work.
public func ignoreWork<M: StateMachine>(
    where predicate: @escaping @Sendable (M.Work) -> Bool
) -> ProofGroup<M> {
    ProofGroup {
        ProofRule<M>.sliceWork { work in predicate(work) ? [] : nil }
        ProofRule<M>.sliceTerminalWork { work in predicate(work) ? [] : nil }
    }
}

/// Silences matching `AsyncWork` operations inside a proof block (both emissions and terminal outcomes).
public func ignoreWork<M: StateMachine, Operation: Hashable & Sendable>(
    where predicate: @escaping @Sendable (Operation) -> Bool
) -> ProofGroup<M> where M.Work == AsyncWork<Operation, M.Intent> {
    ProofGroup {
        ProofRule<M>.sliceWork { work in predicate(work.operation) ? [] : nil }
        ProofRule<M>.sliceTerminalWork { work in predicate(work.operation) ? [] : nil }
    }
}

/// Silences a specific `AsyncWork` operation inside a proof block (e.g. `ignoreWork(.pollHistory)`).
public func ignoreWork<M: StateMachine, Operation: Hashable & Sendable>(
    _ operation: Operation
) -> ProofGroup<M> where M.Work == AsyncWork<Operation, M.Intent> {
    ignoreWork { $0 == operation }
}

// MARK: - Composable Option Modifiers

/// Explores non-cooperative background cancellation races where a late completion arrives right as cancel fires.
public func simulateCancelRaces<M: StateMachine>(_ enabled: Bool = true) -> ProofRule<M> {
    .configureOptions { options in options.allowCancelRaces = enabled }
}

/// Controls whether external `cancellationIntent(for:)` transitions are explored (enabled by default).
/// Pass `false` or call `ignoreExternalCancellations()` when slicing a focused sub-proof; the report
/// notes when external cancellations were excluded.
public func exploreExternalCancellations<M: StateMachine>(_ enabled: Bool = true) -> ProofRule<M> {
    .configureOptions { options in options.exploreExternalCancellations = enabled }
}

/// Excludes external `cancellationIntent(for:)` transitions from this proof slice (noted in the report).
public func ignoreExternalCancellations<M: StateMachine>() -> ProofRule<M> {
    exploreExternalCancellations(false)
}

/// Fails the proof if any declared `Intent` never fired effectively: its precondition was never enabled,
/// or the reducer ignored it in every explored state. Also fails if a dynamic `allowIntents { ... }` rule
/// never produced an effective intent.
public func requireFullCoverage<M: StateMachine>(_ enabled: Bool = true) -> ProofRule<M> {
    .configureOptions { options in options.requireFullCoverage = enabled }
}

/// Accepts a run that was cut short by `maxStates`, `maxDepth`, or `maxInFlightWork` instead of failing it.
/// The result is a bounded check, not a proof: the report says so, states beyond the bound are unchecked,
/// and liveness properties are reported as not checked.
public func allowBoundedExploration<M: StateMachine>(_ enabled: Bool = true) -> ProofRule<M> {
    .configureOptions { options in options.allowBoundedExploration = enabled }
}

/// Also explores cancellation that delivers no intent: `ViewModel.cancel(_:)` for an intent whose
/// `cancellationIntent(for:)` is `nil`, and `ViewModel.cancelAllWork()`. In-flight work disappears
/// without a state change, which can strand a state that was waiting on it (e.g. a stuck spinner).
public func simulateSilentCancellation<M: StateMachine>(_ enabled: Bool = true) -> ProofRule<M> {
    .configureOptions { options in options.exploreSilentCancellation = enabled }
}

/// Caps the maximum number of distinct reachable snapshots explored. Reaching the cap fails the proof
/// unless `allowBoundedExploration()` is also declared.
public func maxStates<M: StateMachine>(_ limit: Int) -> ProofRule<M> {
    .configureOptions { options in options.maxStates = limit }
}

/// Caps the maximum transition depth explored from `initialState`. Cutting off deeper transitions fails
/// the proof unless `allowBoundedExploration()` is also declared.
public func maxDepth<M: StateMachine>(_ depth: Int) -> ProofRule<M> {
    .configureOptions { options in options.maxDepth = depth }
}

/// Caps the maximum number of simultaneously in-flight async work items explored (identical items count
/// separately). Discarding a transition at the cap fails the proof unless `allowBoundedExploration()`
/// is also declared.
public func maxInFlightWork<M: StateMachine>(_ limit: Int) -> ProofRule<M> {
    .configureOptions { options in options.maxInFlightWork = limit }
}

/// Caps how many times each active `AsyncWork.stream` item emits along any execution path. This is a
/// modelling bound (streams are unbounded): reaching it does not fail the proof, but the report notes it.
public func maxStreamEmissions<M: StateMachine>(_ limit: Int) -> ProofRule<M> {
    .configureOptions { options in options.maxStreamEmissions = limit }
}

/// Enables or disables deadlock checking.
public func checkDeadlock<M: StateMachine>(_ enabled: Bool = true) -> ProofRule<M> {
    .configureOptions { options in options.checkDeadlock = enabled }
}

/// Enables or disables liveness verification.
public func checkLiveness<M: StateMachine>(_ enabled: Bool = true) -> ProofRule<M> {
    .configureOptions { options in options.checkLiveness = enabled }
}

/// Chooses the graph exploration strategy. Only `.bfs` yields shortest counterexamples; `.dfs` traces are
/// valid but can be longer than necessary.
public func searchStrategy<M: StateMachine>(_ strategy: SearchStrategy) -> ProofRule<M> {
    .configureOptions { options in options.strategy = strategy }
}

// MARK: - Classic UpperCamelCase DSL (Preserved for Backwards Compatibility)

// swiftlint:disable identifier_name
// swift-format-ignore: AlwaysUseLowerCamelCase
/// Declares a user action (or set of actions) that the verifier may fire, with an optional
/// precondition (`when:`) and automatic invocation budget (`maxTimes:`).
public func Action<M: StateMachine>(
    _ intent: M.Intent,
    when condition: (@Sendable (M.State) -> Bool)? = nil,
    maxTimes: Int? = nil
) -> ProofRule<M> {
    .action(declaredIntents: [intent], intents: { _ in [intent] }, condition: condition, maxTimes: maxTimes)
}

// swift-format-ignore: AlwaysUseLowerCamelCase
/// Declares a set of user actions the verifier may fire (with a shared optional precondition and budget).
public func Action<M: StateMachine>(
    anyOf intents: [M.Intent],
    when condition: (@Sendable (M.State) -> Bool)? = nil,
    maxTimes: Int? = nil
) -> ProofRule<M> {
    .action(declaredIntents: intents, intents: { _ in intents }, condition: condition, maxTimes: maxTimes)
}

// swift-format-ignore: AlwaysUseLowerCamelCase
/// Declares dynamic user actions computed from the current state (with optional invocation budget).
public func UserIntents<M: StateMachine>(
    maxTimes: Int? = nil,
    _ provider: @escaping @Sendable (M.State) -> [M.Intent]
) -> ProofRule<M> {
    .action(declaredIntents: [], intents: provider, condition: nil, maxTimes: maxTimes)
}

// swift-format-ignore: AlwaysUseLowerCamelCase
/// Overrides or supplements `StateMachine.outcomes(of:)` inside a proof block.
public func OnWork<M: StateMachine>(
    _ handler: @escaping @Sendable (M.Work) -> [M.Intent]
) -> ProofRule<M> {
    .onWork(handler)
}

// swift-format-ignore: AlwaysUseLowerCamelCase
/// Safety invariant (`[]P`): must hold in every reachable state.
public func Always<M: StateMachine>(
    _ name: String,
    _ predicate: @escaping @Sendable (M.State) -> Bool
) -> ProofRule<M> {
    .invariant(Invariant(name, predicate))
}

// swift-format-ignore: AlwaysUseLowerCamelCase
/// Negated safety invariant (`[]~P`): `forbidden` must NEVER hold in any reachable state.
public func Never<M: StateMachine>(
    _ name: String,
    _ forbidden: @escaping @Sendable (M.State) -> Bool
) -> ProofRule<M> {
    .invariant(Invariant(name) { state in !forbidden(state) })
}

// swift-format-ignore: AlwaysUseLowerCamelCase
/// Liveness property (`<>P`): every fair execution eventually satisfies `predicate`.
public func Eventually<M: StateMachine>(
    _ name: String,
    _ predicate: @escaping @Sendable (M.State) -> Bool
) -> ProofRule<M> {
    .liveness(.eventually(name, predicate))
}

// swift-format-ignore: AlwaysUseLowerCamelCase
/// Liveness property (`P ~> Q`): whenever `from` holds, every fair execution eventually satisfies `to`.
public func LeadsTo<M: StateMachine>(
    _ name: String,
    from: @escaping @Sendable (M.State) -> Bool,
    to: @escaping @Sendable (M.State) -> Bool
) -> ProofRule<M> {
    .liveness(.leadsTo(name, from: from, to: to))
}

// swift-format-ignore: AlwaysUseLowerCamelCase
/// KeyPath convenience for `LeadsTo`.
public func LeadsTo<M: StateMachine>(
    _ name: String,
    from keyPath: KeyPath<M.State, Bool> & Sendable,
    to: @escaping @Sendable (M.State) -> Bool
) -> ProofRule<M> {
    .liveness(.leadsTo(name, from: { state in state[keyPath: keyPath] }, to: to))
}

// swift-format-ignore: AlwaysUseLowerCamelCase
/// Liveness property (`[]<>P`): every fair execution visits `predicate` infinitely often.
public func AlwaysEventually<M: StateMachine>(
    _ name: String,
    _ predicate: @escaping @Sendable (M.State) -> Bool
) -> ProofRule<M> {
    .liveness(.alwaysEventually(name, predicate))
}

// swift-format-ignore: AlwaysUseLowerCamelCase
/// Configures `VerificationOptions` inline inside a `machine.verify { ... }` block.
///
/// Only parameters you explicitly pass are modified, so `Options(...)` composes cleanly with
/// earlier modifiers like `requireFullCoverage()` or `simulateCancelRaces()`.
public func Options<M: StateMachine>(
    maxStates: Int? = nil,
    maxDepth: Int? = nil,
    maxInFlightWork: Int? = nil,
    maxStreamEmissions: Int? = nil,
    checkDeadlock: Bool? = nil,
    checkLiveness: Bool? = nil,
    allowCancelRaces: Bool? = nil,
    requireFullCoverage: Bool? = nil,
    strategy: SearchStrategy? = nil,
    allowBoundedExploration: Bool? = nil,
    exploreSilentCancellation: Bool? = nil
) -> ProofRule<M> {
    .configureOptions { opts in
        if let maxStates { opts.maxStates = maxStates }
        if let maxDepth { opts.maxDepth = maxDepth }
        if let maxInFlightWork { opts.maxInFlightWork = maxInFlightWork }
        if let maxStreamEmissions { opts.maxStreamEmissions = maxStreamEmissions }
        if let checkDeadlock { opts.checkDeadlock = checkDeadlock }
        if let checkLiveness { opts.checkLiveness = checkLiveness }
        if let allowCancelRaces { opts.allowCancelRaces = allowCancelRaces }
        if let requireFullCoverage { opts.requireFullCoverage = requireFullCoverage }
        if let strategy { opts.strategy = strategy }
        if let allowBoundedExploration { opts.allowBoundedExploration = allowBoundedExploration }
        if let exploreSilentCancellation { opts.exploreSilentCancellation = exploreSilentCancellation }
    }
}

// swiftlint:enable identifier_name

// MARK: - @ProofBuilder

@resultBuilder
public enum ProofBuilder<M: StateMachine> {
    public static func buildExpression(_ rule: ProofRule<M>) -> [ProofRule<M>] {
        [rule]
    }

    public static func buildExpression(_ action: AllowedAction<M>) -> [ProofRule<M>] {
        [action.rule]
    }

    public static func buildExpression(_ group: ProofGroup<M>) -> [ProofRule<M>] {
        group.rules
    }

    public static func buildBlock(_ parts: [ProofRule<M>]...) -> [ProofRule<M>] {
        parts.flatMap(\.self)
    }

    public static func buildOptional(_ part: [ProofRule<M>]?) -> [ProofRule<M>] {
        part ?? []
    }

    public static func buildEither(first part: [ProofRule<M>]) -> [ProofRule<M>] {
        part
    }

    public static func buildEither(second part: [ProofRule<M>]) -> [ProofRule<M>] {
        part
    }
}

/// Compiled proof plan extracted from a `@ProofBuilder` block.
struct ProofPlan<M: StateMachine>: Sendable {
    struct ActionRule: Sendable {
        let declaredIntents: [M.Intent]
        let intents: @Sendable (M.State) -> [M.Intent]
        let condition: (@Sendable (M.State) -> Bool)?
        let maxTimes: Int?
    }

    var actionRules: [ActionRule] = []
    var outcomeOverride: (@Sendable (M.Work) -> [M.Intent])?
    var terminalOutcomeOverride: (@Sendable (M.Work) -> [M.Intent])?
    var hasOutcomeOverride: (@Sendable (M.Work) -> Bool)?
    var hasTerminalOverride: (@Sendable (M.Work) -> Bool)?
    var invariants: [Invariant<M.State>] = []
    var transitionInvariants: [TransitionInvariant<M>] = []
    var liveness: [Liveness<M.State>] = []
    var reachability: [ReachabilityExpectation<M.State>] = []
    var options = VerificationOptions()

    init(
        machine: M,
        rules: [ProofRule<M>],
        baseInvariants: [Invariant<M.State>],
        baseLiveness: [Liveness<M.State>]
    ) {
        invariants = baseInvariants
        liveness = baseLiveness
        var partialOutcomes: [@Sendable (M.Work) -> [M.Intent]?] = []
        var partialTerminals: [@Sendable (M.Work) -> [M.Intent]?] = []
        for rule in rules {
            switch rule {
            case .action(let declared, let intents, let cond, let maxTimes):
                actionRules.append(
                    ActionRule(declaredIntents: declared, intents: intents, condition: cond, maxTimes: maxTimes)
                )
            case .onWork(let handler):
                outcomeOverride = handler
            case .sliceWork(let handler):
                partialOutcomes.append(handler)
            case .sliceTerminalWork(let handler):
                partialTerminals.append(handler)
            case .invariant(let inv):
                invariants.append(inv)
            case .transitionInvariant(let transInv):
                transitionInvariants.append(transInv)
            case .liveness(let prop):
                liveness.append(prop)
            case .reachability(let req):
                reachability.append(req)
            case .options(let opts):
                options = opts
            case .configureOptions(let mutate):
                mutate(&options)
            }
        }
        if outcomeOverride != nil {
            hasOutcomeOverride = { _ in true }
        }
        if !partialOutcomes.isEmpty || !partialTerminals.isEmpty {
            options.workOutcomesSliced = true
            let baseHas = hasOutcomeOverride
            let slices = partialOutcomes
            let terminalSlices = partialTerminals
            hasOutcomeOverride = { work in
                baseHas?(work) == true || slices.contains(where: { $0(work) != nil })
            }
            hasTerminalOverride = { work in
                terminalSlices.contains(where: { $0(work) != nil })
            }
        }
        if !partialOutcomes.isEmpty {
            let base = outcomeOverride
            let slices = partialOutcomes
            outcomeOverride = { work in
                for slice in slices.reversed() {
                    if let overridden = slice(work) {
                        return overridden
                    }
                }
                return base?(work) ?? machine.outcomes(of: work)
            }
        }
        if !partialTerminals.isEmpty {
            let slices = partialTerminals
            terminalOutcomeOverride = { work in
                for slice in slices.reversed() {
                    if let overridden = slice(work) {
                        return overridden
                    }
                }
                return machine.terminalOutcomes(of: work)
            }
        }
    }
}

private func defaultRuleLabel(_ summary: String, fileID: StaticString, line: UInt) -> String {
    "\(summary) (\(fileID):\(line))"
}

// MARK: - Declarative `machine.verify { ... }` Entry Point

public extension StateMachine {
    /// Exhaustively model-checks this `StateMachine` using a declarative `@ProofBuilder` block,
    /// keeping verification rules, action budgets, and properties separate from production code.
    func verify(
        @ProofBuilder<Self> _ build: () -> [ProofRule<Self>]
    ) -> VerificationResult<Self> {
        let plan = ProofPlan(
            machine: self,
            rules: build(),
            baseInvariants: invariants,
            baseLiveness: liveness
        )
        return runProofPlan(machine: self, plan: plan)
    }
}
