import Foundation

/// A `StateMachine` that can emit synchronous `Delegate` events alongside its state mutation and
/// returned async `Work` — ideal for one-shot coordinator or parent signals (navigation, dismissal,
/// confirmation callbacks) that do not belong in persistent `State`.
///
/// Conforming machines implement ``reduce(_:intent:events:)``. The standard two-argument
/// ``StateMachine/reduce(_:intent:)`` requirement is satisfied automatically by forwarding to it and
/// discarding events, so `.verify { ... }` proofs work out of the box with zero extra boilerplate.
public protocol DelegatingStateMachine: StateMachine {
    associatedtype Delegate: Equatable & Sendable

    /// Pure state transition function returning any async work items to spawn and appending
    /// synchronous delegate events to `events` in emission order.
    func reduce(_ state: inout State, intent: Intent, events: inout [Delegate]) -> [Work]
}

public extension DelegatingStateMachine {
    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        var ignored: [Delegate] = []
        return reduce(&state, intent: intent, events: &ignored)
    }
}

/// Returns a delegate-capturing reducer closure when `M` conforms to ``DelegatingStateMachine``,
/// or `nil` for non-delegating machines so they pay zero runtime overhead.
func makeDelegateCapturingReducer<M: StateMachine>(
    for machine: M
) -> ((inout M.State, M.Intent) -> (work: [M.Work], delegates: [Any]))? {
    guard let delegating = machine as? any DelegatingStateMachine else {
        return nil
    }
    return makeTypedDelegateReducer(delegating, as: M.self)
}

private func makeTypedDelegateReducer<D: DelegatingStateMachine, M: StateMachine>(
    _ delegating: D,
    as _: M.Type
) -> (inout M.State, M.Intent) -> (work: [M.Work], delegates: [Any]) {
    { state, intent in
        guard var typedState = state as? D.State,
              let typedIntent = intent as? D.Intent else {
            return ([], [])
        }
        var events: [D.Delegate] = []
        let work = delegating.reduce(&typedState, intent: typedIntent, events: &events)
        if let updatedState = typedState as? M.State {
            state = updatedState
        }
        let mappedWork = (work as? [M.Work]) ?? []
        let mappedDelegates: [Any] = events
        return (mappedWork, mappedDelegates)
    }
}
