import Foundation
@_exported import Verity
@_exported import VerityCore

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
    case invariant(Invariant<M.State>)
    case liveness(Liveness<M.State>)
    case options(VerificationOptions)
}

// swiftlint:disable identifier_name
// swift-format-ignore: AlwaysUseLowerCamelCase
/// Declares a user action (or set of actions) that the verifier may fire, with an optional
/// precondition (`when:`) and automatic invocation budget (`maxTimes:`) — keeping verification
/// bounds completely out of your production `StateMachine`.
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
    .invariant(Invariant(name) { !forbidden($0) })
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
/// KeyPath convenience for `LeadsTo` (e.g. `LeadsTo("hydrationSettles", from: \.isHydrating) { !$0.isHydrating }`).
public func LeadsTo<M: StateMachine>(
    _ name: String,
    from keyPath: KeyPath<M.State, Bool> & Sendable,
    to: @escaping @Sendable (M.State) -> Bool
) -> ProofRule<M> {
    .liveness(.leadsTo(name, from: { $0[keyPath: keyPath] }, to: to))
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
public func Options<M: StateMachine>(
    maxStates: Int = 100_000,
    maxDepth: Int? = nil,
    maxInFlightWork: Int = 8,
    checkDeadlock: Bool = false,
    checkLiveness: Bool = true,
    allowCancelRaces: Bool = false,
    strategy: SearchStrategy = .bfs
) -> ProofRule<M> {
    .options(
        VerificationOptions(
            maxStates: maxStates,
            maxDepth: maxDepth,
            maxInFlightWork: maxInFlightWork,
            checkDeadlock: checkDeadlock,
            checkLiveness: checkLiveness,
            allowCancelRaces: allowCancelRaces,
            strategy: strategy
        )
    )
}

// MARK: - @ProofBuilder

// swiftlint:enable identifier_name

@resultBuilder
public enum ProofBuilder<M: StateMachine> {
    public static func buildExpression(_ rule: ProofRule<M>) -> [ProofRule<M>] {
        [rule]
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
    var invariants: [Invariant<M.State>] = []
    var liveness: [Liveness<M.State>] = []
    var options = VerificationOptions()

    init(rules: [ProofRule<M>], baseInvariants: [Invariant<M.State>], baseLiveness: [Liveness<M.State>]) {
        invariants = baseInvariants
        liveness = baseLiveness
        for rule in rules {
            switch rule {
            case .action(let declared, let intents, let cond, let maxTimes):
                actionRules.append(
                    ActionRule(declaredIntents: declared, intents: intents, condition: cond, maxTimes: maxTimes)
                )
            case .onWork(let handler):
                outcomeOverride = handler
            case .invariant(let inv):
                invariants.append(inv)
            case .liveness(let prop):
                liveness.append(prop)
            case .options(let opts):
                options = opts
            }
        }
    }
}

// MARK: - Declarative `machine.verify { ... }` Entry Point

public extension StateMachine {
    /// Exhaustively model-checks this `StateMachine` using a declarative `@ProofBuilder` block,
    /// keeping verification rules, action budgets (`maxTimes`), and properties separate from
    /// production code.
    func verify(
        @ProofBuilder<Self> _ build: () -> [ProofRule<Self>]
    ) -> VerificationResult<Self> {
        let plan = ProofPlan(
            rules: build(),
            baseInvariants: invariants,
            baseLiveness: liveness
        )
        return runProofPlan(machine: self, plan: plan)
    }
}
