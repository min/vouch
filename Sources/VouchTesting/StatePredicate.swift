import Foundation

/// Composable, `Sendable` state predicate built cleanly from Swift `KeyPath` expressions
/// (e.g. `\.phase == .loading`, `!\.isFiltering && \.displayedFilter != nil`, `\.displayedFilter == \.filter`)
/// so formal proofs read like plain English with zero `$0` boilerplate.
public struct StatePredicate<State: Sendable>: Sendable {
    public let label: String
    public let evaluate: @Sendable (State) -> Bool

    public init(_ label: String, _ evaluate: @escaping @Sendable (State) -> Bool) {
        self.label = label
        self.evaluate = evaluate
    }

    public init(_ keyPath: KeyPath<State, Bool> & Sendable) {
        label = String(describing: keyPath)
        evaluate = { state in state[keyPath: keyPath] }
    }
}

// MARK: - Boolean Negation (`!`)

public prefix func ! <State: Sendable>(
    keyPath: KeyPath<State, Bool> & Sendable
) -> StatePredicate<State> {
    StatePredicate("!\(keyPath)") { state in !state[keyPath: keyPath] }
}

public prefix func ! <State: Sendable>(
    predicate: StatePredicate<State>
) -> StatePredicate<State> {
    StatePredicate("!(\(predicate.label))") { state in !predicate.evaluate(state) }
}

// MARK: - Logical Conjunction (`&&`) & Disjunction (`||`)

public func && <State: Sendable>(
    lhs: StatePredicate<State>,
    rhs: StatePredicate<State>
) -> StatePredicate<State> {
    StatePredicate("(\(lhs.label) && \(rhs.label))") { state in
        lhs.evaluate(state) && rhs.evaluate(state)
    }
}

public func && <State: Sendable>(
    lhs: KeyPath<State, Bool> & Sendable,
    rhs: StatePredicate<State>
) -> StatePredicate<State> {
    StatePredicate(lhs) && rhs
}

public func && <State: Sendable>(
    lhs: StatePredicate<State>,
    rhs: KeyPath<State, Bool> & Sendable
) -> StatePredicate<State> {
    lhs && StatePredicate(rhs)
}

public func && <State: Sendable>(
    lhs: KeyPath<State, Bool> & Sendable,
    rhs: KeyPath<State, Bool> & Sendable
) -> StatePredicate<State> {
    StatePredicate(lhs) && StatePredicate(rhs)
}

public func || <State: Sendable>(
    lhs: StatePredicate<State>,
    rhs: StatePredicate<State>
) -> StatePredicate<State> {
    StatePredicate("(\(lhs.label) || \(rhs.label))") { state in
        lhs.evaluate(state) || rhs.evaluate(state)
    }
}

public func || <State: Sendable>(
    lhs: KeyPath<State, Bool> & Sendable,
    rhs: StatePredicate<State>
) -> StatePredicate<State> {
    StatePredicate(lhs) || rhs
}

public func || <State: Sendable>(
    lhs: StatePredicate<State>,
    rhs: KeyPath<State, Bool> & Sendable
) -> StatePredicate<State> {
    lhs || StatePredicate(rhs)
}

public func || <State: Sendable>(
    lhs: KeyPath<State, Bool> & Sendable,
    rhs: KeyPath<State, Bool> & Sendable
) -> StatePredicate<State> {
    StatePredicate(lhs) || StatePredicate(rhs)
}

// MARK: - KeyPath vs. Value Comparisons

public func == <State: Sendable, Value: Equatable & Sendable>(
    lhs: KeyPath<State, Value> & Sendable,
    rhs: Value
) -> StatePredicate<State> {
    StatePredicate("\(lhs) == \(rhs)") { state in state[keyPath: lhs] == rhs }
}

public func != <State: Sendable, Value: Equatable & Sendable>(
    lhs: KeyPath<State, Value> & Sendable,
    rhs: Value
) -> StatePredicate<State> {
    StatePredicate("\(lhs) != \(rhs)") { state in state[keyPath: lhs] != rhs }
}

public func == <State: Sendable, Value: Equatable & Sendable>(
    lhs: KeyPath<State, Value?> & Sendable,
    rhs: Value
) -> StatePredicate<State> {
    StatePredicate("\(lhs) == \(rhs)") { state in state[keyPath: lhs] == rhs }
}

public func != <State: Sendable, Value: Equatable & Sendable>(
    lhs: KeyPath<State, Value?> & Sendable,
    rhs: Value
) -> StatePredicate<State> {
    StatePredicate("\(lhs) != \(rhs)") { state in state[keyPath: lhs] != rhs }
}

public func < <State: Sendable, Value: Comparable & Sendable>(
    lhs: KeyPath<State, Value> & Sendable,
    rhs: Value
) -> StatePredicate<State> {
    StatePredicate("\(lhs) < \(rhs)") { state in state[keyPath: lhs] < rhs }
}

public func <= <State: Sendable, Value: Comparable & Sendable>(
    lhs: KeyPath<State, Value> & Sendable,
    rhs: Value
) -> StatePredicate<State> {
    StatePredicate("\(lhs) <= \(rhs)") { state in state[keyPath: lhs] <= rhs }
}

public func > <State: Sendable, Value: Comparable & Sendable>(
    lhs: KeyPath<State, Value> & Sendable,
    rhs: Value
) -> StatePredicate<State> {
    StatePredicate("\(lhs) > \(rhs)") { state in state[keyPath: lhs] > rhs }
}

public func >= <State: Sendable, Value: Comparable & Sendable>(
    lhs: KeyPath<State, Value> & Sendable,
    rhs: Value
) -> StatePredicate<State> {
    StatePredicate("\(lhs) >= \(rhs)") { state in state[keyPath: lhs] >= rhs }
}

// MARK: - KeyPath vs. KeyPath Comparisons

public func == <State: Sendable, Value: Equatable & Sendable>(
    lhs: KeyPath<State, Value> & Sendable,
    rhs: KeyPath<State, Value> & Sendable
) -> StatePredicate<State> {
    StatePredicate("\(lhs) == \(rhs)") { state in state[keyPath: lhs] == state[keyPath: rhs] }
}

public func != <State: Sendable, Value: Equatable & Sendable>(
    lhs: KeyPath<State, Value> & Sendable,
    rhs: KeyPath<State, Value> & Sendable
) -> StatePredicate<State> {
    StatePredicate("\(lhs) != \(rhs)") { state in state[keyPath: lhs] != state[keyPath: rhs] }
}

public func == <State: Sendable, Value: Equatable & Sendable>(
    lhs: KeyPath<State, Value?> & Sendable,
    rhs: KeyPath<State, Value> & Sendable
) -> StatePredicate<State> {
    StatePredicate("\(lhs) == \(rhs)") { state in state[keyPath: lhs] == state[keyPath: rhs] }
}

public func != <State: Sendable, Value: Equatable & Sendable>(
    lhs: KeyPath<State, Value?> & Sendable,
    rhs: KeyPath<State, Value> & Sendable
) -> StatePredicate<State> {
    StatePredicate("\(lhs) != \(rhs)") { state in state[keyPath: lhs] != state[keyPath: rhs] }
}

public func == <State: Sendable, Value: Equatable & Sendable>(
    lhs: KeyPath<State, Value> & Sendable,
    rhs: KeyPath<State, Value?> & Sendable
) -> StatePredicate<State> {
    StatePredicate("\(lhs) == \(rhs)") { state in state[keyPath: lhs] == state[keyPath: rhs] }
}

public func != <State: Sendable, Value: Equatable & Sendable>(
    lhs: KeyPath<State, Value> & Sendable,
    rhs: KeyPath<State, Value?> & Sendable
) -> StatePredicate<State> {
    StatePredicate("\(lhs) != \(rhs)") { state in state[keyPath: lhs] != state[keyPath: rhs] }
}

public func < <State: Sendable, Value: Comparable & Sendable>(
    lhs: KeyPath<State, Value> & Sendable,
    rhs: KeyPath<State, Value> & Sendable
) -> StatePredicate<State> {
    StatePredicate("\(lhs) < \(rhs)") { state in state[keyPath: lhs] < state[keyPath: rhs] }
}

public func <= <State: Sendable, Value: Comparable & Sendable>(
    lhs: KeyPath<State, Value> & Sendable,
    rhs: KeyPath<State, Value> & Sendable
) -> StatePredicate<State> {
    StatePredicate("\(lhs) <= \(rhs)") { state in state[keyPath: lhs] <= state[keyPath: rhs] }
}

public func > <State: Sendable, Value: Comparable & Sendable>(
    lhs: KeyPath<State, Value> & Sendable,
    rhs: KeyPath<State, Value> & Sendable
) -> StatePredicate<State> {
    StatePredicate("\(lhs) > \(rhs)") { state in state[keyPath: lhs] > state[keyPath: rhs] }
}

public func >= <State: Sendable, Value: Comparable & Sendable>(
    lhs: KeyPath<State, Value> & Sendable,
    rhs: KeyPath<State, Value> & Sendable
) -> StatePredicate<State> {
    StatePredicate("\(lhs) >= \(rhs)") { state in state[keyPath: lhs] >= state[keyPath: rhs] }
}
