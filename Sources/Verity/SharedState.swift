import Foundation

#if canImport(os)
    import os
#endif

// MARK: - Persistence Backends

/// Storage backend for ``SharedBox`` (in-memory, `UserDefaults`, or JSON file on disk).
public protocol PersistenceBackend<Value>: Sendable {
    associatedtype Value: Sendable
    func load() -> Value?
    func save(_ value: Value)
}

/// Ephemeral in-memory backend (default for tests and session-scoped shared state).
public final class InMemoryPersistence<Value: Sendable>: PersistenceBackend, Sendable {
    #if canImport(os)
        private let lock: OSAllocatedUnfairLock<Value?>
    #endif

    public init(initial: Value? = nil) {
        #if canImport(os)
            lock = OSAllocatedUnfairLock(initialState: initial)
        #endif
    }

    public func load() -> Value? {
        #if canImport(os)
            lock.withLock { $0 }
        #else
            nil
        #endif
    }

    public func save(_ value: Value) {
        #if canImport(os)
            lock.withLock { $0 = value }
        #endif
    }
}

/// `UserDefaults`-backed JSON persistence for Codable shared state.
public struct UserDefaultsPersistence<Value: Codable & Sendable>: PersistenceBackend {
    public let key: String
    public let suiteName: String?

    public init(key: String, suiteName: String? = nil) {
        self.key = key
        self.suiteName = suiteName
    }

    public func load() -> Value? {
        let defaults = suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    public func save(_ value: Value) {
        let defaults = suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        }
    }
}

/// Atomic JSON file persistence on disk for Codable shared state.
public struct FilePersistence<Value: Codable & Sendable>: PersistenceBackend {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func load() -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    public func save(_ value: Value) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(value) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Reactive Thread-Safe SharedBox

/// Reactive, thread-safe shared state container backed by any ``PersistenceBackend``.
///
/// Multiple features or `ViewModel` work handlers can read/mutate a `SharedBox` and subscribe to
/// changes via `values` (`AsyncStream<Value>`).
public final class SharedBox<Value: Equatable & Sendable>: Sendable {
    private struct Storage: Sendable {
        var value: Value
        var continuations: [UUID: AsyncStream<Value>.Continuation] = [:]
    }

    private let backend: any PersistenceBackend<Value>
    #if canImport(os)
        private let lock: OSAllocatedUnfairLock<Storage>
    #endif

    public init(
        wrappedValue: Value,
        backend: any PersistenceBackend<Value> = InMemoryPersistence<Value>()
    ) {
        self.backend = backend
        let initial = backend.load() ?? wrappedValue
        #if canImport(os)
            lock = OSAllocatedUnfairLock(initialState: Storage(value: initial))
        #endif
    }

    /// Current shared value.
    public var value: Value {
        get {
            #if canImport(os)
                lock.withLock(\.value)
            #else
                fatalError("SharedBox requires OSAllocatedUnfairLock")
            #endif
        }
        set {
            mutate { $0 = newValue }
        }
    }

    /// Atomically mutates the shared value, persists it if changed, and notifies all subscribers.
    @discardableResult
    public func mutate<R: Sendable>(_ body: @Sendable (inout Value) -> R) -> R {
        #if canImport(os)
            let outcome: MutationOutcome<R> = lock.withLock { storage in
                let old = storage.value
                let res = body(&storage.value)
                let didChange = storage.value != old
                return MutationOutcome(
                    result: res,
                    changed: didChange,
                    newValue: storage.value,
                    continuations: didChange ? Array(storage.continuations.values) : []
                )
            }
            if outcome.changed {
                backend.save(outcome.newValue)
                for cont in outcome.continuations {
                    cont.yield(outcome.newValue)
                }
            }
            return outcome.result
        #else
            fatalError("SharedBox requires OSAllocatedUnfairLock")
        #endif
    }

    private struct MutationOutcome<R: Sendable>: Sendable {
        let result: R
        let changed: Bool
        let newValue: Value
        let continuations: [AsyncStream<Value>.Continuation]
    }

    /// `AsyncStream` that immediately yields the current value and then every subsequent distinct update.
    public var values: AsyncStream<Value> {
        let id = UUID()
        return AsyncStream { continuation in
            #if canImport(os)
                let initial = self.lock.withLock { storage -> Value in
                    storage.continuations[id] = continuation
                    return storage.value
                }
                continuation.yield(initial)
                continuation.onTermination = { [weak self] _ in
                    self?.lock.withLock { storage in
                        _ = storage.continuations.removeValue(forKey: id)
                    }
                }
            #endif
        }
    }
}

// MARK: - @SharedValue Property Wrapper for State Structs

/// Property wrapper embedding shared state inside a `StateMachine.State` struct.
///
/// - When initialized with `wrappedValue:` (e.g., inside `initialState` for formal proofs), operates with
///   pure value semantics so BFS branches never cross-contaminate one another.
/// - When bound to a live ``SharedBox`` (`SharedValue(box:)`), reads and writes synchronize with the box
///   and broadcast changes across all sharing features while preserving value-based `Hashable`/`Equatable`.
@propertyWrapper
public struct SharedValue<Value: Hashable & Sendable>: Hashable, Sendable, CustomStringConvertible {
    private var snapshot: Value
    private let box: SharedBox<Value>?

    public init(wrappedValue: Value) {
        snapshot = wrappedValue
        box = nil
    }

    public init(box: SharedBox<Value>) {
        snapshot = box.value
        self.box = box
    }

    public var wrappedValue: Value {
        get { box?.value ?? snapshot }
        set {
            snapshot = newValue
            box?.value = newValue
        }
    }

    public var projectedValue: SharedBox<Value>? {
        box
    }

    public var description: String {
        "\(wrappedValue)"
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.wrappedValue == rhs.wrappedValue
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(wrappedValue)
    }
}
