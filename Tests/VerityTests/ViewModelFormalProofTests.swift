import Foundation
import Testing
import Verity
import VerityTesting

// MARK: - Formal Model of Verity's Own ViewModel Runtime Protocol

/// Exhaustive formal model of `ViewModel<M>`'s `@MainActor` dispatch, `runningTasks` registry,
/// `inFlightWork` projection, `IntentSink` late-delivery gate, `cancelsPrevious` superseding,
/// FIFO reentrant observer dispatch, and background task completion/cleanup.
private struct ViewModelProtocolModel: StateMachine {
    enum DispatchMode: Hashable, Sendable {
        /// Models the original buggy order: `reduce` -> `notifyObservers` (synchronous reentrancy) -> `cancel` ->
        /// `launch`.
        case buggyNotifyBeforeLaunch
        /// Models the fixed `ViewModel.send(_:)` order: FIFO queue -> `reduce` -> `cancel` -> `launch` ->
        /// `notifyObservers`.
        case fixedFIFOQueue
    }

    enum DomainIntent: Hashable, Sendable {
        case load
        case logout
        case loadFinished(gen: Int)
        case cancelled
    }

    struct TaskRecord: Hashable, Sendable {
        var taskID: Int
        var generation: Int
        /// Still present in `ViewModel.runningTasks` on `@MainActor`.
        var inRegistry: Bool
        /// Still executing off `@MainActor` (hasn't run `finish()` yet).
        var bgRunning: Bool
        /// Whether this task was cancelled via `shouldCancel` / `cancelsPrevious` / `cancel(...)`.
        var wasCancelled: Bool
    }

    struct State: Hashable, Sendable {
        var isLoggedIn: Bool = true
        var generation: Int = 0
        var stateVersion: Int = 0
        var nextTaskID: Int = 1

        /// Mirrors `ViewModel.runningTasks` + off-actor background tasks still winding down.
        var tasks: [TaskRecord] = []
        /// Mirrors `ViewModel.inFlightWork` (tracked by taskID).
        var inFlightWorkIDs: Set<Int> = []

        /// Mirrors `ViewModel.pendingDispatches` FIFO queue.
        var pendingQueue: [DomainIntent] = []
        /// True while inside `notifyObservers` for a given version, allowing Observer A to reenter synchronously.
        var notifyingVersion: Int?
        var outerPendingLaunchGen: Int?

        /// Ordered state versions observed by Observer A and Observer B.
        var observerAHistory: [Int] = [0]
        var observerBHistory: [Int] = [0]
        /// Whether Observer A will synchronously trigger `send(.logout)` on first loading notification.
        var reentrantLogoutTriggered: Bool = false

        /// Safety violation latches checked by invariants.
        var postCancelDeliveryOccurred: Bool = false
        var observerOrderInverted: Bool = false
    }

    enum Intent: Hashable, Sendable {
        case userSendLoad
        case userSendLogout
        case userCancelActiveHandle
        case userCancelAllWork
        /// Observer A fires a synchronous reentrant `vm.send(.logout)` while being notified.
        case observerAReentrantLogout
        /// Observer notification step finishes delivering to Observer B and drains FIFO queue.
        case finishObserverNotification
        /// Background task delivers `.loadFinished(gen:)` and deregisters in one `@MainActor` turn.
        case bgSinkDeliver(taskID: Int)
        /// Background task exits without delivering (for example after cancellation) and deregisters.
        case bgFinish(taskID: Int)
    }

    let mode: DispatchMode
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        switch intent {
        case .userSendLoad:
            dispatch(&state, domainIntent: .load)

        case .userSendLogout:
            dispatch(&state, domainIntent: .logout)

        case .userCancelActiveHandle:
            guard let activeIdx = state.tasks.firstIndex(where: { $0.inRegistry }) else { return [] }
            state.tasks[activeIdx].inRegistry = false
            state.tasks[activeIdx].wasCancelled = true
            refreshInFlight(&state)
            dispatch(&state, domainIntent: .cancelled)

        case .userCancelAllWork:
            for idx in state.tasks.indices where state.tasks[idx].inRegistry {
                state.tasks[idx].inRegistry = false
                state.tasks[idx].wasCancelled = true
            }
            refreshInFlight(&state)

        case .observerAReentrantLogout:
            guard state.notifyingVersion != nil, !state.reentrantLogoutTriggered else { return [] }
            state.reentrantLogoutTriggered = true
            switch mode {
            case .buggyNotifyBeforeLaunch:
                // Reenters synchronously right in the middle of notifying Observer A -> Observer B!
                reduceAndApplyBuggy(&state, domainIntent: .logout, isReentrant: true)
            case .fixedFIFOQueue:
                // Enqueues into FIFO `pendingDispatches`; drained immediately after current `notifyObservers`.
                state.pendingQueue.append(.logout)
            }

        case .finishObserverNotification:
            guard let ver = state.notifyingVersion else { return [] }
            recordObserver(\.observerBHistory, version: ver, state: &state)
            state.notifyingVersion = nil

            if mode == .buggyNotifyBeforeLaunch, let launchGen = state.outerPendingLaunchGen {
                // Buggy outer `send` resumes after `notifyObservers` and still cancels/launches stale work!
                state.outerPendingLaunchGen = nil
                spawnFetchTask(&state, generation: launchGen)
            }

            if mode == .fixedFIFOQueue {
                drainQueue(&state)
            }

        case .bgSinkDeliver(let taskID):
            guard let idx = state.tasks.firstIndex(where: { $0.taskID == taskID && $0.bgRunning }) else {
                return []
            }
            // Mirrors `guard let self, self.runningTasks[taskID] != nil else { return }` in `ViewModel.launch`.
            guard state.tasks[idx].inRegistry else {
                return []
            }
            if state.tasks[idx].wasCancelled {
                state.postCancelDeliveryOccurred = true
            }
            let gen = state.tasks[idx].generation
            // Mirrors `IntentSink.finish(with:)`: the task leaves `runningTasks` in the same
            // `@MainActor` turn that dispatches its outcome, so it can never deliver twice or be
            // cancelled after its result was applied.
            state.tasks.remove(at: idx)
            refreshInFlight(&state)
            dispatch(&state, domainIntent: .loadFinished(gen: gen))

        case .bgFinish(let taskID):
            guard let idx = state.tasks.firstIndex(where: { $0.taskID == taskID && $0.bgRunning }) else {
                return []
            }
            state.tasks[idx].bgRunning = false
            state.tasks[idx].inRegistry = false
            state.tasks.removeAll { !$0.bgRunning && !$0.inRegistry }
            refreshInFlight(&state)
        }
        return []
    }

    private func dispatch(_ state: inout State, domainIntent: DomainIntent) {
        switch mode {
        case .buggyNotifyBeforeLaunch:
            reduceAndApplyBuggy(&state, domainIntent: domainIntent, isReentrant: false)
        case .fixedFIFOQueue:
            state.pendingQueue.append(domainIntent)
            if state.notifyingVersion == nil {
                drainQueue(&state)
            }
        }
    }

    private func drainQueue(_ state: inout State) {
        while state.notifyingVersion == nil, !state.pendingQueue.isEmpty {
            let next = state.pendingQueue.removeFirst()
            let (changed, shouldSpawnFetch) = applyDomainReduce(&state, intent: next)

            // Cancel superseded or logout-cancelled tasks BEFORE launching or notifying observers.
            if next == .logout || shouldSpawnFetch {
                cancelAllRegistryTasks(&state)
            }
            if shouldSpawnFetch {
                spawnFetchTask(&state, generation: state.generation)
            }

            if changed {
                beginNotifyObservers(&state)
            }
        }
    }

    private func reduceAndApplyBuggy(_ state: inout State, domainIntent: DomainIntent, isReentrant: Bool) {
        let (changed, shouldSpawnFetch) = applyDomainReduce(&state, intent: domainIntent)
        if changed {
            if isReentrant {
                // Synchronous nested `notifyObservers` delivers the newer state to BOTH observers immediately!
                recordObserver(\.observerAHistory, version: state.stateVersion, state: &state)
                recordObserver(\.observerBHistory, version: state.stateVersion, state: &state)
                if domainIntent == .logout || shouldSpawnFetch {
                    cancelAllRegistryTasks(&state)
                }
            } else {
                // Outer `send` notifies Observer A BEFORE cancelling or launching `spawnedWork`.
                recordObserver(\.observerAHistory, version: state.stateVersion, state: &state)
                state.notifyingVersion = state.stateVersion
                state.outerPendingLaunchGen = shouldSpawnFetch ? state.generation : nil
                if domainIntent == .logout {
                    cancelAllRegistryTasks(&state)
                }
            }
        } else if domainIntent == .logout {
            cancelAllRegistryTasks(&state)
        }
    }

    private func applyDomainReduce(_ state: inout State, intent: DomainIntent) -> (changed: Bool, spawnFetch: Bool) {
        switch intent {
        case .load:
            guard state.isLoggedIn else { return (false, false) }
            state.generation += 1
            state.stateVersion += 1
            return (true, true)
        case .logout:
            guard state.isLoggedIn else { return (false, false) }
            state.isLoggedIn = false
            state.stateVersion += 1
            return (true, false)
        case .loadFinished(let gen):
            guard state.isLoggedIn, gen == state.generation else { return (false, false) }
            state.stateVersion += 1
            return (true, false)
        case .cancelled:
            state.stateVersion += 1
            return (true, false)
        }
    }

    private func beginNotifyObservers(_ state: inout State) {
        recordObserver(\.observerAHistory, version: state.stateVersion, state: &state)
        state.notifyingVersion = state.stateVersion
    }

    private func recordObserver(_ path: WritableKeyPath<State, [Int]>, version: Int, state: inout State) {
        if let last = state[keyPath: path].last, version < last {
            state.observerOrderInverted = true
        }
        state[keyPath: path].append(version)
    }

    private func cancelAllRegistryTasks(_ state: inout State) {
        for idx in state.tasks.indices where state.tasks[idx].inRegistry {
            state.tasks[idx].inRegistry = false
            state.tasks[idx].wasCancelled = true
        }
        refreshInFlight(&state)
    }

    private func spawnFetchTask(_ state: inout State, generation: Int) {
        let id = state.nextTaskID
        state.nextTaskID += 1
        state.tasks.append(
            TaskRecord(taskID: id, generation: generation, inRegistry: true, bgRunning: true, wasCancelled: false)
        )
        refreshInFlight(&state)
    }

    private func refreshInFlight(_ state: inout State) {
        state.inFlightWorkIDs = Set(state.tasks.filter(\.inRegistry).map(\.taskID))
    }

    func userIntents(in state: State) -> [Intent] {
        // While mid-observer-notification, either Observer A reenters or notification finishes to Observer B.
        if state.notifyingVersion != nil {
            var actions: [Intent] = [.finishObserverNotification]
            if state.isLoggedIn, !state.reentrantLogoutTriggered {
                actions.append(.observerAReentrantLogout)
            }
            return actions
        }

        var actions: [Intent] = []
        if state.isLoggedIn, state.generation < 2 {
            actions.append(.userSendLoad)
        }
        if state.isLoggedIn, state.generation > 0 {
            actions.append(.userSendLogout)
        }
        if state.tasks.contains(where: \.inRegistry) {
            actions.append(.userCancelActiveHandle)
            actions.append(.userCancelAllWork)
        }
        for task in state.tasks where task.bgRunning {
            actions.append(.bgSinkDeliver(taskID: task.taskID))
            actions.append(.bgFinish(taskID: task.taskID))
        }
        return actions
    }
}

// MARK: - Live Runtime Subject Machine

private struct ReentrantLogoutMachine: StateMachine {
    enum Phase: Hashable, Sendable { case idle, loading, loaded, loggedOut }

    struct State: Hashable, Sendable {
        var phase: Phase = .idle
        var isLoggedIn: Bool = true
        var generation: Int = 0
    }

    enum Intent: Hashable, Sendable {
        case load
        case logout
        case loadDone(gen: Int)
        case loadCancelled
    }

    enum Work: Hashable, Sendable {
        case fetch(gen: Int)
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .load:
            guard state.isLoggedIn else { return [] }
            state.generation += 1
            state.phase = .loading
            return [.fetch(gen: state.generation)]
        case .logout:
            state.isLoggedIn = false
            state.phase = .loggedOut
            return []
        case .loadDone(let gen):
            guard state.isLoggedIn, gen == state.generation else { return [] }
            state.phase = .loaded
            return []
        case .loadCancelled:
            if state.isLoggedIn {
                state.phase = .idle
            }
            return []
        }
    }

    func shouldCancel(_: Work, on intent: Intent, state _: State) -> Bool {
        intent == .logout || intent == .load
    }

    func cancellationIntent(for intent: Intent) -> Intent? {
        intent == .load ? .loadCancelled : nil
    }

    func outcomes(of work: Work) -> [Intent] {
        switch work {
        case .fetch(let gen): [.loadDone(gen: gen)]
        }
    }
}

// MARK: - Tests

@Suite("Formal Proofs of ViewModel Runtime Protocol")
struct ViewModelFormalProofTests {
    @Test(
        "Verity catches observer-reentrancy stale-launch and inverted-notification bugs in the old notify-before-launch order"
    )
    func catchesBuggyNotifyBeforeLaunchOrder() {
        let buggyModel = ViewModelProtocolModel(mode: .buggyNotifyBeforeLaunch)

        let staleWorkResult = buggyModel.verify {
            UserIntents { state in buggyModel.userIntents(in: state) }
            Always("noStaleWorkWhileLoggedOut") { state in
                state.isLoggedIn || state.inFlightWorkIDs.isEmpty
            }
            Options(maxStates: 5000, checkLiveness: false)
        }
        #expect(!staleWorkResult.passed)
        #expect(staleWorkResult.counterexample?.propertyName == "noStaleWorkWhileLoggedOut")

        let orderResult = buggyModel.verify {
            UserIntents { state in buggyModel.userIntents(in: state) }
            Never("observerOrderInverted") { state in
                state.observerOrderInverted
            }
            Options(maxStates: 5000, checkLiveness: false)
        }
        #expect(!orderResult.passed)
        #expect(orderResult.counterexample?.propertyName == "observerOrderInverted")
    }

    /// Exhaustive: every background task delivers at most once (deliver-and-deregister is one step, as
    /// in `IntentSink.finish(with:)`) and loads are capped at two generations, so the model is finite.
    /// Safety only: the model has no `Work`, so there is no fairness assumption to check liveness under.
    @Test(
        "Formally proves fixed ViewModel FIFO dispatch, cancellation gate, inFlightWork mirror, and observer monotonicity"
    )
    func provesFixedViewModelRuntimeProtocol() {
        let fixedModel = ViewModelProtocolModel(mode: .fixedFIFOQueue)

        let result = fixedModel.verify {
            UserIntents { state in fixedModel.userIntents(in: state) }

            Always("inFlightMatchesRegistry") { state in
                let activeIDs = Set(state.tasks.filter(\.inRegistry).map(\.taskID))
                return state.inFlightWorkIDs == activeIDs
            }

            Never("postCancelDelivery") { state in
                state.postCancelDeliveryOccurred
            }

            Always("noStaleWorkWhileLoggedOut") { state in
                if state.notifyingVersion != nil || !state.pendingQueue.isEmpty {
                    return true
                }
                return state.isLoggedIn || state.inFlightWorkIDs.isEmpty
            }

            Always("atMostOneActiveFetchInCancelGroup") { state in
                state.inFlightWorkIDs.count <= 1
            }

            Never("observerOrderInverted") { state in
                state.observerOrderInverted
            }

            Always("observersAgreeWhenQuiescent") { state in
                state.notifyingVersion != nil || state.observerAHistory == state.observerBHistory
            }

            Options(maxStates: 10000)
        }

        #expect(result.passed, "\(result.report)")
        #expect(result.isExhaustive)
        #expect(result.statistics.distinctStates > 20)
    }

    @Test("Live ViewModel obeys proved observer monotonicity and cancels work cleanly on synchronous reentrant logout")
    @MainActor
    func liveViewModelReentrantObserverOrderAndCancellation() async {
        let vm = ViewModel(ReentrantLogoutMachine()) { work in
            if case .fetch(let gen) = work {
                try? await Task.sleep(for: .milliseconds(50))
                return .loadDone(gen: gen)
            }
            return nil
        }

        var observerAPhases: [ReentrantLogoutMachine.Phase] = []
        var observerBPhases: [ReentrantLogoutMachine.Phase] = []
        var queuedHandle: IntentHandle?

        let tokenA = vm.observe { state in
            observerAPhases.append(state.phase)
            if state.phase == .loading {
                // Reentrantly dispatch logout + cancel a queued intent before it runs
                let queued = vm.send(.load)
                queuedHandle = queued
                queued.cancel()
                vm.send(.logout)
            }
        }
        let tokenB = vm.observe { state in
            observerBPhases.append(state.phase)
        }

        vm.send(.load)
        await vm.waitForWork()

        #expect(vm.isLoggedIn == false)
        #expect(vm.phase == .loggedOut)
        #expect(vm.generation == 1) // Cancelled queued `.load` never executed!
        #expect(vm.inFlightWork.isEmpty)
        #expect(queuedHandle?.isRunning == false)
        // Both observers see the exact same chronological sequence: idle -> loading -> loggedOut.
        // The queued `.load` was cancelled before it was ever reduced, so it is dropped silently:
        // no `.loadCancelled` is dispatched for an intent that never changed state or spawned work.
        #expect(observerAPhases == [.idle, .loading, .loggedOut])
        #expect(observerBPhases == [.idle, .loading, .loggedOut])

        tokenA.cancel()
        tokenB.cancel()
    }
}
