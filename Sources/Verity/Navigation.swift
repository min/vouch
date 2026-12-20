import Foundation

/// Deterministic, monotonically assigned identifier for an entry in ``NavigationPathState``.
///
/// Using an incrementing `Int` instead of a random `UUID` keeps `NavigationPathState` deterministic for
/// Verity's exhaustive model checker. IDs are never reused, so a late result tagged with a popped
/// screen's ID can never be delivered to a screen pushed afterwards. Because every push mints a new
/// ID, bound `.push` in proofs (for example `allow(.push(...)).upTo(2)`) to keep the state space finite.
public struct StackElementID: Hashable, Sendable, Comparable, CustomStringConvertible {
    public let rawValue: Int

    public init(_ rawValue: Int) {
        self.rawValue = rawValue
    }

    public var description: String {
        "#\(rawValue)"
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Value-type navigation stack holding ordered child destination states with stable ``StackElementID``s.
///
/// Supports `push`, `pop`, `pop(to:)`, `popFrom(id:)`, `popToRoot`, and lookup by ID while remaining
/// fully `Hashable & Sendable` for formal verification. Equality and hashing include the ID counter as
/// well as the visible `entries`, because the counter decides which ID the next push receives: two
/// stacks that look the same but would behave differently must not be merged by a proof.
public struct NavigationPathState<Element: Hashable & Sendable>:
    RandomAccessCollection, Hashable, Sendable {
    public struct Entry: Identifiable, Hashable, Sendable {
        public let id: StackElementID
        public var element: Element

        public init(id: StackElementID, element: Element) {
            self.id = id
            self.element = element
        }
    }

    public private(set) var entries: [Entry] = []
    private var nextID: Int = 0

    public init() {}

    public init(_ elements: [Element]) {
        for element in elements {
            push(element)
        }
    }

    // MARK: - Collection

    public var startIndex: Int {
        entries.startIndex
    }

    public var endIndex: Int {
        entries.endIndex
    }

    public var count: Int {
        entries.count
    }

    public var isEmpty: Bool {
        entries.isEmpty
    }

    public var ids: [StackElementID] {
        entries.map(\.id)
    }

    public var elements: [Element] {
        entries.map(\.element)
    }

    public var top: Entry? {
        entries.last
    }

    public subscript(position: Int) -> Entry {
        entries[position]
    }

    public subscript(id id: StackElementID) -> Element? {
        get {
            entries.first(where: { $0.id == id })?.element
        }
        set {
            guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
            if let newValue {
                entries[idx].element = newValue
            } else {
                entries.remove(at: idx)
            }
        }
    }

    public func contains(id: StackElementID) -> Bool {
        entries.contains { $0.id == id }
    }

    // MARK: - Stack Mutations

    /// Pushes a new destination onto the top of the stack and returns its assigned ``StackElementID``.
    @discardableResult
    public mutating func push(_ element: Element) -> StackElementID {
        let id = StackElementID(nextID)
        nextID += 1
        entries.append(Entry(id: id, element: element))
        return id
    }

    /// Pops and returns the top entry, or `nil` if the stack is empty.
    @discardableResult
    public mutating func pop() -> Entry? {
        entries.popLast()
    }

    /// Pops the entry with `id` and every entry pushed above it.
    public mutating func popFrom(id: StackElementID) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        entries.removeSubrange(idx...)
    }

    /// Pops all entries strictly above `id`, leaving `id` at the top of the stack.
    public mutating func pop(to id: StackElementID) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        if idx + 1 < entries.count {
            entries.removeSubrange((idx + 1)...)
        }
    }

    /// Truncates the stack to at most `targetCount` entries (used by SwiftUI `NavigationStack` back-button pops).
    public mutating func pop(toCount targetCount: Int) {
        let clamped = Swift.max(0, targetCount)
        if clamped < entries.count {
            entries.removeSubrange(clamped...)
        }
    }

    /// Clears the entire navigation stack back to root.
    public mutating func popToRoot() {
        entries.removeAll()
    }
}

/// Standard intent wrapper for driving a ``NavigationPathState`` stack inside a parent `StateMachine`.
public enum StackIntent<Element: Hashable & Sendable, ElementIntent: Hashable & Sendable>: Hashable, Sendable {
    case push(Element)
    case pop
    case popFrom(id: StackElementID)
    case popToCount(Int)
    case popToRoot
    case element(id: StackElementID, intent: ElementIntent)
}
