import Foundation

// MARK: - Persistence Backends

/// Storage backend for ``SharedBox`` (in-memory, `UserDefaults`, or JSON file on disk).
public protocol PersistenceBackend<Value>: Sendable {
    associatedtype Value: Sendable
    func load() -> Value?
    func save(_ value: Value)
}

/// Ephemeral in-memory backend (default for tests and session-scoped shared state).
public final class InMemoryPersistence<Value: Sendable>: PersistenceBackend, Sendable {
    private let storage: Locked<Value?>

    public init(initial: Value? = nil) {
        storage = Locked(initial)
    }

    public func load() -> Value? {
        storage.withLock { $0 }
    }

    public func save(_ value: Value) {
        storage.withLock { $0 = value }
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

// MARK: - SharedBox Change Fan-Out

/// Process-wide fan-out telling live `ViewModel`s that some ``SharedBox`` changed, so a feature whose
/// `State` embeds `@SharedValue(box:)` re-renders even when another feature (or a work handler) wrote it.
enum SharedBoxChangeCenter {
    private static let listeners = Locked<[UUID: @Sendable (ObjectIdentifier) -> Void]>([:])

    static func register(_ listener: @escaping @Sendable (ObjectIdentifier) -> Void) -> UUID {
        let id = UUID()
        listeners.withLock { $0[id] = listener }
        return id
    }

    static func unregister(_ id: UUID) {
        listeners.withLock { _ = $0.removeValue(forKey: id) }
    }

    static func post(_ box: ObjectIdentifier) {
        let current = listeners.withLock { Array($0.values) }
        for listener in current {
            listener(box)
        }
    }
}

// MARK: - Reactive Thread-Safe SharedBox

/// Reactive, thread-safe shared state container backed by any ``PersistenceBackend``.
///
/// Multiple features or `ViewModel` work handlers can read/mutate a `SharedBox` and subscribe to
/// changes via `values` (`AsyncStream<Value>`). Every live `ViewModel` whose `State` embeds the box
/// through `@SharedValue(box:)` notifies its observers when the box changes.
///
/// Subscribers and the persistence backend always see updates in mutation order: values are yielded
/// while the box's lock is held, and a save that lost a race to a newer one is skipped rather than
/// written last.
public final class SharedBox<Value: Equatable & Sendable>: Sendable {
    private struct Storage: Sendable {
        var value: Value
        var version: UInt64 = 0
        var continuations: [UUID: AsyncStream<Value>.Continuation] = [:]
    }

    private let backend: any PersistenceBackend<Value>
    private let storage: Locked<Storage>
    /// Version of the most recent value handed to `backend.save`, serializing persistence.
    private let lastSavedVersion = Locked<UInt64>(0)

    public init(
        wrappedValue: Value,
        backend: any PersistenceBackend<Value> = InMemoryPersistence<Value>()
    ) {
        self.backend = backend
        let initial = backend.load() ?? wrappedValue
        storage = Locked(Storage(value: initial))
    }

    /// Current shared value.
    public var value: Value {
        get {
            storage.withLock(\.value)
        }
        set {
            mutate { $0 = newValue }
        }
    }

    /// Atomically mutates the shared value, persists it if changed, and notifies all subscribers.
    @discardableResult
    public func mutate<R: Sendable>(_ body: @Sendable (inout Value) -> R) -> R {
        let outcome: MutationOutcome<R> = storage.withLock { storage in
            let old = storage.value
            let res = body(&storage.value)
            let didChange = storage.value != old
            if didChange {
                storage.version += 1
                // Yield under the lock so concurrent mutations reach subscribers in mutation order.
                for cont in storage.continuations.values {
                    cont.yield(storage.value)
                }
            }
            return MutationOutcome(
                result: res,
                changed: didChange,
                newValue: storage.value,
                version: storage.version
            )
        }
        if outcome.changed {
            let backend = backend
            lastSavedVersion.withLock { saved in
                // A newer value already reached the backend: writing this one would leave it stale.
                guard outcome.version > saved else { return }
                saved = outcome.version
                backend.save(outcome.newValue)
            }
            SharedBoxChangeCenter.post(ObjectIdentifier(self))
        }
        return outcome.result
    }

    private struct MutationOutcome<R: Sendable>: Sendable {
        let result: R
        let changed: Bool
        let newValue: Value
        let version: UInt64
    }

    /// `AsyncStream` that immediately yields the current value and then every subsequent distinct update.
    public var values: AsyncStream<Value> {
        let id = UUID()
        return AsyncStream { continuation in
            self.storage.withLock { storage in
                storage.continuations[id] = continuation
                continuation.yield(storage.value)
            }
            continuation.onTermination = { [weak self] _ in
                self?.storage.withLock { storage in
                    _ = storage.continuations.removeValue(forKey: id)
                }
            }
        }
    }
}

// MARK: - @SharedValue Property Wrapper for State Structs

/// Property wrapper embedding shared state inside a `StateMachine.State` struct.
///
/// - When initialized with `wrappedValue:` (e.g., inside `initialState` for formal proofs), operates with
///   pure value semantics so BFS branches never cross-contaminate one another.
/// - When bound to a live ``SharedBox`` (`SharedValue(box:)`), reads and writes synchronize with the box
///   while preserving value-based `Hashable`/`Equatable`. Every live `ViewModel` whose `State` embeds the
///   box notifies its `observe` / `states` / SwiftUI observers when the box changes, whether the write came
///   from its own reducer, another feature, or a background work handler.
package protocol SharedValueProtocol {
    var hasLiveBox: Bool { get }
}

@propertyWrapper
public struct SharedValue<Value: Hashable & Sendable>: Hashable, Sendable, CustomStringConvertible,
    SharedValueProtocol {
    private var snapshot: Value
    private let box: SharedBox<Value>?

    package var hasLiveBox: Bool {
        box != nil
    }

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
