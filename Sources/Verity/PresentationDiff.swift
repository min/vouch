import Foundation

// MARK: - Presentation Equality (runtime change detection that sees through proof-only equality)

/// `State` equality (`==`) is *proof identity*: wrappers such as ``ProofIgnored`` and ``SharedValue``
/// deliberately redefine it so the model checker's state space stays small. The live `ViewModel` must
/// still tell observers when one of those wrapped payloads changed, so it compares *presentation*
/// equality as well: a structural walk that looks inside the wrappers `==` skips.
///
/// The walk only runs when `==` already reported "equal", so ordinary state changes pay nothing for it.
protocol PresentationDiffable {
    /// `true` when `self` and `other` are proof-equal but would render differently.
    func presentationDiffers(from other: Any) -> Bool
    /// `true` when this value embeds a ``SharedValue`` bound to one of the given ``SharedBox`` identities.
    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool
}

enum PresentationDiff {
    /// Types that can never contain a wrapper, letting large collections of them be skipped in O(1).
    private static let leafTypes: Set<ObjectIdentifier> = [
        ObjectIdentifier(Bool.self), ObjectIdentifier(String.self), ObjectIdentifier(Character.self),
        ObjectIdentifier(Int.self), ObjectIdentifier(Int8.self), ObjectIdentifier(Int16.self),
        ObjectIdentifier(Int32.self), ObjectIdentifier(Int64.self), ObjectIdentifier(UInt.self),
        ObjectIdentifier(UInt8.self), ObjectIdentifier(UInt16.self), ObjectIdentifier(UInt32.self),
        ObjectIdentifier(UInt64.self), ObjectIdentifier(Double.self), ObjectIdentifier(Float.self),
        ObjectIdentifier(UUID.self), ObjectIdentifier(Date.self), ObjectIdentifier(URL.self),
        ObjectIdentifier(Data.self), ObjectIdentifier(Duration.self),
    ]

    static func isLeafType(_ type: Any.Type) -> Bool {
        leafTypes.contains(ObjectIdentifier(type))
    }

    static func isEqual<T: Equatable>(_ lhs: T, _ rhs: Any) -> Bool {
        guard let typed = rhs as? T else { return false }
        return typed == lhs
    }

    /// Returns `true` when two proof-equal values differ in a payload that `==` ignores.
    static func differs(_ old: Any, _ new: Any) -> Bool {
        if let diffable = old as? any PresentationDiffable {
            return diffable.presentationDiffers(from: new)
        }
        let oldMirror = Mirror(reflecting: old)
        if oldMirror.children.isEmpty || oldMirror.displayStyle == .class {
            return false
        }
        let newMirror = Mirror(reflecting: new)
        let newChildren = newMirror.children.makeIterator()
        for oldChild in oldMirror.children {
            guard let newChild = newChildren.next() else { return true }
            if differs(oldChild.value, newChild.value) {
                return true
            }
        }
        return newChildren.next() != nil
    }

    /// Returns `true` when `value` embeds a ``SharedValue`` bound to one of the boxes in `ids`.
    static func containsSharedBox(_ value: Any, in ids: Set<ObjectIdentifier>) -> Bool {
        if let diffable = value as? any PresentationDiffable {
            return diffable.containsSharedBox(in: ids)
        }
        let mirror = Mirror(reflecting: value)
        if mirror.children.isEmpty || mirror.displayStyle == .class {
            return false
        }
        return mirror.children.contains { containsSharedBox($0.value, in: ids) }
    }
}

/// Deduplication used by every slice observer (`observe(\.slice)`, ``StateSlice``, ``ScopedViewModel``).
@MainActor
enum PresentationContext {
    /// Boxes whose change triggered the notification currently being delivered. Box-backed
    /// `@SharedValue`s read through to the box, so the previous and next slice compare equal even though
    /// what they render changed; a slice embedding one of these boxes must not be deduplicated.
    static var changedBoxes: Set<ObjectIdentifier> = []

    /// `true` when a slice observer that last delivered `old` can skip `new`.
    static func isUnchanged<Slice: Equatable>(_ old: Slice?, _ new: Slice) -> Bool {
        guard let old, old == new else { return false }
        if PresentationDiff.differs(old, new) { return false }
        return changedBoxes.isEmpty || !PresentationDiff.containsSharedBox(new, in: changedBoxes)
    }
}

// MARK: - Wrapper Conformances

extension ProofIgnored: PresentationDiffable {
    func presentationDiffers(from other: Any) -> Bool {
        guard let other = other as? Self else { return true }
        // A payload that cannot be compared is conservatively treated as changed.
        guard let lhs = wrappedValue as? any Equatable,
              PresentationDiff.isEqual(lhs, other.wrappedValue) else { return true }
        return PresentationDiff.differs(wrappedValue, other.wrappedValue)
    }

    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool {
        PresentationDiff.containsSharedBox(wrappedValue, in: ids)
    }
}

extension SharedValue: PresentationDiffable {
    /// Box-backed changes reach the `ViewModel` through ``SharedBoxChangeCenter``; unboxed values use `==`.
    func presentationDiffers(from _: Any) -> Bool {
        false
    }

    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool {
        guard let box = projectedValue else { return false }
        return ids.contains(ObjectIdentifier(box))
    }
}

// MARK: - Collection Conformances (pair elements by identity, never by iteration order)

extension Array: PresentationDiffable {
    func presentationDiffers(from other: Any) -> Bool {
        if PresentationDiff.isLeafType(Element.self) { return false }
        guard let other = other as? [Element], other.count == count else { return true }
        for (lhs, rhs) in zip(self, other) where PresentationDiff.differs(lhs, rhs) {
            return true
        }
        return false
    }

    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool {
        if PresentationDiff.isLeafType(Element.self) { return false }
        return contains { PresentationDiff.containsSharedBox($0, in: ids) }
    }
}

extension Dictionary: PresentationDiffable {
    func presentationDiffers(from other: Any) -> Bool {
        if PresentationDiff.isLeafType(Value.self) { return false }
        guard let other = other as? [Key: Value], other.count == count else { return true }
        for (key, lhs) in self {
            guard let rhs = other[key] else { return true }
            if PresentationDiff.differs(lhs, rhs) { return true }
        }
        return false
    }

    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool {
        if PresentationDiff.isLeafType(Value.self) { return false }
        return values.contains { PresentationDiff.containsSharedBox($0, in: ids) }
    }
}

extension Set: PresentationDiffable {
    func presentationDiffers(from other: Any) -> Bool {
        if PresentationDiff.isLeafType(Element.self) { return false }
        guard let other = other as? Set<Element>, other.count == count else { return true }
        for lhs in self {
            guard let index = other.firstIndex(of: lhs) else { return true }
            if PresentationDiff.differs(lhs, other[index]) { return true }
        }
        return false
    }

    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool {
        if PresentationDiff.isLeafType(Element.self) { return false }
        return contains { PresentationDiff.containsSharedBox($0, in: ids) }
    }
}

extension IdentifiedList: PresentationDiffable {
    func presentationDiffers(from other: Any) -> Bool {
        guard let other = other as? Self, other.ids == ids else { return true }
        for id in ids {
            guard let lhs = self[id: id], let rhs = other[id: id] else { return true }
            if PresentationDiff.differs(lhs, rhs) { return true }
        }
        return false
    }

    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool {
        contains { PresentationDiff.containsSharedBox($0, in: ids) }
    }
}
