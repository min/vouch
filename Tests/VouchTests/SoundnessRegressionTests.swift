import Foundation
import Testing
import Vouch
import VouchTesting

// Regression tests for soundness defects in the proof engine: each scenario used to report PASS
// (or crash, or report a spurious failure) although the property was violated or never checked.

// MARK: - Fixtures

/// Double-tap save: two identical in-flight saves are two tasks, and both complete.
private struct DoubleSaveMachine: StateMachine {
    struct State: Hashable, Sendable {
        var isSaving = false
        var doubleCompletion = false
    }

    enum Intent: Hashable, Sendable { case tap, saved }
    enum Work: Hashable, Sendable { case save }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .tap:
            state.isSaving = true
            return [.save]
        case .saved:
            if !state.isSaving { state.doubleCompletion = true }
            state.isSaving = false
            return []
        }
    }

    func outcomes(of _: Work) -> [Intent] {
        [.saved]
    }
}

/// A fetch that retries forever on failure, optionally alongside unrelated work that never completes.
private struct RetryMachine: StateMachine {
    enum Extra: Hashable, Sendable { case none, stream, zeroOutcome }

    struct State: Hashable, Sendable {
        var started = false
        var loaded = false
    }

    enum Intent: Hashable, Sendable { case start, loaded, failed, tick }
    enum Operation: Hashable, Sendable { case fetch, updates, fireAndForget }
    typealias Work = AsyncWork<Operation, Intent>

    let extra: Extra
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        let fetch = Work.throwing(.fetch, onSuccess: .loaded, onFailure: .failed)
        switch intent {
        case .start:
            state.started = true
            switch extra {
            case .none: return [fetch]
            case .stream: return [fetch, .stream(.updates, emits: [.tick])]
            case .zeroOutcome: return [fetch, Work(operation: .fireAndForget, kind: .branching(outcomes: []))]
            }
        case .loaded:
            state.loaded = true
            return []
        case .failed:
            return [fetch]
        case .tick:
            return []
        }
    }
}

/// A subscription whose only way to make progress is the stream emitting.
private struct SilentStreamMachine: StateMachine {
    struct State: Hashable, Sendable {
        var subscribed = false
        var ticks = 0
    }

    enum Intent: Hashable, Sendable { case subscribe, tick }
    enum Operation: Hashable, Sendable { case ticker }
    typealias Work = AsyncWork<Operation, Intent>

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .subscribe:
            state.subscribed = true
            return [.stream(.ticker, emits: [.tick])]
        case .tick:
            state.ticks += 1
            return []
        }
    }
}

private struct CounterMachine: StateMachine {
    struct State: Hashable, Sendable {
        var count = 0
    }

    enum Intent: Hashable, Sendable { case increment, noop }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        if intent == .increment { state.count += 1 }
        return []
    }
}

/// Two independent jobs that must never both be pending at once (they can be).
private struct TwoJobsMachine: StateMachine {
    struct State: Hashable, Sendable {
        var aPending = false
        var bPending = false
    }

    enum Intent: Hashable, Sendable { case startA, startB, doneA, doneB }
    enum Work: Hashable, Sendable { case jobA, jobB }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .startA:
            state.aPending = true
            return [.jobA]
        case .startB:
            state.bPending = true
            return [.jobB]
        case .doneA:
            state.aPending = false
            return []
        case .doneB:
            state.bPending = false
            return []
        }
    }

    func outcomes(of work: Work) -> [Intent] {
        work == .jobA ? [.doneA] : [.doneB]
    }
}

/// Logout forgets to clear a `@ProofIgnored` payload.
private struct SessionMachine: StateMachine {
    enum Phase: Hashable, Sendable { case idle, loaded }

    struct State: Hashable, Sendable {
        var loggedIn = true
        var phase: Phase = .idle
        @ProofIgnored var items: [Int] = []
    }

    enum Intent: Hashable, Sendable { case load, logout }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        switch intent {
        case .load:
            guard state.loggedIn else { return [] }
            state.phase = .loaded
            state.items = [1, 2, 3]
        case .logout:
            state.loggedIn = false
            state.phase = .idle
            // BUG: `state.items` is not cleared.
        }
        return []
    }
}

/// Explicit graph `0 -> {1, 2}`, `2 -> 3 -> 4`, `1 -> 4`, `4 -> 99`: node 4 is at depth 2 via node 1,
/// but a depth-first search can discover it first at depth 3 via `2 -> 3`.
private struct DiamondGraphMachine: StateMachine {
    struct State: Hashable, Sendable {
        var node = 0
    }

    enum Intent: Hashable, Sendable { case go(Int) }

    static let successors: [Int: [Int]] = [0: [1, 2], 1: [4], 2: [3], 3: [4], 4: [99]]

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        if case .go(let target) = intent { state.node = target }
        return []
    }
}

/// A spinner that only settles when its fetch completes, with no `cancellationIntent`.
private struct LoaderMachine: StateMachine {
    struct State: Hashable, Sendable {
        var loading = false
    }

    enum Intent: Hashable, Sendable { case load, loaded }
    enum Work: Hashable, Sendable { case fetch }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .load:
            state.loading = true
            return [.fetch]
        case .loaded:
            state.loading = false
            return []
        }
    }

    func outcomes(of _: Work) -> [Intent] {
        [.loaded]
    }
}

/// A long chain of work completions producing a very deep state graph.
private struct DeepChainMachine: StateMachine {
    struct State: Hashable, Sendable {
        var position = 0
    }

    enum Intent: Hashable, Sendable { case start, step }
    enum Work: Hashable, Sendable { case advance }

    let length: Int
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .start:
            return [.advance]
        case .step:
            state.position += 1
            return state.position < length ? [.advance] : []
        }
    }

    func outcomes(of _: Work) -> [Intent] {
        [.step]
    }
}

// MARK: - Tests

@Suite("Proof Engine Soundness Regressions")
struct SoundnessRegressionTests {
    // MARK: Finding 1 — in-flight work is a multiset

    @Test("Identical in-flight work items are tracked separately and each completes")
    func identicalInFlightWorkIsNotCollapsed() throws {
        let result = DoubleSaveMachine().verify {
            allow(.tap).upTo(2)
            Never("doubleCompletion") { $0.doubleCompletion }
        }

        #expect(!result.passed, "\(result.report)")
        let trace = try #require(result.counterexample)
        #expect(trace.kind == .invariant)
        #expect(trace.steps.contains { $0.inFlightCounts[.save] == 2 })
        #expect(result.report.contains("save x2"))
    }

    // MARK: Finding 2 — work that cannot complete must not excuse a liveness cycle

    @Test(
        "A retry loop is a liveness violation even next to a stream or zero-outcome work",
        arguments: [RetryMachine.Extra.none, .stream, .zeroOutcome]
    )
    private func nonCompletableWorkDoesNotHideFairCycles(extra: RetryMachine.Extra) throws {
        let result = RetryMachine(extra: extra).verify {
            allow(.start).upTo(1)
            LeadsTo("startedEventuallyLoads", from: { $0.started }, to: { $0.loaded })
        }

        #expect(!result.passed, "\(result.report)")
        let trace = try #require(result.counterexample)
        #expect(trace.kind == .liveness)

        // Finding 14 — the counterexample is a lasso: the cycle itself is part of the trace.
        let loopStart = try #require(trace.loopStartIndex)
        #expect(trace.steps.count > loopStart + 1)
        #expect(trace.steps.last?.state == trace.steps[loopStart].state)
        #expect(trace.steps[(loopStart + 1)...].contains { step in
            if case .workCompleted(_, delivered: .failed) = step.event { return true }
            return false
        })
        #expect(result.report.contains("loops back to State \(loopStart + 1)"))
    }

    @Test("A stream is never assumed to emit: waiting on it forever is a liveness violation")
    func silentStreamIsLegal() {
        let result = SilentStreamMachine().verify {
            allow(.subscribe).upTo(1)
            LeadsTo("subscriptionEventuallyTicks", from: { $0.subscribed }, to: { $0.ticks > 0 })
        }

        #expect(!result.passed, "\(result.report)")
        #expect(result.counterexample?.kind == .liveness)
    }

    // MARK: Finding 3 — truncated exploration is not a proof

    @Test("Hitting maxStates fails the proof unless allowBoundedExploration() is declared")
    func maxStatesTruncationIsNotAPass() {
        let strict = CounterMachine().verify {
            allow(.increment)
            Always("small") { $0.count < 50 }
            Eventually("neverTrue") { _ in false }
            maxStates(20)
        }
        #expect(!strict.passed)
        #expect(strict.counterexample == nil)
        #expect(strict.truncatingBounds == [.maxStates(20)])
        #expect(!strict.livenessChecked)
        #expect(strict.report.contains("EXPLORATION TRUNCATED"))
        #expect(strict.report.contains("liveness properties were NOT checked"))

        let bounded = CounterMachine().verify {
            allow(.increment)
            Always("small") { $0.count < 50 }
            Eventually("neverTrue") { _ in false }
            maxStates(20)
            allowBoundedExploration()
        }
        #expect(bounded.passed)
        #expect(!bounded.isExhaustive)
        #expect(!bounded.livenessChecked)
        #expect(bounded.report.contains("NOT A PROOF"))
        #expect(bounded.report.contains("liveness properties were NOT checked"))
    }

    @Test("A state space that exactly fits maxStates is exhaustive, not truncated")
    func exactFitIsNotTruncation() {
        let result = CounterMachine().verify {
            allow(.increment).upTo(4)
            Always("small") { $0.count <= 4 }
            maxStates(5)
        }
        #expect(result.passed, "\(result.report)")
        #expect(result.isExhaustive)
        #expect(result.statistics.distinctStates == 5)
        #expect(!result.statistics.hitStateLimit)
    }

    @Test("maxDepth cutting off transitions fails the proof and never fabricates a liveness violation")
    func maxDepthTruncationIsNotAPass() {
        let cut = CounterMachine().verify {
            allow(.increment).upTo(10)
            Always("small") { $0.count < 5 }
            Eventually("reachesTen") { $0.count == 10 }
            maxDepth(3)
        }
        #expect(!cut.passed)
        // Not a spurious liveness failure at the depth cut, and not a pass either.
        #expect(cut.counterexample == nil)
        #expect(cut.truncatingBounds == [.maxDepth(3)])
        #expect(!cut.livenessChecked)

        let deepEnough = CounterMachine().verify {
            allow(.increment).upTo(3)
            Always("small") { $0.count < 5 }
            maxDepth(3)
        }
        #expect(deepEnough.passed, "\(deepEnough.report)")
        #expect(deepEnough.isExhaustive)
    }

    @Test("maxInFlightWork discarding a transition fails the proof instead of hiding the violation")
    func maxInFlightWorkTruncationIsNotAPass() {
        let capped = TwoJobsMachine().verify {
            allow(.startA).upTo(1)
            allow(.startB).upTo(1)
            Never("bothPending") { $0.aPending && $0.bPending }
            maxInFlightWork(1)
        }
        #expect(!capped.passed)
        #expect(capped.counterexample == nil)
        #expect(capped.truncatingBounds == [.maxInFlightWork(1)])

        let uncapped = TwoJobsMachine().verify {
            allow(.startA).upTo(1)
            allow(.startB).upTo(1)
            Never("bothPending") { $0.aPending && $0.bPending }
        }
        #expect(!uncapped.passed)
        #expect(uncapped.counterexample?.kind == .invariant)
    }

    @Test("Reaching maxStreamEmissions is reported as a modelling bound")
    func streamEmissionBoundIsReported() {
        let result = SilentStreamMachine().verify {
            allow(.subscribe).upTo(1)
            Always("ticksWithinBound") { $0.ticks <= 2 }
        }
        #expect(result.passed, "\(result.report)")
        #expect(result.boundsHit == [.maxStreamEmissions(2)])
        #expect(!result.isExhaustive)
        #expect(result.truncatingBounds.isEmpty)
        #expect(result.report.contains("maxStreamEmissions"))
    }

    // MARK: Finding 5 — invariants see every successor, including ones deduplicated via @ProofIgnored

    @Test("Invariants reading @ProofIgnored fields are checked on every generated successor")
    func proofIgnoredSuccessorsAreChecked() throws {
        let result = SessionMachine().verify {
            // `.logout` first, so the clean logged-out state is interned before the dirty one.
            allow(.logout).upTo(1)
            allow(.load).upTo(1)
            Always("loggedOutHasNoItems") { $0.loggedIn || $0.items.isEmpty }
        }

        #expect(!result.passed, "\(result.report)")
        let trace = try #require(result.counterexample)
        #expect(trace.kind == .invariant)
        #expect(trace.steps.last?.state.items == [1, 2, 3])
    }

    // MARK: Finding 6 — DFS honours maxDepth by minimum depth

    @Test(
        "maxDepth explores every state within the bound under both search strategies",
        arguments: [SearchStrategy.bfs, .dfs]
    )
    func depthBoundUsesMinimumDepth(strategy: SearchStrategy) {
        let result = DiamondGraphMachine().verify {
            allowIntents { state in
                (DiamondGraphMachine.successors[state.node] ?? []).map { .go($0) }
            }
            Always("neverReaches99") { $0.node != 99 }
            maxDepth(3)
            searchStrategy(strategy)
        }

        #expect(!result.passed)
        #expect(result.counterexample?.kind == .invariant, "\(result.report)")
    }

    // MARK: Finding 9 — cancellation that delivers no intent

    @Test("simulateSilentCancellation() explores cancel(_:) without a cancellationIntent and cancelAllWork()")
    func silentCancellationStrandsSpinner() throws {
        let baseline = LoaderMachine().verify {
            allow(.load).unless(\.loading).upTo(1)
            LeadsTo("loadingSettles", from: { $0.loading }, to: { !$0.loading })
        }
        #expect(baseline.passed, "\(baseline.report)")

        let withCancel = LoaderMachine().verify {
            allow(.load).unless(\.loading).upTo(1)
            LeadsTo("loadingSettles", from: { $0.loading }, to: { !$0.loading })
            simulateSilentCancellation()
        }
        #expect(!withCancel.passed)
        let trace = try #require(withCancel.counterexample)
        #expect(trace.kind == .liveness)
        #expect(trace.steps.contains { step in
            if case .workDropped = step.event { return true }
            return false
        })
        #expect(trace.steps.last?.state.loading == true)
        #expect(trace.steps.last?.inFlight.isEmpty == true)
    }

    // MARK: Finding 11 — deep graphs do not overflow the stack

    @Test("Liveness checking handles a 50,000-state chain without recursion")
    func deepGraphLivenessDoesNotOverflow() {
        let length = 50000
        let result = DeepChainMachine(length: length).verify {
            allow(.start).upTo(1)
            // Every non-final state has in-flight work, so the whole chain is one long path the SCC
            // search must walk before it can conclude that the property holds.
            LeadsTo("chainFinishes", from: { $0.position > 0 }, to: { $0.position == length })
        }
        #expect(result.passed, "\(result.report)")
        #expect(result.statistics.distinctStates > length)
    }

    // MARK: Finding 13 — coverage cannot be satisfied vacuously

    @Test("requireFullCoverage rejects an intent the reducer ignores everywhere")
    func ignoredIntentIsNotCovered() {
        let result = CounterMachine().verify {
            allow(.increment).upTo(1)
            allow(.noop)
            requireFullCoverage()
        }

        #expect(!result.passed)
        #expect(result.counterexample?.kind == .coverage)
        #expect(result.coverage.noEffectUserIntents == ["noop"])
        #expect(result.coverage.deadUserIntents == ["noop"])
        #expect(result.report.contains("NO EFFECT"))
    }

    @Test("requireFullCoverage rejects a dynamic allowIntents rule that never produces an effective intent")
    func vacuousDynamicRuleIsNotCovered() {
        let empty = CounterMachine().verify {
            allow(.increment).upTo(1)
            allowIntents { _ in [] }
            requireFullCoverage()
        }
        #expect(!empty.passed)
        #expect(empty.counterexample?.kind == .coverage)
        #expect(empty.coverage.vacuousDynamicRules.count == 1)
        #expect(empty.report.contains("VACUOUS"))

        let effective = CounterMachine().verify {
            allowIntents { state in state.count < 2 ? [.increment] : [] }
            requireFullCoverage()
        }
        #expect(effective.passed, "\(effective.report)")
        #expect(effective.coverage.vacuousDynamicRules.isEmpty)
    }

    // MARK: - Review Regressions (H1–H6 + Verifier Mediums)

    @Test("H1: Single-handle cancellation leaves a sibling dispatch of the same intent running")
    func singleHandleCancellationLeavesSiblingRunning() {
        struct DuplicateSaveMachine: StateMachine {
            struct State: Hashable, Sendable {
                var isSaving = false
                var savedAfterCancel = false
            }

            enum Intent: Hashable, Sendable {
                case save
                case saveCancelled
                case saveCompleted
            }

            enum WorkOp: Hashable, Sendable { case persist }

            var initialState: State {
                State()
            }

            func reduce(_ state: inout State, intent: Intent) -> [AsyncWork<WorkOp, Intent>] {
                switch intent {
                case .save:
                    state.isSaving = true
                    return [.run(.persist, onComplete: .saveCompleted)]
                case .saveCancelled:
                    state.isSaving = false
                    return []
                case .saveCompleted:
                    if !state.isSaving {
                        state.savedAfterCancel = true
                    }
                    state.isSaving = false
                    return []
                }
            }

            func cancellationIntent(for intent: Intent) -> Intent? {
                intent == .save ? .saveCancelled : nil
            }
        }

        let result = DuplicateSaveMachine().verify {
            allow(.save).upTo(2)
            Always("save never completes after cancel") { !$0.savedAfterCancel }
        }
        #expect(!result.passed)
        #expect(result.counterexample?.propertyName == "save never completes after cancel")
    }

    @Test("H2: Repeated cancel-and-replace refresh self-loop is caught as a fair livelock")
    func cancelAndReplaceLivelockIsCaught() {
        struct RefreshLivelockMachine: StateMachine {
            struct State: Hashable, Sendable {
                var loading = false
            }

            enum Intent: Hashable, Sendable {
                case refresh
                case loaded
            }

            enum WorkOp: Hashable, Sendable { case fetch }

            var initialState: State {
                State()
            }

            func reduce(_ state: inout State, intent: Intent) -> [AsyncWork<WorkOp, Intent>] {
                switch intent {
                case .refresh:
                    state.loading = true
                    return [.run(.fetch, onComplete: .loaded, cancelGroup: "fetch", cancelsPrevious: true)]
                case .loaded:
                    state.loading = false
                    return []
                }
            }

            var liveness: [Liveness<State>] {
                [.leadsTo("loading settles", from: { $0.loading }, to: { !$0.loading })]
            }
        }

        // Unbounded `.refresh` can cancel and replace `.fetch` forever — no single task is starved.
        let unbounded = RefreshLivelockMachine().verify {
            allow(.refresh)
        }
        #expect(!unbounded.passed)
        #expect(unbounded.counterexample?.kind == .liveness)
        #expect(unbounded.counterexample?.propertyName == "loading settles")

        // Bounding `.refresh` eliminates the livelock.
        let bounded = RefreshLivelockMachine().verify {
            allow(.refresh).upTo(2)
        }
        #expect(bounded.passed, "\(bounded.report)")
    }

    @Test("H3: onWork omitting a declared outcome marks the proof as workOutcomesSliced (not exhaustive)")
    func onWorkOmittingDeclaredOutcomeMarksSliced() {
        struct FetchMachine: StateMachine {
            struct State: Hashable, Sendable { var failed = false }
            enum Intent: Hashable, Sendable { case load, loaded, failed }
            enum WorkOp: Hashable, Sendable { case fetch }
            var initialState: State {
                State()
            }

            func reduce(_ state: inout State, intent: Intent) -> [AsyncWork<WorkOp, Intent>] {
                switch intent {
                case .load:
                    return [.throwing(.fetch, onSuccess: .loaded, onFailure: .failed)]
                case .loaded:
                    return []
                case .failed:
                    state.failed = true
                    return []
                }
            }
        }

        let sliced = FetchMachine().verify {
            allow(.load).upTo(1)
            OnWork { _ in [.loaded] }
            Always("never fails") { !$0.failed }
        }
        #expect(sliced.boundsHit.contains(.workOutcomesSliced))
        #expect(!sliced.isExhaustive)
    }

    @Test(
        "H4: Dynamic composition lifts child liveness in IfPresent(Never), optional IfCase, ForEachChild, ForEachStack"
    )
    func dynamicCompositionLiftsChildLiveness() {
        struct StuckSyncChild: StateMachine {
            struct State: Hashable, Sendable { var stuck = false }
            enum Intent: Hashable, Sendable { case trigger }
            var initialState: State {
                State()
            }

            func reduce(_ state: inout State, intent: Intent) -> [Never] {
                if intent == .trigger { state.stuck = true }
                return []
            }

            func userIntents(in state: State) -> [Intent] {
                state.stuck ? [] : [.trigger]
            }

            var liveness: [Liveness<State>] {
                [.leadsTo("unsticks", from: { $0.stuck }, to: { !$0.stuck })]
            }
        }

        struct PresentParent: ComposedStateMachine {
            struct State: Hashable, Sendable { var child: StuckSyncChild.State? = StuckSyncChild.State() }
            enum Intent: Hashable, Sendable { case child(StuckSyncChild.Intent) }
            typealias Work = Never
            var initialState: State {
                State()
            }

            var body: [StateMachineComponent<State, Intent, Never>] {
                IfPresent(
                    state: \.child,
                    intent: CaseLens(
                        embed: Intent.child,
                        extract: { if case .child(let c) = $0 { return c }; return nil }
                    ),
                    StuckSyncChild()
                )
            }
        }
        let presentResult = PresentParent().verify()
        #expect(!presentResult.passed)
        #expect(presentResult.counterexample?.kind == .liveness)

        struct StuckAsyncRow: StateMachine {
            struct State: Identifiable, Hashable, Sendable {
                let id: Int
                var loading = false
            }

            enum Intent: Hashable, Sendable { case start, done }
            enum WorkOp: Hashable, Sendable { case fetch }
            var initialState: State {
                State(id: 1)
            }

            func reduce(_ state: inout State, intent: Intent) -> [AsyncWork<WorkOp, Intent>] {
                switch intent {
                case .start:
                    state.loading = true
                    return [] // Bug: never spawns work to clear `loading`
                case .done:
                    state.loading = false
                    return []
                }
            }

            func userIntents(in state: State) -> [Intent] {
                state.loading ? [] : [.start]
            }

            var liveness: [Liveness<State>] {
                [.leadsTo("row settles", from: { $0.loading }, to: { !$0.loading })]
            }
        }

        struct ListParent: ComposedStateMachine {
            struct State: Hashable, Sendable {
                var rows: IdentifiedList<StuckAsyncRow.State> = [StuckAsyncRow.State(id: 1)]
            }

            enum Intent: Hashable, Sendable { case row(Int, StuckAsyncRow.Intent) }
            enum Work: Hashable, Sendable { case row(Int, AsyncWork<StuckAsyncRow.WorkOp, StuckAsyncRow.Intent>) }
            var initialState: State {
                State()
            }

            var body: [StateMachineComponent<State, Intent, Work>] {
                ForEachChild(
                    state: \.rows,
                    intent: CaseLens(
                        embed: Intent.row,
                        extract: { if case .row(let id, let i) = $0 { return (id, i) }; return nil }
                    ),
                    work: CaseLens(
                        embed: Work.row,
                        extract: { if case .row(let id, let w) = $0 { return (id, w) }; return nil }
                    ),
                    StuckAsyncRow()
                )
            }
        }
        let listResult = ListParent().verify()
        #expect(!listResult.passed)
        #expect(listResult.counterexample?.kind == .liveness)
    }

    @Test("H5: ViewModel reports runtimeIssue on undeclared stream emissions and perform: outcomes")
    @MainActor
    func runtimeValidatesStreamAndPerformOutcomes() async {
        struct StreamAndSingleMachine: StateMachine {
            struct State: Hashable, Sendable { var ticks = 0 }
            enum Intent: Hashable, Sendable { case startStream, startSingle, tick, sneaky }
            enum WorkOp: Hashable, Sendable { case listen, fetch }
            var initialState: State {
                State()
            }

            func reduce(_ state: inout State, intent: Intent) -> [AsyncWork<WorkOp, Intent>] {
                switch intent {
                case .startStream:
                    return [.stream(.listen, emits: [.tick])]
                case .startSingle:
                    return [.run(.fetch, onComplete: .tick)]
                case .tick, .sneaky:
                    state.ticks += 1
                    return []
                }
            }
        }

        let issues = SharedBox<[String]>(wrappedValue: [])
        let reporter = RuntimeIssueReporter { message in
            issues.mutate { $0.append(message) }
        }

        let vmStream = withServices { services in
            services.runtimeIssue = reporter
        } operation: {
            ViewModel(
                StreamAndSingleMachine(),
                onStream: { _, send in
                    await send(.sneaky) // Undeclared stream emission!
                },
                run: { _ in }
            )
        }
        vmStream.send(.startStream)
        await vmStream.waitForWork()
        #expect(issues.value.count == 1 && issues.value[0].contains("sneaky"))

        issues.value = []
        let vmPerform = withServices { services in
            services.runtimeIssue = reporter
        } operation: {
            ViewModel(StreamAndSingleMachine(), perform: { _ in .sneaky })
        }
        vmPerform.send(.startSingle)
        await vmPerform.waitForWork()
        #expect(issues.value.count == 1 && issues.value[0].contains("sneaky"))
    }

    @Test("H6: Failing proof with two unlabelled Scopes of the same child type formats report without trapping")
    func duplicateUnlabelledScopesReportDoesNotTrap() {
        struct MiniCounter: StateMachine {
            struct State: Hashable, Sendable { var n = 0 }
            enum Intent: Hashable, Sendable { case inc }
            var initialState: State {
                State()
            }

            func reduce(_ state: inout State, intent: Intent) -> [Never] {
                state.n += 1
                return []
            }
        }

        struct DualParent: ComposedStateMachine {
            struct State: Hashable, Sendable {
                var left = MiniCounter.State()
                var right = MiniCounter.State()
            }

            enum Intent: Hashable, Sendable {
                case left(MiniCounter.Intent)
                case right(MiniCounter.Intent)
            }

            typealias Work = Never
            var initialState: State {
                State()
            }

            var body: [StateMachineComponent<State, Intent, Never>] {
                Scope(
                    state: \.left,
                    intent: CaseLens(
                        embed: Intent.left,
                        extract: { if case .left(let c) = $0 { return c }; return nil }
                    ),
                    MiniCounter()
                )
                Scope(
                    state: \.right,
                    intent: CaseLens(
                        embed: Intent.right,
                        extract: { if case .right(let c) = $0 { return c }; return nil }
                    ),
                    MiniCounter()
                )
            }
        }

        let result = DualParent().verify {
            allow(.left(.inc)).upTo(2)
            allow(.right(.inc)).upTo(2)
            Always("left stays under 2") { $0.left.n < 2 }
        }
        #expect(!result.passed)
        let report = result.report
        #expect(report.contains("MiniCounter#1.n"))
        #expect(report.contains("MiniCounter#2.n"))
    }

    @Test(
        "Verifier mediums: Options merges with earlier modifiers, restarted stream resets budget, live SharedBox rejected"
    )
    func verifierMediumFixes() {
        // 1. Options(...) merges with prior modifiers rather than overwriting them.
        let optsResult = CounterMachine().verify {
            allow(.increment).upTo(1)
            allow(.noop).when { _ in false }
            requireFullCoverage()
            Options(maxStates: 500)
        }
        #expect(!optsResult.passed)
        #expect(optsResult.counterexample?.kind == .coverage)

        // 2. Restarted stream gets a fresh emission budget instead of inheriting the old spent count.
        struct RestartableStreamMachine: StateMachine {
            struct State: Hashable, Sendable {
                var generation = 0
                var ticks = 0
            }

            enum Intent: Hashable, Sendable { case start, tick, done }
            enum WorkOp: Hashable, Sendable { case stream }
            var initialState: State {
                State()
            }

            func reduce(_ state: inout State, intent: Intent) -> [AsyncWork<WorkOp, Intent>] {
                switch intent {
                case .start:
                    state.generation += 1
                    return [.stream(.stream, emits: [.tick], onComplete: .done)]
                case .tick:
                    state.ticks += 1
                    return []
                case .done:
                    return []
                }
            }
        }
        let streamResult = RestartableStreamMachine().verify {
            allow(.start).when { $0.generation < 2 }
            Options(maxStreamEmissions: 1, allowBoundedExploration: true)
            // Stream 1 emits 1 tick + finishes, then Stream 2 starts and emits 1 more tick -> ticks == 2!
            Always("reaches two ticks across restarted streams") { $0.ticks < 2 }
        }
        #expect(!streamResult.passed)
        #expect(streamResult.counterexample?.steps.last?.state.ticks == 2)

        // 3. State backed by a live SharedBox is rejected before BFS exploration.
        struct BoxedMachine: StateMachine {
            struct State: Hashable, Sendable {
                @SharedValue var count: Int
                init(box: SharedBox<Int>) {
                    _count = SharedValue(box: box)
                }
            }

            enum Intent: Hashable, Sendable { case inc }
            let box: SharedBox<Int>
            var initialState: State {
                State(box: box)
            }

            func reduce(_ state: inout State, intent: Intent) -> [Never] {
                state.count += 1
                return []
            }
        }
        let box = SharedBox(wrappedValue: 0)
        let boxResult = BoxedMachine(box: box).verify {
            allow(.inc).upTo(1)
        }
        #expect(!boxResult.passed)
        #expect(boxResult.counterexample?.propertyName.contains("SharedBox") == true)
        #expect(box.value == 0)
    }

    @Test("Liveness leadsTo counterexample always visits the trigger state even when a shorter shortcut exists")
    func leadsToCounterexampleMustVisitTrigger() throws {
        struct ShortcutStuckMachine: StateMachine {
            enum Phase: Hashable, Sendable { case start, pending, stuck, done }
            struct State: Hashable, Sendable { var phase = Phase.start }
            enum Intent: Hashable, Sendable { case shortcutToStuck, enterPending, abandonToStuck, finish }
            typealias Work = AsyncWork<String, Intent>
            let initialState = State()

            func reduce(_ state: inout State, intent: Intent) -> [Work] {
                switch (state.phase, intent) {
                case (.start, .shortcutToStuck):
                    state.phase = .stuck
                    return []
                case (.start, .enterPending):
                    state.phase = .pending
                    return [.throwing("op", onSuccess: .finish, onFailure: .abandonToStuck)]
                case (.pending, .abandonToStuck):
                    state.phase = .stuck
                    return []
                case (.pending, .finish):
                    state.phase = .done
                    return []
                default:
                    return []
                }
            }
        }

        // `start -> stuck` (length 2) is shorter than `start -> pending -> stuck` (length 3),
        // and `.pending` has fair work in flight so only `.stuck` can stutter forever.
        // The counterexample must pass through `.pending` instead of taking the shortcut.
        let result = ShortcutStuckMachine().verify {
            allow(.shortcutToStuck).when(\.phase == .start)
            allow(.enterPending).when(\.phase == .start)
            whenever(\.phase == .pending).mustEventually("pending finishes", \.phase == .done)
        }
        #expect(!result.passed)
        let trace = try #require(result.counterexample)
        #expect(trace.kind == .liveness)
        #expect(trace.steps.map(\.state.phase) == [.start, .pending, .stuck])
        #expect(trace.loopStartIndex == 2)
    }

    @Test("Liveness leadsTo cycle counterexample visits trigger before entering a fair cycle")
    func leadsToCycleCounterexampleMustVisitTrigger() throws {
        struct ShortcutCycleMachine: StateMachine {
            enum Phase: Hashable, Sendable { case start, pending, loopA, loopB, done }
            struct State: Hashable, Sendable { var phase = Phase.start }
            enum Intent: Hashable, Sendable { case shortcutToLoop, enterPending, toLoopA, ping, pong, finish }
            typealias Work = AsyncWork<String, Intent>
            let initialState = State()

            func reduce(_ state: inout State, intent: Intent) -> [Work] {
                switch (state.phase, intent) {
                case (.start, .shortcutToLoop):
                    state.phase = .loopA
                    return [.run("a", onComplete: .ping)]
                case (.start, .enterPending):
                    state.phase = .pending
                    return [.throwing("p", onSuccess: .finish, onFailure: .toLoopA)]
                case (.pending, .toLoopA):
                    state.phase = .loopA
                    return [.run("a", onComplete: .ping)]
                case (.pending, .finish):
                    state.phase = .done
                    return []
                case (.loopA, .ping):
                    state.phase = .loopB
                    return [.run("b", onComplete: .pong)]
                case (.loopB, .pong):
                    state.phase = .loopA
                    return [.run("a", onComplete: .ping)]
                default:
                    return []
                }
            }
        }

        // Both `.start -> .loopA` and `.start -> .pending -> .loopA` reach the fair cycle `loopA <-> loopB`,
        // but only the stem through `.pending` actually witnesses `whenever(.pending).mustEventually(.done)`.
        let result = ShortcutCycleMachine().verify {
            allow(.shortcutToLoop).when(\.phase == .start)
            allow(.enterPending).when(\.phase == .start)
            whenever(\.phase == .pending).mustEventually("pending finishes", \.phase == .done)
        }
        #expect(!result.passed)
        let trace = try #require(result.counterexample)
        #expect(trace.kind == .liveness)
        let phases = trace.steps.map(\.state.phase)
        let pendingIdx = try #require(phases.firstIndex(of: .pending))
        #expect(!phases[pendingIdx...].contains(.done))
        #expect(phases.first == .start)
        #expect(trace.loopStartIndex != nil)
    }
}
