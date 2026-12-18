import Foundation
import os
import Testing
import Verity
import VerityTesting

private func isOnMainThread() -> Bool {
    Thread.isMainThread
}

/// Pure production StateMachine using `@ProofIgnored` + self-describing `AsyncWork`:
/// Notice there is ZERO verification boilerplate — no `outcomes(of:)`, no `executor(for:)`,
/// no `userIntents(in:)`, no `maxGenerations`, and no `shouldCancel` for latest-only filtering!
private struct ErgonomicDashboard: StateMachine {
    enum Filter: String, CaseIterable, Hashable, Sendable { case all, active }
    enum Phase: String, Hashable, Sendable { case idle, loading, loaded, failed }

    struct State: Hashable, Sendable {
        var phase: Phase = .idle
        var generation: Int = 0
        var filter: Filter = .all
        var filterToken: Int = 0
        var isFiltering: Bool = false
        var displayedFilter: Filter?

        // Real production payloads that never explode the model-checking state space!
        @ProofIgnored var items: [String] = []
        @ProofIgnored var lastSyncedAt: Date?
    }

    enum Intent: Hashable, Sendable {
        case refresh
        case selectFilter(Filter)
        case fetchSucceeded(generation: Int)
        case fetchFailed(generation: Int)
        case filterDone(filter: Filter, token: Int)
    }

    enum Operation: Hashable, Sendable {
        case fetchDashboard(generation: Int)
        case filterItems(filter: Filter, token: Int)
    }

    typealias Work = AsyncWork<Operation, Intent>

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .refresh:
            state.generation += 1
            let gen = state.generation
            state.phase = .loading
            state.isFiltering = false
            state.displayedFilter = nil
            return [
                .throwing(
                    .fetchDashboard(generation: gen),
                    onSuccess: .fetchSucceeded(generation: gen),
                    onFailure: .fetchFailed(generation: gen),
                    executor: .background(priority: .userInitiated),
                    cancelGroup: "fetch",
                    cancelsPrevious: true
                ),
            ]

        case .fetchSucceeded(let gen):
            guard gen == state.generation, state.phase == .loading else { return [] }
            state.phase = .loaded
            state.items = ["Order #1", "Order #2"]
            state.lastSyncedAt = Date()
            return scheduleFilter(&state)

        case .fetchFailed(let gen):
            guard gen == state.generation, state.phase == .loading else { return [] }
            state.phase = .failed
            state.displayedFilter = nil
            state.isFiltering = false
            return []

        case .selectFilter(let filter):
            guard filter != state.filter else { return [] }
            state.filter = filter
            guard state.phase == .loaded else { return [] }
            return scheduleFilter(&state)

        case .filterDone(let filter, let tok):
            guard tok == state.filterToken, filter == state.filter, state.phase == .loaded else { return [] }
            state.isFiltering = false
            state.displayedFilter = filter
            return []
        }
    }

    private func scheduleFilter(_ state: inout State) -> [Work] {
        state.filterToken += 1
        state.isFiltering = true
        return [
            .run(
                .filterItems(filter: state.filter, token: state.filterToken),
                onComplete: .filterDone(filter: state.filter, token: state.filterToken),
                executor: .background(priority: .userInitiated),
                cancelGroup: "filter",
                cancelsPrevious: true
            ),
        ]
    }
}

@Suite("Proof Ergonomics (@ProofBuilder, @ProofIgnored, AsyncWork, Field Diffs)")
struct ProofErgonomicsTests {
    @Test("Proves pure production StateMachine using declarative @ProofBuilder DSL with zero production boilerplate")
    func declarativeProofDSL() {
        let result = ErgonomicDashboard().verify {
            Action(.refresh, when: { $0.phase != .loading }, maxTimes: 2)
            Action(anyOf: [.selectFilter(.all), .selectFilter(.active)], maxTimes: 2)

            Always("settledFilterMatchesSelection") { state in
                state.isFiltering || state.displayedFilter == nil || state.displayedFilter == state.filter
            }
            Never("displayedFilterDuringFailure") { state in
                state.phase == .failed && state.displayedFilter != nil
            }
            LeadsTo("loadingAlwaysSettles", from: { $0.phase == .loading }, to: { $0.phase != .loading })
            LeadsTo("filteringAlwaysSettles", from: \.isFiltering, to: { !$0.isFiltering })

            Options(allowCancelRaces: true)
        }

        #expect(result.passed, "\(result.report)")
        #expect(result.statistics.distinctStates > 10)
    }

    @Test("@ProofIgnored preserves runtime values while excluding them from state equality & hashing")
    func proofIgnoredBehavior() {
        var a = ErgonomicDashboard.State()
        var b = ErgonomicDashboard.State()
        a.items = ["A", "B"]
        a.lastSyncedAt = Date(timeIntervalSince1970: 100)
        b.items = ["X", "Y", "Z"]
        b.lastSyncedAt = Date(timeIntervalSince1970: 999)

        #expect(a == b)
        #expect(a.hashValue == b.hashValue)
        #expect(a.items == ["A", "B"])
        #expect(b.items == ["X", "Y", "Z"])
    }

    @Test("Counterexample report prints compact Mirror field-level diffs omitting @ProofIgnored fields")
    func fieldLevelDiffTraceReport() {
        let result = ErgonomicDashboard().verify {
            Action(.refresh, maxTimes: 1)
            Never("cannotReachLoaded") { $0.phase == .loaded }
        }

        #expect(!result.passed)
        let report = result.report
        #expect(report.contains("phase: idle -> loading"))
        #expect(report.contains("phase: loading -> loaded"))
        #expect(!report.contains("lastSyncedAt"))
    }

    @Test("ViewModel AsyncWork initializer auto-routes normal return -> onSuccess and thrown error -> onFailure")
    @MainActor
    func viewModelAsyncWorkAutoRouting() async {
        struct FetchError: Error {}
        actor Stub {
            var shouldFail = true
            func run() throws {
                if shouldFail {
                    shouldFail = false
                    throw FetchError()
                }
            }
        }
        let stub = Stub()

        let vm = ViewModel(ErgonomicDashboard()) { work in
            switch work {
            case .fetchDashboard:
                try await stub.run()
            case .filterItems:
                break
            }
        }

        // First refresh throws -> automatically dispatches .fetchFailed
        vm.send(.refresh)
        await vm.waitForWork()
        #expect(vm.phase == .failed)
        #expect(vm.displayedFilter == nil)

        // Second refresh succeeds -> automatically dispatches .fetchSucceeded -> runs filter -> .filterDone
        vm.send(.refresh)
        await vm.waitForWork()
        #expect(vm.phase == .loaded)
        #expect(vm.displayedFilter == .all)
        #expect(vm.items == ["Order #1", "Order #2"])
    }

    @Test("AsyncWork.branching auto-enumerates CaseIterable multi-way domain outcomes")
    func branchingCaseIterableOutcomes() {
        enum PaymentOutcome: CaseIterable, Hashable, Sendable {
            case approved, declined, requires3DS
        }
        struct Checkout: StateMachine {
            struct State: Hashable, Sendable {
                var status: String = "idle"
            }

            enum Intent: Hashable, Sendable {
                case pay
                case result(PaymentOutcome)
            }

            typealias Work = AsyncWork<String, Intent>
            let initialState = State()
            func reduce(_ state: inout State, intent: Intent) -> [Work] {
                switch intent {
                case .pay:
                    state.status = "paying"
                    return [.branching("charge", outcomes: PaymentOutcome.self, map: Intent.result)]
                case .result(let outcome):
                    state.status = "\(outcome)"
                    return []
                }
            }
        }

        let res = Checkout().verify {
            Action(.pay, when: { $0.status == "idle" }, maxTimes: 1)
            LeadsTo("paymentAlwaysFinishes", from: { $0.status == "paying" }, to: { $0.status != "paying" })
        }
        #expect(res.passed, "\(res.report)")
        // idle + paying + approved + declined + requires3DS = 5 distinct states
        #expect(res.statistics.distinctStates == 5)
    }

    @Test("AsyncWork.mainActor runs on @MainActor while AsyncWork.throwing runs off @MainActor")
    @MainActor
    func taskEffectMainActorAndBackground() async {
        struct SaveMachine: StateMachine {
            struct State: Hashable, Sendable {
                var saved = false
                var hapticPlayed = false
            }

            enum Intent: Hashable, Sendable {
                case tapSave, saveSucceeded, saveFailed, hapticDone
            }

            enum Operation: Hashable, Sendable {
                case saveToDisk, playHaptic
            }

            typealias Work = AsyncWork<Operation, Intent>
            let initialState = State()

            func reduce(_ state: inout State, intent: Intent) -> [Work] {
                switch intent {
                case .tapSave:
                    return [.throwing(.saveToDisk, onSuccess: .saveSucceeded, onFailure: .saveFailed)]
                case .saveSucceeded:
                    state.saved = true
                    return [.mainActor(.playHaptic, onComplete: .hapticDone)]
                case .saveFailed:
                    return []
                case .hapticDone:
                    state.hapticPlayed = true
                    return []
                }
            }
        }

        struct ThreadFlags: Sendable {
            var saveRanOffMain = false
            var hapticRanOnMain = false
        }
        let flags = OSAllocatedUnfairLock(initialState: ThreadFlags())

        let vm = ViewModel(
            SaveMachine(),
            onMainActor: { work in
                if case .playHaptic = work {
                    let onMain = isOnMainThread()
                    flags.withLock { $0.hapticRanOnMain = onMain }
                }
            },
            run: { work in
                if case .saveToDisk = work {
                    let offMain = !isOnMainThread()
                    flags.withLock { $0.saveRanOffMain = offMain }
                }
            }
        )

        vm.send(.tapSave)
        await vm.waitForWork()

        let recorded = flags.withLock { $0 }
        #expect(vm.saved == true)
        #expect(vm.hapticPlayed == true)
        #expect(recorded.saveRanOffMain == true)
        #expect(recorded.hapticRanOnMain == true)
    }

    @Test("StateMachine coverage report tracks intent/effect hits and detects dead actions")
    func stateMachineCoverageReport() {
        let result = ErgonomicDashboard().verify {
            Action(.refresh, when: { $0.phase != .loading }, maxTimes: 1)
            // Deliberately impossible precondition -> flagged as unreachable (0 hits)!
            Action(.selectFilter(.active), when: { $0.generation == 999 }, maxTimes: 1)
            Always("nonNegativeGen") { $0.generation >= 0 }
        }

        #expect(result.passed)
        #expect(result.coverage.deadUserIntents.count == 1)
        #expect(result.coverage.deadUserIntents[0].contains("selectFilter"))
        #expect(result.coverage.totalTransitions > 0)
        #expect(result.coverageReport.contains("UNREACHABLE (0 hits)"))
        #expect(result.coverageReport.contains("Work Outcomes:"))
    }
}
