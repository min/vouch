import Observation
import os
import Testing
import Verity
import VerityMacros

@ObservableState
private struct TrackedState: Hashable, Sendable {
    var title: String = "Initial"
    var count: Int = 0
    @ProofIgnored var payload: [String] = []

    var computedSummary: String {
        "\(title): \(count)"
    }
}

private struct TrackedMachine: StateMachine {
    typealias State = TrackedState

    enum Intent: Hashable, Sendable {
        case bumpCount
        case setTitle(String)
    }

    typealias Work = Never
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .bumpCount:
            state.count += 1
        case .setTitle(let title):
            state.title = title
        }
        return []
    }
}

@Suite("VerityMacros (@ObservableState)")
struct ObservableStateMacroTests {
    @Test("@ObservableState emits per-field Observation notifications so unrelated field mutations do not invalidate")
    @MainActor
    func perFieldObservationTracking() {
        let vm = ViewModel(TrackedMachine())

        let titleInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = vm.title
        } onChange: {
            titleInvalidated.withLock { $0 = true }
        }

        // Mutating `count` must NOT invalidate an observer tracking only `title`!
        vm.send(.bumpCount)
        #expect(vm.count == 1)
        #expect(titleInvalidated.withLock { $0 } == false)

        // Mutating `title` MUST invalidate the observer tracking `title`!
        vm.send(.setTitle("Updated"))
        #expect(vm.title == "Updated")
        #expect(titleInvalidated.withLock { $0 } == true)
    }
}
