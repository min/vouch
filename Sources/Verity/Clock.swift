import Foundation

/// Abstraction over async sleep/timing so debounced and delayed `AsyncWork` runs on the real
/// system clock in production (`LiveClock`) and deterministically with zero real waiting in tests (`TestClock`).
public protocol VerityClock: Sendable {
    func sleep(for duration: Duration) async throws
}

/// Production clock backed by Swift's `Task.sleep(for:)`.
public struct LiveClock: VerityClock {
    public init() {}

    public func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

/// Clock that completes sleeps immediately (still honoring `Task.checkCancellation()`).
public struct ImmediateClock: VerityClock {
    public init() {}

    public func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        await Task.yield()
        try Task.checkCancellation()
    }
}

/// Deterministic virtual clock for testing debounced or time-delayed `ViewModel` work without flaky real sleeps.
///
/// ```swift
/// let clock = TestClock()
/// let vm = ViewModel(SearchMachine(), clock: clock) { ... }
/// vm.send(.queryChanged("sw"))
/// vm.send(.queryChanged("swift"))
/// await clock.advance(by: .milliseconds(300))
/// await vm.waitForWork()
/// ```
public final class TestClock: VerityClock, Sendable {
    private struct Waiter: Sendable {
        let id: UUID
        let wakeAt: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct SleeperObserver: Sendable {
        let minimumCount: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private struct Storage: Sendable {
        var now: Duration = .zero
        var waiters: [Waiter] = []
        var sleeperObservers: [SleeperObserver] = []
    }

    private let lock = Locked(Storage())

    public init() {}

    /// Current virtual elapsed time on this clock.
    public var now: Duration {
        withLock { $0.now }
    }

    /// Number of tasks currently suspended in `sleep(for:)`.
    public var pendingSleepCount: Int {
        withLock { $0.waiters.count }
    }

    /// Suspends until at least `count` tasks are suspended in `sleep(for:)`.
    ///
    /// Use this before ``advance(by:)`` when the sleeper is started on another executor (for example a
    /// debounced `ViewModel` work item), so the advance is guaranteed to see it:
    ///
    /// ```swift
    /// vm.send(.queryChanged("a"))
    /// await clock.waitForSleepers()
    /// await clock.advance(by: .milliseconds(300))
    /// ```
    public func waitForSleepers(_ count: Int = 1) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyThere = withLock { storage -> Bool in
                if storage.waiters.count >= count { return true }
                storage.sleeperObservers.append(SleeperObserver(minimumCount: count, continuation: continuation))
                return false
            }
            if alreadyThere {
                continuation.resume()
            }
        }
    }

    public func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        if duration <= .zero {
            await Task.yield()
            try Task.checkCancellation()
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let registration = withLock { storage -> [SleeperObserver]? in
                    if Task.isCancelled {
                        return nil
                    }
                    storage.waiters.append(
                        Waiter(
                            id: waiterID,
                            wakeAt: storage.now + duration,
                            continuation: continuation
                        )
                    )
                    let sleeping = storage.waiters.count
                    let satisfied = storage.sleeperObservers.filter { $0.minimumCount <= sleeping }
                    storage.sleeperObservers.removeAll { $0.minimumCount <= sleeping }
                    return satisfied
                }
                guard let satisfiedObservers = registration else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                for observer in satisfiedObservers {
                    observer.continuation.resume()
                }
            }
        } onCancel: {
            let removed: Waiter? = self.withLock { storage in
                guard let idx = storage.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return storage.waiters.remove(at: idx)
            }
            removed?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Advances virtual time by `duration`, waking any sleepers scheduled at or before the new time.
    ///
    /// Only tasks already suspended in `sleep(for:)` are woken. Work launched on another executor just
    /// before this call (for example a debounced `ViewModel` task) may not have reached its sleep yet;
    /// call ``waitForSleepers(_:)`` first to make that deterministic.
    public func advance(by duration: Duration) async {
        // Yield briefly so newly spawned tasks reach `clock.sleep(for:)` before we wake them.
        await Task.yield()
        let target = withLock { $0.now + duration }
        while true {
            let nextDue: [Waiter] = withLock { storage in
                let due = storage.waiters.filter { $0.wakeAt <= target }
                if due.isEmpty {
                    storage.now = target
                    return []
                }
                let earliest = due.map(\.wakeAt).min() ?? target
                storage.now = earliest
                let ready = storage.waiters.filter { $0.wakeAt <= earliest }
                storage.waiters.removeAll { $0.wakeAt <= earliest }
                return ready
            }
            if nextDue.isEmpty { break }
            for waiter in nextDue {
                waiter.continuation.resume()
            }
            await Task.yield()
        }
        await Task.yield()
    }

    /// Advances virtual time through all scheduled sleepers until none remain.
    public func run() async {
        await Task.yield()
        while true {
            let nextWake: Duration? = withLock { storage in
                storage.waiters.map(\.wakeAt).min()
            }
            guard let nextWake else { break }
            let delta = nextWake - now
            await advance(by: delta > .zero ? delta : .zero)
        }
    }

    private func withLock<R: Sendable>(_ body: @Sendable (inout Storage) -> R) -> R {
        lock.withLock(body)
    }
}
