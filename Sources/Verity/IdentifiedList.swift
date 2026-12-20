import Foundation

/// A zero-dependency, order-preserving, `Hashable & Sendable` collection of `Identifiable` elements
/// with O(1) lookup, update, and removal by `Element.ID`.
///
/// Designed for dynamic `ForEachChild` composition and compact, deterministic state hashing in Verity proofs.
///
/// IDs are unique, so the list is deliberately **not** a `MutableCollection`: the standard in-place
/// algorithms swap elements through a temporarily duplicated slot, which a unique-ID collection cannot
/// represent. Reorder with ``sort(by:)``, ``reverse()``, ``swapAt(_:_:)``, ``shuffle()``,
/// ``partition(by:)``, and ``move(fromOffsets:toOffset:)`` instead.
public struct IdentifiedList<Element: Identifiable & Hashable & Sendable>:
    RandomAccessCollection, ExpressibleByArrayLiteral, Hashable, Sendable
    where Element.ID: Hashable & Sendable {
    public private(set) var ids: [Element.ID] = []
    private var storage: [Element.ID: Element] = [:]

    public init() {}

    public init(_ elements: some Sequence<Element>) {
        for element in elements {
            updateOrAppend(element)
        }
    }

    public init(arrayLiteral elements: Element...) {
        self.init(elements)
    }

    // MARK: - RandomAccessCollection

    public var startIndex: Int {
        ids.startIndex
    }

    public var endIndex: Int {
        ids.endIndex
    }

    public var count: Int {
        ids.count
    }

    public var isEmpty: Bool {
        ids.isEmpty
    }

    /// Reads or replaces the element at `position`.
    ///
    /// Assigning an element whose ID already lives at another position moves it here and removes the
    /// other occurrence, so IDs stay unique (the list becomes one element shorter).
    public subscript(position: Int) -> Element {
        get {
            let id = ids[position]
            guard let element = storage[id] else {
                preconditionFailure("IdentifiedList storage corrupted for id \(id)")
            }
            return element
        }
        set {
            let oldID = ids[position]
            if oldID == newValue.id {
                storage[oldID] = newValue
            } else {
                storage.removeValue(forKey: oldID)
                ids[position] = newValue.id
                if storage[newValue.id] != nil,
                   let duplicate = ids.indices.first(where: { $0 != position && ids[$0] == newValue.id }) {
                    ids.remove(at: duplicate)
                }
                storage[newValue.id] = newValue
            }
        }
    }

    // MARK: - ID-Keyed Access & Mutation

    /// O(1) lookup, update, or removal by `Element.ID`.
    public subscript(id id: Element.ID) -> Element? {
        get { storage[id] }
        set {
            if let newValue {
                precondition(newValue.id == id, "Element ID mismatch: expected \(id), got \(newValue.id)")
                if storage[id] == nil {
                    ids.append(id)
                }
                storage[id] = newValue
            } else if storage.removeValue(forKey: id) != nil {
                ids.removeAll { $0 == id }
            }
        }
    }

    public func contains(id: Element.ID) -> Bool {
        storage[id] != nil
    }

    /// Updates an existing element with the same ID in place, or appends it to the end if new.
    @discardableResult
    public mutating func updateOrAppend(_ element: Element) -> Element? {
        let previous = storage[element.id]
        if previous == nil {
            ids.append(element.id)
        }
        storage[element.id] = element
        return previous
    }

    /// Inserts an element at `index` (if its ID already exists, updates it in place instead).
    public mutating func insert(_ element: Element, at index: Int) {
        if storage[element.id] != nil {
            storage[element.id] = element
            return
        }
        ids.insert(element.id, at: index)
        storage[element.id] = element
    }

    /// Removes and returns the element with `id`, or `nil` if absent.
    @discardableResult
    public mutating func remove(id: Element.ID) -> Element? {
        guard let removed = storage.removeValue(forKey: id) else { return nil }
        ids.removeAll { $0 == id }
        return removed
    }

    public mutating func removeAll(where shouldBeRemoved: (Element) throws -> Bool) rethrows {
        var keptIDs: [Element.ID] = []
        keptIDs.reserveCapacity(ids.count)
        for id in ids {
            guard let element = storage[id] else { continue }
            if try shouldBeRemoved(element) {
                storage.removeValue(forKey: id)
            } else {
                keptIDs.append(id)
            }
        }
        ids = keptIDs
    }

    // MARK: - Reordering

    /// Exchanges the elements at positions `first` and `second`.
    public mutating func swapAt(_ first: Int, _ second: Int) {
        ids.swapAt(first, second)
    }

    /// Reverses the order of the elements in place.
    public mutating func reverse() {
        ids.reverse()
    }

    /// Sorts the elements in place (stable) using `areInIncreasingOrder`.
    public mutating func sort(by areInIncreasingOrder: (Element, Element) throws -> Bool) rethrows {
        ids = try Array(self).sorted(by: areInIncreasingOrder).map(\.id)
    }

    /// Shuffles the elements in place using the system random number generator.
    public mutating func shuffle() {
        ids.shuffle()
    }

    /// Shuffles the elements in place using `generator`.
    public mutating func shuffle(using generator: inout some RandomNumberGenerator) {
        ids.shuffle(using: &generator)
    }

    /// Reorders the elements so that all those matching `belongsInSecondPartition` come after all those
    /// that do not, returning the index of the first element in the second partition.
    @discardableResult
    public mutating func partition(by belongsInSecondPartition: (Element) throws -> Bool) rethrows -> Int {
        var elements = Array(self)
        let pivot = try elements.partition(by: belongsInSecondPartition)
        ids = elements.map(\.id)
        return pivot
    }

    /// Moves the elements at `source` so they start at `destination` (an offset in the list *before*
    /// the move), matching the semantics of SwiftUI's `onMove` / `move(fromOffsets:toOffset:)`.
    public mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.map { ids[$0] }
        let insertionIndex = destination - source.count(in: 0..<destination)
        var remaining = ids
        for index in source.reversed() {
            remaining.remove(at: index)
        }
        remaining.insert(contentsOf: moving, at: insertionIndex)
        ids = remaining
    }

    // MARK: - Deterministic Equatable & Hashable

    public static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.ids == rhs.ids else { return false }
        for id in lhs.ids where lhs.storage[id] != rhs.storage[id] {
            return false
        }
        return true
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(ids.count)
        for id in ids {
            hasher.combine(id)
            hasher.combine(storage[id])
        }
    }
}
