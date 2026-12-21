import Observation
import os
import Testing
import Vouch
import VouchMacros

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

private struct NestedProfile: Hashable, Sendable {
    var isLoaded = false
    @ProofIgnored var avatarName: String = "a"
}

private struct NestedThemeContainer: Hashable, Sendable {
    @SharedValue var theme: String
    init(box: SharedBox<String>) {
        _theme = SharedValue(box: box)
    }
}

@ObservableState
private struct NestedTrackedState: Hashable, Sendable {
    var profile = NestedProfile()
    var appearance: NestedThemeContainer
    var unrelated = 0
}

private struct NestedTrackedMachine: StateMachine {
    typealias State = NestedTrackedState
    enum Intent: Hashable, Sendable { case changeAvatar(String), changeTheme(String), bumpUnrelated }
    let box: SharedBox<String>
    var initialState: State {
        State(appearance: NestedThemeContainer(box: box))
    }

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        switch intent {
        case .changeAvatar(let name):
            state.profile.avatarName = name
        case .changeTheme(let next):
            state.appearance.theme = next
        case .bumpUnrelated:
            state.unrelated += 1
        }
        return []
    }
}

@Suite("VouchMacros (@ObservableState)")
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

    @Test("H11: @ObservableState invalidates views when a nested @ProofIgnored or @SharedValue field mutates")
    @MainActor
    func nestedProofIgnoredAndSharedValueInvalidateObservers() {
        let box = SharedBox(wrappedValue: "light")
        let vm = ViewModel(NestedTrackedMachine(box: box))

        let profileInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = vm.profile
        } onChange: {
            profileInvalidated.withLock { $0 = true }
        }

        // Unrelated mutation should not invalidate `profile`.
        vm.send(.bumpUnrelated)
        #expect(profileInvalidated.withLock { $0 } == false)

        // Nested `@ProofIgnored` change MUST invalidate `profile`.
        vm.send(.changeAvatar("b"))
        #expect(vm.profile.avatarName == "b")
        #expect(profileInvalidated.withLock { $0 } == true)

        // Nested `@SharedValue` change MUST invalidate `appearance`.
        let themeInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = vm.appearance
        } onChange: {
            themeInvalidated.withLock { $0 = true }
        }
        vm.send(.changeTheme("dark"))
        #expect(vm.appearance.theme == "dark")
        #expect(themeInvalidated.withLock { $0 } == true)
    }
}
