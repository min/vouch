import Foundation
import Observation
import os

#if canImport(SwiftUI)
    import SwiftUI
#endif

/// Thread-safe handle allowing long-running background work to emit multiple intents
/// (e.g., progress updates, streaming chunks, completion) back onto the `ViewModel`'s `@MainActor`.
public struct IntentSink<Intent: Sendable>: Sendable {
    private let _send: @Sendable (Intent) async -> Void

    public init(_ send: @escaping @Sendable (Intent) async -> Void) {
        _send = send
    }

    /// Delivers `intent` to the `ViewModel` on `@MainActor` unless the calling `Task` was cancelled.
    public func callAsFunction(_ intent: Intent) async {
        guard !Task.isCancelled else { return }
        await _send(intent)
    }
}

/// Auto-cancelling subscription token returned by `ViewModel.observe(...)` and `ScopedViewModel.observe(...)`.
/// Ideal for `UIViewController` and `UIView`: cancels automatically when deallocated or when `.cancel()` is called.
public final class ObservationToken: Hashable, Sendable {
    public let id = UUID()
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    private let onCancel: @Sendable () -> Void

    init(onCancel: @escaping @Sendable () -> Void) {
        self.onCancel = onCancel
    }

    public var isCancelled: Bool {
        cancelled.withLock { $0 }
    }

    /// Cancels the observation immediately. Safe to call multiple times.
    public func cancel() {
        let shouldFire = cancelled.withLock { flag -> Bool in
            if flag { return false }
            flag = true
            return true
        }
        if shouldFire {
            onCancel()
        }
    }

    /// Convenience helper mirroring Combine's `store(in:)` for storing multiple tokens on a `UIViewController` /
    /// `UIView`.
    public func store(in set: inout Set<ObservationToken>) {
        set.insert(self)
    }

    deinit {
        cancel()
    }

    public static func == (lhs: ObservationToken, rhs: ObservationToken) -> Bool {
        lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

/// Handle returned by `ViewModel.send(_:)` allowing callers (e.g. SwiftUI views or `UIViewController` lifecycle
/// methods)
/// to cancel or await the specific in-flight work spawned by that dispatched intent.
@MainActor
public struct IntentHandle: Hashable {
    public let id: UUID
    private let _cancel: @MainActor () -> Void
    private let _isRunning: @MainActor () -> Bool
    private let _wait: @MainActor () async -> Void

    init(
        id: UUID,
        cancel: @escaping @MainActor () -> Void,
        isRunning: @escaping @MainActor () -> Bool,
        wait: @escaping @MainActor () async -> Void
    ) {
        self.id = id
        _cancel = cancel
        _isRunning = isRunning
        _wait = wait
    }

    /// Whether any work spawned by this intent dispatch is still running.
    public var isRunning: Bool {
        _isRunning()
    }

    /// Cancels all in-flight work spawned by this intent dispatch and invokes
    /// `StateMachine.cancellationIntent(for:)` if configured.
    public func cancel() {
        _cancel()
    }

    /// Suspends until all work spawned by this specific intent dispatch has finished or been cancelled.
    public func wait() async {
        await _wait()
    }

    public nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id
    }

    public nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

/// `@Observable @MainActor` MVVM/MVI runtime shell driven by a formally verifiable `StateMachine`.
///
/// Works seamlessly across SwiftUI (`@Observable`, `@dynamicMemberLookup`, `binding`),
/// UIKit (`UIViewController` / `UIView` via `observe`, deduplicated `observe(\.slice)`, `states`),
/// and AppKit.
/// - State updates always happen on `@MainActor`.
/// - Async `Work` executes off `@MainActor` via `Task.detached` by default (configurable via
/// `StateMachine.executor(for:)`).
/// - Every `send(_:)` returns a cancellable `IntentHandle`, and `cancel(_:)` / `cancel(where:)`
///   allow cancelling active intents at any time.
@MainActor
@dynamicMemberLookup
public final class ViewModel<M: StateMachine>: Observable {
    private let observationRegistrar = ObservationRegistrar()
    private var _state: M.State
    private var _inFlightWork: Set<M.Work> = []

    public var state: M.State {
        observationRegistrar.access(self, keyPath: \.state)
        return _state
    }

    public var inFlightWork: Set<M.Work> {
        observationRegistrar.access(self, keyPath: \.inFlightWork)
        return _inFlightWork
    }

    private struct RunningTask {
        let intentID: UUID
        let originIntent: M.Intent
        let work: M.Work
        let task: Task<Void, Never>
    }

    private let machine: M

    private let workRunner: (@Sendable (M.Work, IntentSink<M.Intent>) async -> Void)?

    private let mainActorRunner: (@MainActor (M.Work, IntentSink<M.Intent>) async -> Void)?

    private let onInvariantViolation: (@MainActor (String, M.State) -> Void)?

    private let clock: any VerityClock

    private var runningTasks: [UUID: RunningTask] = [:]

    private var observers: [UUID: @MainActor (M.State) -> Void] = [:]

    private var streamContinuations: [UUID: AsyncStream<M.State>.Continuation] = [:]

    private var isDispatching = false

    private var pendingDispatches: [(intentID: UUID, intent: M.Intent)] = []

    /// Creates a `ViewModel` with a single-result async work handler (runs off `@MainActor` via `Task.detached`).
    public init(
        _ machine: M,
        clock: (any VerityClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil,
        onMainActor: (@MainActor (M.Work, IntentSink<M.Intent>) async -> Void)? = nil,
        perform workHandler: @escaping @Sendable (M.Work) async -> M.Intent?
    ) {
        self.machine = machine
        self._state = machine.initialState
        self.clock = clock ?? ServiceValues.current.clock
        self.workRunner = { work, send in
            if let intent = await workHandler(work) {
                await send(intent)
            }
        }
        self.mainActorRunner = onMainActor
        self.onInvariantViolation = onInvariantViolation
        self.checkRuntimeInvariants()
    }

    /// Creates a `ViewModel` with a streaming work handler capable of emitting multiple intents
    /// (such as progress updates or streamed chunks) from a background thread.
    public init(
        _ machine: M,
        clock: (any VerityClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil,
        onMainActor: (@MainActor (M.Work, IntentSink<M.Intent>) async -> Void)? = nil,
        stream workHandler: @escaping @Sendable (M.Work, IntentSink<M.Intent>) async -> Void
    ) {
        self.machine = machine
        self._state = machine.initialState
        self.clock = clock ?? ServiceValues.current.clock
        self.workRunner = workHandler
        self.mainActorRunner = onMainActor
        self.onInvariantViolation = onInvariantViolation
        self.checkRuntimeInvariants()
    }

    /// Creates a `ViewModel` for a synchronous `StateMachine` with no async work (`Work == Never`).
    public init(
        _ machine: M,
        clock: (any VerityClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil
    ) where M.Work == Never {
        self.machine = machine
        self._state = machine.initialState
        self.clock = clock ?? ServiceValues.current.clock
        self.workRunner = nil
        self.mainActorRunner = nil
        self.onInvariantViolation = onInvariantViolation
        self.checkRuntimeInvariants()
    }

    /// Creates a `ViewModel` for a `StateMachine` using self-describing `AsyncWork<Operation, Intent>`.
    /// Automatically dispatches `onSuccess` when `run(operation)` returns normally, `onFailure` when it throws,
    /// `onComplete` for `.run(...)` items, and routes `.stream(...)` items to `onStream` — eliminating `do / catch`
    /// boilerplate. Defaults `clock` to `@Service(\.clock)` (`ServiceValues.current.clock`).
    public init<Operation: Hashable & Sendable>(
        _ machine: M,
        clock: (any VerityClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil,
        onMainActor: (@MainActor (Operation) async throws -> Void)? = nil,
        onStream: (@Sendable (Operation, IntentSink<M.Intent>) async -> Void)? = nil,
        run operationHandler: @escaping @Sendable (Operation) async throws -> Void
    ) where M.Work == AsyncWork<Operation, M.Intent> {
        self.machine = machine
        self._state = machine.initialState
        self.clock = clock ?? ServiceValues.current.clock
        self.onInvariantViolation = onInvariantViolation
        self.workRunner = { work, send in
            switch work.kind {
            case .run(let onComplete):
                try? await operationHandler(work.operation)
                if !Task.isCancelled {
                    await send(onComplete)
                }
            case .throwing(let onSuccess, let onFailure):
                do {
                    try await operationHandler(work.operation)
                    if !Task.isCancelled {
                        await send(onSuccess)
                    }
                } catch {
                    if !Task.isCancelled {
                        await send(onFailure)
                    }
                }
            case .branching(let outcomes):
                try? await operationHandler(work.operation)
                if !Task.isCancelled, let first = outcomes.first {
                    await send(first)
                }
            case .stream:
                if let onStream {
                    await onStream(work.operation, send)
                } else {
                    try? await operationHandler(work.operation)
                }
            }
        }
        if let onMainActor {
            self.mainActorRunner = { work, send in
                switch work.kind {
                case .run(let onComplete):
                    try? await onMainActor(work.operation)
                    if !Task.isCancelled {
                        await send(onComplete)
                    }
                case .throwing(let onSuccess, let onFailure):
                    do {
                        try await onMainActor(work.operation)
                        if !Task.isCancelled {
                            await send(onSuccess)
                        }
                    } catch {
                        if !Task.isCancelled {
                            await send(onFailure)
                        }
                    }
                case .branching(let outcomes):
                    try? await onMainActor(work.operation)
                    if !Task.isCancelled, let first = outcomes.first {
                        await send(first)
                    }
                case .stream:
                    if let onStream {
                        await onStream(work.operation, send)
                    } else {
                        try? await onMainActor(work.operation)
                    }
                }
            }
        } else {
            self.mainActorRunner = nil
        }
        self.checkRuntimeInvariants()
    }

    deinit {
        for entry in runningTasks.values {
            entry.task.cancel()
        }
        for cont in streamContinuations.values {
            cont.finish()
        }
    }

    /// Direct read access to `state` properties (e.g. `viewModel.phase`).
    /// When `M.State` conforms to ``FieldObservableState`` (via `@ObservableState`), SwiftUI tracks
    /// this specific field key path so unrelated mutations do not invalidate the reading view.
    public subscript<Value>(dynamicMember keyPath: KeyPath<M.State, Value>) -> Value {
        if M.State.self is any FieldObservableState.Type {
            observationRegistrar.access(self, keyPath: (\ViewModel<M>.state).appending(path: keyPath))
        } else {
            observationRegistrar.access(self, keyPath: \.state)
        }
        return _state[keyPath: keyPath]
    }

    // MARK: - Dispatch & Cancellation

    /// Sends a user or system `Intent` through the pure `StateMachine` reducer,
    /// cancelling matching in-flight work and launching any newly returned work.
    /// Returns an `IntentHandle` that can cancel or await the work spawned by this dispatch.
    @discardableResult
    public func send(_ intent: M.Intent) -> IntentHandle {
        let intentID = UUID()
        let handle = IntentHandle(
            id: intentID,
            cancel: { [weak self] in
                self?.cancelIntent(id: intentID, originIntent: intent)
            },
            isRunning: { [weak self] in
                guard let self else { return false }
                return self.runningTasks.values.contains { $0.intentID == intentID }
                    || self.pendingDispatches.contains { $0.intentID == intentID }
            },
            wait: { [weak self] in
                await self?.waitForIntent(id: intentID)
            }
        )

        pendingDispatches.append((intentID: intentID, intent: intent))
        if !isDispatching {
            drainPendingDispatches()
        }
        return handle
    }

    private func drainPendingDispatches() {
        isDispatching = true
        defer { isDispatching = false }

        while !pendingDispatches.isEmpty {
            let next = pendingDispatches.removeFirst()
            processDispatch(intentID: next.intentID, intent: next.intent)
        }
    }

    private func processDispatch(intentID: UUID, intent: M.Intent) {
        let previousState = _state
        var nextState = _state
        let spawnedWork = machine.reduce(&nextState, intent: intent)
        commitState(from: previousState, to: nextState)
        checkRuntimeInvariants()

        // Cancel any in-flight tasks matching `shouldCancel` or `SelfDescribingWork.cancelsSameGroupOnSpawn`
        // before launching newly spawned work or notifying observers.
        let cancelGroupsToSupersede: Set<String> = Set(
            spawnedWork.compactMap { item in
                guard let sd = item as? any SelfDescribingWork, sd.cancelsSameGroupOnSpawn else { return nil }
                return sd.autoCancelGroup
            }
        )
        let idsToCancel = runningTasks.compactMap { id, entry -> UUID? in
            if machine.shouldCancel(entry.work, on: intent, state: state) { return id }
            if !cancelGroupsToSupersede.isEmpty,
               let sd = entry.work as? any SelfDescribingWork,
               let grp = sd.autoCancelGroup,
               cancelGroupsToSupersede.contains(grp) {
                return id
            }
            return nil
        }
        for id in idsToCancel {
            runningTasks.removeValue(forKey: id)?.task.cancel()
        }
        refreshInFlightSet()

        // Launch newly spawned work tied to this `intentID` before notifying observers so
        // `inFlightWork` is consistent and any reentrant dispatch sees and can cancel it cleanly.
        for item in spawnedWork {
            launch(item, intentID: intentID, originIntent: intent)
        }

        if nextState != previousState {
            notifyObservers(nextState)
        }
    }

    /// Cancels all in-flight work spawned by the dispatch corresponding to `handle`.
    public func cancel(_ handle: IntentHandle) {
        handle.cancel()
    }

    /// Cancels all currently running work that was spawned by `intent`
    /// and dispatches `StateMachine.cancellationIntent(for:)` if configured.
    public func cancel(_ intent: M.Intent) {
        cancel(where: { $0 == intent })
    }

    /// Cancels all currently running work whose originating intent satisfies `predicate`
    /// and dispatches `StateMachine.cancellationIntent(for:)` for each distinct cancelled intent.
    public func cancel(where predicate: (M.Intent) -> Bool) {
        let matched = runningTasks.filter { predicate($0.value.originIntent) }
        guard !matched.isEmpty else { return }

        var distinctOrigins: [M.Intent] = []
        var seen: Set<M.Intent> = []
        for (taskID, entry) in matched {
            runningTasks.removeValue(forKey: taskID)?.task.cancel()
            if seen.insert(entry.originIntent).inserted {
                distinctOrigins.append(entry.originIntent)
            }
        }
        refreshInFlightSet()

        for origin in distinctOrigins {
            if let cancelIntent = machine.cancellationIntent(for: origin) {
                send(cancelIntent)
            }
        }
    }

    /// Cancels all currently running async work across all intents.
    public func cancelAllWork() {
        for entry in runningTasks.values {
            entry.task.cancel()
        }
        runningTasks.removeAll()
        refreshInFlightSet()
    }

    /// Suspends until all currently in-flight work (and any work it chains) has finished.
    public func waitForWork() async {
        while !runningTasks.isEmpty {
            let snapshot = runningTasks.values.map(\.task)
            for task in snapshot {
                await task.value
            }
        }
    }

    // MARK: - UIKit / AppKit / Imperative Observation

    /// Observes every state change on `@MainActor`. Fires immediately with the current state
    /// when `deliverInitial` is `true`, and automatically stops when the returned `ObservationToken`
    /// is deallocated or cancelled.
    public func observe(
        deliverInitial: Bool = true,
        _ handler: @escaping @MainActor (M.State) -> Void
    ) -> ObservationToken {
        let observerID = UUID()
        let token = ObservationToken { [weak self] in
            Task { @MainActor [weak self] in
                self?.observers.removeValue(forKey: observerID)
            }
        }
        observers[observerID] = { [weak token] newState in
            guard let token, !token.isCancelled else { return }
            handler(newState)
        }
        if deliverInitial {
            handler(state)
        }
        return token
    }

    /// Observes a specific `Equatable` slice of `State` (e.g. `\.screenPhase`) on `@MainActor`,
    /// automatically deduplicating consecutive equal values so UIKit views only re-render when
    /// their slice actually changes.
    public func observe<Slice: Equatable>(
        _ keyPath: KeyPath<M.State, Slice>,
        deliverInitial: Bool = true,
        _ handler: @escaping @MainActor (Slice) -> Void
    ) -> ObservationToken {
        var lastValue: Slice?
        if !deliverInitial {
            lastValue = state[keyPath: keyPath]
        }
        return observe(deliverInitial: deliverInitial) { newState in
            let nextSlice = newState[keyPath: keyPath]
            if lastValue != nextSlice {
                lastValue = nextSlice
                handler(nextSlice)
            }
        }
    }

    /// An `AsyncStream` yielding the current state immediately followed by every subsequent state change.
    public var states: AsyncStream<M.State> {
        let streamID = UUID()
        return AsyncStream { continuation in
            continuation.yield(self.state)
            self.streamContinuations[streamID] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.streamContinuations.removeValue(forKey: streamID)
                }
            }
        }
    }

    #if canImport(SwiftUI)
        /// Creates a two-way SwiftUI `Binding` that reads `keyPath` from `state` and dispatches `send(newValue)`.
        public func binding<Value>(
            _ keyPath: KeyPath<M.State, Value>,
            send intentForValue: @escaping @MainActor (Value) -> M.Intent
        ) -> Binding<Value> {
            Binding(
                get: { self.state[keyPath: keyPath] },
                set: { self.send(intentForValue($0)) }
            )
        }
    #endif

    // MARK: - Scoping for Child Views / ViewControllers

    /// Creates a focused child projection for a SwiftUI subview, `UIView`, or child `UIViewController`.
    /// Reads track the parent `ViewModel`'s `@Observable` state with zero state duplication,
    /// and `send` / `cancel` / `observe` / `states` forward seamlessly to the parent.
    public func scope<ChildState: Hashable & Sendable, ChildIntent: Hashable & Sendable>(
        state statePath: KeyPath<M.State, ChildState>,
        intent embedIntent: @escaping @Sendable (ChildIntent) -> M.Intent
    ) -> ScopedViewModel<ChildState, ChildIntent> {
        ScopedViewModel(
            getState: { [weak self] in
                guard let self else {
                    fatalError("Parent ViewModel was deallocated while ScopedViewModel was accessed")
                }
                return self.state[keyPath: statePath]
            },
            send: { [weak self] childIntent in
                guard let self else {
                    return IntentHandle(id: UUID(), cancel: {}, isRunning: { false }, wait: {})
                }
                return self.send(embedIntent(childIntent))
            },
            cancel: { [weak self] childIntent in
                self?.cancel(embedIntent(childIntent))
            },
            observe: { [weak self] deliverInitial, handler in
                guard let self else { return ObservationToken {} }
                return self.observe(statePath, deliverInitial: deliverInitial, handler)
            }
        )
    }

    // MARK: - Internal Helpers

    private func notifyObservers(_ newState: M.State) {
        let activeObservers = Array(observers.values)
        for notify in activeObservers {
            notify(newState)
        }
        for cont in streamContinuations.values {
            cont.yield(newState)
        }
    }

    private func cancelIntent(id intentID: UUID, originIntent: M.Intent) {
        let removedPending = pendingDispatches.contains { $0.intentID == intentID }
        if removedPending {
            pendingDispatches.removeAll { $0.intentID == intentID }
        }
        let idsToCancel = runningTasks.compactMap { taskID, entry -> UUID? in
            entry.intentID == intentID ? taskID : nil
        }
        guard removedPending || !idsToCancel.isEmpty else { return }

        for taskID in idsToCancel {
            runningTasks.removeValue(forKey: taskID)?.task.cancel()
        }
        refreshInFlightSet()

        if let cancelIntent = machine.cancellationIntent(for: originIntent) {
            send(cancelIntent)
        }
    }

    private func waitForIntent(id intentID: UUID) async {
        while true {
            let tasks = runningTasks.values.filter { $0.intentID == intentID }.map(\.task)
            if tasks.isEmpty { break }
            for task in tasks {
                await task.value
            }
        }
    }

    private func launch(_ work: M.Work, intentID: UUID, originIntent: M.Intent) {
        guard let runner = workRunner else { return }
        let taskID = UUID()
        let executor = machine.executor(for: work)

        let sink = IntentSink<M.Intent> { [weak self] intent in
            await MainActor.run { [weak self] in
                guard let self, self.runningTasks[taskID] != nil else { return }
                self.send(intent)
            }
        }

        let finish: @Sendable () async -> Void = { [weak self] in
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.runningTasks.removeValue(forKey: taskID)
                self.refreshInFlightSet()
            }
        }

        let task: Task<Void, Never>
        let debounce = (work as? any SelfDescribingWork)?.debounceDuration
        let activeClock = clock
        switch executor {
        case .background(let priority):
            // Detached task guarantees execution OFF @MainActor even under Swift 6.2 approachable concurrency.
            task = Task.detached(priority: priority) {
                if let debounce, debounce > .zero {
                    do {
                        try await activeClock.sleep(for: debounce)
                    } catch {
                        await finish()
                        return
                    }
                }
                if !Task.isCancelled {
                    await runner(work, sink)
                }
                await finish()
            }
        case .mainActor:
            let uiRunner = mainActorRunner
            task = Task { @MainActor in
                if let debounce, debounce > .zero {
                    do {
                        try await activeClock.sleep(for: debounce)
                    } catch {
                        await finish()
                        return
                    }
                }
                if !Task.isCancelled {
                    if let uiRunner {
                        await uiRunner(work, sink)
                    } else {
                        await runner(work, sink)
                    }
                }
                await finish()
            }
        }

        runningTasks[taskID] = RunningTask(
            intentID: intentID,
            originIntent: originIntent,
            work: work,
            task: task
        )
        refreshInFlightSet()
    }

    private func commitState(from oldState: M.State, to nextState: M.State) {
        if let fieldObs = M.State.self as? any FieldObservableState.Type {
            commitFieldObservable(fieldObs, from: oldState, to: nextState)
        } else {
            observationRegistrar.withMutation(of: self, keyPath: \.state) {
                _state = nextState
            }
        }
    }

    private func commitFieldObservable<T: FieldObservableState>(
        _: T.Type,
        from oldState: M.State,
        to nextState: M.State
    ) {
        let rawStatePath: PartialKeyPath<ViewModel<M>> = \.state
        guard let oldTyped = oldState as? T,
              let newTyped = nextState as? T,
              let statePath = rawStatePath as? KeyPath<ViewModel<M>, T> else {
            observationRegistrar.withMutation(of: self, keyPath: \.state) {
                _state = nextState
            }
            return
        }
        T.withChangedFieldNotifications(
            from: oldTyped,
            to: newTyped,
            on: self,
            statePath: statePath,
            registrar: observationRegistrar
        ) {
            _state = nextState
        }
    }

    private func refreshInFlightSet() {
        let next = Set(runningTasks.values.map(\.work))
        guard next != _inFlightWork else { return }
        observationRegistrar.withMutation(of: self, keyPath: \.inFlightWork) {
            _inFlightWork = next
        }
    }

    private func checkRuntimeInvariants() {
        guard let onInvariantViolation else { return }
        for inv in machine.invariants where !inv.check(state) {
            onInvariantViolation(inv.name, state)
        }
    }
}

/// Focused `@MainActor` projection of a parent `ViewModel` for child SwiftUI views, `UIView`s,
/// or child `UIViewController`s. Supports recursive `.scope(...)`, `@dynamicMemberLookup`,
/// `send(_:)`, `cancel(_:)`, `observe(...)`, `states`, and SwiftUI `binding(...)`.
@MainActor
@dynamicMemberLookup
public final class ScopedViewModel<State: Hashable & Sendable, Intent: Hashable & Sendable> {
    private let _getState: @MainActor () -> State
    private let _send: @MainActor (Intent) -> IntentHandle
    private let _cancel: @MainActor (Intent) -> Void
    private let _observe: @MainActor (Bool, @escaping @MainActor (State) -> Void) -> ObservationToken

    init(
        getState: @escaping @MainActor () -> State,
        send: @escaping @MainActor (Intent) -> IntentHandle,
        cancel: @escaping @MainActor (Intent) -> Void,
        observe: @escaping @MainActor (Bool, @escaping @MainActor (State) -> Void) -> ObservationToken
    ) {
        self._getState = getState
        self._send = send
        self._cancel = cancel
        self._observe = observe
    }

    /// Current slice of parent state (reading inside SwiftUI `body` automatically tracks `@Observable` updates).
    public var state: State {
        _getState()
    }

    public subscript<Value>(dynamicMember keyPath: KeyPath<State, Value>) -> Value {
        state[keyPath: keyPath]
    }

    @discardableResult
    public func send(_ intent: Intent) -> IntentHandle {
        _send(intent)
    }

    public func cancel(_ intent: Intent) {
        _cancel(intent)
    }

    /// Observes changes to this child state slice on `@MainActor` (deduplicated automatically).
    public func observe(
        deliverInitial: Bool = true,
        _ handler: @escaping @MainActor (State) -> Void
    ) -> ObservationToken {
        _observe(deliverInitial, handler)
    }

    /// Observes a nested `Equatable` property of this child state slice on `@MainActor` (deduplicated).
    public func observe<Slice: Equatable>(
        _ keyPath: KeyPath<State, Slice>,
        deliverInitial: Bool = true,
        _ handler: @escaping @MainActor (Slice) -> Void
    ) -> ObservationToken {
        var lastValue: Slice? = deliverInitial ? nil : state[keyPath: keyPath]
        return observe(deliverInitial: deliverInitial) { newState in
            let nextSlice = newState[keyPath: keyPath]
            if lastValue != nextSlice {
                lastValue = nextSlice
                handler(nextSlice)
            }
        }
    }

    /// `AsyncStream` yielding this child slice immediately and whenever it changes.
    public var states: AsyncStream<State> {
        AsyncStream { continuation in
            let token = self.observe(deliverInitial: true) { slice in
                continuation.yield(slice)
            }
            continuation.onTermination = { _ in
                token.cancel()
            }
        }
    }

    #if canImport(SwiftUI)
        /// Creates a two-way SwiftUI `Binding` against this child state slice.
        public func binding<Value>(
            _ keyPath: KeyPath<State, Value>,
            send intentForValue: @escaping @MainActor (Value) -> Intent
        ) -> Binding<Value> {
            Binding(
                get: { self.state[keyPath: keyPath] },
                set: { self.send(intentForValue($0)) }
            )
        }
    #endif

    /// Recursively scopes further down into a nested child feature.
    public func scope<GrandchildState: Hashable & Sendable, GrandchildIntent: Hashable & Sendable>(
        state statePath: KeyPath<State, GrandchildState>,
        intent embedIntent: @escaping @Sendable (GrandchildIntent) -> Intent
    ) -> ScopedViewModel<GrandchildState, GrandchildIntent> {
        ScopedViewModel<GrandchildState, GrandchildIntent>(
            getState: { [weak self] in
                guard let self else { fatalError("Parent ScopedViewModel was deallocated") }
                return self.state[keyPath: statePath]
            },
            send: { [weak self] grandchildIntent in
                guard let self else {
                    return IntentHandle(id: UUID(), cancel: {}, isRunning: { false }, wait: {})
                }
                return self.send(embedIntent(grandchildIntent))
            },
            cancel: { [weak self] grandchildIntent in
                self?.cancel(embedIntent(grandchildIntent))
            },
            observe: { [weak self] deliverInitial, handler in
                guard let self else { return ObservationToken {} }
                return self.observe(statePath, deliverInitial: deliverInitial, handler)
            }
        )
    }
}
