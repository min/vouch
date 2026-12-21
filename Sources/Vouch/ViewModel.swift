import Foundation
import Observation

#if canImport(SwiftUI)
    import SwiftUI
#endif

/// Thread-safe handle allowing long-running background work to emit multiple intents
/// (e.g., progress updates, streaming chunks, completion) back onto the `ViewModel`'s `@MainActor`.
public struct IntentSink<Intent: Sendable>: Sendable {
    private let _send: @Sendable (Intent) async -> Void
    private let _finish: (@Sendable (Intent) async -> Void)?
    private let finished = Locked(false)
    let validatesOutcomes: Bool

    public init(_ send: @escaping @Sendable (Intent) async -> Void) {
        _send = send
        _finish = nil
        validatesOutcomes = false
    }

    /// Creates a sink for a runtime that hosts a `StateMachine`.
    ///
    /// - Parameters:
    ///   - send: Delivers an intermediate intent while the work stays in flight.
    ///   - finish: Delivers the work's final intent and deregisters the work in the same step, so a
    ///     cancellation arriving afterwards can no longer find it.
    public init(
        send: @escaping @Sendable (Intent) async -> Void,
        finish: @escaping @Sendable (Intent) async -> Void
    ) {
        _send = send
        _finish = finish
        validatesOutcomes = false
    }

    init(
        validatesOutcomes: Bool,
        send: @escaping @Sendable (Intent) async -> Void,
        finish: @escaping @Sendable (Intent) async -> Void
    ) {
        _send = send
        _finish = finish
        self.validatesOutcomes = validatesOutcomes
    }

    /// `true` once ``finish(with:)`` has been invoked on this sink.
    public var hasFinished: Bool {
        finished.withLock { $0 }
    }

    /// Delivers `intent` to the `ViewModel` on `@MainActor` unless the calling `Task` was cancelled
    /// or ``finish(with:)`` has already been called.
    public func callAsFunction(_ intent: Intent) async {
        guard !Task.isCancelled, !hasFinished else { return }
        await _send(intent)
    }

    /// Delivers `intent` as this work item's **final** outcome.
    ///
    /// The work is marked finished in the same `@MainActor` turn that dispatches `intent`, so once the
    /// outcome has been applied a later `cancel(_:)` can no longer find the work or dispatch its
    /// `cancellationIntent`. Anything sent through this sink afterwards is dropped.
    public func finish(with intent: Intent) async {
        guard !Task.isCancelled else { return }
        let shouldDeliver = finished.withLock { flag -> Bool in
            if flag { return false }
            flag = true
            return true
        }
        guard shouldDeliver else { return }
        await (_finish ?? _send)(intent)
    }

    /// Returns a child `IntentSink` that maps both intermediate emissions and `finish(with:)` into `self`.
    public func map<ChildIntent: Sendable>(
        _ transform: @escaping @Sendable (ChildIntent) -> Intent
    ) -> IntentSink<ChildIntent> {
        IntentSink<ChildIntent>(
            validatesOutcomes: validatesOutcomes,
            send: { childIntent in await self(transform(childIntent)) },
            finish: { childIntent in await finish(with: transform(childIntent)) }
        )
    }
}

/// Auto-cancelling subscription token returned by `ViewModel.observe(...)` and `ScopedViewModel.observe(...)`.
/// Ideal for `UIViewController` and `UIView`: cancels automatically when deallocated or when `.cancel()` is called.
public final class ObservationToken: Hashable, Sendable {
    public let id = UUID()
    private let cancelled = Locked(false)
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
/// - Async `Work` executes off `@MainActor` on Swift's cooperative background thread pool by default
///   (preserving caller `@TaskLocal`s; configurable via `StateMachine.executor(for:)`).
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
        let launchOrder: UInt64
        let task: Task<Void, Never>
    }

    private var nextLaunchOrder: UInt64 = 0

    private let machine: M

    private let workRunner: (@Sendable (M.Work, IntentSink<M.Intent>) async -> Void)?

    private let mainActorRunner: (@MainActor (M.Work, IntentSink<M.Intent>) async -> Void)?

    private var delegatingReduce: ((inout M.State, M.Intent) -> (work: [M.Work], deliver: (@MainActor () -> Void)?))?

    private let onInvariantViolation: (@MainActor (String, M.State) -> Void)?

    private let clock: any VouchClock

    /// Services captured when the `ViewModel` was created; re-established inside every work task
    /// (layered under whatever `withServices` overrides are active at `send` time).
    private let baseServices: ServiceValues
    private let capturedWorkContext: WorkContextBridge.Runner = ServiceValues.current.workContext.capture()

    /// Key paths `@ObservableState` tracks per field.
    private let trackedFieldPaths: Set<AnyKeyPath>

    private final class DynamicKeyPathTracker {
        let evaluateChange: @MainActor (M.State) -> Bool
        let commitSnapshot: @MainActor (M.State) -> Void
        let willSet: @MainActor (ViewModel<M>) -> Void
        let didSet: @MainActor (ViewModel<M>) -> Void

        init(
            evaluateChange: @escaping @MainActor (M.State) -> Bool,
            commitSnapshot: @escaping @MainActor (M.State) -> Void,
            willSet: @escaping @MainActor (ViewModel<M>) -> Void,
            didSet: @escaping @MainActor (ViewModel<M>) -> Void
        ) {
            self.evaluateChange = evaluateChange
            self.commitSnapshot = commitSnapshot
            self.willSet = willSet
            self.didSet = didSet
        }
    }

    private static var maxDynamicObservedKeyPaths: Int {
        256
    }

    /// Per-field Observation trackers created lazily on first `Equatable` dynamic-member read,
    /// giving SwiftUI and UIKit `observe { ... }` fine-grained invalidation without macros.
    private var dynamicObservedKeyPaths: [AnyKeyPath: DynamicKeyPathTracker] = [:]

    private var runningTasks: [UUID: RunningTask] = [:]

    private var observers: [UUID: @MainActor (M.State) -> Void] = [:]

    /// Invoked when the `ViewModel` is deallocated so derived `AsyncStream`s can finish.
    private var finishHandlers: [UUID: @Sendable () -> Void] = [:]

    private let sharedBoxInbox = SharedBoxInbox()
    private let sharedBoxRegistration = Locked<UUID?>(nil)

    private var streamContinuations: [UUID: AsyncStream<M.State>.Continuation] = [:]

    private var isDispatching = false

    private var pendingDispatches: [(intentID: UUID, intent: M.Intent)] = []

    /// Creates a `ViewModel` with a single-result async work handler (runs off `@MainActor` while preserving
    /// `@TaskLocal`s).
    public init(
        _ machine: M,
        clock: (any VouchClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil,
        onMainActor: (@MainActor (M.Work, IntentSink<M.Intent>) async -> Void)? = nil,
        perform workHandler: @escaping @Sendable (M.Work) async -> M.Intent?
    ) {
        self.machine = machine
        self._state = machine.initialState
        self.clock = clock ?? ServiceValues.current.clock
        self.baseServices = ServiceValues.current
        self.trackedFieldPaths = Self.trackedFieldPaths()
        self.workRunner = { work, send in
            if let intent = await workHandler(work) {
                await send.finish(with: intent)
            }
        }
        self.mainActorRunner = onMainActor
        self.onInvariantViolation = onInvariantViolation
        self.finishInit()
    }

    /// Creates a `ViewModel` with a streaming work handler capable of emitting multiple intents
    /// (such as progress updates or streamed chunks) from a background thread.
    public init(
        _ machine: M,
        clock: (any VouchClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil,
        onMainActor: (@MainActor (M.Work, IntentSink<M.Intent>) async -> Void)? = nil,
        stream workHandler: @escaping @Sendable (M.Work, IntentSink<M.Intent>) async -> Void
    ) {
        self.machine = machine
        self._state = machine.initialState
        self.clock = clock ?? ServiceValues.current.clock
        self.baseServices = ServiceValues.current
        self.trackedFieldPaths = Self.trackedFieldPaths()
        self.workRunner = workHandler
        self.mainActorRunner = onMainActor
        self.onInvariantViolation = onInvariantViolation
        self.finishInit()
    }

    /// Creates a `ViewModel` for a synchronous `StateMachine` with no async work (`Work == Never`).
    public init(
        _ machine: M,
        clock: (any VouchClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil
    ) where M.Work == Never {
        self.machine = machine
        self._state = machine.initialState
        self.clock = clock ?? ServiceValues.current.clock
        self.baseServices = ServiceValues.current
        self.trackedFieldPaths = Self.trackedFieldPaths()
        self.workRunner = nil
        self.mainActorRunner = nil
        self.onInvariantViolation = onInvariantViolation
        self.finishInit()
    }

    /// Creates a `ViewModel` for a `StateMachine` using self-describing `AsyncWork<Operation, Intent>`.
    /// Automatically dispatches `onSuccess` when `run(operation)` returns normally, `onFailure` when it throws,
    /// `onComplete` for `.run(...)` items, and routes `.stream(...)` items to `onStream` — eliminating `do / catch`
    /// boilerplate. Defaults `clock` to `@Service(\.clock)` (`ServiceValues.current.clock`).
    ///
    /// - Parameters:
    ///   - onMainActor: Runs work whose executor is `.mainActor`. Required when the machine uses
    ///     `.mainActor` work: without it the runtime reports an issue and uses `run` off the main actor.
    ///   - onBranch: Chooses the outcome of `.branching(...)` work. It performs the operation and returns
    ///     which of the declared outcomes happened (or `nil` to deliver nothing). Required whenever a
    ///     `.branching` item declares more than one outcome — the runtime never guesses.
    public init<Operation: Hashable & Sendable>(
        _ machine: M,
        clock: (any VouchClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil,
        onMainActor: (@MainActor (Operation) async throws -> Void)? = nil,
        onStream: (@Sendable (Operation, IntentSink<M.Intent>) async -> Void)? = nil,
        onBranch: (@Sendable (Operation) async -> M.Intent?)? = nil,
        run operationHandler: @escaping @Sendable (Operation) async throws -> Void
    ) where M.Work == AsyncWork<Operation, M.Intent> {
        self.machine = machine
        self._state = machine.initialState
        self.clock = clock ?? ServiceValues.current.clock
        self.baseServices = ServiceValues.current
        self.trackedFieldPaths = Self.trackedFieldPaths()
        self.onInvariantViolation = onInvariantViolation
        let reportIssue = ServiceValues.current.runtimeIssue
        self.workRunner = AsyncWorkRunner.run(
            onStream: onStream, onBranch: onBranch, reportIssue: reportIssue, run: operationHandler
        )
        if let onMainActor {
            self.mainActorRunner = AsyncWorkRunner.run(
                onStream: onStream, onBranch: onBranch, reportIssue: reportIssue,
                run: { operation in try await onMainActor(operation) }
            )
        } else {
            self.mainActorRunner = nil
        }
        self.finishInit()
    }

    /// Creates a `ViewModel` for a `StateMachine` using self-describing ``AsyncWork`` where operations
    /// return their concrete completion `Intent` (for example, carrying runtime data inside ``ProofIgnored``).
    ///
    /// - Single-shot work (`.run`, `.throwing`, `.branching`) invokes `execute(operation)` and validates that
    ///   the returned intent matches one of `work.autoOutcomes` (reporting a ``RuntimeIssueReporter`` issue if
    ///   not; ``ProofIgnored`` payloads compare equal automatically so real runtime values pass validation).
    /// - Streaming work (`.stream` and `.finiteStream`) invokes `onStream(operation, sink)`. For finite
    ///   streams with `.complete` or `.throwing`, returning normally automatically finishes with `onComplete` /
    ///   `onSuccess` (unless `sink.finish(with:)` was already called) and throwing finishes with `onFailure`.
    public init<Operation: Hashable & Sendable>(
        _ machine: M,
        clock: (any VouchClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil,
        onMainActor: (@MainActor (Operation) async -> M.Intent?)? = nil,
        onStream: (@Sendable (Operation, IntentSink<M.Intent>) async throws -> Void)? = nil,
        execute operationHandler: @escaping @Sendable (Operation) async -> M.Intent?
    ) where M.Work == AsyncWork<Operation, M.Intent> {
        self.machine = machine
        self._state = machine.initialState
        self.clock = clock ?? ServiceValues.current.clock
        self.baseServices = ServiceValues.current
        self.trackedFieldPaths = Self.trackedFieldPaths()
        self.onInvariantViolation = onInvariantViolation
        let reportIssue = ServiceValues.current.runtimeIssue
        self.workRunner = AsyncWorkRunner.execute(
            onStream: onStream, reportIssue: reportIssue, execute: operationHandler
        )
        if let onMainActor {
            self.mainActorRunner = AsyncWorkRunner.execute(
                onStream: onStream, reportIssue: reportIssue,
                execute: { operation in await onMainActor(operation) }
            )
        } else {
            self.mainActorRunner = nil
        }
        self.finishInit()
    }

    /// Creates a `ViewModel` directly from an ``ExecutableStateMachine`` whose runtime runners
    /// (`execute`, `stream`, `executeOnMainActor`) live on the machine itself — no external factory needed.
    public convenience init(
        _ machine: M,
        clock: (any VouchClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil
    ) where M: ExecutableStateMachine {
        self.init(
            machine,
            clock: clock,
            onInvariantViolation: onInvariantViolation,
            onMainActor: { op in await machine.executeOnMainActor(op) },
            onStream: { op, sink in try await machine.stream(op, send: sink) },
            execute: { op in await machine.execute(op) }
        )
    }

    deinit {
        for entry in runningTasks.values {
            entry.task.cancel()
        }
        for cont in streamContinuations.values {
            cont.finish()
        }
        for finish in finishHandlers.values {
            finish()
        }
        if let registration = sharedBoxRegistration.withLock({ $0 }) {
            SharedBoxChangeCenter.unregister(registration)
        }
    }

    /// Direct read access to `Equatable` properties on `state` (stored, computed, `@ProofIgnored`,
    /// or `@SharedValue`), automatically tracking per-field `Observation` dependencies with zero macros.
    ///
    /// SwiftUI views and UIKit `observe { ... }` closures reading `viewModel.isLoading` or
    /// `viewModel.showsThinkingRow` only invalidate when that property's value actually changes.
    public subscript<Value: Equatable>(dynamicMember keyPath: KeyPath<M.State, Value>) -> Value {
        if trackedFieldPaths.contains(keyPath) {
            observationRegistrar.access(self, keyPath: (\ViewModel<M>.state).appending(path: keyPath))
        } else if dynamicObservedKeyPaths[keyPath] != nil
            || dynamicObservedKeyPaths.count < Self.maxDynamicObservedKeyPaths {
            if dynamicObservedKeyPaths[keyPath] == nil {
                registerDynamicKeyPath(keyPath)
            }
            observationRegistrar.access(self, keyPath: (\ViewModel<M>.state).appending(path: keyPath))
        } else {
            observationRegistrar.access(self, keyPath: \.state)
        }
        return _state[keyPath: keyPath]
    }

    /// Direct read access to non-`Equatable` properties on `state` (falls back to whole-state tracking
    /// unless covered by `@ObservableState`).
    public subscript<Value>(dynamicMember keyPath: KeyPath<M.State, Value>) -> Value {
        if trackedFieldPaths.contains(keyPath) {
            observationRegistrar.access(self, keyPath: (\ViewModel<M>.state).appending(path: keyPath))
        } else {
            observationRegistrar.access(self, keyPath: \.state)
        }
        return _state[keyPath: keyPath]
    }

    private func registerDynamicKeyPath<Value: Equatable>(_ keyPath: KeyPath<M.State, Value>) {
        let fullPath = (\ViewModel<M>.state).appending(path: keyPath)
        var lastValue: Value = _state[keyPath: keyPath]
        dynamicObservedKeyPaths[keyPath] = DynamicKeyPathTracker(
            evaluateChange: { nextState in
                let nextValue = nextState[keyPath: keyPath]
                return !PresentationContext.isUnchanged(lastValue, nextValue)
            },
            commitSnapshot: { nextState in
                lastValue = nextState[keyPath: keyPath]
            },
            willSet: { viewModel in
                viewModel.observationRegistrar.willSet(viewModel, keyPath: fullPath)
            },
            didSet: { viewModel in
                viewModel.observationRegistrar.didSet(viewModel, keyPath: fullPath)
            }
        )
    }

    // MARK: - Dispatch & Cancellation

    /// Sends a user or system `Intent` through the pure `StateMachine` reducer,
    /// cancelling matching in-flight work and launching any newly returned work.
    /// Returns an `IntentHandle` that can cancel or await the work spawned by this dispatch.
    @discardableResult
    public func send(_ intent: M.Intent) -> IntentHandle {
        let intentID = UUID()
        if !isDispatching {
            isDispatching = true
            let spawnedAny = processDispatch(intentID: intentID, intent: intent)
            while !pendingDispatches.isEmpty {
                let next = pendingDispatches.removeFirst()
                _ = processDispatch(intentID: next.intentID, intent: next.intent)
            }
            isDispatching = false
            if !spawnedAny {
                return IntentHandle(id: intentID, cancel: {}, isRunning: { false }, wait: {})
            }
        } else {
            pendingDispatches.append((intentID: intentID, intent: intent))
        }
        return IntentHandle(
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
    }

    @discardableResult
    private func processDispatch(intentID: UUID, intent: M.Intent) -> Bool {
        let previousState = _state
        var nextState = _state
        let spawnedWork: [M.Work]
        let deliverDelegates: (@MainActor () -> Void)?
        if let delegatingReduce {
            let result = delegatingReduce(&nextState, intent)
            spawnedWork = result.work
            deliverDelegates = result.deliver
        } else {
            spawnedWork = machine.reduce(&nextState, intent: intent)
            deliverDelegates = nil
        }
        // Drain box notifications now: every write up to this point is already visible in `nextState`.
        let changedBoxes = sharedBoxChanges(in: nextState)
        // `==` is proof identity: `@ProofIgnored` payloads and box-backed `@SharedValue`s are invisible
        // to it, so also check what observers would actually render differently.
        let didChange = nextState != previousState
            || !changedBoxes.isEmpty
            || PresentationDiff.differs(previousState, nextState)
        if didChange {
            commitState(from: previousState, to: nextState, changedBoxes: changedBoxes)
        }
        checkRuntimeInvariants()

        // Cancel any in-flight tasks matching `shouldCancel` or a superseding cancellation group
        // (`WorkMetadata.cancelsPreviousInGroup`) before launching newly spawned work or notifying observers.
        if !runningTasks.isEmpty {
            var cancelGroupsToSupersede: Set<String> = []
            for item in spawnedWork {
                let metadata = machine.workMetadata(for: item)
                if metadata.cancelsPreviousInGroup, let group = metadata.cancelGroup {
                    cancelGroupsToSupersede.insert(group)
                }
            }
            var idsToCancel: [UUID] = []
            for (id, entry) in runningTasks {
                if machine.shouldCancel(entry.work, on: intent, state: _state) {
                    idsToCancel.append(id)
                } else if !cancelGroupsToSupersede.isEmpty,
                          let grp = machine.workMetadata(for: entry.work).cancelGroup,
                          cancelGroupsToSupersede.contains(grp) {
                    idsToCancel.append(id)
                }
            }
            if !idsToCancel.isEmpty {
                for id in idsToCancel {
                    runningTasks.removeValue(forKey: id)?.task.cancel()
                }
                refreshInFlightSet()
            }
        }

        // Launch newly spawned work tied to this `intentID` before notifying observers so
        // `inFlightWork` is consistent and any reentrant dispatch sees and can cancel it cleanly.
        if !spawnedWork.isEmpty {
            for item in spawnedWork {
                launch(item, intentID: intentID, originIntent: intent)
            }
        }

        if didChange, !observers.isEmpty || !streamContinuations.isEmpty {
            notifyObservers(nextState, changedBoxes: changedBoxes)
        }
        deliverDelegates?()
        return !spawnedWork.isEmpty
    }

    /// Consumes pending ``SharedBox`` change notifications, returning them when one is embedded in `state`.
    private func sharedBoxChanges(in state: M.State) -> Set<ObjectIdentifier> {
        let changed = sharedBoxInbox.take()
        guard !changed.isEmpty, PresentationDiff.containsSharedBox(state, in: changed) else { return [] }
        return changed
    }

    /// Called (on `@MainActor`) after a ``SharedBox`` was written outside this `ViewModel`'s own dispatch.
    private func drainSharedBoxChanges() {
        let changedBoxes = sharedBoxChanges(in: _state)
        guard !changedBoxes.isEmpty else { return }
        // Box-backed fields read through to the box, so the state is already current: re-announce it
        // along with any dynamically observed key paths whose value changed.
        commitState(from: _state, to: _state, changedBoxes: changedBoxes)
        notifyObservers(_state, changedBoxes: changedBoxes)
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
    /// and dispatches `StateMachine.cancellationIntent(for:)` for each distinct cancelled intent
    /// in deterministic launch order.
    public func cancel(where predicate: (M.Intent) -> Bool) {
        let matched = runningTasks
            .filter { predicate($0.value.originIntent) }
            .sorted { $0.value.launchOrder < $1.value.launchOrder }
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
        observe(deliverInitial: deliverInitial, onFinish: nil, handler)
    }

    /// Core observation primitive. `onFinish` runs when this `ViewModel` is deallocated, letting
    /// derived `AsyncStream`s (such as `ScopedViewModel.states`) terminate instead of hanging.
    func observe(
        deliverInitial: Bool,
        onFinish: (@Sendable () -> Void)?,
        _ handler: @escaping @MainActor (M.State) -> Void
    ) -> ObservationToken {
        let observerID = UUID()
        let token = ObservationToken { [weak self] in
            Task { @MainActor [weak self] in
                self?.observers.removeValue(forKey: observerID)
                self?.finishHandlers.removeValue(forKey: observerID)
            }
        }
        observers[observerID] = { [weak token] newState in
            guard let token, !token.isCancelled else { return }
            handler(newState)
        }
        if let onFinish {
            finishHandlers[observerID] = onFinish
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
        observe(keyPath, deliverInitial: deliverInitial, onFinish: nil, handler)
    }

    func observe<Slice: Equatable>(
        _ keyPath: KeyPath<M.State, Slice>,
        deliverInitial: Bool,
        onFinish: (@Sendable () -> Void)?,
        _ handler: @escaping @MainActor (Slice) -> Void
    ) -> ObservationToken {
        var lastValue: Slice?
        if !deliverInitial {
            lastValue = state[keyPath: keyPath]
        }
        return observe(deliverInitial: deliverInitial, onFinish: onFinish) { newState in
            let nextSlice = newState[keyPath: keyPath]
            if !PresentationContext.isUnchanged(lastValue, nextSlice) {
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
    ///
    /// The projection holds the parent weakly. If the parent is deallocated first, reads return the last
    /// state the projection saw, `send` / `cancel` become no-ops, and `states` finishes.
    public func scope<ChildState: Equatable & Sendable, ChildIntent: Hashable & Sendable>(
        state statePath: KeyPath<M.State, ChildState>,
        intent embedIntent: @escaping @Sendable (ChildIntent) -> M.Intent
    ) -> ScopedViewModel<ChildState, ChildIntent> {
        let cache = StateCache(_state[keyPath: statePath])
        let tracker = scoped(along: statePath) { cache.last }
        return ScopedViewModel(
            getState: { [weak self] in
                if let self {
                    cache.last = self.state[keyPath: statePath]
                }
                return cache.last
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
            observe: { [weak self] deliverInitial, onFinish, handler in
                guard let self else {
                    if deliverInitial { handler(cache.last) }
                    onFinish?()
                    return ObservationToken {}
                }
                return self.observe(statePath, deliverInitial: deliverInitial, onFinish: onFinish) { child in
                    cache.last = child
                    handler(child)
                }
            },
            fieldTracker: tracker
        )
    }

    // MARK: - Internal Helpers

    private func notifyObservers(_ newState: M.State, changedBoxes: Set<ObjectIdentifier>) {
        // Slice observers consult this to avoid deduplicating a slice whose shared box just changed.
        let outerChangedBoxes = PresentationContext.changedBoxes
        PresentationContext.changedBoxes = changedBoxes
        defer { PresentationContext.changedBoxes = outerChangedBoxes }
        let activeObservers = Array(observers.values)
        for notify in activeObservers {
            notify(newState)
        }
        for cont in streamContinuations.values {
            cont.yield(newState)
        }
    }

    private func cancelIntent(id intentID: UUID, originIntent: M.Intent) {
        // An intent still queued behind a reentrant dispatch was never reduced: drop it without a
        // `cancellationIntent`, because there is no state change or work to roll back.
        if pendingDispatches.contains(where: { $0.intentID == intentID }) {
            pendingDispatches.removeAll { $0.intentID == intentID }
            return
        }
        let idsToCancel = runningTasks.compactMap { taskID, entry -> UUID? in
            entry.intentID == intentID ? taskID : nil
        }
        guard !idsToCancel.isEmpty else { return }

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
        let metadata = machine.workMetadata(for: work)
        let declaredOutcomes = machine.outcomes(of: work)
        let declaredTerminalOutcomes = machine.terminalOutcomes(of: work)
        let services = baseServices.merging(ServiceValues.current)

        let validateDelivered: @MainActor (M.Intent, Bool) -> Void = { intent, isFinish in
            guard !metadata.hasUnverifiedOutcomes else { return }
            if metadata.isStreaming {
                if isFinish {
                    let allowed = declaredTerminalOutcomes.isEmpty ? declaredOutcomes : declaredTerminalOutcomes
                    if !allowed.isEmpty, !allowed.contains(intent) {
                        services.runtimeIssue(
                            "Stream work \(work) finished with \(intent), which is not one of its declared "
                                + "outcomes \(allowed); proofs did not explore this completion."
                        )
                    }
                } else if !declaredOutcomes.isEmpty, !declaredOutcomes.contains(intent) {
                    services.runtimeIssue(
                        "Stream work \(work) emitted \(intent), which is not one of its declared "
                            + "outcomes \(declaredOutcomes); proofs did not explore this emission."
                    )
                }
            } else if !declaredOutcomes.isEmpty, !declaredOutcomes.contains(intent) {
                services.runtimeIssue(
                    "Work \(work) delivered \(intent), which is not one of its declared "
                        + "outcomes \(declaredOutcomes); proofs did not explore this completion."
                )
            }
        }

        let sink = IntentSink<M.Intent>(
            validatesOutcomes: true,
            send: { [weak self] intent in
                await MainActor.run { [weak self] in
                    guard let owner = self, owner.runningTasks[taskID] != nil else { return }
                    validateDelivered(intent, false)
                    owner.send(intent)
                }
            },
            finish: { [weak self] intent in
                await MainActor.run { [weak self] in
                    // Deregister and deliver in one `@MainActor` turn: once the outcome is applied,
                    // `cancel(_:)` can no longer find this work or dispatch its `cancellationIntent`.
                    guard let owner = self, owner.runningTasks.removeValue(forKey: taskID) != nil else { return }
                    owner.refreshInFlightSet()
                    validateDelivered(intent, true)
                    owner.send(intent)
                }
            }
        )

        let finish: @Sendable () async -> Void = { [weak self] in
            await MainActor.run { [weak self] in
                guard let owner = self else { return }
                owner.runningTasks.removeValue(forKey: taskID)
                owner.refreshInFlightSet()
            }
        }

        let task: Task<Void, Never>
        let debounce = metadata.debounce
        let activeClock = clock
        let workContext = capturedWorkContext
        switch executor {
        case .background(let priority):
            // Spawning via a `nonisolated` function runs OFF `@MainActor` on the global cooperative
            // executor while preserving caller `@TaskLocal`s (unlike `Task.detached`, which strips them).
            task = Self.launchOffMainActor(priority: priority) {
                await workContext {
                    await ServiceValues.$current.withValue(services) {
                        if let debounce, debounce > .zero {
                            do {
                                try await activeClock.sleep(for: debounce)
                            } catch {
                                return
                            }
                        }
                        if !Task.isCancelled {
                            await runner(work, sink)
                        }
                    }
                }
                await finish()
            }
        case .mainActor:
            let uiRunner = mainActorRunner
            if uiRunner == nil {
                services.runtimeIssue(
                    "Work \(work) asks for the .mainActor executor, but the ViewModel has no onMainActor: "
                        + "handler; it ran on the background handler instead."
                )
            }
            task = Task { @MainActor in
                await workContext {
                    await ServiceValues.$current.withValue(services) {
                        if let debounce, debounce > .zero {
                            do {
                                try await activeClock.sleep(for: debounce)
                            } catch {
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
                    }
                }
                await finish()
            }
        }

        nextLaunchOrder += 1
        runningTasks[taskID] = RunningTask(
            intentID: intentID,
            originIntent: originIntent,
            work: work,
            launchOrder: nextLaunchOrder,
            task: task
        )
        refreshInFlightSet()
    }

    private nonisolated static func launchOffMainActor(
        priority: TaskPriority?,
        operation: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never> {
        Task(priority: priority) {
            await operation()
        }
    }

    private func commitState(from oldState: M.State, to nextState: M.State, changedBoxes: Set<ObjectIdentifier>) {
        let changedDynamic: [DynamicKeyPathTracker]
        if dynamicObservedKeyPaths.isEmpty {
            changedDynamic = []
        } else {
            let outerChangedBoxes = PresentationContext.changedBoxes
            PresentationContext.changedBoxes = changedBoxes
            changedDynamic = dynamicObservedKeyPaths.values.filter { tracker in
                tracker.evaluateChange(nextState)
            }
            PresentationContext.changedBoxes = outerChangedBoxes
        }

        let applyMutation: () -> Void = if changedDynamic.isEmpty {
            {
                self._state = nextState
            }
        } else {
            {
                for tracker in changedDynamic {
                    tracker.willSet(self)
                }
                self._state = nextState
                for tracker in changedDynamic {
                    tracker.commitSnapshot(nextState)
                }
                for tracker in changedDynamic {
                    tracker.didSet(self)
                }
            }
        }

        if let fieldObs = M.State.self as? any FieldObservableState.Type {
            let outerChangedBoxes = PresentationContext.changedBoxes
            PresentationContext.changedBoxes = changedBoxes
            defer { PresentationContext.changedBoxes = outerChangedBoxes }
            commitFieldObservable(fieldObs, from: oldState, to: nextState, mutate: applyMutation)
        } else {
            observationRegistrar.withMutation(of: self, keyPath: \.state, applyMutation)
        }
    }

    private func commitFieldObservable<T: FieldObservableState>(
        _: T.Type,
        from oldState: M.State,
        to nextState: M.State,
        mutate: () -> Void
    ) {
        let rawStatePath: PartialKeyPath<ViewModel<M>> = \.state
        guard let oldTyped = oldState as? T,
              let newTyped = nextState as? T,
              let statePath = rawStatePath as? KeyPath<ViewModel<M>, T> else {
            observationRegistrar.withMutation(of: self, keyPath: \.state, mutate)
            return
        }
        T.withChangedFieldNotifications(
            from: oldTyped,
            to: newTyped,
            on: self,
            statePath: statePath,
            registrar: observationRegistrar,
            mutate: mutate
        )
    }

    private func refreshInFlightSet() {
        let next = Set(runningTasks.values.map(\.work))
        guard next != _inFlightWork else { return }
        observationRegistrar.withMutation(of: self, keyPath: \.inFlightWork) {
            _inFlightWork = next
        }
    }

    private static func trackedFieldPaths() -> Set<AnyKeyPath> {
        guard let fieldObservable = M.State.self as? any FieldObservableState.Type else { return [] }
        return fieldObservable.erasedObservableFieldKeyPaths
    }

    /// Shared tail of every initializer: validates the initial state and starts listening for
    /// ``SharedBox`` writes made outside this `ViewModel`'s own dispatches.
    private func finishInit() {
        checkRuntimeInvariants()
        let inbox = sharedBoxInbox
        let registration = SharedBoxChangeCenter.register { [weak self] box in
            guard inbox.add(box) else { return }
            Task { @MainActor [weak self] in
                self?.drainSharedBoxChanges()
            }
        }
        sharedBoxRegistration.withLock { $0 = registration }
    }

    private func checkRuntimeInvariants() {
        guard let onInvariantViolation else { return }
        for inv in machine.invariants where !inv.check(state) {
            onInvariantViolation(inv.name, state)
        }
    }
}

public extension ViewModel where M: DelegatingStateMachine {
    /// Creates a `ViewModel` directly from an ``ExecutableStateMachine`` that also conforms to
    /// ``DelegatingStateMachine``, delivering emitted delegate events synchronously on `@MainActor`
    /// after each state mutation is committed.
    convenience init(
        _ machine: M,
        clock: (any VouchClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil,
        onDelegate: @escaping @MainActor (M.Delegate) -> Void
    ) where M: ExecutableStateMachine {
        self.init(
            machine,
            clock: clock,
            onInvariantViolation: onInvariantViolation,
            onMainActor: { op in await machine.executeOnMainActor(op) },
            onStream: { op, sink in try await machine.stream(op, send: sink) },
            execute: { op in await machine.execute(op) }
        )
        installDelegateHandler(onDelegate)
    }

    /// Creates a `ViewModel` for a synchronous ``DelegatingStateMachine`` (`Work == Never`),
    /// delivering emitted delegate events synchronously on `@MainActor` after each state mutation is committed.
    convenience init(
        _ machine: M,
        clock: (any VouchClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil,
        onDelegate: @escaping @MainActor (M.Delegate) -> Void
    ) where M.Work == Never {
        self.init(
            machine,
            clock: clock,
            onInvariantViolation: onInvariantViolation
        )
        installDelegateHandler(onDelegate)
    }

    /// Creates a `ViewModel` for a ``DelegatingStateMachine`` with a single-result async work handler,
    /// delivering emitted delegate events synchronously on `@MainActor` after each state mutation is committed.
    convenience init(
        _ machine: M,
        clock: (any VouchClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil,
        onMainActor: (@MainActor (M.Work, IntentSink<M.Intent>) async -> Void)? = nil,
        onDelegate: @escaping @MainActor (M.Delegate) -> Void,
        perform workHandler: @escaping @Sendable (M.Work) async -> M.Intent?
    ) {
        self.init(
            machine,
            clock: clock,
            onInvariantViolation: onInvariantViolation,
            onMainActor: onMainActor,
            perform: workHandler
        )
        installDelegateHandler(onDelegate)
    }

    /// Creates a `ViewModel` for a ``DelegatingStateMachine`` with a streaming work handler,
    /// delivering emitted delegate events synchronously on `@MainActor` after each state mutation is committed.
    convenience init(
        _ machine: M,
        clock: (any VouchClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil,
        onMainActor: (@MainActor (M.Work, IntentSink<M.Intent>) async -> Void)? = nil,
        onDelegate: @escaping @MainActor (M.Delegate) -> Void,
        stream workHandler: @escaping @Sendable (M.Work, IntentSink<M.Intent>) async -> Void
    ) {
        self.init(
            machine,
            clock: clock,
            onInvariantViolation: onInvariantViolation,
            onMainActor: onMainActor,
            stream: workHandler
        )
        installDelegateHandler(onDelegate)
    }

    /// Creates a `ViewModel` for a ``DelegatingStateMachine`` using self-describing ``AsyncWork`` (`run:`),
    /// delivering emitted delegate events synchronously on `@MainActor` after each state mutation is committed.
    convenience init<Operation: Hashable & Sendable>(
        _ machine: M,
        clock: (any VouchClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil,
        onMainActor: (@MainActor (Operation) async throws -> Void)? = nil,
        onStream: (@Sendable (Operation, IntentSink<M.Intent>) async -> Void)? = nil,
        onBranch: (@Sendable (Operation) async -> M.Intent?)? = nil,
        onDelegate: @escaping @MainActor (M.Delegate) -> Void,
        run operationHandler: @escaping @Sendable (Operation) async throws -> Void
    ) where M.Work == AsyncWork<Operation, M.Intent> {
        self.init(
            machine,
            clock: clock,
            onInvariantViolation: onInvariantViolation,
            onMainActor: onMainActor,
            onStream: onStream,
            onBranch: onBranch,
            run: operationHandler
        )
        installDelegateHandler(onDelegate)
    }

    /// Creates a `ViewModel` for a ``DelegatingStateMachine`` using self-describing ``AsyncWork`` (`execute:`),
    /// delivering emitted delegate events synchronously on `@MainActor` after each state mutation is committed.
    convenience init<Operation: Hashable & Sendable>(
        _ machine: M,
        clock: (any VouchClock)? = nil,
        onInvariantViolation: (@MainActor (String, M.State) -> Void)? = nil,
        onMainActor: (@MainActor (Operation) async -> M.Intent?)? = nil,
        onStream: (@Sendable (Operation, IntentSink<M.Intent>) async throws -> Void)? = nil,
        onDelegate: @escaping @MainActor (M.Delegate) -> Void,
        execute operationHandler: @escaping @Sendable (Operation) async -> M.Intent?
    ) where M.Work == AsyncWork<Operation, M.Intent> {
        self.init(
            machine,
            clock: clock,
            onInvariantViolation: onInvariantViolation,
            onMainActor: onMainActor,
            onStream: onStream,
            execute: operationHandler
        )
        installDelegateHandler(onDelegate)
    }

    private func installDelegateHandler(_ onDelegate: @escaping @MainActor (M.Delegate) -> Void) {
        let activeMachine = machine
        delegatingReduce = { state, intent in
            var events: [M.Delegate] = []
            let work = activeMachine.reduce(&state, intent: intent, events: &events)
            guard !events.isEmpty else { return (work, nil) }
            let emitted = events
            return (work, {
                for event in emitted {
                    onDelegate(event)
                }
            })
        }
    }
}

/// Last value a projection saw, so reads stay safe after its source disappears.
@MainActor
final class StateCache<Value> {
    var last: Value
    init(_ value: Value) {
        last = value
    }
}

/// Coalesces ``SharedBox`` change notifications arriving from any thread for one `ViewModel`.
final class SharedBoxInbox: Sendable {
    private struct Storage: Sendable {
        var pending: Set<ObjectIdentifier> = []
        var isDrainScheduled = false
    }

    private let storage = Locked(Storage())

    /// Records a changed box. Returns `true` when the caller must schedule a drain.
    func add(_ box: ObjectIdentifier) -> Bool {
        storage.withLock { storage in
            storage.pending.insert(box)
            if storage.isDrainScheduled { return false }
            storage.isDrainScheduled = true
            return true
        }
    }

    /// Removes and returns every pending box identity.
    func take() -> Set<ObjectIdentifier> {
        storage.withLock { storage in
            let pending = storage.pending
            storage.pending = []
            storage.isDrainScheduled = false
            return pending
        }
    }
}

/// Focused `@MainActor` projection of a parent `ViewModel` for child SwiftUI views, `UIView`s,
/// or child `UIViewController`s. Supports recursive `.scope(...)`, `@dynamicMemberLookup`,
/// `send(_:)`, `cancel(_:)`, `observe(...)`, `states`, and SwiftUI `binding(...)`.
///
/// A projection holds its root `ViewModel` weakly. Once the root is gone, reads return the last state
/// the projection saw, `send` / `cancel` do nothing, and `states` finishes.
@MainActor
@dynamicMemberLookup
public final class ScopedViewModel<State: Equatable & Sendable, Intent: Hashable & Sendable> {
    typealias ObserveCore = @MainActor (
        _ deliverInitial: Bool,
        _ onFinish: (@Sendable () -> Void)?,
        _ handler: @escaping @MainActor (State) -> Void
    ) -> ObservationToken

    private let _getState: @MainActor () -> State
    private let _send: @MainActor (Intent) -> IntentHandle
    private let _cancel: @MainActor (Intent) -> Void
    private let _observe: ObserveCore
    private let fieldTracker: (any StateFieldTracking<State>)?

    init(
        getState: @escaping @MainActor () -> State,
        send: @escaping @MainActor (Intent) -> IntentHandle,
        cancel: @escaping @MainActor (Intent) -> Void,
        observe: @escaping ObserveCore,
        fieldTracker: (any StateFieldTracking<State>)? = nil
    ) {
        self._getState = getState
        self._send = send
        self._cancel = cancel
        self._observe = observe
        self.fieldTracker = fieldTracker
    }

    /// Current slice of parent state (reading inside SwiftUI `body` automatically tracks `@Observable` updates).
    public var state: State {
        _getState()
    }

    /// Direct read access to `Equatable` properties on this child slice with fine-grained per-field
    /// `Observation` tracking through the root `ViewModel`.
    public subscript<Value: Equatable>(dynamicMember keyPath: KeyPath<State, Value>) -> Value {
        if let fieldTracker {
            return fieldTracker.trackEquatable(keyPath)
        }
        return state[keyPath: keyPath]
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
        _observe(deliverInitial, nil, handler)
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
            if !PresentationContext.isUnchanged(lastValue, nextSlice) {
                lastValue = nextSlice
                handler(nextSlice)
            }
        }
    }

    /// `AsyncStream` yielding this child slice immediately and whenever it changes. Finishes when the
    /// root `ViewModel` is deallocated.
    public var states: AsyncStream<State> {
        AsyncStream { continuation in
            let token = self._observe(true, { continuation.finish() }, { slice in continuation.yield(slice) })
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
    ///
    /// The grandchild is built from this projection's own accessors rather than from the projection
    /// object, so it keeps working even when nothing retains the intermediate `ScopedViewModel`
    /// (as in `viewModel.scope(...).scope(...)`).
    public func scope<GrandchildState: Equatable & Sendable, GrandchildIntent: Hashable & Sendable>(
        state statePath: KeyPath<State, GrandchildState>,
        intent embedIntent: @escaping @Sendable (GrandchildIntent) -> Intent
    ) -> ScopedViewModel<GrandchildState, GrandchildIntent> {
        let getParentState = _getState
        let sendToParent = _send
        let cancelInParent = _cancel
        let observeParent = _observe
        let childTracker = fieldTracker?.scoped(along: statePath) { getParentState()[keyPath: statePath] }
        return ScopedViewModel<GrandchildState, GrandchildIntent>(
            getState: { getParentState()[keyPath: statePath] },
            send: { grandchildIntent in sendToParent(embedIntent(grandchildIntent)) },
            cancel: { grandchildIntent in cancelInParent(embedIntent(grandchildIntent)) },
            observe: { deliverInitial, onFinish, handler in
                var lastValue: GrandchildState? = deliverInitial ? nil : getParentState()[keyPath: statePath]
                return observeParent(deliverInitial, onFinish) { parentState in
                    let next = parentState[keyPath: statePath]
                    if !PresentationContext.isUnchanged(lastValue, next) {
                        lastValue = next
                        handler(next)
                    }
                }
            },
            fieldTracker: childTracker
        )
    }

    /// Creates a dismissal-safe grandchild projection when `state[keyPath: statePath]` is non-`nil`.
    ///
    /// Retains the last non-`nil` state if the parent clears the optional during dismissal animations.
    public func scopeIfPresent<GrandchildState: Equatable & Sendable, GrandchildIntent: Hashable & Sendable>(
        state statePath: KeyPath<State, GrandchildState?>,
        intent embedIntent: @escaping @Sendable (GrandchildIntent) -> Intent
    ) -> ScopedViewModel<GrandchildState, GrandchildIntent>? {
        guard let initial = state[keyPath: statePath] else { return nil }
        let cache = StateCache(initial)
        let getParentState = _getState
        let sendToParent = _send
        let cancelInParent = _cancel
        let observeParent = _observe
        return ScopedViewModel<GrandchildState, GrandchildIntent>(
            getState: {
                if let live = getParentState()[keyPath: statePath] {
                    cache.last = live
                }
                return cache.last
            },
            send: { grandchildIntent in sendToParent(embedIntent(grandchildIntent)) },
            cancel: { grandchildIntent in cancelInParent(embedIntent(grandchildIntent)) },
            observe: { deliverInitial, onFinish, handler in
                var lastDelivered: GrandchildState? = deliverInitial
                    ? nil
                    : (getParentState()[keyPath: statePath] ?? cache.last)
                return observeParent(deliverInitial, onFinish) { parentState in
                    guard let next = parentState[keyPath: statePath] else { return }
                    cache.last = next
                    if !PresentationContext.isUnchanged(lastDelivered, next) {
                        lastDelivered = next
                        handler(next)
                    }
                }
            }
        )
    }
}

// MARK: - Internal Per-Field Tracking Bridge for ScopedViewModel

@MainActor
protocol StateFieldTracking<TrackedState>: AnyObject {
    associatedtype TrackedState
    func trackEquatable<Value: Equatable>(_ keyPath: KeyPath<TrackedState, Value>) -> Value
    func scoped<Child>(
        along path: KeyPath<TrackedState, Child>,
        fallback: @escaping @MainActor () -> Child
    ) -> any StateFieldTracking<Child>
}

extension StateFieldTracking {
    func scoped<Child>(
        along path: KeyPath<TrackedState, Child>,
        fallback: @escaping @MainActor () -> Child
    ) -> any StateFieldTracking<Child> {
        ScopedFieldTracker(parent: self, statePath: path, fallback: fallback)
    }
}

extension ViewModel: StateFieldTracking {
    func trackEquatable<Value: Equatable>(_ keyPath: KeyPath<M.State, Value>) -> Value {
        self[dynamicMember: keyPath]
    }
}

@MainActor
private final class ScopedFieldTracker<Parent: StateFieldTracking, ChildState>: StateFieldTracking {
    private weak var parent: Parent?
    private let statePath: KeyPath<Parent.TrackedState, ChildState>
    private let fallback: @MainActor () -> ChildState

    init(
        parent: Parent,
        statePath: KeyPath<Parent.TrackedState, ChildState>,
        fallback: @escaping @MainActor () -> ChildState
    ) {
        self.parent = parent
        self.statePath = statePath
        self.fallback = fallback
    }

    func trackEquatable<Value: Equatable>(_ keyPath: KeyPath<ChildState, Value>) -> Value {
        if let parent {
            return parent.trackEquatable(statePath.appending(path: keyPath))
        }
        return fallback()[keyPath: keyPath]
    }
}
