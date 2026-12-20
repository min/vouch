import Foundation
import Testing
import Verity
import VerityTesting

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
}
