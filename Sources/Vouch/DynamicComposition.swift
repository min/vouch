import Foundation

// MARK: - Optional Child Composition (`IfPresent`)

/// Composes an optional child `StateMachine` (`Child.State?`) into a parent feature inside `Compose { ... }`.
///
/// - When the child state is non-nil, child intents are forwarded to `child.reduce`.
/// - When the child state is `nil`, any stray child intents are safely ignored.
/// - **Automatic cancel-on-dismiss:** Whenever the parent transitions the child state to `nil`,
///   all in-flight `Child.Work` items are automatically cancelled (in both live `ViewModel` and `VouchTesting`).
/// - Child invariants are lifted and checked whenever the child state is present.
public struct IfPresent<
    Child: StateMachine,
    ParentState: Equatable & Sendable,
    ParentIntent: Hashable & Sendable,
    ParentWork: Hashable & Sendable
>: Sendable {
    let component: StateMachineComponent<ParentState, ParentIntent, ParentWork>

    public init(
        state statePath: WritableKeyPath<ParentState, Child.State?> & Sendable,
        intent intentLens: CaseLens<ParentIntent, Child.Intent>,
        work workLens: CaseLens<ParentWork, Child.Work>,
        label: String? = nil,
        _ child: Child
    ) {
        let prefix = label ?? String(describing: Child.self)
        let liftedInvariants: [Invariant<ParentState>] = child.invariants.map { inv in
            Invariant("\(prefix).\(inv.name)") { parentState in
                guard let childState = parentState[keyPath: statePath] else { return true }
                return inv.check(childState)
            }
        }

        let liftedLiveness: [Liveness<ParentState>] = liftOptionalLiveness(
            child.liveness, prefix: prefix
        ) { parentState in
            parentState[keyPath: statePath]
        }
        let namespace = "\(prefix)[\(statePath)]"

        component = StateMachineComponent(
            metadata: { parentWork in
                guard let childWork = workLens.extract(parentWork) else { return nil }
                return child.workMetadata(for: childWork).namespaced(namespace)
            },
            reduce: { parentState, parentIntent in
                guard let childIntent = intentLens.extract(parentIntent),
                      var childState = parentState[keyPath: statePath] else {
                    return []
                }
                let spawned = child.reduce(&childState, intent: childIntent).map(workLens.embed)
                parentState[keyPath: statePath] = childState
                return spawned
            },
            shouldCancel: { parentWork, parentIntent, parentState in
                guard let childWork = workLens.extract(parentWork) else { return false }
                // Dismissing the optional child automatically cancels all of its in-flight work.
                guard let childState = parentState[keyPath: statePath] else { return true }
                guard let childIntent = intentLens.extract(parentIntent) else { return false }
                return child.shouldCancel(childWork, on: childIntent, state: childState)
            },
            cancellationIntent: { parentIntent in
                guard let childIntent = intentLens.extract(parentIntent),
                      let cancel = child.cancellationIntent(for: childIntent) else {
                    return nil
                }
                return intentLens.embed(cancel)
            },
            explicitExecutor: { parentWork in
                guard let childWork = workLens.extract(parentWork) else { return nil }
                return child.executor(for: childWork)
            },
            userIntents: { parentState in
                guard let childState = parentState[keyPath: statePath] else { return [] }
                return child.userIntents(in: childState).map(intentLens.embed)
            },
            outcomes: { parentWork in
                guard let childWork = workLens.extract(parentWork) else { return [] }
                return child.outcomes(of: childWork).map(intentLens.embed)
            },
            terminalOutcomes: { parentWork in
                guard let childWork = workLens.extract(parentWork) else { return [] }
                return child.terminalOutcomes(of: childWork).map(intentLens.embed)
            },
            invariants: liftedInvariants,
            liveness: liftedLiveness,
            proofKeyContribution: (prefix, { parentState in
                AnyProofKey(parentState[keyPath: statePath].map { child.proofKey(for: $0) })
            })
        )
    }

    /// Convenience initializer for synchronous optional child machines (`Work == Never`).
    public init(
        state statePath: WritableKeyPath<ParentState, Child.State?> & Sendable,
        intent intentLens: CaseLens<ParentIntent, Child.Intent>,
        label: String? = nil,
        _ child: Child
    ) where Child.Work == Never {
        let prefix = label ?? String(describing: Child.self)
        let liftedInvariants: [Invariant<ParentState>] = child.invariants.map { inv in
            Invariant("\(prefix).\(inv.name)") { parentState in
                guard let childState = parentState[keyPath: statePath] else { return true }
                return inv.check(childState)
            }
        }
        let liftedLiveness: [Liveness<ParentState>] = liftOptionalLiveness(
            child.liveness, prefix: prefix
        ) { parentState in
            parentState[keyPath: statePath]
        }

        component = StateMachineComponent(
            reduce: { parentState, parentIntent in
                guard let childIntent = intentLens.extract(parentIntent),
                      var childState = parentState[keyPath: statePath] else {
                    return []
                }
                _ = child.reduce(&childState, intent: childIntent)
                parentState[keyPath: statePath] = childState
                return []
            },
            shouldCancel: { _, _, _ in false },
            cancellationIntent: { parentIntent in
                guard let childIntent = intentLens.extract(parentIntent),
                      let cancel = child.cancellationIntent(for: childIntent) else {
                    return nil
                }
                return intentLens.embed(cancel)
            },
            explicitExecutor: { _ in nil },
            userIntents: { parentState in
                guard let childState = parentState[keyPath: statePath] else { return [] }
                return child.userIntents(in: childState).map(intentLens.embed)
            },
            outcomes: { _ in [] },
            invariants: liftedInvariants,
            liveness: liftedLiveness,
            proofKeyContribution: (prefix, { parentState in
                AnyProofKey(parentState[keyPath: statePath].map { child.proofKey(for: $0) })
            })
        )
    }
}

// MARK: - Enum Case Child Composition (`IfCase`)

/// Composes one case of an enum destination `State` (e.g. `Destination.detail(Detail.State)`)
/// inside a parent `Compose { ... }` block.
///
/// - Forwards child intents only while the parent's destination matches `caseLens`.
/// - **Automatic cancel-on-switch:** Whenever the parent switches to another case (or dismisses),
///   all in-flight `Child.Work` for this case is automatically cancelled.
public struct IfCase<
    Child: StateMachine,
    ParentState: Equatable & Sendable,
    ParentIntent: Hashable & Sendable,
    ParentWork: Hashable & Sendable
>: Sendable {
    let component: StateMachineComponent<ParentState, ParentIntent, ParentWork>

    public init<EnumState: Equatable & Sendable>(
        state enumPath: WritableKeyPath<ParentState, EnumState> & Sendable,
        case stateLens: CaseLens<EnumState, Child.State>,
        intent intentLens: CaseLens<ParentIntent, Child.Intent>,
        work workLens: CaseLens<ParentWork, Child.Work>,
        label: String? = nil,
        _ child: Child
    ) {
        let prefix = label ?? String(describing: Child.self)
        let liftedInvariants: [Invariant<ParentState>] = child.invariants.map { inv in
            Invariant("\(prefix).\(inv.name)") { parentState in
                guard let childState = stateLens.extract(parentState[keyPath: enumPath]) else { return true }
                return inv.check(childState)
            }
        }

        let liftedLiveness: [Liveness<ParentState>] = liftOptionalLiveness(
            child.liveness, prefix: prefix
        ) { parentState in
            stateLens.extract(parentState[keyPath: enumPath])
        }
        let namespace = "\(prefix)[\(enumPath)]"

        component = StateMachineComponent(
            metadata: { parentWork in
                guard let childWork = workLens.extract(parentWork) else { return nil }
                return child.workMetadata(for: childWork).namespaced(namespace)
            },
            reduce: { parentState, parentIntent in
                guard let childIntent = intentLens.extract(parentIntent),
                      var childState = stateLens.extract(parentState[keyPath: enumPath]) else {
                    return []
                }
                let spawned = child.reduce(&childState, intent: childIntent).map(workLens.embed)
                parentState[keyPath: enumPath] = stateLens.embed(childState)
                return spawned
            },
            shouldCancel: { parentWork, parentIntent, parentState in
                guard let childWork = workLens.extract(parentWork) else { return false }
                guard let childState = stateLens.extract(parentState[keyPath: enumPath]) else { return true }
                guard let childIntent = intentLens.extract(parentIntent) else { return false }
                return child.shouldCancel(childWork, on: childIntent, state: childState)
            },
            cancellationIntent: { parentIntent in
                guard let childIntent = intentLens.extract(parentIntent),
                      let cancel = child.cancellationIntent(for: childIntent) else {
                    return nil
                }
                return intentLens.embed(cancel)
            },
            explicitExecutor: { parentWork in
                guard let childWork = workLens.extract(parentWork) else { return nil }
                return child.executor(for: childWork)
            },
            userIntents: { parentState in
                guard let childState = stateLens.extract(parentState[keyPath: enumPath]) else { return [] }
                return child.userIntents(in: childState).map(intentLens.embed)
            },
            outcomes: { parentWork in
                guard let childWork = workLens.extract(parentWork) else { return [] }
                return child.outcomes(of: childWork).map(intentLens.embed)
            },
            terminalOutcomes: { parentWork in
                guard let childWork = workLens.extract(parentWork) else { return [] }
                return child.terminalOutcomes(of: childWork).map(intentLens.embed)
            },
            invariants: liftedInvariants,
            liveness: liftedLiveness,
            proofKeyContribution: (prefix, { parentState in
                AnyProofKey(stateLens.extract(parentState[keyPath: enumPath]).map { child.proofKey(for: $0) })
            })
        )
    }

    /// Convenience initializer when the destination property on `ParentState` is itself optional (`EnumState?`).
    public init<EnumState: Equatable & Sendable>(
        state enumPath: WritableKeyPath<ParentState, EnumState?> & Sendable,
        case stateLens: CaseLens<EnumState, Child.State>,
        intent intentLens: CaseLens<ParentIntent, Child.Intent>,
        work workLens: CaseLens<ParentWork, Child.Work>,
        label: String? = nil,
        _ child: Child
    ) {
        let prefix = label ?? String(describing: Child.self)
        let liftedInvariants: [Invariant<ParentState>] = child.invariants.map { inv in
            Invariant("\(prefix).\(inv.name)") { parentState in
                guard let enumVal = parentState[keyPath: enumPath],
                      let childState = stateLens.extract(enumVal) else { return true }
                return inv.check(childState)
            }
        }
        let liftedLiveness: [Liveness<ParentState>] = liftOptionalLiveness(
            child.liveness, prefix: prefix
        ) { parentState in
            parentState[keyPath: enumPath].flatMap(stateLens.extract)
        }
        let namespace = "\(prefix)[\(enumPath)]"

        component = StateMachineComponent(
            metadata: { parentWork in
                guard let childWork = workLens.extract(parentWork) else { return nil }
                return child.workMetadata(for: childWork).namespaced(namespace)
            },
            reduce: { parentState, parentIntent in
                guard let childIntent = intentLens.extract(parentIntent),
                      let enumVal = parentState[keyPath: enumPath],
                      var childState = stateLens.extract(enumVal) else {
                    return []
                }
                let spawned = child.reduce(&childState, intent: childIntent).map(workLens.embed)
                parentState[keyPath: enumPath] = stateLens.embed(childState)
                return spawned
            },
            shouldCancel: { parentWork, parentIntent, parentState in
                guard let childWork = workLens.extract(parentWork) else { return false }
                guard let enumVal = parentState[keyPath: enumPath],
                      let childState = stateLens.extract(enumVal) else { return true }
                guard let childIntent = intentLens.extract(parentIntent) else { return false }
                return child.shouldCancel(childWork, on: childIntent, state: childState)
            },
            cancellationIntent: { parentIntent in
                guard let childIntent = intentLens.extract(parentIntent),
                      let cancel = child.cancellationIntent(for: childIntent) else {
                    return nil
                }
                return intentLens.embed(cancel)
            },
            explicitExecutor: { parentWork in
                guard let childWork = workLens.extract(parentWork) else { return nil }
                return child.executor(for: childWork)
            },
            userIntents: { parentState in
                guard let enumVal = parentState[keyPath: enumPath],
                      let childState = stateLens.extract(enumVal) else { return [] }
                return child.userIntents(in: childState).map(intentLens.embed)
            },
            outcomes: { parentWork in
                guard let childWork = workLens.extract(parentWork) else { return [] }
                return child.outcomes(of: childWork).map(intentLens.embed)
            },
            terminalOutcomes: { parentWork in
                guard let childWork = workLens.extract(parentWork) else { return [] }
                return child.terminalOutcomes(of: childWork).map(intentLens.embed)
            },
            invariants: liftedInvariants,
            liveness: liftedLiveness,
            proofKeyContribution: (prefix, { parentState in
                AnyProofKey(
                    parentState[keyPath: enumPath]
                        .flatMap(stateLens.extract)
                        .map { child.proofKey(for: $0) }
                )
            })
        )
    }
}

// MARK: - Collection Child Composition (`ForEachChild`)

/// Composes a dynamic collection of identifiable child `StateMachine`s (`IdentifiedList<Child.State>`)
/// inside a parent `Compose { ... }` block.
///
/// - Routes keyed `(Child.State.ID, Child.Intent)` intents to the element with matching ID.
/// - **Automatic cancel-on-remove:** Removing an element from the `IdentifiedList` automatically
///   cancels all in-flight work tagged with that element's ID.
/// - Lifts child invariants to hold for every element currently in the list.
public struct ForEachChild<
    Child: StateMachine,
    ParentState: Equatable & Sendable,
    ParentIntent: Hashable & Sendable,
    ParentWork: Hashable & Sendable
>: Sendable where Child.State: Identifiable & Hashable, Child.State.ID: Hashable & Sendable {
    public typealias ElementID = Child.State.ID

    let component: StateMachineComponent<ParentState, ParentIntent, ParentWork>

    public init(
        state listPath: WritableKeyPath<ParentState, IdentifiedList<Child.State>> & Sendable,
        intent intentLens: CaseLens<ParentIntent, (ElementID, Child.Intent)>,
        work workLens: CaseLens<ParentWork, (ElementID, Child.Work)>,
        label: String? = nil,
        _ child: Child
    ) {
        let prefix = label ?? String(describing: Child.self)
        let liftedInvariants: [Invariant<ParentState>] = child.invariants.map { inv in
            Invariant("\(prefix).\(inv.name)") { parentState in
                parentState[keyPath: listPath].allSatisfy { element in inv.check(element) }
            }
        }
        let liftedLiveness: [Liveness<ParentState>] = liftCollectionLiveness(
            child.liveness, prefix: prefix
        ) { parentState in
            Array(parentState[keyPath: listPath])
        }
        let namespace = "\(prefix)[\(listPath)]"

        component = StateMachineComponent(
            metadata: { parentWork in
                guard let (id, childWork) = workLens.extract(parentWork) else { return nil }
                // Each element gets its own group, so one row's debounce never cancels another row's.
                return child.workMetadata(for: childWork).namespaced("\(namespace)[\(id)]")
            },
            reduce: { parentState, parentIntent in
                guard let (id, childIntent) = intentLens.extract(parentIntent),
                      var element = parentState[keyPath: listPath][id: id] else {
                    return []
                }
                let spawned = child.reduce(&element, intent: childIntent).map { work in
                    workLens.embed((id, work))
                }
                parentState[keyPath: listPath][id: id] = element
                return spawned
            },
            shouldCancel: { parentWork, parentIntent, parentState in
                guard let (workID, childWork) = workLens.extract(parentWork) else { return false }
                // Removing an element from the list cancels all of its in-flight work.
                guard let element = parentState[keyPath: listPath][id: workID] else { return true }
                guard let (intentID, childIntent) = intentLens.extract(parentIntent),
                      intentID == workID else {
                    return false
                }
                return child.shouldCancel(childWork, on: childIntent, state: element)
            },
            cancellationIntent: { parentIntent in
                guard let (id, childIntent) = intentLens.extract(parentIntent),
                      let cancel = child.cancellationIntent(for: childIntent) else {
                    return nil
                }
                return intentLens.embed((id, cancel))
            },
            explicitExecutor: { parentWork in
                guard let (_, childWork) = workLens.extract(parentWork) else { return nil }
                return child.executor(for: childWork)
            },
            userIntents: { parentState in
                parentState[keyPath: listPath].flatMap { element in
                    child.userIntents(in: element).map { intentLens.embed((element.id, $0)) }
                }
            },
            outcomes: { parentWork in
                guard let (id, childWork) = workLens.extract(parentWork) else { return [] }
                return child.outcomes(of: childWork).map { intentLens.embed((id, $0)) }
            },
            terminalOutcomes: { parentWork in
                guard let (id, childWork) = workLens.extract(parentWork) else { return [] }
                return child.terminalOutcomes(of: childWork).map { intentLens.embed((id, $0)) }
            },
            invariants: liftedInvariants,
            liveness: liftedLiveness,
            proofKeyContribution: (prefix, { parentState in
                AnyProofKey(parentState[keyPath: listPath].map { child.proofKey(for: $0) })
            })
        )
    }
}

// MARK: - Navigation Stack Child Composition (`ForEachStack`)

/// Composes a `NavigationPathState<Child.State>` stack inside a parent `Compose { ... }` block.
///
/// - Automatically handles `.push`, `.pop`, `.popFrom(id:)`, `.popToCount(_:)`, `.popToRoot`, and
///   `.element(id:intent:)` via ``StackIntent``.
/// - **Automatic cancel-on-pop:** Popping a screen from the stack automatically cancels all of its
///   in-flight work (verified both at runtime and in formal proofs).
public struct ForEachStack<
    Child: StateMachine,
    ParentState: Equatable & Sendable,
    ParentIntent: Hashable & Sendable,
    ParentWork: Hashable & Sendable
>: Sendable where Child.State: Hashable {
    let component: StateMachineComponent<ParentState, ParentIntent, ParentWork>

    public init(
        state stackPath: WritableKeyPath<ParentState, NavigationPathState<Child.State>> & Sendable,
        intent stackIntentLens: CaseLens<ParentIntent, StackIntent<Child.State, Child.Intent>>,
        work workLens: CaseLens<ParentWork, (StackElementID, Child.Work)>,
        label: String? = nil,
        _ child: Child
    ) {
        let prefix = label ?? String(describing: Child.self)
        let liftedInvariants: [Invariant<ParentState>] = child.invariants.map { inv in
            Invariant("\(prefix).\(inv.name)") { parentState in
                parentState[keyPath: stackPath].allSatisfy { entry in inv.check(entry.element) }
            }
        }
        let liftedLiveness: [Liveness<ParentState>] = liftCollectionLiveness(
            child.liveness, prefix: prefix
        ) { parentState in
            parentState[keyPath: stackPath].map(\.element)
        }
        let namespace = "\(prefix)[\(stackPath)]"

        component = StateMachineComponent(
            metadata: { parentWork in
                guard let (id, childWork) = workLens.extract(parentWork) else { return nil }
                return child.workMetadata(for: childWork).namespaced("\(namespace)[\(id)]")
            },
            reduce: { parentState, parentIntent in
                guard let stackIntent = stackIntentLens.extract(parentIntent) else { return [] }
                switch stackIntent {
                case .push(let element):
                    parentState[keyPath: stackPath].push(element)
                    return []
                case .pop:
                    parentState[keyPath: stackPath].pop()
                    return []
                case .popFrom(let id):
                    parentState[keyPath: stackPath].popFrom(id: id)
                    return []
                case .popToCount(let count):
                    parentState[keyPath: stackPath].pop(toCount: count)
                    return []
                case .popToRoot:
                    parentState[keyPath: stackPath].popToRoot()
                    return []
                case .element(let id, let childIntent):
                    guard var element = parentState[keyPath: stackPath][id: id] else { return [] }
                    let spawned = child.reduce(&element, intent: childIntent).map { work in
                        workLens.embed((id, work))
                    }
                    parentState[keyPath: stackPath][id: id] = element
                    return spawned
                }
            },
            shouldCancel: { parentWork, parentIntent, parentState in
                guard let (workID, childWork) = workLens.extract(parentWork) else { return false }
                // Popping a screen from the stack cancels all of its in-flight work.
                guard let element = parentState[keyPath: stackPath][id: workID] else { return true }
                guard case .element(let intentID, let childIntent)? = stackIntentLens.extract(parentIntent),
                      intentID == workID else {
                    return false
                }
                return child.shouldCancel(childWork, on: childIntent, state: element)
            },
            cancellationIntent: { parentIntent in
                guard case .element(let id, let childIntent)? = stackIntentLens.extract(parentIntent),
                      let cancel = child.cancellationIntent(for: childIntent) else {
                    return nil
                }
                return stackIntentLens.embed(.element(id: id, intent: cancel))
            },
            explicitExecutor: { parentWork in
                guard let (_, childWork) = workLens.extract(parentWork) else { return nil }
                return child.executor(for: childWork)
            },
            userIntents: { parentState in
                parentState[keyPath: stackPath].flatMap { entry in
                    child.userIntents(in: entry.element).map { childIntent in
                        stackIntentLens.embed(.element(id: entry.id, intent: childIntent))
                    }
                }
            },
            outcomes: { parentWork in
                guard let (id, childWork) = workLens.extract(parentWork) else { return [] }
                return child.outcomes(of: childWork).map { outcomeIntent in
                    stackIntentLens.embed(.element(id: id, intent: outcomeIntent))
                }
            },
            terminalOutcomes: { parentWork in
                guard let (id, childWork) = workLens.extract(parentWork) else { return [] }
                return child.terminalOutcomes(of: childWork).map { outcomeIntent in
                    stackIntentLens.embed(.element(id: id, intent: outcomeIntent))
                }
            },
            invariants: liftedInvariants,
            liveness: liftedLiveness,
            proofKeyContribution: (prefix, { parentState in
                AnyProofKey(parentState[keyPath: stackPath].map { entry in
                    StackEntryProofKey(
                        id: entry.id,
                        key: AnyProofKey(child.proofKey(for: entry.element))
                    )
                })
            })
        )
    }
}

private struct StackEntryProofKey: Hashable, Sendable {
    let id: StackElementID
    let key: AnyProofKey
}

// MARK: - StateMachineBuilder Integration

public extension StateMachineBuilder {
    static func buildExpression(
        _ child: IfPresent<some StateMachine, State, Intent, Work>
    ) -> [StateMachineComponent<State, Intent, Work>] {
        [child.component]
    }

    static func buildExpression(
        _ child: IfCase<some StateMachine, State, Intent, Work>
    ) -> [StateMachineComponent<State, Intent, Work>] {
        [child.component]
    }

    static func buildExpression(
        _ child: ForEachChild<some StateMachine, State, Intent, Work>
    ) -> [StateMachineComponent<State, Intent, Work>] {
        [child.component]
    }

    static func buildExpression(
        _ child: ForEachStack<some StateMachine, State, Intent, Work>
    ) -> [StateMachineComponent<State, Intent, Work>] {
        [child.component]
    }
}

// MARK: - Conditional Child Liveness Lifting Helper

private func liftOptionalLiveness<ParentState: Sendable, ChildState: Sendable>(
    _ childLiveness: [Liveness<ChildState>],
    prefix: String,
    extract: @escaping @Sendable (ParentState) -> ChildState?
) -> [Liveness<ParentState>] {
    childLiveness.map { prop in
        switch prop {
        case .eventually(let name, let target):
            .leadsTo(
                "\(prefix).\(name)",
                from: { extract($0) != nil },
                to: { parent in
                    guard let child = extract(parent) else { return true }
                    return target(child)
                }
            )
        case .leadsTo(let name, let from, let to):
            .leadsTo(
                "\(prefix).\(name)",
                from: { parent in
                    guard let child = extract(parent) else { return false }
                    return from(child)
                },
                to: { parent in
                    guard let child = extract(parent) else { return true }
                    return to(child)
                }
            )
        case .alwaysEventually(let name, let target):
            .alwaysEventually("\(prefix).\(name)") { parent in
                guard let child = extract(parent) else { return true }
                return target(child)
            }
        }
    }
}

private func liftCollectionLiveness<ParentState: Sendable, ChildState: Sendable>(
    _ childLiveness: [Liveness<ChildState>],
    prefix: String,
    elements: @escaping @Sendable (ParentState) -> [ChildState]
) -> [Liveness<ParentState>] {
    childLiveness.map { prop in
        switch prop {
        case .eventually(let name, let target):
            .leadsTo(
                "\(prefix).\(name)",
                from: { !elements($0).isEmpty },
                to: { elements($0).allSatisfy(target) }
            )
        case .leadsTo(let name, let from, let to):
            .leadsTo(
                "\(prefix).\(name)",
                from: { elements($0).contains(where: from) },
                to: { elements($0).allSatisfy(to) }
            )
        case .alwaysEventually(let name, let target):
            .alwaysEventually("\(prefix).\(name)") { parent in
                elements(parent).allSatisfy(target)
            }
        }
    }
}
