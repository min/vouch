import Foundation

// MARK: - CaseLens (Prism for Enum Intents & Work)

/// Bidirectional projection between a parent enum (e.g. `AppIntent`) and a child case (e.g. `FeedIntent`).
public struct CaseLens<Parent: Sendable, Child: Sendable>: Sendable {
    public let embed: @Sendable (Child) -> Parent
    public let extract: @Sendable (Parent) -> Child?

    public init(
        embed: @escaping @Sendable (Child) -> Parent,
        extract: @escaping @Sendable (Parent) -> Child?
    ) {
        self.embed = embed
        self.extract = extract
    }

    /// Identity lens when parent and child share the exact same type.
    public static var identity: CaseLens<Parent, Parent> {
        CaseLens<Parent, Parent>(embed: { $0 }, extract: { $0 })
    }
}

// MARK: - Type-Erased StateMachine

/// Type-erased `StateMachine` wrapper used internally by `@StateMachineBuilder` and `Compose`.
public struct AnyStateMachine<
    State: Equatable & Sendable,
    Intent: Hashable & Sendable,
    Work: Hashable & Sendable
>: StateMachine {
    public typealias ProofKey = AnyProofKey

    public let initialState: State

    private let _proofKey: @Sendable (State) -> AnyProofKey
    private let _reduce: @Sendable (inout State, Intent) -> [Work]
    private let _shouldCancel: @Sendable (Work, Intent, State) -> Bool
    private let _cancellationIntent: @Sendable (Intent) -> Intent?
    private let _executor: @Sendable (Work) -> Executor?
    private let _metadata: @Sendable (Work) -> WorkMetadata
    private let _userIntents: @Sendable (State) -> [Intent]
    private let _outcomes: @Sendable (Work) -> [Intent]
    private let _terminalOutcomes: @Sendable (Work) -> [Intent]
    public let invariants: [Invariant<State>]
    public let liveness: [Liveness<State>]

    public init<M: StateMachine>(_ machine: M) where M.State == State, M.Intent == Intent, M.Work == Work {
        initialState = machine.initialState
        _proofKey = { state in AnyProofKey(machine.proofKey(for: state)) }
        _reduce = { state, intent in machine.reduce(&state, intent: intent) }
        _shouldCancel = { work, intent, state in machine.shouldCancel(work, on: intent, state: state) }
        _cancellationIntent = { intent in machine.cancellationIntent(for: intent) }
        _executor = { work in machine.executor(for: work) }
        _metadata = { work in machine.workMetadata(for: work) }
        _userIntents = { state in machine.userIntents(in: state) }
        _outcomes = { work in machine.outcomes(of: work) }
        _terminalOutcomes = { work in machine.terminalOutcomes(of: work) }
        invariants = machine.invariants
        liveness = machine.liveness
    }

    init(
        initialState: State,
        proofKey: @escaping @Sendable (State) -> AnyProofKey,
        reduce: @escaping @Sendable (inout State, Intent) -> [Work],
        shouldCancel: @escaping @Sendable (Work, Intent, State) -> Bool = { _, _, _ in false },
        cancellationIntent: @escaping @Sendable (Intent) -> Intent? = { _ in nil },
        executor: @escaping @Sendable (Work) -> Executor? = { _ in nil },
        metadata: @escaping @Sendable (Work) -> WorkMetadata = { WorkMetadata(describing: $0) },
        userIntents: @escaping @Sendable (State) -> [Intent] = { _ in [] },
        outcomes: @escaping @Sendable (Work) -> [Intent] = { _ in [] },
        terminalOutcomes: @escaping @Sendable (Work) -> [Intent] = { _ in [] },
        invariants: [Invariant<State>] = [],
        liveness: [Liveness<State>] = []
    ) {
        self.initialState = initialState
        _proofKey = proofKey
        _metadata = metadata
        _reduce = reduce
        _shouldCancel = shouldCancel
        _cancellationIntent = cancellationIntent
        _executor = executor
        _userIntents = userIntents
        _outcomes = outcomes
        _terminalOutcomes = terminalOutcomes
        self.invariants = invariants
        self.liveness = liveness
    }

    public func proofKey(for state: State) -> AnyProofKey {
        _proofKey(state)
    }

    public func reduce(_ state: inout State, intent: Intent) -> [Work] {
        _reduce(&state, intent)
    }

    public func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        _shouldCancel(work, intent, state)
    }

    public func cancellationIntent(for intent: Intent) -> Intent? {
        _cancellationIntent(intent)
    }

    public func executor(for work: Work) -> Executor {
        _executor(work) ?? .background(priority: nil)
    }

    func explicitExecutor(for work: Work) -> Executor? {
        _executor(work)
    }

    public func workMetadata(for work: Work) -> WorkMetadata {
        _metadata(work)
    }

    public func userIntents(in state: State) -> [Intent] {
        _userIntents(state)
    }

    public func outcomes(of work: Work) -> [Intent] {
        _outcomes(work)
    }

    public func terminalOutcomes(of work: Work) -> [Intent] {
        _terminalOutcomes(work)
    }
}

// MARK: - Scoping a Child StateMachine into a Parent Domain

/// A child `StateMachine` lifted into a parent `(ParentState, ParentIntent, ParentWork)` domain.
/// Preserves the child's reducer, work, cancellation rules, executor policy, verification intents/outcomes,
/// invariants, and liveness properties.
public struct ScopedStateMachine<
    Child: StateMachine,
    ParentState: Equatable & Sendable,
    ParentIntent: Hashable & Sendable,
    ParentWork: Hashable & Sendable
>: StateMachine {
    public typealias ProofKey = AnyProofKey

    public let initialState: ParentState
    private let _proofKey: @Sendable (ParentState) -> AnyProofKey
    private let child: Child
    private let statePath: WritableKeyPath<ParentState, Child.State> & Sendable
    private let intentLens: CaseLens<ParentIntent, Child.Intent>
    private let workLens: CaseLens<ParentWork, Child.Work>
    private let label: String

    public init(
        child: Child,
        initialParentState: ParentState,
        state statePath: WritableKeyPath<ParentState, Child.State> & Sendable,
        intent intentLens: CaseLens<ParentIntent, Child.Intent>,
        work workLens: CaseLens<ParentWork, Child.Work>,
        label: String? = nil
    ) where ParentState: Hashable {
        self.child = child
        initialState = initialParentState
        _proofKey = { AnyProofKey($0) }
        self.statePath = statePath
        self.intentLens = intentLens
        self.workLens = workLens
        self.label = label ?? String(describing: Child.self)
    }

    public init(
        child: Child,
        initialParentState: ParentState,
        proofKey: @escaping @Sendable (ParentState) -> some Hashable & Sendable,
        state statePath: WritableKeyPath<ParentState, Child.State> & Sendable,
        intent intentLens: CaseLens<ParentIntent, Child.Intent>,
        work workLens: CaseLens<ParentWork, Child.Work>,
        label: String? = nil
    ) {
        self.child = child
        initialState = initialParentState
        _proofKey = { AnyProofKey(proofKey($0)) }
        self.statePath = statePath
        self.intentLens = intentLens
        self.workLens = workLens
        self.label = label ?? String(describing: Child.self)
    }

    public func proofKey(for state: ParentState) -> AnyProofKey {
        _proofKey(state)
    }

    public func reduce(_ state: inout ParentState, intent: ParentIntent) -> [ParentWork] {
        guard let childIntent = intentLens.extract(intent) else { return [] }
        let childWork = child.reduce(&state[keyPath: statePath], intent: childIntent)
        return childWork.map(workLens.embed)
    }

    public func shouldCancel(_ work: ParentWork, on intent: ParentIntent, state: ParentState) -> Bool {
        guard let childWork = workLens.extract(work),
              let childIntent = intentLens.extract(intent) else {
            return false
        }
        return child.shouldCancel(childWork, on: childIntent, state: state[keyPath: statePath])
    }

    public func cancellationIntent(for intent: ParentIntent) -> ParentIntent? {
        guard let childIntent = intentLens.extract(intent),
              let childCancel = child.cancellationIntent(for: childIntent) else {
            return nil
        }
        return intentLens.embed(childCancel)
    }

    public func executor(for work: ParentWork) -> Executor {
        if let childWork = workLens.extract(work) {
            return child.executor(for: childWork)
        }
        return .background(priority: nil)
    }

    func explicitExecutor(for work: ParentWork) -> Executor? {
        guard let childWork = workLens.extract(work) else { return nil }
        return child.executor(for: childWork)
    }

    public func workMetadata(for work: ParentWork) -> WorkMetadata {
        guard let childWork = workLens.extract(work) else { return WorkMetadata(describing: work) }
        return child.workMetadata(for: childWork).namespaced("\(label)[\(statePath)]")
    }

    public func userIntents(in state: ParentState) -> [ParentIntent] {
        child.userIntents(in: state[keyPath: statePath]).map(intentLens.embed)
    }

    public func outcomes(of work: ParentWork) -> [ParentIntent] {
        guard let childWork = workLens.extract(work) else { return [] }
        return child.outcomes(of: childWork).map(intentLens.embed)
    }

    public func terminalOutcomes(of work: ParentWork) -> [ParentIntent] {
        guard let childWork = workLens.extract(work) else { return [] }
        return child.terminalOutcomes(of: childWork).map(intentLens.embed)
    }

    public var invariants: [Invariant<ParentState>] {
        let path = statePath
        let prefix = label
        return child.invariants.map { inv in
            Invariant("\(prefix).\(inv.name)") { parentState in
                inv.check(parentState[keyPath: path])
            }
        }
    }

    public var liveness: [Liveness<ParentState>] {
        let path = statePath
        let prefix = label
        return child.liveness.map { prop in
            switch prop {
            case .eventually(let name, let pred):
                .eventually("\(prefix).\(name)") { pred($0[keyPath: path]) }
            case .leadsTo(let name, let from, let to):
                .leadsTo(
                    "\(prefix).\(name)",
                    from: { from($0[keyPath: path]) },
                    to: { to($0[keyPath: path]) }
                )
            case .alwaysEventually(let name, let pred):
                .alwaysEventually("\(prefix).\(name)") { pred($0[keyPath: path]) }
            }
        }
    }
}

// MARK: - Inline Reducer Component (for Cross-Feature Coordination)

/// Lightweight reducer component for cross-feature glue logic inside `Compose { ... }`.
public struct Reduce<
    State: Equatable & Sendable,
    Intent: Hashable & Sendable,
    Work: Hashable & Sendable
>: Sendable {
    let body: @Sendable (inout State, Intent) -> [Work]

    public init(_ body: @escaping @Sendable (inout State, Intent) -> [Work]) {
        self.body = body
    }
}

// MARK: - Composite ProofKey (Auto-Lifted from Composed Children)

/// A `Hashable & Sendable` proof key assembled automatically from an optional parent projection
/// and the `proofKey(for:)` projections of composed child `StateMachine`s.
public struct CompositeProofKey: Hashable, Sendable, CustomStringConvertible {
    public struct ChildKey: Hashable, Sendable, CustomStringConvertible {
        public let label: String
        public let key: AnyProofKey

        public init(label: String, key: AnyProofKey) {
            self.label = label
            self.key = key
        }

        public var description: String {
            "\(label): \(key)"
        }
    }

    public let parent: AnyProofKey?
    public let children: [ChildKey]

    public init(parent: AnyProofKey? = nil, children: [ChildKey]) {
        self.parent = parent
        self.children = children
    }

    public var description: String {
        var parts: [String] = []
        if let parent {
            parts.append("parent: \(parent)")
        }
        parts.append(contentsOf: children.map(\.description))
        return "CompositeProofKey(\(parts.joined(separator: ", ")))"
    }

    static func from<State>(
        components: [StateMachineComponent<State, some Any, some Any>],
        state: State,
        parent: AnyProofKey? = nil
    ) -> Self {
        let childKeys = components.compactMap { component -> ChildKey? in
            guard let contribution = component.proofKeyContribution else { return nil }
            return ChildKey(label: contribution.label, key: contribution.project(state))
        }
        return Self(parent: parent, children: childKeys)
    }
}

// MARK: - Result Builder & Composed StateMachine

/// A composable component operating on `(State, Intent, Work)` used inside `Compose(initialState:) { ... }`
/// or ``ComposedStateMachine/body``.
public struct StateMachineComponent<
    State: Equatable & Sendable,
    Intent: Hashable & Sendable,
    Work: Hashable & Sendable
>: Sendable {
    let reduce: @Sendable (inout State, Intent) -> [Work]
    let shouldCancel: @Sendable (Work, Intent, State) -> Bool
    let cancellationIntent: @Sendable (Intent) -> Intent?
    let explicitExecutor: @Sendable (Work) -> Executor?
    /// Metadata for work this component owns, or `nil` when the work belongs to another component.
    let metadata: @Sendable (Work) -> WorkMetadata?
    /// Whether this work certainly belongs to this component, because its lens takes it.
    let owns: @Sendable (Work) -> Bool
    /// Whether this is a `Reduce` block, whose work belongs to no component.
    let isBlock: Bool
    let userIntents: @Sendable (State) -> [Intent]
    let outcomes: @Sendable (Work) -> [Intent]
    let terminalOutcomes: @Sendable (Work) -> [Intent]
    let invariants: [Invariant<State>]
    let liveness: [Liveness<State>]
    let proofKeyContribution: (label: String, project: @Sendable (State) -> AnyProofKey)?

    public init<M: StateMachine>(_ machine: M) where M.State == State, M.Intent == Intent, M.Work == Work {
        reduce = { state, intent in machine.reduce(&state, intent: intent) }
        shouldCancel = { work, intent, state in machine.shouldCancel(work, on: intent, state: state) }
        cancellationIntent = { intent in machine.cancellationIntent(for: intent) }
        explicitExecutor = { work in machine.executor(for: work) }
        metadata = { work in
            let described = machine.workMetadata(for: work)
            return described == .none ? nil : described
        }
        owns = { work in (machine as? any WorkOwner)?.owns(work) ?? false }
        isBlock = false
        userIntents = { state in machine.userIntents(in: state) }
        outcomes = { work in machine.outcomes(of: work) }
        terminalOutcomes = { work in machine.terminalOutcomes(of: work) }
        invariants = machine.invariants
        liveness = machine.liveness
        proofKeyContribution = (String(describing: M.self), { AnyProofKey(machine.proofKey(for: $0)) })
    }

    init(
        metadata: @escaping @Sendable (Work) -> WorkMetadata? = { _ in nil },
        reduce: @escaping @Sendable (inout State, Intent) -> [Work] = { _, _ in [] },
        shouldCancel: @escaping @Sendable (Work, Intent, State) -> Bool = { _, _, _ in false },
        cancellationIntent: @escaping @Sendable (Intent) -> Intent? = { _ in nil },
        explicitExecutor: @escaping @Sendable (Work) -> Executor? = { _ in nil },
        userIntents: @escaping @Sendable (State) -> [Intent] = { _ in [] },
        outcomes: @escaping @Sendable (Work) -> [Intent] = { _ in [] },
        terminalOutcomes: @escaping @Sendable (Work) -> [Intent] = { _ in [] },
        invariants: [Invariant<State>] = [],
        liveness: [Liveness<State>] = [],
        proofKeyContribution: (label: String, project: @Sendable (State) -> AnyProofKey)? = nil,
        isBlock: Bool = false
    ) {
        self.reduce = reduce
        self.isBlock = isBlock
        owns = { metadata($0) != nil }
        self.metadata = metadata
        self.shouldCancel = shouldCancel
        self.cancellationIntent = cancellationIntent
        self.explicitExecutor = explicitExecutor
        self.userIntents = userIntents
        self.outcomes = outcomes
        self.terminalOutcomes = terminalOutcomes
        self.invariants = invariants
        self.liveness = liveness
        self.proofKeyContribution = proofKeyContribution
    }
}

/// A machine that can tell which work is its own.
private protocol WorkOwner {
    func owns(_ work: Any) -> Bool
}

extension ScopedStateMachine: WorkOwner {
    fileprivate func owns(_ work: Any) -> Bool {
        (work as? ParentWork).flatMap(workLens.extract) != nil
    }
}

private extension Array {
    /// Whether `work` can come from a `Reduce` block: there is one, and no component says anything about the work.
    func mayStartItself<State, Intent, Work>(_ work: Work) -> Bool
        where Element == StateMachineComponent<State, Intent, Work> {
        contains(where: \.isBlock) && !contains {
            $0.owns(work) || !$0.outcomes(work).isEmpty || !$0.terminalOutcomes(work).isEmpty
        }
    }
}

/// Scopes a child `StateMachine` directly into a `StateMachineComponent` for use inside `Compose { ... }`.
public struct Scope<
    Child: StateMachine,
    ParentState: Equatable & Sendable,
    ParentIntent: Hashable & Sendable,
    ParentWork: Hashable & Sendable
>: Sendable {
    let component: StateMachineComponent<ParentState, ParentIntent, ParentWork>

    public init(
        state statePath: WritableKeyPath<ParentState, Child.State> & Sendable,
        intent intentLens: CaseLens<ParentIntent, Child.Intent>,
        work workLens: CaseLens<ParentWork, Child.Work>,
        label: String? = nil,
        _ child: Child
    ) {
        let prefix = label ?? String(describing: Child.self)
        let namespace = "\(prefix)[\(statePath)]"
        let liftedInvariants: [Invariant<ParentState>] = child.invariants.map { inv in
            Invariant("\(prefix).\(inv.name)") { inv.check($0[keyPath: statePath]) }
        }
        let liftedLiveness: [Liveness<ParentState>] = child.liveness.map { prop in
            switch prop {
            case .eventually(let n, let p):
                .eventually("\(prefix).\(n)") { p($0[keyPath: statePath]) }
            case .leadsTo(let n, let f, let t):
                .leadsTo(
                    "\(prefix).\(n)", from: { f($0[keyPath: statePath]) }, to: { t($0[keyPath: statePath]) }
                )
            case .alwaysEventually(let n, let p):
                .alwaysEventually("\(prefix).\(n)") { p($0[keyPath: statePath]) }
            }
        }
        component = StateMachineComponent(
            metadata: { parentWork in
                guard let cw = workLens.extract(parentWork) else { return nil }
                return child.workMetadata(for: cw).namespaced(namespace)
            },
            reduce: { parentState, parentIntent in
                guard let childIntent = intentLens.extract(parentIntent) else { return [] }
                return child.reduce(&parentState[keyPath: statePath], intent: childIntent).map(workLens.embed)
            },
            shouldCancel: { parentWork, parentIntent, parentState in
                guard let cw = workLens.extract(parentWork),
                      let ci = intentLens.extract(parentIntent) else { return false }
                return child.shouldCancel(cw, on: ci, state: parentState[keyPath: statePath])
            },
            cancellationIntent: { parentIntent in
                guard let ci = intentLens.extract(parentIntent),
                      let cancel = child.cancellationIntent(for: ci) else { return nil }
                return intentLens.embed(cancel)
            },
            explicitExecutor: { parentWork in
                guard let cw = workLens.extract(parentWork) else { return nil }
                return child.executor(for: cw)
            },
            userIntents: { parentState in
                child.userIntents(in: parentState[keyPath: statePath]).map(intentLens.embed)
            },
            outcomes: { parentWork in
                guard let cw = workLens.extract(parentWork) else { return [] }
                return child.outcomes(of: cw).map(intentLens.embed)
            },
            terminalOutcomes: { parentWork in
                guard let cw = workLens.extract(parentWork) else { return [] }
                return child.terminalOutcomes(of: cw).map(intentLens.embed)
            },
            invariants: liftedInvariants,
            liveness: liftedLiveness,
            proofKeyContribution: (prefix, { AnyProofKey(child.proofKey(for: $0[keyPath: statePath])) })
        )
    }

    /// Convenience initializer for synchronous child machines (`Work == Never`).
    public init(
        state statePath: WritableKeyPath<ParentState, Child.State> & Sendable,
        intent intentLens: CaseLens<ParentIntent, Child.Intent>,
        label: String? = nil,
        _ child: Child
    ) where Child.Work == Never {
        let prefix = label ?? String(describing: Child.self)
        let liftedInvariants: [Invariant<ParentState>] = child.invariants.map { inv in
            Invariant("\(prefix).\(inv.name)") { inv.check($0[keyPath: statePath]) }
        }
        let liftedLiveness: [Liveness<ParentState>] = child.liveness.map { prop in
            switch prop {
            case .eventually(let n, let p):
                .eventually("\(prefix).\(n)") { p($0[keyPath: statePath]) }
            case .leadsTo(let n, let f, let t):
                .leadsTo(
                    "\(prefix).\(n)", from: { f($0[keyPath: statePath]) }, to: { t($0[keyPath: statePath]) }
                )
            case .alwaysEventually(let n, let p):
                .alwaysEventually("\(prefix).\(n)") { p($0[keyPath: statePath]) }
            }
        }
        component = StateMachineComponent(
            reduce: { parentState, parentIntent in
                guard let childIntent = intentLens.extract(parentIntent) else { return [] }
                _ = child.reduce(&parentState[keyPath: statePath], intent: childIntent)
                return []
            },
            shouldCancel: { _, _, _ in false },
            cancellationIntent: { parentIntent in
                guard let ci = intentLens.extract(parentIntent),
                      let cancel = child.cancellationIntent(for: ci) else { return nil }
                return intentLens.embed(cancel)
            },
            explicitExecutor: { _ in nil },
            userIntents: { parentState in
                child.userIntents(in: parentState[keyPath: statePath]).map(intentLens.embed)
            },
            outcomes: { _ in [] },
            invariants: liftedInvariants,
            liveness: liftedLiveness,
            proofKeyContribution: (prefix, { AnyProofKey(child.proofKey(for: $0[keyPath: statePath])) })
        )
    }
}

@resultBuilder
public enum StateMachineBuilder<
    State: Equatable & Sendable,
    Intent: Hashable & Sendable,
    Work: Hashable & Sendable
> {
    public static func buildExpression(
        _ component: StateMachineComponent<State, Intent, Work>
    ) -> [StateMachineComponent<State, Intent, Work>] {
        [component]
    }

    public static func buildExpression<M: StateMachine>(
        _ machine: M
    ) -> [StateMachineComponent<State, Intent, Work>]
        where M.State == State, M.Intent == Intent, M.Work == Work {
        [StateMachineComponent(machine)]
    }

    public static func buildExpression(
        _ scope: Scope<some StateMachine, State, Intent, Work>
    ) -> [StateMachineComponent<State, Intent, Work>] {
        [scope.component]
    }

    public static func buildExpression(
        _ reducer: Reduce<State, Intent, Work>
    ) -> [StateMachineComponent<State, Intent, Work>] {
        [StateMachineComponent(reduce: reducer.body, isBlock: true)]
    }

    public static func buildBlock(
        _ parts: [StateMachineComponent<State, Intent, Work>]...
    ) -> [StateMachineComponent<State, Intent, Work>] {
        parts.flatMap(\.self)
    }

    public static func buildOptional(
        _ component: [StateMachineComponent<State, Intent, Work>]?
    ) -> [StateMachineComponent<State, Intent, Work>] {
        component ?? []
    }

    public static func buildEither(
        first component: [StateMachineComponent<State, Intent, Work>]
    ) -> [StateMachineComponent<State, Intent, Work>] {
        component
    }

    public static func buildEither(
        second component: [StateMachineComponent<State, Intent, Work>]
    ) -> [StateMachineComponent<State, Intent, Work>] {
        component
    }
}

/// Composes multiple child `StateMachine`s (`Scope(...)`) and cross-feature `Reduce` blocks
/// into a single unified `StateMachine` that works identically in `ViewModel` and `.verify()`.
public struct Compose<
    State: Equatable & Sendable,
    Intent: Hashable & Sendable,
    Work: Hashable & Sendable
>: StateMachine {
    public typealias ProofKey = AnyProofKey

    public let initialState: State
    private let _proofKey: @Sendable (State) -> AnyProofKey
    private let components: [StateMachineComponent<State, Intent, Work>]

    public init(
        initialState: State,
        @StateMachineBuilder<State, Intent, Work> _ build: () -> [StateMachineComponent<State, Intent, Work>]
    ) where State: Hashable {
        self.initialState = initialState
        _proofKey = { AnyProofKey($0) }
        components = build()
    }

    /// Composes child machines into a parent whose `State` is `Equatable & Sendable` (not necessarily
    /// `Hashable`) using an explicit `proofKey` projection for state-space deduplication.
    public init(
        initialState: State,
        proofKey: @escaping @Sendable (State) -> some Hashable & Sendable,
        @StateMachineBuilder<State, Intent, Work> _ build: () -> [StateMachineComponent<State, Intent, Work>]
    ) {
        self.initialState = initialState
        _proofKey = { AnyProofKey(proofKey($0)) }
        components = build()
    }

    /// Composes child machines and automatically combines `parentProofKey(state)` with every child
    /// component's `proofKey(for:)` projection into a ``CompositeProofKey`` — no manual wiring of
    /// child `proofKey(for:)` calls needed.
    public init(
        initialState: State,
        parentProofKey: @escaping @Sendable (State) -> some Hashable & Sendable,
        @StateMachineBuilder<State, Intent, Work> _ build: () -> [StateMachineComponent<State, Intent, Work>]
    ) {
        let built = build()
        self.initialState = initialState
        components = built
        _proofKey = { state in
            AnyProofKey(
                CompositeProofKey.from(
                    components: built,
                    state: state,
                    parent: AnyProofKey(parentProofKey(state))
                )
            )
        }
    }

    /// Composes child machines whose `ParentState` holds only the scoped child states (no extra
    /// parent control fields), automatically projecting each child's `proofKey(for:)` into a
    /// ``CompositeProofKey``.
    public static func autoProjected(
        initialState: State,
        @StateMachineBuilder<State, Intent, Work> _ build: () -> [StateMachineComponent<State, Intent, Work>]
    ) -> Self {
        let built = build()
        return Self(initialState: initialState, components: built) { state in
            AnyProofKey(CompositeProofKey.from(components: built, state: state))
        }
    }

    private init(
        initialState: State,
        components: [StateMachineComponent<State, Intent, Work>],
        proofKey: @escaping @Sendable (State) -> AnyProofKey
    ) {
        self.initialState = initialState
        self.components = components
        _proofKey = proofKey
    }

    public func proofKey(for state: State) -> AnyProofKey {
        _proofKey(state)
    }

    public func reduce(_ state: inout State, intent: Intent) -> [Work] {
        var allWork: [Work] = []
        for component in components {
            allWork.append(contentsOf: component.reduce(&state, intent))
        }
        return allWork
    }

    public func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        components.contains { $0.shouldCancel(work, intent, state) }
    }

    public func cancellationIntent(for intent: Intent) -> Intent? {
        for component in components {
            if let cancel = component.cancellationIntent(intent) {
                return cancel
            }
        }
        return nil
    }

    public func executor(for work: Work) -> Executor {
        for component in components {
            if let exec = component.explicitExecutor(work) {
                return exec
            }
        }
        return .background(priority: nil)
    }

    public func workMetadata(for work: Work) -> WorkMetadata {
        for component in components {
            if let described = component.metadata(work) {
                return described
            }
        }
        return WorkMetadata(describing: work)
    }

    public func userIntents(in state: State) -> [Intent] {
        var seen: Set<Intent> = []
        var result: [Intent] = []
        for component in components {
            for intent in component.userIntents(state) where seen.insert(intent).inserted {
                result.append(intent)
            }
        }
        return result
    }

    public func outcomes(of work: Work) -> [Intent] {
        var seen: Set<Intent> = []
        var result: [Intent] = []
        for component in components {
            for intent in component.outcomes(work) where seen.insert(intent).inserted {
                result.append(intent)
            }
        }
        // What a `Reduce` block starts belongs to no component, and describes itself.
        if components.mayStartItself(work) {
            return (work as? any SelfDescribingWork)?.outcomes(as: Intent.self) ?? []
        }
        return result
    }

    public func terminalOutcomes(of work: Work) -> [Intent] {
        var seen: Set<Intent> = []
        var result: [Intent] = []
        for component in components {
            for intent in component.terminalOutcomes(work) where seen.insert(intent).inserted {
                result.append(intent)
            }
        }
        // What a `Reduce` block starts belongs to no component, and describes itself.
        if components.mayStartItself(work) {
            return (work as? any SelfDescribingWork)?.terminalOutcomes(as: Intent.self) ?? []
        }
        return result
    }

    public var invariants: [Invariant<State>] {
        components.flatMap(\.invariants)
    }

    public var liveness: [Liveness<State>] {
        components.flatMap(\.liveness)
    }
}

// MARK: - Declarative `body`-Style ComposedStateMachine

/// Declarative `body`-style composite `StateMachine` (analogous to TCA's `@Reducer var body`),
/// letting you declare child `Scope`, `IfPresent`, `IfCase`, `ForEachChild`, `ForEachStack`, and
/// `Reduce` blocks directly as a computed `body` property.
public protocol ComposedStateMachine: StateMachine {
    @StateMachineBuilder<State, Intent, Work>
    var body: [StateMachineComponent<State, Intent, Work>] { get }
}

public extension ComposedStateMachine {
    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        var allWork: [Work] = []
        for component in body {
            allWork.append(contentsOf: component.reduce(&state, intent))
        }
        return allWork
    }

    func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        body.contains { $0.shouldCancel(work, intent, state) }
    }

    func cancellationIntent(for intent: Intent) -> Intent? {
        for component in body {
            if let cancel = component.cancellationIntent(intent) {
                return cancel
            }
        }
        return nil
    }

    func executor(for work: Work) -> Executor {
        for component in body {
            if let exec = component.explicitExecutor(work) {
                return exec
            }
        }
        return .background(priority: nil)
    }

    func workMetadata(for work: Work) -> WorkMetadata {
        for component in body {
            if let described = component.metadata(work) {
                return described
            }
        }
        return WorkMetadata(describing: work)
    }

    func userIntents(in state: State) -> [Intent] {
        var seen: Set<Intent> = []
        var result: [Intent] = []
        for component in body {
            for intent in component.userIntents(state) where seen.insert(intent).inserted {
                result.append(intent)
            }
        }
        return result
    }

    func outcomes(of work: Work) -> [Intent] {
        var seen: Set<Intent> = []
        var result: [Intent] = []
        for component in body {
            for intent in component.outcomes(work) where seen.insert(intent).inserted {
                result.append(intent)
            }
        }
        // What a `Reduce` block starts belongs to no component, and describes itself.
        if body.mayStartItself(work) {
            return (work as? any SelfDescribingWork)?.outcomes(as: Intent.self) ?? []
        }
        return result
    }

    func terminalOutcomes(of work: Work) -> [Intent] {
        var seen: Set<Intent> = []
        var result: [Intent] = []
        for component in body {
            for intent in component.terminalOutcomes(work) where seen.insert(intent).inserted {
                result.append(intent)
            }
        }
        // What a `Reduce` block starts belongs to no component, and describes itself.
        if body.mayStartItself(work) {
            return (work as? any SelfDescribingWork)?.terminalOutcomes(as: Intent.self) ?? []
        }
        return result
    }

    var invariants: [Invariant<State>] {
        body.flatMap(\.invariants)
    }

    var liveness: [Liveness<State>] {
        body.flatMap(\.liveness)
    }
}

public extension ComposedStateMachine where ProofKey == CompositeProofKey {
    func proofKey(for state: State) -> CompositeProofKey {
        CompositeProofKey.from(components: body, state: state)
    }
}

// MARK: - Fluent Modifiers on Any StateMachine

public extension StateMachine {
    /// Attaches an additional safety `Invariant` to this `StateMachine`.
    func invariant(
        _ name: String,
        _ check: @escaping @Sendable (State) -> Bool
    ) -> AnyStateMachine<State, Intent, Work> {
        AnyStateMachine(
            initialState: initialState,
            proofKey: { AnyProofKey(self.proofKey(for: $0)) },
            reduce: { s, i in self.reduce(&s, intent: i) },
            shouldCancel: { w, i, s in self.shouldCancel(w, on: i, state: s) },
            cancellationIntent: { i in self.cancellationIntent(for: i) },
            executor: { w in self.executor(for: w) },
            metadata: { w in self.workMetadata(for: w) },
            userIntents: { s in self.userIntents(in: s) },
            outcomes: { w in self.outcomes(of: w) },
            terminalOutcomes: { w in self.terminalOutcomes(of: w) },
            invariants: invariants + [Invariant(name, check)],
            liveness: liveness
        )
    }

    /// Attaches an additional `Liveness` temporal property to this `StateMachine`.
    func liveness(_ property: Liveness<State>) -> AnyStateMachine<State, Intent, Work> {
        AnyStateMachine(
            initialState: initialState,
            proofKey: { AnyProofKey(self.proofKey(for: $0)) },
            reduce: { s, i in self.reduce(&s, intent: i) },
            shouldCancel: { w, i, s in self.shouldCancel(w, on: i, state: s) },
            cancellationIntent: { i in self.cancellationIntent(for: i) },
            executor: { w in self.executor(for: w) },
            metadata: { w in self.workMetadata(for: w) },
            userIntents: { s in self.userIntents(in: s) },
            outcomes: { w in self.outcomes(of: w) },
            terminalOutcomes: { w in self.terminalOutcomes(of: w) },
            invariants: invariants,
            liveness: liveness + [property]
        )
    }

    /// Attaches an additional cross-feature cancellation rule (OR'd with existing `shouldCancel`).
    func cancelling(
        _ rule: @escaping @Sendable (Work, Intent, State) -> Bool
    ) -> AnyStateMachine<State, Intent, Work> {
        AnyStateMachine(
            initialState: initialState,
            proofKey: { AnyProofKey(self.proofKey(for: $0)) },
            reduce: { s, i in self.reduce(&s, intent: i) },
            shouldCancel: { w, i, s in self.shouldCancel(w, on: i, state: s) || rule(w, i, s) },
            cancellationIntent: { i in self.cancellationIntent(for: i) },
            executor: { w in self.executor(for: w) },
            metadata: { w in self.workMetadata(for: w) },
            userIntents: { s in self.userIntents(in: s) },
            outcomes: { w in self.outcomes(of: w) },
            terminalOutcomes: { w in self.terminalOutcomes(of: w) },
            invariants: invariants,
            liveness: liveness
        )
    }
}

// MARK: - ExecutableStateMachine Child Composition Helpers

public extension ExecutableStateMachine {
    /// Runs this child's `reduce` on `state` and lifts every returned `AsyncWork` into a parent
    /// `(ParentOperation, ParentIntent)` domain.
    func reduceMapped<ParentOperation: Hashable & Sendable, ParentIntent: Hashable & Sendable>(
        _ state: inout State,
        intent: Intent,
        operation transformOperation: (Operation) -> ParentOperation,
        intent transformIntent: (Intent) -> ParentIntent,
        cancelGroupPrefix: String? = nil
    ) -> [AsyncWork<ParentOperation, ParentIntent>] {
        reduce(&state, intent: intent).map { work in
            work.map(
                operation: transformOperation,
                intent: transformIntent,
                cancelGroupPrefix: cancelGroupPrefix
            )
        }
    }

    /// Runs this child's `reduce` when `state` is non-`nil` and lifts returned `AsyncWork` into the
    /// parent domain. Returns `[]` when `state` is `nil`.
    func reduceOptional<ParentOperation: Hashable & Sendable, ParentIntent: Hashable & Sendable>(
        _ state: inout State?,
        intent: Intent,
        operation transformOperation: (Operation) -> ParentOperation,
        intent transformIntent: (Intent) -> ParentIntent,
        cancelGroupPrefix: String? = nil
    ) -> [AsyncWork<ParentOperation, ParentIntent>] {
        guard var unwrapped = state else { return [] }
        let work = reduceMapped(
            &unwrapped,
            intent: intent,
            operation: transformOperation,
            intent: transformIntent,
            cancelGroupPrefix: cancelGroupPrefix
        )
        state = unwrapped
        return work
    }

    /// Evaluates this child's `shouldCancel` for a parent `AsyncWork` item whose `operation` belongs
    /// to this child, stripping `cancelGroupPrefix` if present.
    ///
    /// The child receives its operation, executor, cancel group and debounce. It does not receive the
    /// work's declared outcomes, because parent intents cannot be mapped back: the work's `kind` is
    /// `.fireAndForget`, `.dynamic` or `.dynamicStream`. A child `shouldCancel` must therefore decide
    /// from the operation and cancel group, not from `kind` or `autoOutcomes`.
    func shouldCancelMapped(
        _ parentWork: AsyncWork<some Hashable & Sendable, some Hashable & Sendable>,
        childOperation: Operation,
        on childIntent: Intent,
        state: State,
        cancelGroupPrefix: String? = nil
    ) -> Bool {
        let strippedGroup: String? = if let prefix = cancelGroupPrefix, let group = parentWork.cancelGroup {
            group.hasPrefix("\(prefix).") ? String(group.dropFirst(prefix.count + 1)) : group
        } else {
            parentWork.cancelGroup
        }
        let childKind: AsyncWork<Operation, Intent>.Kind = if case .fireAndForget = parentWork.kind {
            .fireAndForget
        } else if parentWork.isStreaming {
            .dynamicStream
        } else {
            .dynamic
        }
        let reconstructed = AsyncWork<Operation, Intent>(
            operation: childOperation,
            kind: childKind,
            executor: parentWork.executor,
            cancelGroup: strippedGroup,
            cancelsPreviousInGroup: parentWork.cancelsPreviousInGroup,
            debounceDuration: parentWork.debounceDuration
        )
        return shouldCancel(reconstructed, on: childIntent, state: state)
    }

    /// Executes `operation` on this child and maps any returned `Intent` into `ParentIntent`.
    func executeMapped<ParentIntent: Hashable & Sendable>(
        _ operation: Operation,
        intent transformIntent: (Intent) -> ParentIntent
    ) async -> ParentIntent? {
        await execute(operation).map(transformIntent)
    }

    /// Streams `operation` on this child, mapping emitted and terminal intents into `send`.
    func streamMapped<ParentIntent: Hashable & Sendable>(
        _ operation: Operation,
        send: IntentSink<ParentIntent>,
        intent transformIntent: @escaping @Sendable (Intent) -> ParentIntent
    ) async throws {
        try await stream(operation, send: send.map(transformIntent))
    }

    /// Executes a `@MainActor` `operation` on this child and maps any returned `Intent` into `ParentIntent`.
    @MainActor
    func executeOnMainActorMapped<ParentIntent: Hashable & Sendable>(
        _ operation: Operation,
        intent transformIntent: (Intent) -> ParentIntent
    ) async -> ParentIntent? {
        await executeOnMainActor(operation).map(transformIntent)
    }

    /// Runs `child`'s delegating `reduce(_:intent:events:)` on `state`, lifting every returned
    /// `AsyncWork` into this parent's `(Operation, Intent)` domain and returning both the mapped
    /// work and any emitted child delegate events.
    func reduceDelegating<Child: ExecutableStateMachine & DelegatingStateMachine>(
        _ child: Child,
        state: inout Child.State,
        intent: Child.Intent,
        operation transformOperation: (Child.Operation) -> Operation,
        intent transformIntent: (Child.Intent) -> Intent,
        cancelGroupPrefix: String? = nil
    ) -> (work: [Work], delegates: [Child.Delegate]) {
        child.reduceDelegating(
            &state,
            intent: intent,
            operation: transformOperation,
            intent: transformIntent,
            cancelGroupPrefix: cancelGroupPrefix
        )
    }

    /// Runs `child`'s delegating `reduce(_:intent:events:)` when `state` is non-`nil`, lifting
    /// returned `AsyncWork` into this parent's `(Operation, Intent)` domain and returning any
    /// emitted child delegate events. Returns `([], [])` when `state` is `nil`.
    func reduceOptionalDelegating<Child: ExecutableStateMachine & DelegatingStateMachine>(
        _ child: Child,
        state: inout Child.State?,
        intent: Child.Intent,
        operation transformOperation: (Child.Operation) -> Operation,
        intent transformIntent: (Child.Intent) -> Intent,
        cancelGroupPrefix: String? = nil
    ) -> (work: [Work], delegates: [Child.Delegate]) {
        child.reduceOptionalDelegating(
            &state,
            intent: intent,
            operation: transformOperation,
            intent: transformIntent,
            cancelGroupPrefix: cancelGroupPrefix
        )
    }
}

public extension ExecutableStateMachine where Self: DelegatingStateMachine {
    /// Runs this child's delegating `reduce(_:intent:events:)` on `state`, lifting every returned
    /// `AsyncWork` into a parent `(ParentOperation, ParentIntent)` domain and returning both the
    /// mapped work and any emitted delegate events.
    func reduceDelegating<ParentOperation: Hashable & Sendable, ParentIntent: Hashable & Sendable>(
        _ state: inout State,
        intent: Intent,
        operation transformOperation: (Operation) -> ParentOperation,
        intent transformIntent: (Intent) -> ParentIntent,
        cancelGroupPrefix: String? = nil
    ) -> (work: [AsyncWork<ParentOperation, ParentIntent>], delegates: [Delegate]) {
        var delegates: [Delegate] = []
        let mappedWork = reduce(&state, intent: intent, events: &delegates).map { work in
            work.map(
                operation: transformOperation,
                intent: transformIntent,
                cancelGroupPrefix: cancelGroupPrefix
            )
        }
        return (work: mappedWork, delegates: delegates)
    }

    /// Runs this child's delegating `reduce(_:intent:events:)` when `state` is non-`nil`, lifting
    /// returned `AsyncWork` into the parent domain and returning any emitted delegate events.
    /// Returns `([], [])` when `state` is `nil`.
    func reduceOptionalDelegating<ParentOperation: Hashable & Sendable, ParentIntent: Hashable & Sendable>(
        _ state: inout State?,
        intent: Intent,
        operation transformOperation: (Operation) -> ParentOperation,
        intent transformIntent: (Intent) -> ParentIntent,
        cancelGroupPrefix: String? = nil
    ) -> (work: [AsyncWork<ParentOperation, ParentIntent>], delegates: [Delegate]) {
        guard var unwrapped = state else { return ([], []) }
        let result = reduceDelegating(
            &unwrapped,
            intent: intent,
            operation: transformOperation,
            intent: transformIntent,
            cancelGroupPrefix: cancelGroupPrefix
        )
        state = unwrapped
        return result
    }
}
