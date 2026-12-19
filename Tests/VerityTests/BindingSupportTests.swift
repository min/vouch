import Foundation
import Testing
import Verity
import VerityTesting

private struct SettingsFormMachine: StateMachine {
    struct State: Hashable, Sendable {
        var name = ""
        var notificationsEnabled = false
        var badgeCount = 0
    }

    enum Intent: Hashable, Sendable {
        case binding(BindingUpdate<State>)
        case bumpBadge
    }

    typealias Work = Never
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .binding(let update):
            update.apply(to: &state)
            return []
        case .bumpBadge:
            state.badgeCount += 1
            return []
        }
    }
}

@Suite("Zero-Dep Ergonomics (BindingUpdate & StateSlice)")
struct BindingSupportTests {
    @Test("BindingUpdate supports equality, hashing, descriptions, targets(), and formal proofs")
    @MainActor
    func bindingUpdateAndFormalProof() {
        let u1 = BindingUpdate<SettingsFormMachine.State>.set(\.name, to: "Alice")
        let u2 = BindingUpdate<SettingsFormMachine.State>.set(\.name, to: "Alice")
        let u3 = BindingUpdate<SettingsFormMachine.State>.set(\.name, to: "Bob")
        let u4 = BindingUpdate<SettingsFormMachine.State>.set(\.notificationsEnabled, to: true)

        #expect(u1 == u2)
        #expect(u1.hashValue == u2.hashValue)
        #expect(u1 != u3)
        #expect(u1 != u4)
        #expect(u1.targets(\.name))
        #expect(!u1.targets(\.notificationsEnabled))
        #expect(u1.description.contains("Alice"))

        let proof = SettingsFormMachine().verify {
            allow(.binding(.set(\.name, to: "Alice"))).upTo(1)
            allow(.binding(.set(\.notificationsEnabled, to: true))).upTo(1)
            allow(.bumpBadge).upTo(1)

            neverDecreases(\.badgeCount)
            mustReach("name and notifications set", \.name == "Alice" && \.notificationsEnabled)
            requireFullCoverage()
        }
        #expect(proof.passed, "\(proof.report)")

        let vm = ViewModel(SettingsFormMachine())
        #if canImport(SwiftUI)
            let nameBinding = vm.binding(\.name, via: SettingsFormMachine.Intent.binding)
            nameBinding.wrappedValue = "Min"
            #expect(vm.name == "Min")

            let scoped = vm.scope(state: \.self, intent: { $0 })
            let toggleBinding = scoped.binding(\.notificationsEnabled, via: SettingsFormMachine.Intent.binding)
            toggleBinding.wrappedValue = true
            #expect(vm.notificationsEnabled)
        #else
            vm.send(.binding(.set(\.name, to: "Min")))
            #expect(vm.name == "Min")
        #endif
    }

    @Test("StateSlice deduplicates updates so unrelated field changes do not mutate slice")
    @MainActor
    func stateSliceDeduplication() {
        let vm = ViewModel(SettingsFormMachine())
        let nameSlice = vm.slice(\.name)
        let scoped = vm.scope(state: \.self, intent: { $0 })
        let badgeSlice = scoped.slice(\.badgeCount)

        #expect(nameSlice.value.isEmpty)
        #expect(badgeSlice.value == 0)

        vm.send(.bumpBadge)
        #expect(nameSlice.value.isEmpty)
        #expect(badgeSlice.value == 1)

        vm.send(.binding(.set(\.name, to: "Updated")))
        #expect(nameSlice.value == "Updated")
        #expect(badgeSlice.value == 1)
    }
}
