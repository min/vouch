import Foundation

/// A zero-dependency, order-preserving, `Hashable & Sendable` collection of `Identifiable` elements
/// with O(1) lookup, update, and removal by `Element.ID`.
///
/// Designed for dynamic `ForEachChild` composition and compact, deterministic state hashing in Verity proofs.
public struct IdentifiedList<Element: Identifiable & Hashable & Sendable>:
    RandomAccessCollection, MutableCollection, ExpressibleByArrayLiteral, Hashable, Sendable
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

    // MARK: - RandomAccessCollection & MutableCollection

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
                if storage[newValue.id] != nil {
                    ids.removeAll { $0 == newValue.id }
                }
                ids[position] = newValue.id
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
