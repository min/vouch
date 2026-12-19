import Foundation
import Testing
import Verity
import VerityCore
import VerityTesting

private struct FluentDashboard: StateMachine {
    enum Filter: String, CaseIterable, Hashable, Sendable { case all, active }
    enum Phase: String, Hashable, Sendable { case idle, loading, loaded, failed }

    struct State: Hashable, Sendable {
        var phase: Phase = .idle
        var generation: Int = 0
        var remainingQuota: Int = 5
        var filter: Filter = .all
        var filterToken: Int = 0
        var isFiltering: Bool = false
        var hasLoadedOnce: Bool = false
        var displayedFilter: Filter?
        @ProofIgnored var items: [String] = []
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
            if state.remainingQuota > 0 {
                state.remainingQuota -= 1
            }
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
            state.hasLoadedOnce = true
            state.items = ["Order #1", "Order #2"]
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

private struct MonotonicCounterMachine: StateMachine {
    struct State: Hashable, Sendable {
        var count: Int = 0
        var budget: Int = 3
        var ready: Bool = true
        var finished: Bool = false
    }

    enum Intent: Hashable, Sendable {
        case increment
        case reset
        case finish
    }

    typealias Work = Never

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .increment:
            state.count += 1
            state.budget -= 1
            return []
        case .reset:
            state.count = 0
            state.budget = 3
            return []
        case .finish:
            state.finished = true
            return []
        }
    }
}

@Suite("Fluent Zero-$0 Proof DSL & StatePredicate")
struct FluentProofDSLTests {
    @Test("Proves FluentDashboard using zero-$0 natural-English DSL, ProofGroup, and full coverage")
    func zeroDollarZeroDashboardProof() {
        let sharedSafety = ProofGroup<FluentDashboard> {
            whenever(!\.isFiltering && \.displayedFilter != nil)
                .mustHold("settled filter matches selection", \.displayedFilter == \.filter)

            whenever(\.phase == .failed)
                .mustNotHold("no filter shown during failure", \.displayedFilter != nil)

            always("generation non-negative", \.generation >= 0)
            never("negative quota", \.remainingQuota < 0)
            neverDecreases("generation is monotonic", \.generation)
            neverIncreases("quota only goes down", \.remainingQuota)
        }

        let result = FluentDashboard().verify {
            allow(.refresh)
                .unless(\.phase == .loading)
                .upTo(2)

            allow(each: FluentDashboard.Filter.self, via: FluentDashboard.Intent.selectFilter)
                .upTo(2)

            sharedSafety

            whenever(\.phase == .loading)
                .mustEventually("loading settles", \.phase != .loading)

            eventuallyFinishes("filtering settles", \.isFiltering)
            mustReach("reaches loaded state", \.phase == .loaded)
            mustReach("reaches failed state", \.phase == .failed)
            mustReach("active filter displayed", \.displayedFilter == .active)

            simulateCancelRaces()
            requireFullCoverage()
        }

        #expect(result.passed, "\(result.report)")
        #expect(result.coverage.deadUserIntents.isEmpty)
        #expect(result.statistics.distinctStates > 10)
    }

    @Test("StatePredicate supports all boolean, equality, optional, and ordering operators")
    func statePredicateOperators() {
        struct Sample: Sendable {
            var a: Int
            var b: Int
            var flag1: Bool
            var flag2: Bool
            var opt: Int?
        }

        let s1 = Sample(a: 2, b: 5, flag1: true, flag2: false, opt: 2)
        let s2 = Sample(a: 5, b: 5, flag1: false, flag2: true, opt: nil)

        // Negation
        let notKp: StatePredicate<Sample> = !\.flag1
        #expect(!notKp.evaluate(s1))
        #expect(notKp.evaluate(s2))
        let notPred: StatePredicate<Sample> = !(\.a == 2)
        #expect(!notPred.evaluate(s1))
        #expect(notPred.evaluate(s2))

        // Conjunction (all 4 overloads)
        let c1: StatePredicate<Sample> = (\.a == 2) && (\.b == 5)
        let c2: StatePredicate<Sample> = \.flag1 && (\.b == 5)
        let c3: StatePredicate<Sample> = (\.a == 2) && \.flag1
        let c4: StatePredicate<Sample> = \.flag1 && \.flag2
        #expect(c1.evaluate(s1))
        #expect(c2.evaluate(s1))
        #expect(c3.evaluate(s1))
        #expect(!c4.evaluate(s1))

        // Disjunction (all 4 overloads)
        let d1: StatePredicate<Sample> = (\.a == 99) || (\.b == 5)
        let d2: StatePredicate<Sample> = \.flag1 || (\.a == 99)
        let d3: StatePredicate<Sample> = (\.a == 99) || \.flag2
        let d4: StatePredicate<Sample> = \.flag1 || \.flag2
        #expect(d1.evaluate(s1))
        #expect(d2.evaluate(s1))
        #expect(d3.evaluate(s2))
        #expect(d4.evaluate(s1))

        // KeyPath vs Value
        let eqVal: StatePredicate<Sample> = \.a == 2
        let neVal: StatePredicate<Sample> = \.a != 2
        let ltVal: StatePredicate<Sample> = \.a < 3
        let leVal: StatePredicate<Sample> = \.a <= 2
        let gtVal: StatePredicate<Sample> = \.b > 4
        let geVal: StatePredicate<Sample> = \.b >= 5
        #expect(eqVal.evaluate(s1))
        #expect(neVal.evaluate(s2))
        #expect(ltVal.evaluate(s1))
        #expect(leVal.evaluate(s1))
        #expect(gtVal.evaluate(s1))
        #expect(geVal.evaluate(s1))

        // Optional KeyPath vs nil and non-optional Value
        let optIsNil: StatePredicate<Sample> = \.opt == nil
        let optNotNil: StatePredicate<Sample> = \.opt != nil
        let optEqVal: StatePredicate<Sample> = \.opt == 2
        let optNeVal: StatePredicate<Sample> = \.opt != 2
        #expect(!optIsNil.evaluate(s1))
        #expect(optIsNil.evaluate(s2))
        #expect(optNotNil.evaluate(s1))
        #expect(!optNotNil.evaluate(s2))
        #expect(optEqVal.evaluate(s1))
        #expect(!optEqVal.evaluate(s2))
        #expect(!optNeVal.evaluate(s1))
        #expect(optNeVal.evaluate(s2))

        // KeyPath vs KeyPath (including Optional vs Non-Optional both ways)
        let kpEq: StatePredicate<Sample> = \.a == \.b
        let kpNe: StatePredicate<Sample> = \.a != \.b
        let optEqKp: StatePredicate<Sample> = \.opt == \.a
        let optNeKp: StatePredicate<Sample> = \.opt != \.b
        let kpEqOpt: StatePredicate<Sample> = \.a == \.opt
        let kpNeOpt: StatePredicate<Sample> = \.b != \.opt
        let kpLt: StatePredicate<Sample> = \.a < \.b
        let kpLe: StatePredicate<Sample> = \.a <= \.b
        let kpGt: StatePredicate<Sample> = \.b > \.a
        let kpGe: StatePredicate<Sample> = \.b >= \.a
        #expect(!kpEq.evaluate(s1))
        #expect(kpEq.evaluate(s2))
        #expect(kpNe.evaluate(s1))
        #expect(optEqKp.evaluate(s1))
        #expect(optNeKp.evaluate(s1))
        #expect(kpEqOpt.evaluate(s1))
        #expect(kpNeOpt.evaluate(s1))
        #expect(kpLt.evaluate(s1))
        #expect(kpLe.evaluate(s2))
        #expect(kpGt.evaluate(s1))
        #expect(kpGe.evaluate(s2))
    }

    @Test("Transition invariants catch violations in neverDecreases, neverIncreases, and onEveryTransition")
    func transitionInvariantViolations() {
        let decFail = MonotonicCounterMachine().verify {
            allow(.increment).when(\.count < 2).upTo(2)
            allow(.reset).when(\.count > 0).upTo(1)
            neverDecreases(\.count)
        }
        #expect(!decFail.passed)
        #expect(decFail.counterexample?.kind == .transition)
        #expect(decFail.report.contains("TRANSITION INVARIANT VIOLATED"))
        #expect(decFail.report.contains("count: 1 -> 0"))

        let incFail = MonotonicCounterMachine().verify {
            allow(.increment).when(\.count < 2).upTo(2)
            allow(.reset).when(\.count > 0).upTo(1)
            neverIncreases(\.budget)
        }
        #expect(!incFail.passed)
        #expect(incFail.counterexample?.kind == .transition)
        #expect(incFail.report.contains("budget: 2 -> 3"))

        let customFail = MonotonicCounterMachine().verify {
            allow(.increment).upTo(2)
            onEveryTransition { before, _, after in
                after.count == before.count
            }
        }
        #expect(!customFail.passed)
        #expect(customFail.counterexample?.kind == .transition)

        let customPass = MonotonicCounterMachine().verify {
            allow(.increment).when(\.count < 2).upTo(2)
            onEveryTransition("step increases count by 1") { before, event, after in
                if case .user(.increment) = event {
                    return after.count == before.count + 1
                }
                return true
            }
        }
        #expect(customPass.passed, "\(customPass.report)")
    }

    @Test("mustReach and requireFullCoverage fail vacuous proofs with clear diagnostics")
    func antiVacuityReachabilityAndCoverage() {
        let reachFail = MonotonicCounterMachine().verify {
            allow(.increment).when(\.count < 2).upTo(2)
            mustReach("count hits 99", \.count == 99)
        }
        #expect(!reachFail.passed)
        #expect(reachFail.counterexample?.kind == .reachability)
        #expect(reachFail.report.contains("UNREACHABLE STATE: count hits 99"))

        let covFail = MonotonicCounterMachine().verify {
            allow(.increment).when(\.count < 2).upTo(2)
            allow(.finish).when(\.count == 99).upTo(1)
            requireFullCoverage()
        }
        #expect(!covFail.passed)
        #expect(covFail.counterexample?.kind == .coverage)
        #expect(covFail.report.contains("INCOMPLETE COVERAGE"))
        #expect(covFail.report.contains("UNREACHABLE (0 hits)"))
    }

    @Test("Supports unnamed 1-arg rules, closure overloads, AllowedAction chaining, and composable option modifiers")
    func allFluentOverloadsAndOptions() {
        let includeExtra = true
        let useBranch = false

        let result = MonotonicCounterMachine().verify {
            allow(.increment)
                .when(\.ready)
                .when(\.count < 2)
                .when { state in state.budget > 0 }
                .unless(\.finished)
                .unless { state in state.count >= 2 }
                .upTo(2)

            allow(anyOf: .finish)
                .when(\.count == 2)
                .upTo(1)

            allow(anyOf: [MonotonicCounterMachine.Intent.finish])
                .when(\.count == 2)
                .upTo(1)

            allowIntents { state in state.count == 1 ? [.increment] : [] }
                .upTo(1)

            if includeExtra {
                always(\.ready)
                always(\.count >= 0)
                always("bounded count") { state in state.count <= 3 }
                always { state in state.budget >= 0 }

                never(\.count < 0)
                never("never negative budget") { state in state.budget < 0 }
                never { state in state.count > 10 }
            }

            if useBranch {
                always("branch A", \.ready)
            } else {
                always("branch B", \.ready)
            }

            whenever(\.finished).mustHold(\.ready)
            whenever(\.finished).mustHold("count positive when finished", \.count > 0)
            whenever(\.finished).mustHold(\.count > 0)
            whenever(\.finished).mustHold("closure check") { state in state.count > 0 }
            whenever(\.finished).mustHold { state in state.count > 0 }

            whenever(\.count == 0).mustNotHold(\.finished)
            whenever(\.count == 0).mustNotHold("not finished at zero", \.finished)
            whenever(\.count == 0).mustNotHold(\.count > 0)
            whenever(\.count == 0).mustNotHold("closure forbidden") { state in state.finished }
            whenever(\.count == 0).mustNotHold { state in state.finished }

            whenever { state in state.count == 1 }.mustHold(\.ready)
            whenever(\.ready).mustHold("still ready", \.ready)

            mustReach(\.finished)
            mustReach("reached count 2") { state in state.count == 2 }
            mustReach { state in state.count == 1 }

            maxStates(10000)
            maxDepth(20)
            maxInFlightWork(4)
            checkDeadlock(false)
            checkLiveness(false)
            searchStrategy(.bfs)
        }

        #expect(result.passed, "\(result.report)")
    }

    @Test("Liveness fluent helpers (eventually, eventuallyFinishes, alwaysEventually, mustEventually, onWork)")
    func livenessFluentHelpers() {
        let result = FluentDashboard().verify {
            allow(.refresh).unless(\.phase == .loading).upTo(1)
            onWork { work in
                switch work.operation {
                case .fetchDashboard(let gen):
                    [.fetchSucceeded(generation: gen)]
                case .filterItems(let filter, let tok):
                    [.filterDone(filter: filter, token: tok)]
                }
            }

            whenever(\.phase == .loading).mustEventually(\.phase != .loading)
            whenever(\.phase == .loading).mustEventually("hasLoadedOnce", \.hasLoadedOnce)
            whenever(\.phase == .loading).mustEventually(\.hasLoadedOnce)
            whenever(\.phase == .loading).mustEventually("closure settles") { state in state.phase != .loading }
            whenever(\.phase == .loading).mustEventually { state in state.phase != .loading }

            eventuallyFinishes(\.isFiltering)
            eventuallyFinishes("loading finishes", \.phase == .loading)
            eventuallyFinishes(\.phase == .loading)
            eventuallyFinishes("closure finishes") { state in state.isFiltering }
            eventuallyFinishes { state in state.isFiltering }

            eventually("reaches idle or loaded", \.phase != .failed)
            eventually(\.phase != .failed)
            eventually("closure eventually") { state in state.phase != .failed }
            eventually { state in state.phase != .failed }

            alwaysEventually("always eventually not failed", \.phase != .failed)
            alwaysEventually(\.phase != .failed)
            alwaysEventually("closure alwaysEventually") { state in state.phase != .failed }
            alwaysEventually { state in state.phase != .failed }

            checkLiveness(true)
        }

        #expect(result.passed, "\(result.report)")

        // Exercise Bool-KeyPath overloads for eventually & alwaysEventually on a machine starting with a true flag
        let boolLiveness = MonotonicCounterMachine().verify {
            allow(.increment).when(\.count < 1).upTo(1)
            eventually("ready", \.ready)
            eventually(\.ready)
            alwaysEventually("ready", \.ready)
            alwaysEventually(\.ready)
            never("not impossible", \.finished)
            never(\.finished)
            mustReach("ready", \.ready)
            checkLiveness(true)
        }
        #expect(boolLiveness.passed, "\(boolLiveness.report)")
    }

    @Test("TLADiagnostics formats transition, reachability, and coverage violation kinds")
    func diagnosticsFormattingForNewViolationKinds() {
        let stats = ModelCheckStatistics(
            distinctStates: 3,
            transitionsExplored: 4,
            maxDepthReached: 2,
            durationSeconds: 0.001,
            hitStateLimit: false
        )
        for (kind, expected) in [
            (ViolationKind.transition, "TRANSITION INVARIANT VIOLATED"),
            (ViolationKind.reachability, "UNREACHABLE STATE"),
            (ViolationKind.coverage, "INCOMPLETE COVERAGE"),
        ] {
            let res = ModelCheckResult(
                passed: false,
                counterexample: Counterexample(kind: kind, propertyName: "Prop", steps: []),
                statistics: stats
            )
            let text = TLADiagnostics.formatText(result: res, moduleName: "Demo")
            #expect(text.contains(expected))
        }
    }
}
