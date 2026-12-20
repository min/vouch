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
        case setPayload([String])
    }

    typealias Work = Never
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .bumpCount:
            state.count += 1
        case .setTitle(let title):
            state.title = title
        case .setPayload(let payload):
            state.payload = payload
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

    @Test("@ObservableState keeps computed properties and @ProofIgnored fields from going stale")
    @MainActor
    func untrackedKeyPathsFallBackToWholeState() {
        let vm = ViewModel(TrackedMachine())

        // A computed property derived from `count` must be invalidated when `count` changes.
        let summaryInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = vm.computedSummary
        } onChange: {
            summaryInvalidated.withLock { $0 = true }
        }
        vm.send(.bumpCount)
        #expect(vm.computedSummary == "Initial: 1")
        #expect(summaryInvalidated.withLock { $0 })

        // A `@ProofIgnored` field is skipped by per-field tracking, so it is observed via the whole state.
        let payloadInvalidated = OSAllocatedUnfairLock(initialState: false)
        var observedPayloads: [[String]] = []
        let token = vm.observe(\.payload, deliverInitial: false) { observedPayloads.append($0) }
        withObservationTracking {
            _ = vm.payload
        } onChange: {
            payloadInvalidated.withLock { $0 = true }
        }
        vm.send(.setPayload(["row"]))
        #expect(vm.payload == ["row"])
        #expect(payloadInvalidated.withLock { $0 })
        #expect(observedPayloads == [["row"]])
        token.cancel()
    }
}
