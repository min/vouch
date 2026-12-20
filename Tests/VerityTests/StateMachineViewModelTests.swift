import Foundation
import Testing
import Verity
import VerityTesting

/// Synchronous helper so Swift 6 allows checking thread identity inside async contexts.
private func isRunningOnMainThread() -> Bool {
    Thread.isMainThread
}

/// Machine exercising expensive background CPU work + streaming progress + a lightweight MainActor effect.
private struct HeavyExportMachine: StateMachine {
    struct State: Hashable, Sendable {
        var progress: Int = 0
        var isExporting: Bool = false
        var exportedBytes: Int?
        var ranOffMainThread: Bool?
        var hapticRanOnMainThread: Bool?
    }

    enum Intent: Hashable, Sendable {
        case startExport
        case cancelExport
        case exportProgress(Int)
        case exportFinished(bytes: Int, wasOffMainThread: Bool)
        case hapticPlayed(wasOnMainThread: Bool)
    }

    enum Work: Hashable, Sendable {
        case computeExport
        case playCompletionHaptic
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .startExport:
            guard !state.isExporting else { return [] }
            state.isExporting = true
            state.progress = 0
            state.exportedBytes = nil
            return [.computeExport]
        case .cancelExport:
            state.isExporting = false
            state.progress = 0
            return []
        case .exportProgress(let pct):
            guard state.isExporting else { return [] }
            state.progress = pct
            return []
        case .exportFinished(let bytes, let offMain):
            guard state.isExporting else { return [] }
            state.isExporting = false
            state.progress = 100
            state.exportedBytes = bytes
            state.ranOffMainThread = offMain
            return [.playCompletionHaptic]
        case .hapticPlayed(let onMain):
            state.hapticRanOnMainThread = onMain
            return []
        }
    }

    func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        work == .computeExport && intent == .cancelExport
    }

    func cancellationIntent(for intent: Intent) -> Intent? {
        intent == .startExport ? .cancelExport : nil
    }

    func executor(for work: Work) -> Executor {
        switch work {
        case .computeExport: .background(priority: .utility)
        case .playCompletionHaptic: .mainActor
        }
    }

    func userIntents(in state: State) -> [Intent] {
        state.isExporting ? [.cancelExport] : [.startExport]
    }

    func outcomes(of work: Work) -> [Intent] {
        switch work {
        case .computeExport:
            [.exportFinished(bytes: 1024, wasOffMainThread: true)]
        case .playCompletionHaptic:
            [.hapticPlayed(wasOnMainThread: true)]
        }
    }

    var invariants: [Invariant<State>] {
        [
            Invariant("progressInBounds") { $0.progress >= 0 && $0.progress <= 100 },
            Invariant("noExportBytesWhileExporting") { !$0.isExporting || $0.exportedBytes == nil },
        ]
    }
}

/// Machine that relies ONLY on `shouldCancel` without a reducer guard — passes naive verification,
/// fails when `allowCancelRaces: true` models a late background completion racing cancellation.
private struct CancelRaceMachine: StateMachine {
    struct State: Hashable, Sendable {
        var active = false
        var leakedResult = false
    }

    enum Intent: Hashable, Sendable { case start, cancel, done }
    enum Work: Hashable, Sendable { case work }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .start:
            guard !state.active else { return [] }
            state.active = true
            return [.work]
        case .cancel:
            state.active = false
            return []
        case .done:
            // Bug: trusts `shouldCancel` instead of checking `guard state.active`
            if !state.active { state.leakedResult = true }
            state.active = false
            return []
        }
    }

    func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        intent == .cancel
    }

    func userIntents(in state: State) -> [Intent] {
        state.active ? [.cancel] : [.start]
    }

    func outcomes(of work: Work) -> [Intent] {
        [.done]
    }

    var invariants: [Invariant<State>] {
        [Invariant("noLeakedResultAfterCancel") { !$0.leakedResult }]
    }
}

// MARK: - Test Machines

/// Deliberately buggy MVI machine: forgets to guard against logout-mid-fetch and stale out-of-order responses.
private struct BuggyFeedMachine: StateMachine {
    enum Phase: String, Hashable, Sendable { case idle, loading, loaded, failed }

    struct State: Hashable, Sendable {
        var phase: Phase = .idle
        var isLoggedIn: Bool = true
        var activeRequestID: Int = 0
        var displayedVersion: Int = 0
    }

    enum Intent: Hashable, Sendable {
        case tapRefresh
        case tapLogout
        case fetchSucceeded(requestID: Int)
        case fetchFailed(requestID: Int)
    }

    enum Work: Hashable, Sendable {
        case fetchFeed(requestID: Int)
    }

    let initialState = State()
    let guardLogout: Bool
    let guardStaleID: Bool
    let forgetFailureTransition: Bool

    init(guardLogout: Bool = false, guardStaleID: Bool = true, forgetFailureTransition: Bool = false) {
        self.guardLogout = guardLogout
        self.guardStaleID = guardStaleID
        self.forgetFailureTransition = forgetFailureTransition
    }

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .tapRefresh:
            guard state.isLoggedIn else { return [] }
            state.activeRequestID += 1
            state.phase = .loading
            return [.fetchFeed(requestID: state.activeRequestID)]
        case .tapLogout:
            state.isLoggedIn = false
            state.phase = .idle
            state.displayedVersion = 0
            return []
        case .fetchSucceeded(let id):
            if guardLogout, !state.isLoggedIn { return [] }
            if guardStaleID, id < state.displayedVersion { return [] }
            state.phase = .loaded
            state.displayedVersion = id
            return []
        case .fetchFailed(let id):
            if guardLogout, !state.isLoggedIn { return [] }
            if guardStaleID, id != state.activeRequestID { return [] }
            if !forgetFailureTransition {
                state.phase = .failed
            }
            return []
        }
    }

    func userIntents(in state: State) -> [Intent] {
        var out: [Intent] = []
        if state.isLoggedIn, state.activeRequestID < 2 {
            out.append(.tapRefresh)
        }
        if state.isLoggedIn {
            out.append(.tapLogout)
        }
        return out
    }

    func outcomes(of work: Work) -> [Intent] {
        switch work {
        case .fetchFeed(let id):
            [.fetchSucceeded(requestID: id), .fetchFailed(requestID: id)]
        }
    }
}

/// Fixed MVI machine handling logout-mid-fetch, stale responses, cancellation, and failure transitions.
private struct SafeFeedMachine: StateMachine {
    enum Phase: String, Hashable, Sendable { case idle, loading, loaded, failed }

    struct State: Hashable, Sendable {
        var phase: Phase = .idle
        var isLoggedIn: Bool = true
        var activeRequestID: Int = 0
        var displayedVersion: Int = 0
        var errorMessage: String?
    }

    enum Intent: Hashable, Sendable {
        case tapRefresh
        case tapLogout
        case fetchSucceeded(requestID: Int)
        case fetchFailed(requestID: Int)
    }

    enum Work: Hashable, Sendable {
        case fetchFeed(requestID: Int)
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .tapRefresh:
            guard state.isLoggedIn else { return [] }
            state.activeRequestID += 1
            state.phase = .loading
            state.errorMessage = nil
            return [.fetchFeed(requestID: state.activeRequestID)]
        case .tapLogout:
            state.isLoggedIn = false
            state.phase = .idle
            state.displayedVersion = 0
            state.errorMessage = nil
            return []
        case .fetchSucceeded(let id):
            guard state.isLoggedIn, id == state.activeRequestID else { return [] }
            state.phase = .loaded
            state.displayedVersion = id
            state.errorMessage = nil
            return []
        case .fetchFailed(let id):
            guard state.isLoggedIn, id == state.activeRequestID else { return [] }
            state.phase = .failed
            state.errorMessage = "Failed"
            return []
        }
    }

    func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        if case .tapLogout = intent { return true }
        return false
    }

    func userIntents(in state: State) -> [Intent] {
        var out: [Intent] = []
        if state.isLoggedIn, state.activeRequestID < 2 { out.append(.tapRefresh) }
        if state.isLoggedIn { out.append(.tapLogout) }
        return out
    }

    func outcomes(of work: Work) -> [Intent] {
        switch work {
        case .fetchFeed(let id):
            [.fetchSucceeded(requestID: id), .fetchFailed(requestID: id)]
        }
    }

    var invariants: [Invariant<State>] {
        [
            Invariant("noDataWhenLoggedOut") { $0.isLoggedIn || $0.displayedVersion == 0 },
            Invariant("noErrorWhileLoading") { $0.phase != .loading || $0.errorMessage == nil },
            Invariant("noStaleOverwrite") { $0.phase != .loaded || $0.displayedVersion == $0.activeRequestID },
        ]
    }

    var liveness: [Liveness<State>] {
        [
            .leadsTo("loadingAlwaysSettles", from: { $0.phase == .loading }, to: { $0.phase != .loading }),
        ]
    }
}

// MARK: - Tests

@Suite("StateMachine & ViewModel MVI Tests")
struct StateMachineViewModelTests {
    @Test("Catches logout-mid-fetch race when in-flight effect completes after logout")
    func catchesLogoutMidFetchBug() throws {
        let machine = BuggyFeedMachine(guardLogout: false, guardStaleID: true)
        let result = machine.verify(invariants: [
            Invariant("noDataWhenLoggedOut") { $0.isLoggedIn || $0.displayedVersion == 0 },
        ])

        #expect(!result.passed)
        let ce = try #require(result.counterexample)
        #expect(ce.kind == .invariant)
        #expect(ce.propertyName == "noDataWhenLoggedOut")
        // Init -> tapRefresh -> tapLogout -> effectCompleted(fetchSucceeded(1))
        #expect(ce.steps.count == 4)
        #expect(ce.steps.last?.state.isLoggedIn == false)
        #expect(ce.steps.last?.state.displayedVersion == 1)
        #expect(result.report.contains("INVARIANT VIOLATED: noDataWhenLoggedOut"))

        let snippet = try #require(result.swiftTestSnippet)
        #expect(snippet.contains("machine.reduce(&state, intent: .tapRefresh)"))
        #expect(snippet.contains("machine.reduce(&state, intent: .tapLogout)"))
    }

    @Test("Catches stale out-of-order response overwriting newer data")
    func catchesStaleResponseRace() throws {
        let machine = BuggyFeedMachine(guardLogout: true, guardStaleID: false)
        let result = machine.verify(invariants: [
            Invariant("loadedVersionMatchesLatestRequest") { state in
                state.phase != .loaded || state.displayedVersion == state.activeRequestID
            },
        ])

        #expect(!result.passed)
        let ce = try #require(result.counterexample)
        #expect(ce.kind == .invariant)
        #expect(ce.propertyName == "loadedVersionMatchesLatestRequest")
        // Request 1 & 2 both in-flight, request 1 completes after request 2 was dispatched -> displayedVersion=1 !=
        // activeRequestID=2
        #expect(ce.steps.last?.state.activeRequestID == 2)
        #expect(ce.steps.last?.state.displayedVersion == 1)
    }

    @Test("Catches infinite-spinner liveness bug when failure leaves UI in .loading")
    func catchesStuckSpinnerLivenessBug() throws {
        let machine = BuggyFeedMachine(guardLogout: true, guardStaleID: true, forgetFailureTransition: true)
        let result = machine.verify(liveness: [
            .leadsTo("loadingAlwaysSettles", from: { $0.phase == .loading }, to: { $0.phase != .loading }),
        ])

        #expect(!result.passed)
        let ce = try #require(result.counterexample)
        #expect(ce.kind == .liveness)
        #expect(ce.propertyName == "loadingAlwaysSettles")
        #expect(ce.steps.last?.state.phase == .loading)
        #expect(ce.steps.last?.inFlight.isEmpty == true)
    }

    @Test("Proves SafeFeedMachine satisfies all safety invariants and loading liveness")
    func provesSafeFeedMachine() {
        let result = SafeFeedMachine().verify()
        #expect(result.passed, "\(result.report)")
        #expect(result.statistics.distinctStates > 5)
    }

    @Test("Observable ViewModel executes async effects and cancels in-flight work on logout")
    @MainActor
    func observableViewModelRuntime() async {
        var violations: [String] = []
        let vm = ViewModel(
            SafeFeedMachine(),
            onInvariantViolation: { name, _ in violations.append(name) },
            perform: { work in
                switch work {
                case .fetchFeed(let id):
                    try? await Task.sleep(for: .milliseconds(10))
                    return .fetchSucceeded(requestID: id)
                }
            }
        )

        // Dynamic member lookup reads `state` directly
        #expect(vm.phase == .idle)
        #expect(vm.displayedVersion == 0)

        vm.send(.tapRefresh)
        #expect(vm.phase == .loading)
        #expect(vm.inFlightWork == [.fetchFeed(requestID: 1)])

        await vm.waitForWork()
        #expect(vm.phase == .loaded)
        #expect(vm.displayedVersion == 1)
        #expect(vm.inFlightWork.isEmpty)

        // Start a second refresh and immediately log out -> cancels in-flight task cleanly
        vm.send(.tapRefresh)
        #expect(vm.inFlightWork == [.fetchFeed(requestID: 2)])
        vm.send(.tapLogout)
        #expect(vm.isLoggedIn == false)
        #expect(vm.inFlightWork.isEmpty)

        await vm.waitForWork()
        #expect(vm.displayedVersion == 0)
        #expect(violations.isEmpty)
    }

    @Test(
        "Expensive background work runs off @MainActor and streams progress while mainActor effects run on main thread"
    )
    @MainActor
    func backgroundExecutionAndStreaming() async {
        // 1. Formally verify the export state machine (even under cancel races!)
        // The user can start/cancel exports indefinitely, and every export leaves work behind (a haptic,
        // or a late result that lost a cancel race). Identical in-flight items are counted separately, so
        // the unbudgeted state space is unbounded; budget the user intents to get an exhaustive proof.
        let exportMachine = HeavyExportMachine()
        let check = exportMachine.verify {
            allowIntents { state in exportMachine.userIntents(in: state) }.upTo(4)
            simulateCancelRaces()
        }
        #expect(check.isExhaustive)
        #expect(check.passed, "\(check.report)")

        // 2. Execute live ViewModel and confirm thread placement + streamed progress
        let vm = ViewModel(
            HeavyExportMachine(),
            onMainActor: { work, send in
                if case .playCompletionHaptic = work {
                    await send(.hapticPlayed(wasOnMainThread: isRunningOnMainThread()))
                }
            },
            stream: { work, send in
                if case .computeExport = work {
                    let offMain = !isRunningOnMainThread()
                    await send(.exportProgress(50))
                    // Simulate CPU-bound work off the main thread
                    var checksum = 0
                    for i in 1...10000 {
                        checksum &+= i
                    }
                    await send(.exportFinished(bytes: checksum > 0 ? 4096 : 0, wasOffMainThread: offMain))
                }
            }
        )

        vm.send(.startExport)
        await vm.waitForWork()

        #expect(vm.isExporting == false)
        #expect(vm.progress == 100)
        #expect(vm.exportedBytes == 4096)
        #expect(vm.ranOffMainThread == true)
        #expect(vm.hapticRanOnMainThread == true)
    }

    @Test("allowCancelRaces catches reducers that trust shouldCancel without guarding late background completions")
    func cancelRaceVerification() {
        let naive = CancelRaceMachine().verify(options: VerificationOptions(allowCancelRaces: false))
        #expect(naive.passed)

        let strict = CancelRaceMachine().verify(options: VerificationOptions(allowCancelRaces: true))
        #expect(!strict.passed)
        #expect(strict.counterexample?.propertyName == "noLeakedResultAfterCancel")
    }

    @Test("IntentHandle.cancel() cancels a specific in-flight intent and dispatches cancellationIntent")
    @MainActor
    func cancelViaIntentHandle() async {
        let vm = ViewModel(HeavyExportMachine()) { work, send in
            if case .computeExport = work {
                await send(.exportProgress(25))
                try? await Task.sleep(for: .milliseconds(200))
                await send(.exportFinished(bytes: 999, wasOffMainThread: true))
            }
        }

        let handle = vm.send(.startExport)
        #expect(handle.isRunning)
        #expect(vm.isExporting == true)

        // Cancel directly via handle — stops background work and fires `.cancelExport` automatically
        handle.cancel()
        await handle.wait()

        #expect(!handle.isRunning)
        #expect(vm.isExporting == false)
        #expect(vm.progress == 0)
        #expect(vm.exportedBytes == nil)
        #expect(vm.inFlightWork.isEmpty)
    }

    @Test("viewModel.cancel(_:) and cancel(where:) cancel matching intents without affecting unrelated intents")
    @MainActor
    func cancelSpecificIntentLeavesOthersRunning() async {
        struct MultiJobMachine: StateMachine {
            struct State: Hashable, Sendable {
                var completed: Set<String> = []
                var cancelled: Set<String> = []
            }

            enum Intent: Hashable, Sendable {
                case run(String)
                case didCancel(String)
                case didFinish(String)
            }

            enum Work: Hashable, Sendable {
                case job(String)
            }

            let initialState = State()

            func reduce(_ state: inout State, intent: Intent) -> [Work] {
                switch intent {
                case .run(let id): return [.job(id)]
                case .didCancel(let id): state.cancelled.insert(id); return []
                case .didFinish(let id): state.completed.insert(id); return []
                }
            }

            func cancellationIntent(for intent: Intent) -> Intent? {
                if case .run(let id) = intent { return .didCancel(id) }
                return nil
            }

            func outcomes(of work: Work) -> [Intent] {
                if case .job(let id) = work { return [.didFinish(id)] }
                return []
            }
        }

        let vm = ViewModel(MultiJobMachine()) { work in
            if case .job(let id) = work {
                try? await Task.sleep(for: .milliseconds(50))
                return .didFinish(id)
            }
            return nil
        }

        let hA = vm.send(.run("A"))
        let hB = vm.send(.run("B"))
        #expect(hA.isRunning && hB.isRunning)

        // Cancel only "A" by intent value; "B" must still finish cleanly
        vm.cancel(.run("A"))
        #expect(!hA.isRunning)
        #expect(hB.isRunning)

        await vm.waitForWork()
        #expect(vm.cancelled == ["A"])
        #expect(vm.completed == ["B"])
    }

    @Test("UIKit observe, deduplicated KeyPath slice observe, auto-cancel on deinit, and AsyncStream states")
    @MainActor
    func uikitObservationAndAsyncStream() async {
        struct CounterMachine: StateMachine {
            struct State: Hashable, Sendable {
                var count = 0
                var label = "a"
            }

            enum Intent: Hashable, Sendable {
                case inc
                case setLabel(String)
            }

            let initialState = State()
            func reduce(_ state: inout State, intent: Intent) -> [Never] {
                switch intent {
                case .inc: state.count += 1
                case .setLabel(let s): state.label = s
                }
                return []
            }
        }

        let vm = ViewModel(CounterMachine())
        var observedCounts: [Int] = []
        var observedLabels: [String] = []
        var tokens: Set<ObservationToken> = []

        vm.observe(\.count) { count in
            observedCounts.append(count)
        }.store(in: &tokens)

        vm.observe(\.label) { label in
            observedLabels.append(label)
        }.store(in: &tokens)

        // Initial values delivered immediately
        #expect(observedCounts == [0])
        #expect(observedLabels == ["a"])

        // Mutating `count` MUST NOT re-fire `label` observer (slice deduplication)
        vm.send(.inc)
        #expect(observedCounts == [0, 1])
        #expect(observedLabels == ["a"])

        // Mutating `label` MUST NOT re-fire `count` observer
        vm.send(.setLabel("b"))
        #expect(observedCounts == [0, 1])
        #expect(observedLabels == ["a", "b"])

        // Releasing tokens cancels observations automatically
        tokens.removeAll()
        vm.send(.inc)
        #expect(observedCounts == [0, 1])

        // AsyncStream yields current state + subsequent mutations
        var collected: [Int] = []
        let streamTask = Task { @MainActor in
            for await state in vm.states {
                collected.append(state.count)
                if collected.count == 3 { break }
            }
        }
        await Task.yield()
        vm.send(.inc)
        vm.send(.inc)
        await streamTask.value
        #expect(collected == [2, 3, 4])

        // ScopedViewModel observe forwards and deduplicates cleanly
        let scoped = vm.scope(state: \.label, intent: CounterMachine.Intent.setLabel)
        var scopedLabels: [String] = []
        let scopedToken = scoped.observe { scopedLabels.append($0) }
        vm.send(.inc) // unrelated mutation -> should NOT fire scoped observer
        scoped.send("c")
        #expect(scopedLabels == ["b", "c"])
        scopedToken.cancel()
        scoped.send("d")
        #expect(scopedLabels == ["b", "c"])
    }
}
