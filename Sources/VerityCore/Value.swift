import Foundation

/// Canonical, deterministic, `Hashable` and `Comparable` runtime value in TLA+.
public indirect enum TLAValue: Hashable, Sendable, Comparable, CustomStringConvertible {
    case bool(Bool)
    case int(Int)
    case string(String)
    case modelValue(String)
    /// Sorted, deduplicated set of values (canonical representation for deterministic hashing).
    case set([Self])
    /// 1-indexed TLA+ sequence / tuple `<<e1, e2, ...>>`.
    case sequence([Self])
    /// Canonical sorted key-value map representing a TLA+ function `[k |-> v]` or record `[f |-> v]`.
    /// Records are represented as functions whose keys are `.string(fieldName)`.
    case function([(Self, Self)])

    // MARK: - Canonical Constructors

    public static func makeSet(_ elements: some Sequence<Self>) -> Self {
        let unique = Array(Set(elements)).sorted()
        return .set(unique)
    }

    public static func makeRecord(_ fields: [String: Self]) -> Self {
        let pairs = fields.keys.sorted().compactMap { key -> (Self, Self)? in
            guard let val = fields[key] else { return nil }
            return (Self.string(key), val)
        }
        return .function(pairs)
    }

    public static func makeFunction(_ mapping: [Self: Self]) -> Self {
        let pairs = mapping.keys.sorted().compactMap { key -> (Self, Self)? in
            guard let val = mapping[key] else { return nil }
            return (key, val)
        }
        return .function(pairs)
    }

    public static func makeFunction(pairs: [(Self, Self)]) -> Self {
        var dict: [Self: Self] = [:]
        dict.reserveCapacity(pairs.count)
        for (k, v) in pairs {
            dict[k] = v
        }
        return makeFunction(dict)
    }

    // MARK: - Convenience Accessors

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var intValue: Int? {
        if case .int(let i) = self { return i }
        return nil
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var setElements: [Self]? {
        if case .set(let elems) = self { return elems }
        return nil
    }

    public var sequenceElements: [Self]? {
        if case .sequence(let elems) = self { return elems }
        return nil
    }

    /// Domain of a function or sequence (1..Len(seq) for sequences).
    public var domain: [Self]? {
        switch self {
        case .function(let pairs):
            pairs.map(\.0)
        case .sequence(let elems):
            elems.isEmpty ? [] : (1...elems.count).map { .int($0) }
        default:
            nil
        }
    }

    /// Function/sequence/record application `f[arg]`.
    public func apply(_ arg: Self) -> Self? {
        switch self {
        case .function(let pairs):
            for (k, v) in pairs where k == arg {
                return v
            }
            return nil
        case .sequence(let elems):
            guard case .int(let idx) = arg, idx >= 1, idx <= elems.count else {
                return nil
            }
            return elems[idx - 1]
        default:
            return nil
        }
    }

    /// Record field access `r.field`.
    public func field(_ name: String) -> Self? {
        apply(.string(name))
    }

    /// Functional update `[f EXCEPT ![key] = val]`.
    public func updated(at key: Self, to value: Self) -> Self? {
        switch self {
        case .function(var pairs):
            for i in pairs.indices where pairs[i].0 == key {
                pairs[i].1 = value
                return .function(pairs)
            }
            return nil
        case .sequence(var elems):
            guard case .int(let idx) = key, idx >= 1, idx <= elems.count else {
                return nil
            }
            elems[idx - 1] = value
            return .sequence(elems)
        default:
            return nil
        }
    }

    // MARK: - Equatable / Hashable / Comparable

    private var typeRank: Int {
        switch self {
        case .bool: 0
        case .int: 1
        case .string: 2
        case .modelValue: 3
        case .set: 4
        case .sequence: 5
        case .function: 6
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.bool(let a), .bool(let b)): return a == b
        case (.int(let a), .int(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.modelValue(let a), .modelValue(let b)): return a == b
        case (.set(let a), .set(let b)): return a == b
        case (.sequence(let a), .sequence(let b)): return a == b
        case (.function(let a), .function(let b)):
            guard a.count == b.count else { return false }
            for i in a.indices {
                if a[i].0 != b[i].0 || a[i].1 != b[i].1 { return false }
            }
            return true
        // In TLA+, a sequence <<a, b>> is mathematically equivalent to the function (1 :> a @@ 2 :> b).
        case (.sequence(let seq), .function(let pairs)), (.function(let pairs), .sequence(let seq)):
            guard seq.count == pairs.count else { return false }
            for i in seq.indices {
                if pairs[i].0 != .int(i + 1) || pairs[i].1 != seq[i] { return false }
            }
            return true
        default:
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .bool(let b):
            hasher.combine(0)
            hasher.combine(b)
        case .int(let i):
            hasher.combine(1)
            hasher.combine(i)
        case .string(let s):
            hasher.combine(2)
            hasher.combine(s)
        case .modelValue(let m):
            hasher.combine(3)
            hasher.combine(m)
        case .set(let elems):
            hasher.combine(4)
            hasher.combine(elems)
        case .sequence(let elems):
            hasher.combine(5)
            hasher.combine(elems)
        case .function(let pairs):
            // Ensure functions with domain 1..n hash consistently with sequences
            if isSequenceShaped(pairs) {
                hasher.combine(5)
                hasher.combine(pairs.map(\.1))
            } else {
                hasher.combine(6)
                hasher.combine(pairs.count)
                for (k, v) in pairs {
                    hasher.combine(k)
                    hasher.combine(v)
                }
            }
        }
    }

    private func isSequenceShaped(_ pairs: [(Self, Self)]) -> Bool {
        for (idx, pair) in pairs.enumerated() where pair.0 != .int(idx + 1) {
            return false
        }
        return true
    }

    /// A function whose domain is exactly `1..n` IS a sequence in TLA+; ordering must agree with `==`/`hash`
    /// so canonical (sorted) sets do not depend on which representation produced the value.
    private var orderingCanonical: Self {
        if case .function(let pairs) = self, isSequenceShaped(pairs) {
            return .sequence(pairs.map(\.1))
        }
        return self
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        let lhs = lhs.orderingCanonical
        let rhs = rhs.orderingCanonical
        if lhs.typeRank != rhs.typeRank {
            return lhs.typeRank < rhs.typeRank
        }
        switch (lhs, rhs) {
        case (.bool(let a), .bool(let b)): return !a && b
        case (.int(let a), .int(let b)): return a < b
        case (.string(let a), .string(let b)): return a < b
        case (.modelValue(let a), .modelValue(let b)): return a < b
        case (.set(let a), .set(let b)):
            return lexicographicalLess(a, b)
        case (.sequence(let a), .sequence(let b)):
            return lexicographicalLess(a, b)
        case (.function(let a), .function(let b)):
            let count = min(a.count, b.count)
            for i in 0..<count {
                if a[i].0 != b[i].0 { return a[i].0 < b[i].0 }
                if a[i].1 != b[i].1 { return a[i].1 < b[i].1 }
            }
            return a.count < b.count
        default:
            return false
        }
    }

    private static func lexicographicalLess(_ a: [Self], _ b: [Self]) -> Bool {
        let count = min(a.count, b.count)
        for i in 0..<count where a[i] != b[i] {
            return a[i] < b[i]
        }
        return a.count < b.count
    }

    // MARK: - Formatting

    public var description: String {
        switch self {
        case .bool(let b): return b ? "TRUE" : "FALSE"
        case .int(let i): return String(i)
        case .string(let s):
            let escaped =
                s
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        case .modelValue(let m): return m
        case .set(let elems):
            return "{\(elems.map(\.description).joined(separator: ", "))}"
        case .sequence(let elems):
            return "<<\(elems.map(\.description).joined(separator: ", "))>>"
        case .function(let pairs):
            if pairs.isEmpty {
                return "<<>>"
            }
            let isRecord = pairs.allSatisfy { pair in
                if case .string(let key) = pair.0,
                   let first = key.first,
                   first.isLetter || first == "_",
                   key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
                    return true
                }
                return false
            }
            if isRecord {
                let body = pairs.map { pair -> String in
                    if case .string(let k) = pair.0 {
                        return "\(k) |-> \(pair.1.description)"
                    }
                    return "\(pair.0.description) :> \(pair.1.description)"
                }.joined(separator: ", ")
                return "[\(body)]"
            } else {
                let body = pairs.map { "\($0.0.description) :> \($0.1.description)" }.joined(separator: " @@ ")
                return "(\(body))"
            }
        }
    }
}

/// A concrete TLA+ state mapping each declared state variable name to its value.
public struct TLAState: Hashable, Sendable, CustomStringConvertible {
    public let values: [String: TLAValue]

    public init(_ values: [String: TLAValue]) {
        self.values = values
    }

    public subscript(variable: String) -> TLAValue? {
        values[variable]
    }

    public var sortedVariables: [String] {
        values.keys.sorted()
    }

    public var description: String {
        sortedVariables.compactMap { key in
            values[key].map { "\(key) = \($0)" }
        }.joined(separator: ", ")
    }
}
