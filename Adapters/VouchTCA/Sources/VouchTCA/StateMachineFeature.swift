import ComposableArchitecture
import Foundation
import Vouch

/// Runs a Vouch `StateMachine` as a Composable Architecture reducer.
///
/// Write the feature as a `StateMachine`, prove it with `VouchTesting`, then host it in an existing
/// TCA app:
///
/// ```swift
/// let store = Store(initialState: StateMachineFeature<FeedMachine>.State(FeedMachine())) {
///     StateMachineFeature(FeedMachine(), run: { operation in try await api.perform(operation) })
/// }
/// store.send(.intent(.refresh))
/// ```
///
/// The reducer follows the same rules as Vouch's `ViewModel`, which are the rules proofs model:
///
/// - An intent runs `reduce`, then cancels in-flight work matched by `shouldCancel` (evaluated on the
///   new state) or superseded by a cancel group, then launches the work `reduce` returned.
/// - In-flight work lives in ``State/inFlight``. Anything a piece of work sends is dropped unless that
///   work is still registered there, so a cancelled or finished item can never deliver late.
/// - A work item's final intent deregisters it and is reduced in the same step.
/// - ``Action/cancel(_:)`` cancels the work an intent started and then delivers the machine's
///   `cancellationIntent(for:)`, if it declares one.
///
/// Debounced work sleeps on TCA's `\.continuousClock` dependency, and work identifiers come from
/// `\.uuid`, so both are controllable in a `TestStore`.
public struct StateMachineFeature<M: StateMachine>: Reducer {
    public typealias WorkRunner = @Sendable (M.Work, IntentSink<M.Intent>) async -> Void
    public typealias MainActorWorkRunner = @MainActor @Sendable (M.Work, IntentSink<M.Intent>) async -> Void

    /// One piece of work the machine started that has not finished or been cancelled.
    public struct InFlightWork: Equatable, Sendable, Identifiable {
        public let id: UUID
        public let work: M.Work
        /// The intent whose reduction started this work.
        public let origin: M.Intent
    }

    @ObservableState
    public struct State: Equatable, Sendable {
        /// The `StateMachine`'s own state.
        public var machine: M.State
        /// Work currently in flight, oldest first.
        public internal(set) var inFlight: [InFlightWork] = []

        public init(_ machineState: M.State) {
            machine = machineState
        }

        /// Starts from `machine.initialState`.
        public init(_ machine: M) {
            self.machine = machine.initialState
        }

        /// The distinct work values currently in flight.
        public var inFlightWork: Set<M.Work> {
            Set(inFlight.map(\.work))
        }
    }

    /// Something a piece of in-flight work reported. Created only by the reducer's own effects.
    public struct WorkEvent: Equatable, Sendable {
        enum Delivery: Equatable, Sendable {
            /// The work sent an intent and stays in flight.
            case emitted(M.Intent)
            /// The work ended, optionally with a final intent.
            case finished(M.Intent?)
            /// The work's effect was cancelled externally (outside `.cancel(_:)` / `.cancelAllWork` / `shouldCancel`).
            case externallyCancelled
        }

        let id: UUID
        let delivery: Delivery
    }

    @CasePathable
    public enum Action: Equatable, Sendable {
        /// Sends an intent to the machine.
        case intent(M.Intent)
        /// Cancels all in-flight work started by this intent, then delivers the machine's
        /// `cancellationIntent(for:)` if it declares one. Does nothing when no such work is in flight.
        case cancel(M.Intent)
        /// Cancels all in-flight work without delivering any intent.
        case cancelAllWork
        /// Sent by in-flight work. Do not send this yourself.
        case work(WorkEvent)
    }

    private struct WorkCancelID: Hashable, Sendable {
        let id: UUID
    }

    private let machine: M
    private let runner: WorkRunner?
    private let mainActorRunner: MainActorWorkRunner?
    private let reportsInvariantViolations: Bool
    /// `withServices` overrides in effect when the reducer was created, carried into every work task.
    private let baseServices = ServiceValues.current

    @Dependency(\.uuid) private var uuid
    @Dependency(\.continuousClock) private var clock

    /// Creates a reducer whose work handler receives each work item and a sink to report through.
    ///
    /// - Parameters:
    ///   - onMainActor: Runs work whose executor is `.mainActor`.
    ///   - reportsInvariantViolations: When `true`, reports an issue whenever a reduced state breaks
    ///     one of the machine's declared invariants.
    public init(
        _ machine: M,
        reportsInvariantViolations: Bool = false,
        onMainActor: MainActorWorkRunner? = nil,
        stream runner: @escaping WorkRunner
    ) {
        self.machine = machine
        self.runner = runner
        mainActorRunner = onMainActor
        self.reportsInvariantViolations = reportsInvariantViolations
    }

    /// Creates a reducer for a machine with no async work.
    public init(_ machine: M, reportsInvariantViolations: Bool = false) where M.Work == Never {
        self.machine = machine
        runner = nil
        mainActorRunner = nil
        self.reportsInvariantViolations = reportsInvariantViolations
    }

    /// Creates a reducer for a machine using `AsyncWork`, where the handler performs the operation and
    /// the declared `onComplete` / `onSuccess` / `onFailure` outcome is delivered for it.
    public init<Operation: Hashable & Sendable>(
        _ machine: M,
        reportsInvariantViolations: Bool = false,
        onMainActor: (@MainActor @Sendable (Operation) async throws -> Void)? = nil,
        onStream: (@Sendable (Operation, IntentSink<M.Intent>) async -> Void)? = nil,
        onBranch: (@Sendable (Operation) async -> M.Intent?)? = nil,
        run handler: @escaping @Sendable (Operation) async throws -> Void
    ) where M.Work == AsyncWork<Operation, M.Intent> {
        self.machine = machine
        self.reportsInvariantViolations = reportsInvariantViolations
        runner = AsyncWorkRunner.run(onStream: onStream, onBranch: onBranch, reportIssue: .tca, run: handler)
        if let onMainActor {
            let onMain = AsyncWorkRunner.run(
                onStream: onStream, onBranch: onBranch, reportIssue: .tca,
                run: { operation in try await onMainActor(operation) }
            )
            mainActorRunner = { work, sink in await onMain(work, sink) }
        } else {
            mainActorRunner = nil
        }
    }

    /// Creates a reducer for a machine using `AsyncWork`, where the handler returns the concrete
    /// completion intent (for example one carrying runtime data inside `ProofIgnored`).
    public init<Operation: Hashable & Sendable>(
        _ machine: M,
        reportsInvariantViolations: Bool = false,
        onMainActor: (@MainActor @Sendable (Operation) async -> M.Intent?)? = nil,
        onStream: (@Sendable (Operation, IntentSink<M.Intent>) async throws -> Void)? = nil,
        execute handler: @escaping @Sendable (Operation) async -> M.Intent?
    ) where M.Work == AsyncWork<Operation, M.Intent> {
        self.machine = machine
        self.reportsInvariantViolations = reportsInvariantViolations
        runner = AsyncWorkRunner.execute(onStream: onStream, reportIssue: .tca, execute: handler)
        if let onMainActor {
            let onMain = AsyncWorkRunner.execute(
                onStream: onStream, reportIssue: .tca,
                execute: { operation in await onMainActor(operation) }
            )
            mainActorRunner = { work, sink in await onMain(work, sink) }
        } else {
            mainActorRunner = nil
        }
    }

    /// Creates a reducer from an `ExecutableStateMachine`, whose `execute`, `stream` and
    /// `executeOnMainActor` methods perform the work.
    public init(_ machine: M, reportsInvariantViolations: Bool = false) where M: ExecutableStateMachine {
        self.init(
            machine,
            reportsInvariantViolations: reportsInvariantViolations,
            onMainActor: { operation in await machine.executeOnMainActor(operation) },
            onStream: { operation, sink in try await machine.stream(operation, send: sink) },
            execute: { operation in await machine.execute(operation) }
        )
    }

    public func reduce(into state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case .intent(let intent):
            return dispatch(intent, into: &state)

        case .cancel(let origin):
            let matched = state.inFlight.filter { $0.origin == origin }
            guard !matched.isEmpty else { return .none }
            state.inFlight.removeAll { $0.origin == origin }
            var effects = matched.map { entry -> Effect<Action> in
                InternalCancelRegistry.markCancelled(entry.id)
                return .cancel(id: WorkCancelID(id: entry.id))
            }
            if let cancelIntent = machine.cancellationIntent(for: origin) {
                effects.append(dispatch(cancelIntent, into: &state))
            }
            return .merge(effects)

        case .cancelAllWork:
            let cancelled = state.inFlight
            state.inFlight.removeAll()
            return .merge(cancelled.map { entry in
                InternalCancelRegistry.markCancelled(entry.id)
                return .cancel(id: WorkCancelID(id: entry.id))
            })

        case .work(let event):
            // The gate: work that was cancelled or already finished is no longer registered, and
            // whatever it sends is dropped.
            guard let index = state.inFlight.firstIndex(where: { $0.id == event.id }) else { return .none }
            switch event.delivery {
            case .emitted(let intent):
                return dispatch(intent, into: &state)
            case .finished(let intent):
                state.inFlight.remove(at: index)
                guard let intent else { return .none }
                return dispatch(intent, into: &state)
            case .externallyCancelled:
                let entry = state.inFlight.remove(at: index)
                guard let cancelIntent = machine.cancellationIntent(for: entry.origin) else { return .none }
                return dispatch(cancelIntent, into: &state)
            }
        }
    }

    private func dispatch(_ intent: M.Intent, into state: inout State) -> Effect<Action> {
        let spawned = machine.reduce(&state.machine, intent: intent)
        if reportsInvariantViolations {
            for invariant in machine.invariants where !invariant.check(state.machine) {
                reportIssue("Invariant \"\(invariant.name)\" does not hold after \(intent).")
            }
        }

        let supersededGroups = Set(
            spawned.compactMap { item -> String? in
                let metadata = machine.workMetadata(for: item)
                return metadata.cancelsPreviousInGroup ? metadata.cancelGroup : nil
            }
        )
        let machineState = state.machine
        let cancelled = state.inFlight.filter { entry in
            if machine.shouldCancel(entry.work, on: intent, state: machineState) { return true }
            guard !supersededGroups.isEmpty, let group = machine.workMetadata(for: entry.work).cancelGroup else {
                return false
            }
            return supersededGroups.contains(group)
        }
        var effects: [Effect<Action>] = []
        if !cancelled.isEmpty {
            let cancelledIDs = Set(cancelled.map(\.id))
            state.inFlight.removeAll { cancelledIDs.contains($0.id) }
            effects += cancelled.map { entry in
                InternalCancelRegistry.markCancelled(entry.id)
                return .cancel(id: WorkCancelID(id: entry.id))
            }
        }

        for item in spawned {
            guard runner != nil else { continue }
            let entry = InFlightWork(id: uuid(), work: item, origin: intent)
            state.inFlight.append(entry)
            effects.append(launch(entry))
        }
        return .merge(effects)
    }

    private func launch(_ entry: InFlightWork) -> Effect<Action> {
        guard let runner else { return .none }
        let id = entry.id
        let work = entry.work
        let debounce = machine.workMetadata(for: work).debounce
        let executor = machine.executor(for: work)
        let priority: TaskPriority? = if case .background(let priority) = executor { priority } else { nil }

        return .run(priority: priority) { [clock, mainActorRunner, baseServices] send in
            let sink = IntentSink<M.Intent>(
                send: { intent in await send(.work(WorkEvent(id: id, delivery: .emitted(intent)))) },
                finish: { intent in await send(.work(WorkEvent(id: id, delivery: .finished(intent)))) }
            )
            let reconciled = ExternalCancelGate()
            let reconcileExternalCancellation: @Sendable () -> Void = {
                guard !sink.hasFinished,
                      reconciled.claim(),
                      !InternalCancelRegistry.consumeCancelled(id) else { return }
                // TCA's `Send` drops actions sent from a cancelled task, so external cancellations must
                // reconcile from a fresh task outside the cancelled effect.
                Task { @MainActor in
                    send(.work(WorkEvent(id: id, delivery: .externallyCancelled)))
                }
            }

            await withTaskCancellationHandler {
                do {
                    if let debounce, debounce > .zero {
                        try await clock.sleep(for: debounce)
                    }
                    guard !Task.isCancelled else {
                        reconcileExternalCancellation()
                        return
                    }
                    let services = baseServices.merging(ServiceValues.current)
                    await ServiceValues.$current.withValue(services) {
                        switch executor {
                        case .background:
                            await runner(work, sink)
                        case .mainActor:
                            if let mainActorRunner {
                                await mainActorRunner(work, sink)
                            } else {
                                reportIssue(
                                    "Work \(work) asks for the .mainActor executor, but the reducer has no onMainActor: "
                                        + "handler; it ran on the background handler instead."
                                )
                                await runner(work, sink)
                            }
                        }
                    }
                    if Task.isCancelled {
                        reconcileExternalCancellation()
                    } else if !sink.hasFinished, reconciled.claim() {
                        // Deregisters work that ended without a final intent.
                        await send(.work(WorkEvent(id: id, delivery: .finished(nil))))
                    }
                } catch {
                    if Task.isCancelled {
                        reconcileExternalCancellation()
                    } else if !sink.hasFinished, reconciled.claim() {
                        await send(.work(WorkEvent(id: id, delivery: .finished(nil))))
                    }
                }
            } onCancel: {
                reconcileExternalCancellation()
            }
        }
        .cancellable(id: WorkCancelID(id: id))
    }
}

/// Distinguishes cancellations initiated by `StateMachineFeature` itself (which already updated
/// `state.inFlight` and dispatched any `cancellationIntent`) from external TCA effect cancellations.
private enum InternalCancelRegistry {
    private static let cancelled = LockIsolated<Set<UUID>>([])

    static func markCancelled(_ id: UUID) {
        _ = cancelled.withValue { $0.insert(id) }
    }

    static func consumeCancelled(_ id: UUID) -> Bool {
        cancelled.withValue { $0.remove(id) != nil }
    }
}

/// Ensures at most one terminal reconciliation (`.externallyCancelled` or `.finished(nil)`) fires per effect.
private final class ExternalCancelGate: Sendable {
    private let claimed = LockIsolated(false)

    func claim() -> Bool {
        claimed.withValue { flag in
            guard !flag else { return false }
            flag = true
            return true
        }
    }
}

extension RuntimeIssueReporter {
    /// Reports through TCA's issue reporting: a runtime warning in Xcode, a failure in tests.
    static var tca: Self {
        Self { message in reportIssue(message) }
    }
}
