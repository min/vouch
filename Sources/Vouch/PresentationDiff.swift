import Foundation

// MARK: - Presentation Equality (runtime change detection that sees through proof-only equality)

/// `State` equality (`==`) is *proof identity*: wrappers such as ``ProofIgnored`` and ``SharedValue``
/// deliberately redefine it so the model checker's state space stays small. The live `ViewModel` must
/// still tell observers when one of those wrapped payloads changed, so it compares *presentation*
/// equality as well: a structural walk that looks inside the wrappers `==` skips.
///
/// Performance:
/// - Copy-on-write collections (`Array`) short-circuit in O(1) via buffer pointer identity when unchanged.
/// - Pure value types with no `ProofIgnored`, `SharedValue`, or `enum` fields are cached once on
///   `@MainActor` in ``PresentationDiff/knownWrapperFree`` so subsequent checks skip `Mirror` in O(1).
/// - What a type conforms to is looked up once (``PresentationDiff/conformances(of:)``).
///
/// The cache is per type, so it is only filled where one value speaks for every value of its type.
/// Type-erased storage does not: `AnyHashable`, collections of existentials, and collection types
/// without a ``WrapperClassifiable`` conformance are always walked.
///
/// Known limit: a struct that stores an existential (`any P`) directly, with a hand-written `==`, is
/// classified from the first value seen, because reflection does not expose a field's declared type.
/// Wrap such a field in an `enum`, which is always walked, if its concrete types differ in whether
/// they hold a `ProofIgnored` or `SharedValue`.
@MainActor
protocol PresentationDiffable {
    /// `true` when `self` and `other` are proof-equal but would render differently.
    func presentationDiffers(from other: Any) -> Bool
    /// `true` when this value embeds a ``SharedValue`` bound to one of the given ``SharedBox`` identities.
    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool
}

extension PresentationDiffable {
    /// ``presentationDiffers(from:)`` of `old`, which is a `Self`.
    static func presentationDiffers(_ old: Any, from new: Any) -> Bool {
        guard let old = old as? Self else { return true }
        return old.presentationDiffers(from: new)
    }

    /// ``containsSharedBox(in:)`` of `value`, which is a `Self`.
    static func containsSharedBox(_ value: Any, in ids: Set<ObjectIdentifier>) -> Bool {
        guard let value = value as? Self else { return false }
        return value.containsSharedBox(in: ids)
    }
}

/// Fast O(1) storage-identity check for copy-on-write value containers (such as `Array`).
/// When two values share the exact same immutable backing buffer, neither `==` nor `ProofIgnored`
/// payloads inside them can differ.
@MainActor
protocol FastSameStorageCheckable {
    func hasIdenticalStorage(to other: Any) -> Bool
}

extension FastSameStorageCheckable {
    /// ``hasIdenticalStorage(to:)`` of `old`, which is a `Self`.
    static func hasIdenticalStorage(_ old: Any, _ new: Any) -> Bool {
        guard let old = old as? Self else { return false }
        return old.hasIdenticalStorage(to: new)
    }
}

/// Static wrapper-presence classification for container types (`Optional`, `Array`, `Dictionary`, `Set`,
/// `IdentifiedList`, `ProofIgnored`, `SharedValue`), enabling O(1) type-level caching even on empty
/// collections or `nil` optionals once the inner element type has been proven wrapper-free.
@MainActor
protocol WrapperClassifiable {
    func classifyPresentationWrappers() -> WrapperClassification
}

extension WrapperClassifiable {
    /// ``classifyPresentationWrappers()`` of `value`, which is a `Self`.
    static func classifyPresentationWrappers(_ value: Any) -> WrapperClassification {
        guard let value = value as? Self else { return .mayContainWrapper }
        return value.classifyPresentationWrappers()
    }
}

enum WrapperClassification {
    /// No value of this static type can ever contain a `ProofIgnored` or `SharedValue`.
    case wrapperFree
    /// Cannot determine yet (e.g. an empty collection or `nil` optional whose element type is unknown).
    case indeterminate
    /// This type may contain a `ProofIgnored`, `SharedValue`, or `enum` with wrapped payloads.
    case mayContainWrapper
}

@MainActor
package enum PresentationDiff {
    /// Types statically proven to never contain a `ProofIgnored` or `SharedValue` wrapper.
    /// Pre-seeded with standard library leaf types and populated lazily on first inspection.
    private static var knownWrapperFree: Set<ObjectIdentifier> = [
        ObjectIdentifier(Bool.self), ObjectIdentifier(String.self), ObjectIdentifier(Character.self),
        ObjectIdentifier(Int.self), ObjectIdentifier(Int8.self), ObjectIdentifier(Int16.self),
        ObjectIdentifier(Int32.self), ObjectIdentifier(Int64.self), ObjectIdentifier(UInt.self),
        ObjectIdentifier(UInt8.self), ObjectIdentifier(UInt16.self), ObjectIdentifier(UInt32.self),
        ObjectIdentifier(UInt64.self), ObjectIdentifier(Double.self), ObjectIdentifier(Float.self),
        ObjectIdentifier(UUID.self), ObjectIdentifier(Date.self), ObjectIdentifier(URL.self),
        ObjectIdentifier(Data.self), ObjectIdentifier(Duration.self), ObjectIdentifier(Never.self),
    ]

    /// Types definitively known to contain a `ProofIgnored`, `SharedValue`, or `enum`.
    ///
    /// `AnyHashable` is pre-seeded: it erases its payload's type, so what it holds today says nothing
    /// about what it will hold later.
    private static var knownMayContainWrapper: Set<ObjectIdentifier> = [ObjectIdentifier(AnyHashable.self)]

    /// A type as the protocols here that it conforms to.
    private struct Conformances {
        let classifiable: (any WrapperClassifiable.Type)?
        let diffable: (any PresentationDiffable.Type)?
        let fast: (any FastSameStorageCheckable.Type)?

        init(type: Any.Type) {
            classifiable = type as? any WrapperClassifiable.Type
            diffable = type as? any PresentationDiffable.Type
            fast = type as? any FastSameStorageCheckable.Type
        }
    }

    private static var knownConformances: [ObjectIdentifier: Conformances] = [:]

    /// What `type` conforms to, looked up the first time it is asked.
    ///
    /// The Swift runtime keeps the answers to `as? any P` too, but drops all of them whenever a library with
    /// conformances of its own is loaded, as the first keyboard in an iOS app does. Every type in the state was then
    /// searched for among all the conformances of the process again, in the middle of a `send`. An answer kept here
    /// stays true: the protocols are internal, and all their conformances are in this file, without conditions.
    ///
    /// It is the type that is asked, not a value: a cast of an `Optional` or `AnyHashable` value looks at what is
    /// inside it, so two values of one type can answer differently.
    private static func conformances(of type: Any.Type) -> Conformances {
        let typeID = ObjectIdentifier(type)
        if let known = knownConformances[typeID] { return known }
        let found = Conformances(type: type)
        knownConformances[typeID] = found
        return found
    }

    /// Returns `true` when two values are known to share their storage, so nothing in them can differ.
    static func hasIdenticalStorage(_ old: Any, _ new: Any) -> Bool {
        conformances(of: type(of: old)).fast?.hasIdenticalStorage(old, new) ?? false
    }

    static func isKnownWrapperFree(_ type: Any.Type) -> Bool {
        knownWrapperFree.contains(ObjectIdentifier(type))
    }

    static func isKnownMayContainWrapper(_ type: Any.Type) -> Bool {
        knownMayContainWrapper.contains(ObjectIdentifier(type))
    }

    static func markWrapperFree(_ type: Any.Type) {
        knownWrapperFree.insert(ObjectIdentifier(type))
    }

    static func markMayContainWrapper(_ type: Any.Type) {
        knownMayContainWrapper.insert(ObjectIdentifier(type))
    }

    /// Classifies whether `value`'s concrete type can ever contain a `ProofIgnored` or `SharedValue`.
    /// Caches definitive results in `knownWrapperFree` / `knownMayContainWrapper` for O(1) reuse.
    static func classify(_ value: Any) -> WrapperClassification {
        let concreteType = type(of: value)
        let typeID = ObjectIdentifier(concreteType)
        if knownWrapperFree.contains(typeID) { return .wrapperFree }
        if knownMayContainWrapper.contains(typeID) { return .mayContainWrapper }

        if let classifiable = conformances(of: concreteType).classifiable {
            let result = classifiable.classifyPresentationWrappers(value)
            switch result {
            case .wrapperFree:
                knownWrapperFree.insert(typeID)
            case .mayContainWrapper:
                knownMayContainWrapper.insert(typeID)
            case .indeterminate:
                break
            }
            return result
        }

        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .class:
            // Classes are never walked by `differs` or `containsSharedBox`.
            knownWrapperFree.insert(typeID)
            return .wrapperFree
        case .enum:
            // Another case of the same enum could carry a `ProofIgnored` or `SharedValue` payload.
            knownMayContainWrapper.insert(typeID)
            return .mayContainWrapper
        case .collection, .set, .dictionary:
            // A collection type without a `WrapperClassifiable` conformance (`ContiguousArray`,
            // `ArraySlice`, third-party collections). Its elements cannot be classified from one
            // value, and an empty one has no children at all, so it is always walked.
            knownMayContainWrapper.insert(typeID)
            return .mayContainWrapper
        default:
            break
        }

        if mirror.children.isEmpty {
            knownWrapperFree.insert(typeID)
            return .wrapperFree
        }

        var hasIndeterminate = false
        for child in mirror.children {
            switch classify(child.value) {
            case .wrapperFree:
                continue
            case .indeterminate:
                hasIndeterminate = true
            case .mayContainWrapper:
                knownMayContainWrapper.insert(typeID)
                return .mayContainWrapper
            }
        }
        if hasIndeterminate {
            return .indeterminate
        }
        knownWrapperFree.insert(typeID)
        return .wrapperFree
    }

    /// Classifies a collection's element type from one `sample` element.
    ///
    /// One element only speaks for the others when the declared element type is concrete. When the
    /// sample's dynamic type differs from `declared`, the element type is an existential (or a class
    /// with subclasses), other elements may be of other types, and the collection must be walked.
    static func classifyElement(_ sample: Any, declared: Any.Type) -> WrapperClassification {
        guard type(of: sample) == declared else {
            knownMayContainWrapper.insert(ObjectIdentifier(declared))
            return .mayContainWrapper
        }
        return classify(sample)
    }

    static func isEqual<T: Equatable>(_ lhs: T, _ rhs: Any) -> Bool {
        guard let typed = rhs as? T else { return false }
        return typed == lhs
    }

    /// Returns `true` when two proof-equal values differ in a payload that `==` ignores.
    static func differs(_ old: Any, _ new: Any) -> Bool {
        if isKnownWrapperFree(type(of: old)) {
            return false
        }
        if hasIdenticalStorage(old, new) {
            return false
        }
        if classify(old) == .wrapperFree {
            return false
        }
        if let diffable = conformances(of: type(of: old)).diffable {
            return diffable.presentationDiffers(old, from: new)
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
        if isKnownWrapperFree(type(of: value)) || classify(value) == .wrapperFree {
            return false
        }
        if let diffable = conformances(of: type(of: value)).diffable {
            return diffable.containsSharedBox(value, in: ids)
        }
        let mirror = Mirror(reflecting: value)
        if mirror.children.isEmpty || mirror.displayStyle == .class {
            return false
        }
        return mirror.children.contains { containsSharedBox($0.value, in: ids) }
    }

    /// How many values deeper than `usualDepth` the checks for proofs look into: a value can describe itself as holding
    /// itself.
    private nonisolated static let mostBelow = 10000
    private nonisolated static let usualDepth = 100

    /// Whether `isFound` gives `true` for `value` or a value inside it. It gives `nil` to look further inside.
    /// `nil` when the value goes on for too long to tell.
    private nonisolated static func finds(in value: Any, _ isFound: (Any) -> Bool?) -> Bool? {
        var waiting: [(value: Any, depth: Int)] = [(value, 0)]
        var room = mostBelow
        var isCut = false
        while let (value, depth) = waiting.popLast() {
            if let found = isFound(value) {
                if found { return true }
                continue
            }
            let mirror = Mirror(reflecting: value)
            if mirror.children.isEmpty || mirror.displayStyle == .class { continue }
            if depth >= usualDepth { room -= 1 }
            guard room > 0 else {
                isCut = true
                continue
            }
            waiting.append(contentsOf: mirror.children.map { ($0.value, depth + 1) })
        }
        return isCut ? nil : false
    }

    /// Returns `true` when `value` embeds any ``SharedValue`` bound to a live ``SharedBox``.
    package nonisolated static func containsLiveSharedBox(_ value: Any) -> Bool {
        finds(in: value) { ($0 as? any SharedValueProtocol)?.hasLiveBox } ?? false
    }

    /// Returns `true` when `value` embeds any ``ProofIgnored`` wrapper (at any nesting depth), or when that cannot be
    /// told.
    package nonisolated static func containsProofIgnored(_ value: Any) -> Bool {
        finds(in: value) { $0 is any ProofIgnoredProtocol ? true : nil } ?? true
    }

    /// Non-isolated comparison of `@ProofIgnored` payloads used by `VouchTesting` to count merged states.
    ///
    /// Payloads that are not `Equatable` are compared by their description, or, with `orCannotTell`, always differ.
    package nonisolated static func proofIgnoredDiffers(_ old: Any, _ new: Any, orCannotTell: Bool = false) -> Bool {
        var waiting: [(pair: (old: Any, new: Any), depth: Int)] = [((old, new), 0)]
        var room = mostBelow
        var isCut = false
        while let ((old, new), depth) = waiting.popLast() {
            if let ignored = old as? any ProofIgnoredProtocol {
                if ignored.proofIgnoredPayloadDiffers(from: new, orCannotTell: orCannotTell) { return true }
                continue
            }
            let oldMirror = Mirror(reflecting: old)
            let newMirror = Mirror(reflecting: new)
            if oldMirror.displayStyle == .class || newMirror.displayStyle == .class { continue }
            if depth >= usualDepth { room -= 1 }
            guard room > 0 else {
                isCut = true
                continue
            }
            let newChildren = newMirror.children.makeIterator()
            for lhs in oldMirror.children {
                guard let rhs = newChildren.next(), lhs.label == rhs.label else { return true }
                waiting.append(((lhs.value, rhs.value), depth + 1))
            }
            if newChildren.next() != nil { return true }
        }
        return isCut && orCannotTell
    }
}

/// Deduplication used by every slice observer (`observe(\.slice)`, ``StateSlice``, ``ScopedViewModel``,
/// and ``ObservableState``).
@MainActor
public enum PresentationContext {
    /// Boxes whose change triggered the notification currently being delivered. Box-backed
    /// `@SharedValue`s read through to the box, so the previous and next slice compare equal even though
    /// what they render changed; a slice embedding one of these boxes must not be deduplicated.
    static var changedBoxes: Set<ObjectIdentifier> = []

    /// `true` when a slice observer that last delivered `old` can skip `new`.
    public static func isUnchanged<Slice: Equatable>(_ old: Slice?, _ new: Slice) -> Bool {
        guard let old else { return false }
        if PresentationDiff.hasIdenticalStorage(old, new) {
            return changedBoxes.isEmpty || !PresentationDiff.containsSharedBox(new, in: changedBoxes)
        }
        guard old == new else { return false }
        if PresentationDiff.differs(old, new) { return false }
        return changedBoxes.isEmpty || !PresentationDiff.containsSharedBox(new, in: changedBoxes)
    }
}

/// What an observer saw last of the slice it reads.
///
/// The newest value is kept even when it is unchanged. A reducer may put an equal copy in the place of a list, as when
/// the same list is read again. Comparing with the list from before would then find no storage in common, and walk both
/// in full at every later change of the state.
@MainActor
struct LastSeen<Slice: Equatable> {
    private var slice: Slice?

    init(_ slice: Slice?) {
        self.slice = slice
    }

    /// Remembers `next`, and returns `true` when an observer has to be told of it.
    mutating func isChanged(by next: Slice) -> Bool {
        let isUnchanged = PresentationContext.isUnchanged(slice, next)
        slice = next
        return !isUnchanged
    }
}

// MARK: - Wrapper Conformances

extension ProofIgnored: PresentationDiffable, WrapperClassifiable {
    func classifyPresentationWrappers() -> WrapperClassification {
        .mayContainWrapper
    }

    func presentationDiffers(from other: Any) -> Bool {
        guard let other = other as? Self else { return true }
        if PresentationDiff.hasIdenticalStorage(wrappedValue, other.wrappedValue) {
            return false
        }
        // A payload that cannot be compared is conservatively treated as changed.
        guard let lhs = wrappedValue as? any Equatable,
              PresentationDiff.isEqual(lhs, other.wrappedValue) else { return true }
        return PresentationDiff.differs(wrappedValue, other.wrappedValue)
    }

    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool {
        PresentationDiff.containsSharedBox(wrappedValue, in: ids)
    }
}

extension SharedValue: PresentationDiffable, WrapperClassifiable {
    func classifyPresentationWrappers() -> WrapperClassification {
        .mayContainWrapper
    }

    /// Box-backed changes reach the `ViewModel` through ``SharedBoxChangeCenter``; unboxed values use `==`.
    func presentationDiffers(from _: Any) -> Bool {
        false
    }

    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool {
        guard let box = projectedValue else { return false }
        return ids.contains(ObjectIdentifier(box))
    }
}

extension Optional: PresentationDiffable, FastSameStorageCheckable, WrapperClassifiable {
    func hasIdenticalStorage(to other: Any) -> Bool {
        guard let other = other as? Self else { return false }
        return switch (self, other) {
        case (.none, .none): true
        case (.some(let lhs), .some(let rhs)): PresentationDiff.hasIdenticalStorage(lhs, rhs)
        default: false
        }
    }

    func classifyPresentationWrappers() -> WrapperClassification {
        if PresentationDiff.isKnownWrapperFree(Wrapped.self) { return .wrapperFree }
        if PresentationDiff.isKnownMayContainWrapper(Wrapped.self) { return .mayContainWrapper }
        guard case .some(let unwrapped) = self else { return .indeterminate }
        return PresentationDiff.classifyElement(unwrapped, declared: Wrapped.self)
    }

    func presentationDiffers(from other: Any) -> Bool {
        guard let other = other as? Self else { return true }
        return switch (self, other) {
        case (.none, .none): false
        case (.some(let lhs), .some(let rhs)): PresentationDiff.differs(lhs, rhs)
        default: true
        }
    }

    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool {
        guard case .some(let wrapped) = self else { return false }
        return PresentationDiff.containsSharedBox(wrapped, in: ids)
    }
}

// MARK: - Collection Conformances (pair elements by identity, never by iteration order)

extension Array: PresentationDiffable, FastSameStorageCheckable, WrapperClassifiable {
    func hasIdenticalStorage(to other: Any) -> Bool {
        guard let other = other as? [Element], other.count == count else { return false }
        if isEmpty { return true }
        return withUnsafeBufferPointer { lhsBuf in
            other.withUnsafeBufferPointer { rhsBuf in
                guard let lhsBase = lhsBuf.baseAddress, let rhsBase = rhsBuf.baseAddress else { return false }
                return lhsBase == rhsBase
            }
        }
    }

    func classifyPresentationWrappers() -> WrapperClassification {
        if PresentationDiff.isKnownWrapperFree(Element.self) { return .wrapperFree }
        if PresentationDiff.isKnownMayContainWrapper(Element.self) { return .mayContainWrapper }
        guard let sample = first else { return .indeterminate }
        return PresentationDiff.classifyElement(sample, declared: Element.self)
    }

    func presentationDiffers(from other: Any) -> Bool {
        guard let other = other as? [Element], other.count == count else { return true }
        if isEmpty || hasIdenticalStorage(to: other) { return false }
        if PresentationDiff.isKnownWrapperFree(Element.self) { return false }
        if let sample = first, PresentationDiff.classifyElement(sample, declared: Element.self) == .wrapperFree {
            return false
        }
        for (lhs, rhs) in zip(self, other) where PresentationDiff.differs(lhs, rhs) {
            return true
        }
        return false
    }

    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool {
        if isEmpty || PresentationDiff.isKnownWrapperFree(Element.self) { return false }
        if let sample = first, PresentationDiff.classifyElement(sample, declared: Element.self) == .wrapperFree {
            return false
        }
        return contains { PresentationDiff.containsSharedBox($0, in: ids) }
    }
}

extension Dictionary: PresentationDiffable, WrapperClassifiable {
    func classifyPresentationWrappers() -> WrapperClassification {
        if PresentationDiff.isKnownWrapperFree(Value.self) { return .wrapperFree }
        if PresentationDiff.isKnownMayContainWrapper(Value.self) { return .mayContainWrapper }
        guard let sample = values.first else { return .indeterminate }
        return PresentationDiff.classifyElement(sample, declared: Value.self)
    }

    func presentationDiffers(from other: Any) -> Bool {
        guard let other = other as? [Key: Value], other.count == count else { return true }
        if isEmpty || PresentationDiff.isKnownWrapperFree(Value.self) { return false }
        if let sample = values.first,
           PresentationDiff.classifyElement(sample, declared: Value.self) == .wrapperFree {
            return false
        }
        for (key, lhs) in self {
            guard let rhs = other[key] else { return true }
            if PresentationDiff.differs(lhs, rhs) { return true }
        }
        return false
    }

    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool {
        if isEmpty || PresentationDiff.isKnownWrapperFree(Value.self) { return false }
        if let sample = values.first,
           PresentationDiff.classifyElement(sample, declared: Value.self) == .wrapperFree {
            return false
        }
        return values.contains { PresentationDiff.containsSharedBox($0, in: ids) }
    }
}

extension Set: PresentationDiffable, WrapperClassifiable {
    func classifyPresentationWrappers() -> WrapperClassification {
        if PresentationDiff.isKnownWrapperFree(Element.self) { return .wrapperFree }
        if PresentationDiff.isKnownMayContainWrapper(Element.self) { return .mayContainWrapper }
        guard let sample = first else { return .indeterminate }
        return PresentationDiff.classifyElement(sample, declared: Element.self)
    }

    func presentationDiffers(from other: Any) -> Bool {
        guard let other = other as? Set<Element>, other.count == count else { return true }
        if isEmpty || PresentationDiff.isKnownWrapperFree(Element.self) { return false }
        if let sample = first, PresentationDiff.classifyElement(sample, declared: Element.self) == .wrapperFree {
            return false
        }
        for lhs in self {
            guard let index = other.firstIndex(of: lhs) else { return true }
            if PresentationDiff.differs(lhs, other[index]) { return true }
        }
        return false
    }

    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool {
        if isEmpty || PresentationDiff.isKnownWrapperFree(Element.self) { return false }
        if let sample = first, PresentationDiff.classifyElement(sample, declared: Element.self) == .wrapperFree {
            return false
        }
        return contains { PresentationDiff.containsSharedBox($0, in: ids) }
    }
}

extension IdentifiedList: PresentationDiffable, WrapperClassifiable {
    func classifyPresentationWrappers() -> WrapperClassification {
        if PresentationDiff.isKnownWrapperFree(Element.self) { return .wrapperFree }
        if PresentationDiff.isKnownMayContainWrapper(Element.self) { return .mayContainWrapper }
        guard let sample = first else { return .indeterminate }
        return PresentationDiff.classifyElement(sample, declared: Element.self)
    }

    func presentationDiffers(from other: Any) -> Bool {
        guard let other = other as? Self, other.ids == ids else { return true }
        if isEmpty || PresentationDiff.isKnownWrapperFree(Element.self) { return false }
        if let sample = first, PresentationDiff.classifyElement(sample, declared: Element.self) == .wrapperFree {
            return false
        }
        for id in ids {
            guard let lhs = self[id: id], let rhs = other[id: id] else { return true }
            if PresentationDiff.differs(lhs, rhs) { return true }
        }
        return false
    }

    func containsSharedBox(in ids: Set<ObjectIdentifier>) -> Bool {
        if isEmpty || PresentationDiff.isKnownWrapperFree(Element.self) { return false }
        if let sample = first, PresentationDiff.classifyElement(sample, declared: Element.self) == .wrapperFree {
            return false
        }
        return contains { PresentationDiff.containsSharedBox($0, in: ids) }
    }
}
