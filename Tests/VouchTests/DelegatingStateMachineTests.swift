import Foundation
import Testing
@testable import Vouch
import VouchTesting

// MARK: - Test Fixtures

private struct SyncDelegatingMachine: DelegatingStateMachine {
    struct State: Hashable, Sendable {
        var count = 0
        var dismissed = false
    }

    enum Intent: Hashable, Sendable {
        case increment
        case close
        case multiEmit
        case followUp
    }

    enum Delegate: Equatable, Sendable {
        case reachedTarget(Int)
        case didClose
        case first
        case second
        case followUpHandled
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent, events: inout [Delegate]) -> [Never] {
        switch intent {
        case .increment:
            state.count += 1
            if state.count == 2 {
                events.append(.reachedTarget(state.count))
            }
            return []
        case .close:
            state.dismissed = true
            events.append(.didClose)
            return []
        case .multiEmit:
            state.count += 10
            events.append(.first)
            events.append(.second)
            return []
        case .followUp:
            state.count += 100
            events.append(.followUpHandled)
            return []
        }
    }
}

private struct CheckoutEditorMachine: ExecutableStateMachine, DelegatingStateMachine {
    struct State: Hashable, Sendable {
        var isSaving = false
        var savedValue: String?
    }

    enum Intent: Hashable, Sendable {
        case tapSave(String)
        case saveSucceeded(String)
        case saveFailed
        case tapCancel
    }

    enum Operation: Hashable, Sendable {
        case save(String)
    }

    enum Delegate: Equatable, Sendable {
        case startedSaving
        case saved(String)
        case saveError
        case cancelled
    }

    let initialState = State()
    let shouldFail: Bool

    init(shouldFail: Bool = false) {
        self.shouldFail = shouldFail
    }

    func reduce(
        _ state: inout State,
        intent: Intent,
        events: inout [Delegate]
    ) -> [AsyncWork<Operation, Intent>] {
        switch intent {
        case .tapSave(let value):
            guard !state.isSaving else { return [] }
            state.isSaving = true
            events.append(.startedSaving)
            return [
                .throwing(
                    .save(value),
                    onSuccess: .saveSucceeded(value),
                    onFailure: .saveFailed,
                    cancelGroup: "save",
                    cancelsPrevious: true
                ),
            ]
        case .saveSucceeded(let value):
            state.isSaving = false
            state.savedValue = value
            events.append(.saved(value))
            return []
        case .saveFailed:
            state.isSaving = false
            events.append(.saveError)
            return []
        case .tapCancel:
            state.isSaving = false
            events.append(.cancelled)
            return []
        }
    }

    func execute(_ operation: Operation) async -> Intent? {
        switch operation {
        case .save(let value):
            shouldFail ? .saveFailed : .saveSucceeded(value)
        }
    }
}

private struct CustomWorkDelegatingMachine: DelegatingStateMachine {
    struct State: Hashable, Sendable {
        var completed = false
    }

    enum Intent: Hashable, Sendable {
        case start
        case done
    }

    enum Work: Hashable, Sendable {
        case fetch
    }

    enum Delegate: Equatable, Sendable {
        case started
        case finished
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent, events: inout [Delegate]) -> [Work] {
        switch intent {
        case .start:
            events.append(.started)
            return [.fetch]
        case .done:
            state.completed = true
            events.append(.finished)
            return []
        }
    }

    func outcomes(of work: Work) -> [Intent] {
        [.done]
    }
}

private struct ParentCoordinatorMachine: ExecutableStateMachine, DelegatingStateMachine {
    struct State: Hashable, Sendable {
        var primary = CheckoutEditorMachine.State()
        var modal: CheckoutEditorMachine.State?
        var lastSavedFromChild: String?
        var childEventLog: [String] = []
    }

    enum Intent: Hashable, Sendable {
        case primary(CheckoutEditorMachine.Intent)
        case openModal
        case modal(CheckoutEditorMachine.Intent)
    }

    enum Operation: Hashable, Sendable {
        case primary(CheckoutEditorMachine.Operation)
        case modal(CheckoutEditorMachine.Operation)
    }

    enum Delegate: Equatable, Sendable {
        case childSaved(source: String, value: String)
        case modalDismissed
    }

    let initialState = State()
    private let childMachine: CheckoutEditorMachine

    init(shouldFail: Bool = false) {
        childMachine = CheckoutEditorMachine(shouldFail: shouldFail)
    }

    func reduce(
        _ state: inout State,
        intent: Intent,
        events: inout [Delegate]
    ) -> [AsyncWork<Operation, Intent>] {
        switch intent {
        case .primary(let childIntent):
            // Exercises parent-side `reduceDelegating(_:state:intent:operation:intent:cancelGroupPrefix:)`.
            let (work, delegates) = reduceDelegating(
                childMachine,
                state: &state.primary,
                intent: childIntent,
                operation: Operation.primary,
                intent: Intent.primary,
                cancelGroupPrefix: "primary"
            )
            for delegate in delegates {
                switch delegate {
                case .startedSaving:
                    state.childEventLog.append("primary:start")
                case .saved(let value):
                    state.lastSavedFromChild = value
                    state.childEventLog.append("primary:saved:\(value)")
                    events.append(.childSaved(source: "primary", value: value))
                case .saveError:
                    state.childEventLog.append("primary:error")
                case .cancelled:
                    state.childEventLog.append("primary:cancelled")
                }
            }
            return work

        case .openModal:
            state.modal = CheckoutEditorMachine.State()
            return []

        case .modal(let childIntent):
            // Exercises parent-side `reduceOptionalDelegating(_:state:intent:operation:intent:cancelGroupPrefix:)`.
            let (work, delegates) = reduceOptionalDelegating(
                childMachine,
                state: &state.modal,
                intent: childIntent,
                operation: Operation.modal,
                intent: Intent.modal,
                cancelGroupPrefix: "modal"
            )
            for delegate in delegates {
                switch delegate {
                case .startedSaving:
                    state.childEventLog.append("modal:start")
                case .saved(let value):
                    state.modal = nil
                    state.lastSavedFromChild = value
                    state.childEventLog.append("modal:saved:\(value)")
                    events.append(.childSaved(source: "modal", value: value))
                    events.append(.modalDismissed)
                case .saveError:
                    state.childEventLog.append("modal:error")
                case .cancelled:
                    state.modal = nil
                    state.childEventLog.append("modal:cancelled")
                    events.append(.modalDismissed)
                }
            }
            return work
        }
    }

    func execute(_ operation: Operation) async -> Intent? {
        switch operation {
        case .primary(let op):
            await childMachine.executeMapped(op, intent: Intent.primary)
        case .modal(let op):
            await childMachine.executeMapped(op, intent: Intent.modal)
        }
    }
}

// MARK: - Tests

@Suite("DelegatingStateMachine")
struct DelegatingStateMachineTests {
    @Test("Default two-argument reduce works seamlessly with formal .verify proofs")
    func verifyWorksWithDelegatingStateMachine() {
        let result = CheckoutEditorMachine().verify {
            allow(.tapSave("item")).unless(\.isSaving).upTo(1)
            allow(.tapCancel).when(\.isSaving).upTo(1)

            eventuallyFinishes("saving settles", \.isSaving)
            mustReach("saved value populated") { $0.savedValue == "item" }
            requireFullCoverage()
        }
        #expect(result.passed, "\(result.report)")
    }

    @Test("TestDriver captures delegates across send and receive with ExecutableStateMachine")
    @MainActor
    func driverExecutableDelegateCapture() async throws {
        let driver = TestDriver(CheckoutEditorMachine())

        try await driver.send(.tapSave("order-1")) { state in
            state.isSaving = true
        }
        #expect(driver.delegates == [.startedSaving])
        try driver.expectDelegates([.startedSaving])
        #expect(driver.delegates.isEmpty)

        try await driver.receive(.saveSucceeded("order-1")) { state in
            state.isSaving = false
            state.savedValue = "order-1"
        }
        #expect(driver.takeDelegates() == [.saved("order-1")])
        #expect(driver.delegates.isEmpty)

        try await driver.send(.tapCancel)
        driver.clearDelegates()
        #expect(driver.delegates.isEmpty)
        try driver.expectDelegates([])

        try await driver.finish()
    }

    @Test("TestDriver captures delegates across manual stream, run, execute, and sync initializers")
    @MainActor
    func driverAllInitializerOverloadsCaptureDelegates() async throws {
        // 1. Synchronous machine via default `TestDriver(machine)` init
        let syncDriver = TestDriver(SyncDelegatingMachine())
        try await syncDriver.send(.increment) { $0.count = 1 }
        try syncDriver.expectDelegates([])
        try await syncDriver.send(.increment) { $0.count = 2 }
        try syncDriver.expectDelegates([.reachedTarget(2)])
        try await syncDriver.send(.multiEmit) { $0.count = 12 }
        #expect(syncDriver.delegates == [.first, .second])
        #expect(syncDriver.takeDelegates() == [.first, .second])
        try await syncDriver.finish()

        // 2. Manual `stream:` init with custom `Work`
        let customDriver = TestDriver(CustomWorkDelegatingMachine()) { work, sink in
            if work == .fetch {
                await sink.finish(with: .done)
            }
        }
        try await customDriver.send(.start)
        try customDriver.expectDelegates([.started])
        try await customDriver.receive(.done) { $0.completed = true }
        try customDriver.expectDelegates([.finished])
        try await customDriver.finish()

        // 3. `run:` init with `AsyncWork`
        let runDriver = TestDriver(CheckoutEditorMachine()) { _ in }
        try await runDriver.send(.tapSave("run-item")) { $0.isSaving = true }
        try runDriver.expectDelegates([.startedSaving])
        try await runDriver.receive(.saveSucceeded("run-item")) { state in
            state.isSaving = false
            state.savedValue = "run-item"
        }
        try runDriver.expectDelegates([.saved("run-item")])
        try await runDriver.finish()

        // 4. `execute:` init with `AsyncWork`
        let execDriver = TestDriver(CheckoutEditorMachine()) { _ in .saveFailed }
        try await execDriver.send(.tapSave("exec-item")) { $0.isSaving = true }
        try execDriver.expectDelegates([.startedSaving])
        try await execDriver.receive(.saveFailed) { $0.isSaving = false }
        try execDriver.expectDelegates([.saveError])
        try await execDriver.finish()
    }

    @Test("TestDriver.expectDelegates throws a clear TestDriverFailure on mismatch and clears buffer")
    @MainActor
    func driverExpectDelegatesFailure() async throws {
        let driver = TestDriver(SyncDelegatingMachine())
        try await driver.send(.multiEmit) { $0.count = 10 }

        #expect(throws: TestDriverFailure.self) {
            try driver.expectDelegates([.first])
        }
        // Buffer is cleared by `expectDelegates` even on failure.
        #expect(driver.delegates.isEmpty)
    }

    @Test("TestDriver.finish() fails in .full exhaustivity mode if unasserted delegates remain")
    @MainActor
    func driverFinishFailsOnUnassertedDelegates() async throws {
        let driver = TestDriver(SyncDelegatingMachine())
        try await driver.send(.multiEmit) { $0.count = 10 }

        await #expect(throws: TestDriverFailure.self) {
            try await driver.finish()
        }
        driver.clearDelegates()
        try await driver.finish()
    }

    @Test("ViewModel delivers delegates synchronously on MainActor after state is committed")
    @MainActor
    func viewModelExecutableOnDelegateObservesCommittedState() async {
        struct Snapshot: Equatable {
            let delegate: CheckoutEditorMachine.Delegate
            let isSaving: Bool
            let savedValue: String?
        }

        @MainActor
        final class Ref {
            weak var vm: ViewModel<CheckoutEditorMachine>?
        }

        let ref = Ref()
        var observed: [Snapshot] = []
        let vm = ViewModel(CheckoutEditorMachine()) { delegate in
            if let current = ref.vm?.state {
                observed.append(
                    Snapshot(delegate: delegate, isSaving: current.isSaving, savedValue: current.savedValue)
                )
            }
        }
        ref.vm = vm

        let handle = vm.send(.tapSave("widget"))
        // `.startedSaving` is delivered synchronously inside `send` AFTER `state.isSaving = true`.
        #expect(observed == [Snapshot(delegate: .startedSaving, isSaving: true, savedValue: nil)])

        await handle.wait()
        // `.saved("widget")` is delivered AFTER `state.isSaving = false` and `state.savedValue = "widget"`.
        #expect(observed == [
            Snapshot(delegate: .startedSaving, isSaving: true, savedValue: nil),
            Snapshot(delegate: .saved("widget"), isSaving: false, savedValue: "widget"),
        ])
    }

    @Test("ViewModel supports synchronous onDelegate, reentrant send from onDelegate, and no-delegate init")
    @MainActor
    func viewModelSyncAndReentrantOnDelegate() {
        @MainActor
        final class Ref {
            weak var vm: ViewModel<SyncDelegatingMachine>?
        }

        let ref = Ref()
        var events: [(delegate: SyncDelegatingMachine.Delegate, countAtDelivery: Int)] = []
        let vm = ViewModel(SyncDelegatingMachine()) { delegate in
            guard let activeVM = ref.vm else { return }
            events.append((delegate, activeVM.state.count))
            if delegate == .first {
                activeVM.send(.followUp)
            }
        }
        ref.vm = vm

        vm.send(.multiEmit)
        // Both `.first` and `.second` see `count == 10` before the queued `.followUp` runs (`count == 110`).
        #expect(events.count == 3)
        #expect(events[0].delegate == .first)
        #expect(events[0].countAtDelivery == 10)
        #expect(events[1].delegate == .second)
        #expect(events[1].countAtDelivery == 10)
        #expect(events[2].delegate == .followUpHandled)
        #expect(events[2].countAtDelivery == 110)
        #expect(vm.state.count == 110)

        // Existing init without `onDelegate:` remains completely unambiguous and functional.
        let plainVM = ViewModel(SyncDelegatingMachine())
        plainVM.send(.close)
        #expect(plainVM.state.dismissed)
    }

    @Test("ViewModel onDelegate works with perform, stream, run, and execute initializers")
    @MainActor
    func viewModelCustomRunnerOnDelegateOverloads() async {
        // 1. `perform:`
        var performEvents: [CustomWorkDelegatingMachine.Delegate] = []
        let performVM = ViewModel(
            CustomWorkDelegatingMachine(),
            onDelegate: { performEvents.append($0) },
            perform: { _ in .done }
        )
        let h1 = performVM.send(.start)
        await h1.wait()
        #expect(performEvents == [.started, .finished])

        // 2. `stream:`
        var streamEvents: [CustomWorkDelegatingMachine.Delegate] = []
        let streamVM = ViewModel(
            CustomWorkDelegatingMachine(),
            onDelegate: { streamEvents.append($0) },
            stream: { _, sink in await sink.finish(with: .done) }
        )
        let h2 = streamVM.send(.start)
        await h2.wait()
        #expect(streamEvents == [.started, .finished])

        // 3. `run:`
        var runEvents: [CheckoutEditorMachine.Delegate] = []
        let runVM = ViewModel(
            CheckoutEditorMachine(),
            onDelegate: { runEvents.append($0) },
            run: { _ in }
        )
        let h3 = runVM.send(.tapSave("run"))
        await h3.wait()
        #expect(runEvents == [.startedSaving, .saved("run")])

        // 4. `execute:`
        var execEvents: [CheckoutEditorMachine.Delegate] = []
        let execVM = ViewModel(
            CheckoutEditorMachine(),
            onDelegate: { execEvents.append($0) },
            execute: { _ in .saveFailed }
        )
        let h4 = execVM.send(.tapSave("exec"))
        await h4.wait()
        #expect(execEvents == [.startedSaving, .saveError])
    }

    @Test("reduceDelegating and reduceOptionalDelegating lift work with prefix and return child delegates")
    @MainActor
    func childCompositionDelegatingHelpers() async throws {
        // Direct child-side `reduceDelegating` and `reduceOptionalDelegating`
        let child = CheckoutEditorMachine()
        var directState = child.initialState
        let directResult = child.reduceDelegating(
            &directState,
            intent: .tapSave("direct"),
            operation: ParentCoordinatorMachine.Operation.primary,
            intent: ParentCoordinatorMachine.Intent.primary,
            cancelGroupPrefix: "editor"
        )
        #expect(directState.isSaving)
        #expect(directResult.delegates == [.startedSaving])
        #expect(directResult.work.count == 1)
        #expect(directResult.work[0].cancelGroup == "editor.save")

        var nilModalState: CheckoutEditorMachine.State?
        let nilResult = child.reduceOptionalDelegating(
            &nilModalState,
            intent: .tapSave("ignored"),
            operation: ParentCoordinatorMachine.Operation.modal,
            intent: ParentCoordinatorMachine.Intent.modal,
            cancelGroupPrefix: "modal"
        )
        #expect(nilResult.work.isEmpty)
        #expect(nilResult.delegates.isEmpty)
        #expect(nilModalState == nil)

        // End-to-end parent-child composition through `TestDriver` and `ViewModel`
        let driver = TestDriver(ParentCoordinatorMachine())
        // Modal intent while modal is `nil` is a no-op returning `([], [])`
        try await driver.send(.modal(.tapSave("ignored")))
        try driver.expectDelegates([])

        // Primary child flow via parent `reduceDelegating`
        try await driver.send(.primary(.tapSave("alpha"))) { state in
            state.primary.isSaving = true
            state.childEventLog = ["primary:start"]
        }
        try driver.expectDelegates([])
        try await driver.receive(.primary(.saveSucceeded("alpha"))) { state in
            state.primary.isSaving = false
            state.primary.savedValue = "alpha"
            state.lastSavedFromChild = "alpha"
            state.childEventLog = ["primary:start", "primary:saved:alpha"]
        }
        try driver.expectDelegates([.childSaved(source: "primary", value: "alpha")])

        // Optional modal child flow via parent `reduceOptionalDelegating`
        try await driver.send(.openModal) { state in
            state.modal = CheckoutEditorMachine.State()
        }
        try await driver.send(.modal(.tapSave("beta"))) { state in
            state.modal?.isSaving = true
            state.childEventLog.append("modal:start")
        }
        try await driver.receive(.modal(.saveSucceeded("beta"))) { state in
            state.modal = nil
            state.lastSavedFromChild = "beta"
            state.childEventLog.append("modal:saved:beta")
        }
        try driver.expectDelegates([
            .childSaved(source: "modal", value: "beta"),
            .modalDismissed,
        ])
        try await driver.finish()

        // Same parent machine running live in `ViewModel(..., onDelegate:)`
        var parentDelegates: [ParentCoordinatorMachine.Delegate] = []
        let vm = ViewModel(ParentCoordinatorMachine()) { delegate in
            parentDelegates.append(delegate)
        }
        vm.send(.openModal)
        let handle = vm.send(.modal(.tapSave("gamma")))
        await handle.wait()
        #expect(vm.state.modal == nil)
        #expect(vm.state.lastSavedFromChild == "gamma")
        #expect(parentDelegates == [
            .childSaved(source: "modal", value: "gamma"),
            .modalDismissed,
        ])
    }
}
