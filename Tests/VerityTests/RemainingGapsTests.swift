import Foundation
import os
import Testing
import Verity
import VerityTesting

private struct DeleteFlowMachine: StateMachine {
    enum AlertAction: Hashable, Sendable {
        case confirmDelete
    }

    enum SheetAction: Hashable, Sendable {
        case archive
        case delete
    }

    struct State: Hashable, Sendable {
        var deleted = false
        var archived = false
        var alert: AlertState<AlertAction>?
        var dialog: ConfirmationDialogState<SheetAction>?
    }

    enum Intent: Hashable, Sendable {
        case tapDelete
        case tapMore
        case alert(DialogIntent<AlertAction>)
        case dialog(DialogIntent<SheetAction>)
    }

    typealias Work = Never
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .tapDelete:
            state.alert = AlertState(
                title: "Delete Item?",
                message: "This cannot be undone.",
                buttons: [
                    .cancel(),
                    .destructive("Delete", send: .confirmDelete),
                ]
            )
        case .tapMore:
            state.dialog = ConfirmationDialogState(
                title: "Actions",
                titleVisibility: .visible,
                buttons: [
                    .default("Archive", send: .archive),
                    .destructive("Delete", send: .delete),
                    .cancel(),
                ]
            )
        case .alert(.presented(.confirmDelete)):
            state.alert = nil
            state.deleted = true
        case .alert(.dismiss):
            state.alert = nil
        case .dialog(.presented(.archive)):
            state.dialog = nil
            state.archived = true
        case .dialog(.presented(.delete)):
            state.dialog = nil
            state.deleted = true
        case .dialog(.dismiss):
            state.dialog = nil
        }
        return []
    }
}

private struct UnboundedCounterMachine: StateMachine {
    struct State: Hashable, Sendable {
        var counter = 0
        var flag = false
    }

    enum Intent: Hashable, Sendable {
        case increment
        case toggle
    }

    typealias Work = Never
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .increment: state.counter += 1
        case .toggle: state.flag.toggle()
        }
        return []
    }
}

private struct StuckModalChild: StateMachine {
    let bugLeaveStuck: Bool

    struct State: Hashable, Sendable {
        var isLoading = false
    }

    enum Intent: Hashable, Sendable {
        case start
        case finish
    }

    enum Work: Hashable, Sendable {
        case fetch
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .start:
            state.isLoading = true
            return bugLeaveStuck ? [] : [.fetch]
        case .finish:
            state.isLoading = false
            return []
        }
    }

    func outcomes(of work: Work) -> [Intent] {
        [.finish]
    }

    var liveness: [Liveness<State>] {
        [.leadsTo("loadingSettles", from: { $0.isLoading }, to: { !$0.isLoading })]
    }
}

@Suite("Alerts, Dialogs, Dismiss, SharedValue, Conditional Liveness, State-Space Advisor & TestDriver")
struct RemainingGapsTests {
    @Test("AlertState & ConfirmationDialogState are formally verifiable and bridge SwiftUI bindings")
    @MainActor
    func alertsAndConfirmationDialogs() {
        let proof = DeleteFlowMachine().verify {
            allow(.tapDelete).when(\.alert == nil).upTo(1)
            allow(.alert(.presented(.confirmDelete))).when(\.alert != nil).upTo(1)
            allow(.alert(.dismiss)).when(\.alert != nil).upTo(1)
            allow(.tapMore).when(\.dialog == nil).upTo(1)
            allow(.dialog(.presented(.archive))).when(\.dialog != nil).upTo(1)
            allow(.dialog(.dismiss)).when(\.dialog != nil).upTo(1)

            mustReach("deleted", \.deleted)
            mustReach("archived", \.archived)
            requireFullCoverage()
        }
        #expect(proof.passed, "\(proof.report)")

        let vm = ViewModel(DeleteFlowMachine())
        vm.send(.tapDelete)
        #expect(vm.alert?.title == "Delete Item?")
        #expect(vm.alert?.buttons.count == 2)

        #if canImport(SwiftUI)
            let alertBinding = vm.alertBinding(\.alert, onDismiss: .alert(.dismiss))
            #expect(alertBinding.wrappedValue != nil)
            alertBinding.wrappedValue = nil
            #expect(vm.alert == nil)

            vm.send(.tapMore)
            let dialogBinding = vm.confirmationDialogBinding(\.dialog, onDismiss: .dialog(.dismiss))
            #expect(dialogBinding.wrappedValue != nil)
            dialogBinding.wrappedValue = nil
            #expect(vm.dialog == nil)
        #endif
    }

    @Test("DismissEffect and automatic @Service(\\.clock) injection into ViewModel")
    @MainActor
    func dismissServiceAndAutomaticClock() async {
        let dismissed = OSAllocatedUnfairLock(initialState: false)
        await withServices { services in
            services.dismiss = DismissEffect {
                dismissed.withLock { $0 = true }
            }
        } operation: {
            @Service(\.dismiss) var dismiss
            await dismiss()
        }
        #expect(dismissed.withLock { $0 } == true)

        let syncDismiss = OSAllocatedUnfairLock(initialState: false)
        let capturedDismiss = withDismiss {
            syncDismiss.withLock { $0 = true }
        } operation: {
            ServiceValues.current.dismiss
        }
        await capturedDismiss()
        #expect(syncDismiss.withLock { $0 } == true)

        // ViewModel automatically inherits TestClock from ServiceValues.current.clock
        struct DebouncedMachine: StateMachine {
            struct State: Hashable, Sendable { var done = false }
            enum Intent: Hashable, Sendable { case trigger, finished }
            enum Operation: Hashable, Sendable { case work }
            typealias Work = AsyncWork<Operation, Intent>
            let initialState = State()
            func reduce(_ state: inout State, intent: Intent) -> [Work] {
                switch intent {
                case .trigger:
                    [.debounced(.work, for: .milliseconds(200), onComplete: .finished, cancelGroup: "g")]
                case .finished:
                    {
                        state.done = true
                        return []
                    }()
                }
            }
        }

        let clock = TestClock()
        let vm = withServices { services in
            services.clock = clock
        } operation: {
            ViewModel(DebouncedMachine()) { _ in }
        }

        vm.send(.trigger)
        await clock.advance(by: .milliseconds(100))
        #expect(!vm.done)
        await clock.advance(by: .milliseconds(150))
        await vm.waitForWork()
        #expect(vm.done)
    }

    @Test("@SharedValue uses pure value semantics in proofs and live sync when bound to SharedBox")
    func sharedValueSemantics() {
        struct State: Hashable, Sendable {
            @SharedValue var theme: String = "light"
        }

        let a = State()
        var b = a
        b.theme = "dark"
        #expect(a.theme == "light")
        #expect(b.theme == "dark")
        #expect(a != b)
        #expect(a.$theme == nil)
        #expect(a.theme == "light")

        // Live synced SharedBox
        let box = SharedBox(wrappedValue: "light")
        var s1 = SharedValue(box: box)
        let s2 = SharedValue(box: box)
        #expect(s1.projectedValue === box)
        s1.wrappedValue = "dark"
        #expect(s2.wrappedValue == "dark")
        #expect(s1 == s2)
        #expect(s1.hashValue == s2.hashValue)
        #expect(s1.description == "dark")
    }

    @Test("IfPresent lifts child liveness conditionally: passes when fixed, fails when modal gets stuck")
    func conditionalChildLivenessLifting() {
        struct ParentState: Hashable, Sendable {
            var modal: StuckModalChild.State?
        }
        enum ParentIntent: Hashable, Sendable {
            case open
            case modal(StuckModalChild.Intent)
        }
        enum ParentWork: Hashable, Sendable {
            case modal(StuckModalChild.Work)
        }

        let intentLens = CaseLens<ParentIntent, StuckModalChild.Intent>(
            embed: ParentIntent.modal,
            extract: { if case .modal(let i) = $0 { i } else { nil } }
        )
        let workLens = CaseLens<ParentWork, StuckModalChild.Work>(
            embed: ParentWork.modal,
            extract: { if case .modal(let w) = $0 { w } else { nil } }
        )

        func makeMachine(buggy: Bool) -> Compose<ParentState, ParentIntent, ParentWork> {
            Compose(initialState: ParentState()) {
                Reduce { state, intent in
                    if intent == .open {
                        state.modal = StuckModalChild.State()
                    }
                    return []
                }
                IfPresent(
                    state: \.modal,
                    intent: intentLens,
                    work: workLens,
                    StuckModalChild(bugLeaveStuck: buggy)
                )
            }
        }

        let fixedResult = makeMachine(buggy: false).verify {
            allow(.open).when(\.modal == nil).upTo(1)
            allow(.modal(.start)).when(\.modal != nil).upTo(1)
        }
        #expect(fixedResult.passed, "\(fixedResult.report)")

        let buggyResult = makeMachine(buggy: true).verify {
            allow(.open).when(\.modal == nil).upTo(1)
            allow(.modal(.start)).when(\.modal != nil).upTo(1)
        }
        #expect(!buggyResult.passed)
        #expect(buggyResult.counterexample?.kind == .liveness)
    }

    @Test("State-Space Advisor ranks highest-cardinality fields when maxStates is hit")
    func stateSpaceExplosionAdvisor() {
        let result = UnboundedCounterMachine().verify {
            allow(.increment)
            allow(.toggle)
            maxStates(30)
        }

        // A run cut short by `maxStates` is not a proof and must not report `passed`.
        #expect(!result.passed)
        #expect(result.counterexample == nil)
        #expect(result.truncatingBounds == [.maxStates(30)])
        #expect(result.report.contains("EXPLORATION TRUNCATED"))
        #expect(result.statistics.hitStateLimit)
        #expect(result.stateSpaceDiagnostics.fieldCardinalities.first?.field == "counter")
        #expect((result.stateSpaceDiagnostics.fieldCardinalities.first?.distinctValues ?? 0) >= 10)
        #expect(result.report.contains("State-Space Field Cardinality"))
        #expect(result.report.contains("counter"))
    }

    @Test("TestDriver supports CaseLens receive(case:) and non-exhaustive mode")
    @MainActor
    func driverLensReceiveAndNonExhaustive() async throws {
        struct Machine: StateMachine {
            struct State: Hashable, Sendable {
                var value: Int = 0
                var loading = false
            }

            enum Intent: Hashable, Sendable {
                case fetch
                case loaded(Int)
            }

            enum Operation: Hashable, Sendable { case load }
            typealias Work = AsyncWork<Operation, Intent>
            let initialState = State()

            func reduce(_ state: inout State, intent: Intent) -> [Work] {
                switch intent {
                case .fetch:
                    state.loading = true
                    return [.run(.load, onComplete: .loaded(42))]
                case .loaded(let n):
                    state.loading = false
                    state.value = n
                    return []
                }
            }
        }

        let loadedLens = CaseLens<Machine.Intent, Int>(
            embed: Machine.Intent.loaded,
            extract: { if case .loaded(let n) = $0 { n } else { nil } }
        )

        // 1. Strict mode with CaseLens receive(case:)
        let strictDriver = TestDriver(Machine()) { _ in }
        try await strictDriver.send(.fetch) { $0.loading = true }
        let payload = try await strictDriver.receive(case: loadedLens) { state in
            state.loading = false
            state.value = 42
        }
        #expect(payload == 42)
        try await strictDriver.finish()

        // 2. Non-exhaustive mode skips unasserted mutations & drains remaining intents at finish()
        let relaxedDriver = TestDriver(Machine(), exhaustivity: .off) { _ in }
        try await relaxedDriver.send(.fetch)
        try await relaxedDriver.finish()
        #expect(relaxedDriver.state.value == 42)
        #expect(!relaxedDriver.state.loading)
    }
}
