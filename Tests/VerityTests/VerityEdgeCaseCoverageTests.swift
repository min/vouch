import Foundation
import os
import Testing
import Verity
import VerityTesting
#if canImport(SwiftUI)
    import SwiftUI
#endif

// MARK: - Helpers

private struct PureCounterMachine: StateMachine {
    struct State: Hashable, Sendable {
        var count: Int = 0
        var title: String = "init"
    }

    enum Intent: Hashable, Sendable {
        case increment
        case decrement
        case setTitle(String)
        case noop
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        switch intent {
        case .increment:
            state.count += 1
        case .decrement:
            state.count -= 1
        case .setTitle(let value):
            state.title = value
        case .noop:
            break
        }
        return []
    }

    var invariants: [Invariant<State>] {
        [Invariant("nonNegative") { $0.count >= 0 }]
    }

    var liveness: [Liveness<State>] {
        [
            .eventually("reachesPositive") { $0.count > 0 },
            .alwaysEventually("staysValid") { $0.count >= 0 },
        ]
    }
}

private struct WorkerChild: StateMachine {
    struct State: Hashable, Sendable {
        var count: Int = 0
        var busy: Bool = false
        var cancelled: Bool = false
    }

    enum Intent: Hashable, Sendable {
        case start
        case finish
        case fail
        case didCancel
        case cleanupDone
    }

    enum Work: Hashable, Sendable {
        case compute
        case uiPing
        case cleanup
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .start:
            state.busy = true
            return [.compute]
        case .finish:
            state.busy = false
            state.count += 1
            return []
        case .fail:
            state.busy = false
            return []
        case .didCancel:
            state.busy = false
            state.cancelled = true
            return [.cleanup]
        case .cleanupDone:
            return []
        }
    }

    func shouldCancel(_ work: Work, on intent: Intent, state _: State) -> Bool {
        work == .compute && intent == .didCancel
    }

    func cancellationIntent(for intent: Intent) -> Intent? {
        intent == .start ? .didCancel : nil
    }

    func executor(for work: Work) -> Executor {
        work == .uiPing ? .mainActor : .background(priority: .utility)
    }

    func userIntents(in state: State) -> [Intent] {
        state.count < 1 && !state.busy ? [.start] : []
    }

    func outcomes(of work: Work) -> [Intent] {
        switch work {
        case .compute: [.finish, .fail]
        case .uiPing: [.finish]
        case .cleanup: [.cleanupDone]
        }
    }

    var invariants: [Invariant<State>] {
        [Invariant("countNonNegative") { $0.count >= 0 }]
    }

    var liveness: [Liveness<State>] {
        [
            .eventually("eventuallyIdle") { !$0.busy },
            .leadsTo("busySettles", from: { $0.busy }, to: { !$0.busy }),
            .alwaysEventually("alwaysEventuallyIdle") { !$0.busy },
        ]
    }
}

private struct NestedParentState: Hashable, Sendable {
    var worker = WorkerChild.State()
    var counter = PureCounterMachine.State()
}

private enum NestedParentIntent: Hashable, Sendable {
    case worker(WorkerChild.Intent)
    case counter(PureCounterMachine.Intent)
}

private enum NestedParentWork: Hashable, Sendable {
    case worker(WorkerChild.Work)
}

private struct AsyncWorkTestMachine: StateMachine {
    struct State: Hashable, Sendable {
        var value: Int = 0
        var uiRuns: Int = 0
        var failures: Int = 0
    }

    enum Intent: Hashable, Sendable {
        case runBackground
        case runBackgroundBranching
        case runMainActorThrowing(shouldFail: Bool)
        case runMainActorSimple
        case runMainActorBranching
        case done
        case failed
        case uiDone
    }

    enum Operation: Hashable, Sendable {
        case bg
        case uiThrowing(shouldFail: Bool)
        case uiSimple
    }

    enum BranchOutcome: CaseIterable, Hashable, Sendable {
        case ok
        case err
    }

    typealias Work = AsyncWork<Operation, Intent>

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .runBackground:
            return [.run(.bg, onComplete: .done)]
        case .runBackgroundBranching:
            return [
                .branching(
                    .bg,
                    outcomes: BranchOutcome.self,
                    map: { $0 == .ok ? .done : .failed }
                ),
            ]
        case .runMainActorThrowing(let shouldFail):
            return [
                .throwing(
                    .uiThrowing(shouldFail: shouldFail),
                    onSuccess: .uiDone,
                    onFailure: .failed,
                    executor: .mainActor
                ),
            ]
        case .runMainActorSimple:
            return [.mainActor(.uiSimple, onComplete: .uiDone)]
        case .runMainActorBranching:
            return [
                .branching(
                    .uiSimple,
                    outcomes: BranchOutcome.self,
                    map: { $0 == .ok ? .uiDone : .failed },
                    executor: .mainActor
                ),
            ]
        case .done:
            state.value += 1
            return []
        case .uiDone:
            state.uiRuns += 1
            return []
        case .failed:
            state.failures += 1
            return []
        }
    }
}

private struct DeadlockingMachine: StateMachine {
    struct State: Hashable, Sendable {
        var step: Int = 0
    }

    enum Intent: Hashable, Sendable {
        case advance
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        if intent == .advance {
            state.step += 1
        }
        return []
    }

    func userIntents(in state: State) -> [Intent] {
        state.step == 0 ? [.advance] : []
    }
}

private struct BrokenInitialInvariantMachine: StateMachine {
    struct State: Hashable, Sendable {
        var ok: Bool = false
    }

    enum Intent: Hashable, Sendable {
        case fix
    }

    let initialState = State()

    func reduce(_ state: inout State, intent _: Intent) -> [Never] {
        state.ok = true
        return []
    }

    var invariants: [Invariant<State>] {
        [Invariant("mustBeOk") { $0.ok }]
    }
}

private struct InfiniteGrowthMachine: StateMachine {
    struct State: Hashable, Sendable {
        var count: Int = 0
    }

    enum Intent: Hashable, Sendable {
        case inc
    }

    let initialState = State()

    func reduce(_ state: inout State, intent _: Intent) -> [Never] {
        state.count += 1
        return []
    }

    func userIntents(in _: State) -> [Intent] {
        [.inc]
    }
}

private struct UnsettledLivenessMachine: StateMachine {
    struct State: Hashable, Sendable {
        var done: Bool = false
        var tick: Int = 0
    }

    enum Intent: Hashable, Sendable {
        case spin
    }

    let initialState = State()

    func reduce(_ state: inout State, intent _: Intent) -> [Never] {
        state.tick = (state.tick + 1) % 2
        return []
    }
}

// MARK: - Tests

@Suite("Verity & VerityTesting Comprehensive Coverage")
struct VerityEdgeCaseCoverageTests {
    @Test("CaseLens.identity, AnyStateMachine, ScopedStateMachine, and StateMachineBuilder branches")
    func compositionPrimitivesAndModifiers() {
        let idLens = CaseLens<Int, Int>.identity
        #expect(idLens.embed(42) == 42)
        #expect(idLens.extract(42) == 42)

        let worker = WorkerChild()
        let erased = AnyStateMachine(worker).liveness(.eventually("extra") { $0.count >= 0 })
        #expect(erased.invariants.count == 1)
        #expect(erased.liveness.count == 4)
        #expect(erased.executor(for: .uiPing) == .mainActor)
        #expect(erased.shouldCancel(.compute, on: .didCancel, state: worker.initialState))
        #expect(erased.cancellationIntent(for: .start) == .didCancel)
        #expect(erased.outcomes(of: .compute) == [.finish, .fail])
        #expect(erased.userIntents(in: worker.initialState) == [.start])

        let workerIntentLens = CaseLens<NestedParentIntent, WorkerChild.Intent>(
            embed: NestedParentIntent.worker,
            extract: { if case .worker(let i) = $0 { return i }; return nil }
        )
        let workerWorkLens = CaseLens<NestedParentWork, WorkerChild.Work>(
            embed: NestedParentWork.worker,
            extract: { if case .worker(let w) = $0 { return w }; return nil }
        )
        let counterIntentLens = CaseLens<NestedParentIntent, PureCounterMachine.Intent>(
            embed: NestedParentIntent.counter,
            extract: { if case .counter(let i) = $0 { return i }; return nil }
        )

        let scoped = ScopedStateMachine(
            child: worker,
            initialParentState: NestedParentState(),
            state: \.worker,
            intent: workerIntentLens,
            work: workerWorkLens,
            label: "W"
        )
        var parentState = scoped.initialState
        let emitted = scoped.reduce(&parentState, intent: .worker(.start))
        #expect(emitted == [.worker(.compute)])
        #expect(scoped.reduce(&parentState, intent: .counter(.increment)).isEmpty)
        #expect(scoped.shouldCancel(.worker(.compute), on: .worker(.didCancel), state: parentState))
        #expect(!scoped.shouldCancel(.worker(.compute), on: .counter(.increment), state: parentState))
        #expect(scoped.cancellationIntent(for: .worker(.start)) == .worker(.didCancel))
        #expect(scoped.cancellationIntent(for: .counter(.increment)) == nil)
        #expect(scoped.executor(for: .worker(.uiPing)) == .mainActor)
        #expect(scoped.userIntents(in: NestedParentState()) == [.worker(.start)])
        #expect(scoped.outcomes(of: .worker(.compute)) == [.worker(.finish), .worker(.fail)])
        #expect(scoped.invariants.count == 1)
        #expect(scoped.invariants[0].check(parentState))
        #expect(scoped.liveness.count == 3)

        func buildComposed(includeOptional: Bool, useFirstBranch: Bool) -> Compose<
            NestedParentState, NestedParentIntent, NestedParentWork
        > {
            // Exercise Compose builder with if/else, optional, direct component, and direct machine
            Compose(initialState: NestedParentState()) {
                Scope(
                    state: \.worker,
                    intent: workerIntentLens,
                    work: workerWorkLens,
                    worker
                )
                Scope(
                    state: \.counter,
                    intent: counterIntentLens,
                    PureCounterMachine()
                )
                if includeOptional {
                    StateMachineComponent(scoped)
                }
                if useFirstBranch {
                    scoped
                } else {
                    Reduce<NestedParentState, NestedParentIntent, NestedParentWork> { _, _ in [] }
                }
            }
        }

        let composedA = buildComposed(includeOptional: true, useFirstBranch: true)
        let composedB = buildComposed(includeOptional: false, useFirstBranch: false)
        #expect(composedA.cancellationIntent(for: .counter(.increment)) == nil)
        #expect(composedB.executor(for: .worker(.compute)) == .background(priority: .utility))
        #expect(composedB.invariants.count == 2)
        #expect(composedB.liveness.count == 5)
    }

    @Test(
        "ViewModel Never-work init, IntentHandle Hashable, cancelAllWork, runtime invariants, SwiftUI bindings, and nested ScopedViewModel"
    )
    @MainActor
    func viewModelFullSurface() async {
        // 1. Pure Work == Never ViewModel + runtime invariant violation hook + SwiftUI Binding
        let violated = OSAllocatedUnfairLock<[String]>(initialState: [])
        let vm = ViewModel(
            PureCounterMachine(),
            onInvariantViolation: { name, _ in
                violated.withLock { $0.append(name) }
            }
        )

        let handle1 = vm.send(.increment)
        let handle2 = vm.send(.increment)
        #expect(handle1 != handle2)
        let handleSet: Set<IntentHandle> = [handle1, handle2]
        #expect(handleSet.count == 2)
        vm.cancel(handle1)

        // Trigger invariant violation
        vm.send(.decrement)
        vm.send(.decrement)
        vm.send(.decrement)
        #expect(violated.withLock { $0 } == ["nonNegative"])

        // Stream + observe(deliverInitial: false)
        var nonInitialObserved: [Int] = []
        let obsToken = vm.observe(\.count, deliverInitial: false) { count in
            nonInitialObserved.append(count)
        }
        vm.send(.increment)
        #expect(nonInitialObserved == [0])
        obsToken.cancel()

        #if canImport(SwiftUI)
            let titleBinding = vm.binding(\.title, send: PureCounterMachine.Intent.setTitle)
            #expect(titleBinding.wrappedValue == "init")
            titleBinding.wrappedValue = "updated"
            #expect(vm.title == "updated")
        #endif

        // ScopedViewModel -> nested grandchild ScopedViewModel + binding + observe + states + cancel
        let childScope = vm.scope(state: \.self, intent: { $0 })
        let grandScope = childScope.scope(state: \.title, intent: { PureCounterMachine.Intent.setTitle($0) })
        var childObservedTitles: [String] = []
        let childObs = childScope.observe(\.title, deliverInitial: false) { title in
            childObservedTitles.append(title)
        }
        #if canImport(SwiftUI)
            let scopedBinding = childScope.binding(\.title, send: PureCounterMachine.Intent.setTitle)
            scopedBinding.wrappedValue = "scoped-title"
            #expect(grandScope.state == "scoped-title")
            #expect(childObservedTitles == ["scoped-title"])
        #endif
        childScope.cancel(.increment)
        grandScope.cancel("x")
        _ = grandScope.send("grand-title")
        #expect(vm.title == "grand-title")

        let streamTask = Task { @MainActor in
            var received: [String] = []
            for await slice in grandScope.states {
                received.append(slice)
                if received.count == 2 { break }
            }
            return received
        }
        await Task.yield()
        grandScope.send("streamed")
        let streamed = await streamTask.value
        #expect(streamed.contains("streamed"))
        childObs.cancel()

        // Exercise deinit cleanup with active AsyncStream
        let (parentStream, detachedScope) = { () -> (
            AsyncStream<PureCounterMachine.State>,
            ScopedViewModel<PureCounterMachine.State, PureCounterMachine.Intent>
        ) in
            let tempVM = ViewModel(PureCounterMachine())
            return (tempVM.states, tempVM.scope(state: \.self, intent: { $0 }))
        }()
        let parentStreamReader = Task {
            var count = 0
            for await _ in parentStream {
                count += 1
            }
            return count
        }
        let receivedCount = await parentStreamReader.value
        #expect(receivedCount == 1)
        _ = detachedScope.send(.increment) // safe no-op after parent dealloc
    }

    @Test("ViewModel AsyncWork supports .run, .mainActor, throwing mainActor failure, and cancelAllWork")
    @MainActor
    func asyncWorkAndCancelAll() async {
        struct Boom: Error {}

        let vm = ViewModel(
            AsyncWorkTestMachine(),
            onMainActor: { op in
                switch op {
                case .uiThrowing(let shouldFail):
                    if shouldFail { throw Boom() }
                case .uiSimple, .bg:
                    break
                }
            },
            // `.branching` work never guesses its outcome: the handler chooses one of the declared outcomes.
            onBranch: { op in op == .bg ? .done : .uiDone },
            run: { op in
                if case .bg = op {
                    try await Task.sleep(for: .milliseconds(30))
                }
            }
        )

        let h1 = vm.send(.runMainActorSimple)
        await h1.wait()
        #expect(vm.uiRuns == 1)

        let h1b = vm.send(.runMainActorBranching)
        await h1b.wait()
        #expect(vm.uiRuns == 2)

        let h2 = vm.send(.runMainActorThrowing(shouldFail: false))
        await h2.wait()
        #expect(vm.uiRuns == 3)

        let h3 = vm.send(.runMainActorThrowing(shouldFail: true))
        await h3.wait()
        #expect(vm.failures == 1)

        let h4 = vm.send(.runBackground)
        await h4.wait()
        #expect(vm.value == 1)

        let h4b = vm.send(.runBackgroundBranching)
        await h4b.wait()
        #expect(vm.value == 2)

        // Start background work and cancelAllWork immediately
        vm.send(.runBackground)
        #expect(!vm.inFlightWork.isEmpty)
        vm.cancelAllWork()
        #expect(vm.inFlightWork.isEmpty)

        // `.mainActor` work with no `onMainActor:` handler still completes via the background handler,
        // but the misconfiguration is reported instead of passing silently.
        let issues = OSAllocatedUnfairLock(initialState: [String]())
        let fallbackVM = withServices { services in
            services.runtimeIssue = RuntimeIssueReporter { message in issues.withLock { $0.append(message) } }
        } operation: {
            ViewModel(AsyncWorkTestMachine(), run: { _ in })
        }
        let hf = fallbackVM.send(.runMainActorSimple)
        await hf.wait()
        #expect(fallbackVM.uiRuns == 1)
        #expect(issues.withLock { $0 }.contains { $0.contains("onMainActor") })
    }

    @Test(
        "ProofDSL full rule set and Verifier DFS, deadlock, maxStates, cancel-race follow-up work, and report formatting"
    )
    func proofDSLAndVerifierEdgeCases() {
        // 1. ProofDSL: UserIntents closure, OnWork, Eventually, AlwaysEventually, if/else, Options
        let includeExtra = true
        let useFirst = false
        let dslResult = WorkerChild().verify {
            UserIntents(maxTimes: 1) { state in
                state.busy ? [] : [.start]
            }
            OnWork { work in
                switch work {
                case .compute: [.finish, .fail]
                case .uiPing: [.finish]
                case .cleanup: [.cleanupDone]
                }
            }
            Always("nonNegative") { $0.count >= 0 }
            Eventually("settlesIdle") { !$0.busy }
            AlwaysEventually("alwaysIdleEventually") { !$0.busy }
            if includeExtra {
                Never("negativeCount") { $0.count < 0 }
            }
            if useFirst {
                Always("branchA") { _ in true }
            } else {
                Always("branchB") { _ in true }
            }
            Options(maxStates: 2000, maxDepth: 20, allowCancelRaces: true, strategy: .dfs)
        }
        #expect(dslResult.passed, "\(dslResult.report)")
        #expect(dslResult.description.contains("PASS"))

        // 2. Initial state invariant violation
        let initFail = BrokenInitialInvariantMachine().verify()
        #expect(!initFail.passed)
        #expect(initFail.counterexample?.kind == .invariant)
        #expect(initFail.report.contains("FAIL"))

        // 3. Deadlock detection
        let deadlock = DeadlockingMachine().verify(
            options: VerificationOptions(checkDeadlock: true)
        )
        #expect(!deadlock.passed)
        #expect(deadlock.counterexample?.kind == .deadlock)
        #expect(deadlock.report.contains("Deadlock"))

        // 4. Hit maxStates limit
        let limited = InfiniteGrowthMachine().verify(
            options: VerificationOptions(maxStates: 5, checkLiveness: false)
        )
        // A run cut short by `maxStates` is not a proof and must not report `passed`.
        #expect(!limited.passed)
        #expect(!limited.isExhaustive)
        #expect(limited.statistics.hitStateLimit)
        #expect(limited.report.contains("maxStates limit"))

        // 5. Eventually & AlwaysEventually liveness failure with lasso loop report + unchanged state
        let livenessFail = UnsettledLivenessMachine().verify {
            Action(.spin)
            Eventually("neverReached") { $0.done }
            Options(maxStates: 100)
        }
        #expect(!livenessFail.passed)
        #expect(livenessFail.counterexample?.kind == .liveness)
        #expect(livenessFail.counterexample?.loopStartIndex != nil)
        #expect(livenessFail.report.contains("loops back to State"))

        let aeFail = UnsettledLivenessMachine().verify {
            Action(.spin)
            AlwaysEventually("neverReachedAE") { $0.done }
            Options(maxStates: 100)
        }
        #expect(!aeFail.passed)
        #expect(aeFail.counterexample?.kind == .liveness)

        // 6. Cancellation counterexample trace + Swift regression test emission + unchanged state
        let cancelFail = WorkerChild().verify {
            Action(.start, maxTimes: 1)
            OnWork { work in
                work == .compute ? [.finish] : [.cleanupDone]
            }
            Never("cancelledForbidden") { $0.cancelled }
            Options(maxStates: 500, allowCancelRaces: true)
        }
        #expect(!cancelFail.passed)
        #expect(cancelFail.report.contains("cancel("))
        let regression = cancelFail.swiftTestSnippet ?? ""
        #expect(regression.contains("Cancelled intent"))

        // 7. Non-struct (enum) state machine + unchanged-state transition formatting
        struct EnumStateMachine: StateMachine {
            enum State: Hashable, Sendable { case a, b }
            enum Intent: Hashable, Sendable { case go, noop }
            let initialState = State.a
            func reduce(_ state: inout State, intent: Intent) -> [Never] {
                if intent == .go { state = .b }
                return []
            }
        }
        let enumFail = EnumStateMachine().verify {
            Action(.go)
            Never("reachedB") { $0 == .b }
        }
        #expect(!enumFail.passed)
        #expect(enumFail.report.contains("state = b"))

        let unchangedFail = PureCounterMachine().verify {
            Action(.noop, maxTimes: 1)
            Action(.decrement, maxTimes: 1)
            Always("nonNegative") { $0.count >= 0 }
        }
        #expect(!unchangedFail.passed)
        #expect(unchangedFail.report.contains("count"))
    }
}
