import Foundation
import Testing
import Verity
import VerityTesting

// MARK: - Test Child Machines

private struct EditorChild: StateMachine {
    struct State: Hashable, Sendable {
        var draft: String = ""
        var isSaving: Bool = false
        var savedCount: Int = 0
    }

    enum Intent: Hashable, Sendable {
        case edit(String)
        case save
        case saveCompleted
    }

    enum Work: Hashable, Sendable {
        case saveDraft
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .edit(let text):
            state.draft = text
            return []
        case .save:
            guard !state.isSaving else { return [] }
            state.isSaving = true
            return [.saveDraft]
        case .saveCompleted:
            guard state.isSaving else { return [] }
            state.isSaving = false
            state.savedCount += 1
            return []
        }
    }

    func outcomes(of work: Work) -> [Intent] {
        switch work {
        case .saveDraft: [.saveCompleted]
        }
    }

    var invariants: [Invariant<State>] {
        [Invariant("savedCountNonNegative") { $0.savedCount >= 0 }]
    }
}

private struct RowChild: StateMachine {
    struct State: Identifiable, Hashable, Sendable {
        let id: Int
        var isRefreshing: Bool = false
        var refreshes: Int = 0
    }

    enum Intent: Hashable, Sendable {
        case refresh
        case refreshed
    }

    enum Work: Hashable, Sendable {
        case fetchRow
    }

    let initialState = State(id: 0)

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .refresh:
            guard !state.isRefreshing else { return [] }
            state.isRefreshing = true
            return [.fetchRow]
        case .refreshed:
            guard state.isRefreshing else { return [] }
            state.isRefreshing = false
            state.refreshes += 1
            return []
        }
    }

    func outcomes(of work: Work) -> [Intent] {
        switch work {
        case .fetchRow: [.refreshed]
        }
    }

    var invariants: [Invariant<State>] {
        [Invariant("refreshesNonNegative") { $0.refreshes >= 0 }]
    }
}

// MARK: - Suite

@Suite("Dynamic Composition & Navigation (IfPresent, IfCase, ForEachChild, ForEachStack)")
struct DynamicCompositionTests {
    @Test("IdentifiedList preserves order, supports O(1) ID lookup/mutation, and deterministic hashing")
    func identifiedListOperations() {
        struct Item: Identifiable, Hashable, Sendable {
            let id: Int
            var title: String
        }

        var list: IdentifiedList<Item> = [Item(id: 1, title: "A"), Item(id: 2, title: "B")]
        #expect(list.count == 2)
        #expect(!list.isEmpty)
        #expect(list[0] == Item(id: 1, title: "A"))
        #expect(list[id: 2]?.title == "B")
        #expect(list.contains(id: 1))
        #expect(!list.contains(id: 99))

        // In-place update via updateOrAppend
        let old = list.updateOrAppend(Item(id: 2, title: "B2"))
        #expect(old?.title == "B")
        #expect(list[id: 2]?.title == "B2")
        #expect(list.ids == [1, 2])

        // Insert new at index 0 and existing ID update
        list.insert(Item(id: 0, title: "Zero"), at: 0)
        list.insert(Item(id: 1, title: "A2"), at: 2)
        #expect(list.ids == [0, 1, 2])
        #expect(list[id: 1]?.title == "A2")

        // Index setter replacing same ID & replacing with different ID
        list[0] = Item(id: 0, title: "Zero2")
        #expect(list[id: 0]?.title == "Zero2")
        list[0] = Item(id: 10, title: "Ten")
        #expect(!list.contains(id: 0))
        #expect(list[id: 10]?.title == "Ten")

        // Subscript[id:] insert & delete
        list[id: 3] = Item(id: 3, title: "Three")
        #expect(list.contains(id: 3))
        list[id: 3] = nil
        #expect(!list.contains(id: 3))

        // remove(id:) and removeAll(where:)
        let removed = list.remove(id: 10)
        #expect(removed?.title == "Ten")
        #expect(list.remove(id: 999) == nil)
        list.removeAll { $0.id == 1 }
        #expect(list.ids == [2])

        // Equality & hashing
        let copy = IdentifiedList([Item(id: 2, title: "B2")])
        #expect(list == copy)
        #expect(list.hashValue == copy.hashValue)
    }

    @Test("NavigationPathState supports push, pop, popFrom, pop(to:), pop(toCount:), and popToRoot")
    func navigationPathStateOperations() {
        var path = NavigationPathState<String>(["Home"])
        #expect(path.count == 1)
        #expect(!path.isEmpty)
        let firstID = path[0].id
        let detailID = path.push("Detail")
        let settingsID = path.push("Settings")
        #expect(firstID < detailID)
        #expect(detailID < settingsID)
        #expect(firstID.description == "#0")
        #expect(path.elements == ["Home", "Detail", "Settings"])
        #expect(path.top?.element == "Settings")
        #expect(path.contains(id: detailID))

        path[id: detailID] = "Detail Updated"
        #expect(path[id: detailID] == "Detail Updated")

        path.pop(to: detailID)
        #expect(path.elements == ["Home", "Detail Updated"])

        let extraID = path.push("Extra")
        path.popFrom(id: detailID)
        #expect(!path.contains(id: extraID))
        #expect(path.elements == ["Home"])

        path.push("A")
        path.push("B")
        path.pop(toCount: 2)
        #expect(path.elements == ["Home", "A"])

        _ = path.pop()
        #expect(path.elements == ["Home"])
        path[id: firstID] = nil
        #expect(path.isEmpty)

        path.push("X")
        path.popToRoot()
        #expect(path.isEmpty)
    }

    @Test("IfPresent formally proves dismiss cancels child work and live ViewModel presentationBinding works")
    @MainActor
    func ifPresentCompositionAndPresentationBinding() async {
        struct ParentState: Hashable, Sendable {
            var editor: EditorChild.State?
            var dismissCount: Int = 0
        }

        enum ParentIntent: Hashable, Sendable {
            case openEditor
            case dismissEditor
            case editor(EditorChild.Intent)
        }

        enum ParentWork: Hashable, Sendable {
            case editor(EditorChild.Work)
        }

        let editorIntentLens = CaseLens<ParentIntent, EditorChild.Intent>(
            embed: ParentIntent.editor,
            extract: { if case .editor(let i) = $0 { i } else { nil } }
        )
        let editorWorkLens = CaseLens<ParentWork, EditorChild.Work>(
            embed: ParentWork.editor,
            extract: { if case .editor(let w) = $0 { w } else { nil } }
        )

        let machine = Compose<ParentState, ParentIntent, ParentWork>(initialState: ParentState()) {
            Reduce { state, intent in
                switch intent {
                case .openEditor:
                    state.editor = EditorChild.State(draft: "init")
                    return []
                case .dismissEditor:
                    state.editor = nil
                    state.dismissCount += 1
                    return []
                case .editor:
                    return []
                }
            }
            IfPresent(state: \.editor, intent: editorIntentLens, work: editorWorkLens, EditorChild())
        }

        // Formal proof: even under cancel races, dismissed editor never mutates or resurrects state!
        let proof = machine.verify {
            allow(.openEditor).when(\.editor == nil).upTo(1)
            allow(.editor(.save)).when(\.editor != nil).upTo(1)
            allow(.dismissEditor).when(\.editor != nil).upTo(1)

            always("dismissed means nil editor") { state in
                state.dismissCount == 0 || state.editor == nil
            }
            mustReach("editor saved") { state in state.editor?.savedCount == 1 }
            mustReach("editor dismissed", \.dismissCount == 1)
            simulateCancelRaces()
            requireFullCoverage()
        }
        #expect(proof.passed, "\(proof.report)")

        // Live ViewModel + presentationBinding + cancellation on dismiss
        let vm = ViewModel(machine) { work, sink in
            switch work {
            case .editor(.saveDraft):
                try? await Task.sleep(for: .milliseconds(30))
                if !Task.isCancelled {
                    await sink(.editor(.saveCompleted))
                }
            }
        }

        #expect(vm.scopeIfPresent(state: \.editor, intent: ParentIntent.editor) == nil)
        vm.send(.openEditor)
        let childVM = vm.scopeIfPresent(state: \.editor, intent: ParentIntent.editor)
        #expect(childVM?.draft == "init")

        childVM?.send(.save)
        #expect(vm.inFlightWork.contains(.editor(.saveDraft)))

        #if canImport(SwiftUI)
            let sheetBinding = vm.presentationBinding(
                state: \.editor,
                intent: ParentIntent.editor,
                onDismiss: .dismissEditor
            )
            #expect(sheetBinding.wrappedValue != nil)
            // Dismissing via binding dispatches .dismissEditor and cancels in-flight work!
            sheetBinding.wrappedValue = nil
        #else
            vm.send(.dismissEditor)
        #endif

        #expect(vm.editor == nil)
        #expect(vm.inFlightWork.isEmpty)
        // Cached state remains safely readable for SwiftUI dismissal transition frames
        #expect(childVM?.draft == "init")
        await vm.waitForWork()
        #expect(vm.editor == nil)
    }

    @Test("IfCase cancels previous enum destination work on case switch and scopes cleanly")
    @MainActor
    func ifCaseDestinationSwitching() {
        enum Destination: Hashable, Sendable {
            case none
            case editor(EditorChild.State)
        }
        struct State: Hashable, Sendable {
            var destination: Destination = .none
            var optionalDestination: Destination?
        }
        enum Intent: Hashable, Sendable {
            case showEditor
            case clear
            case editor(EditorChild.Intent)
        }
        enum Work: Hashable, Sendable {
            case editor(EditorChild.Work)
        }

        let destLens = CaseLens<Destination, EditorChild.State>(
            embed: Destination.editor,
            extract: { if case .editor(let s) = $0 { s } else { nil } }
        )
        let intentLens = CaseLens<Intent, EditorChild.Intent>(
            embed: Intent.editor,
            extract: { if case .editor(let i) = $0 { i } else { nil } }
        )
        let workLens = CaseLens<Work, EditorChild.Work>(
            embed: Work.editor,
            extract: { if case .editor(let w) = $0 { w } else { nil } }
        )

        let machine = Compose<State, Intent, Work>(initialState: State()) {
            Reduce { state, intent in
                switch intent {
                case .showEditor:
                    state.destination = .editor(EditorChild.State(draft: "case"))
                    state.optionalDestination = .editor(EditorChild.State(draft: "opt"))
                    return []
                case .clear:
                    state.destination = .none
                    state.optionalDestination = nil
                    return []
                case .editor:
                    return []
                }
            }
            IfCase(state: \.destination, case: destLens, intent: intentLens, work: workLens, EditorChild())
            IfCase(state: \.optionalDestination, case: destLens, intent: intentLens, work: workLens, EditorChild())
        }

        let proof = machine.verify {
            allow(.showEditor).when(\.destination == .none).upTo(1)
            allow(.editor(.save)).when(\.destination != .none).upTo(1)
            allow(.clear).when(\.destination != .none).upTo(1)
            mustReach("returned to none", \.destination == .none)
            simulateCancelRaces()
            requireFullCoverage()
        }
        #expect(proof.passed, "\(proof.report)")

        let vm = ViewModel(machine) { _, _ in }
        #expect(vm.scopeIfCase(state: \.destination, case: destLens, intent: Intent.editor) == nil)
        vm.send(.showEditor)
        let scoped = vm.scopeIfCase(state: \.destination, case: destLens, intent: Intent.editor)
        #expect(scoped?.draft == "case")
        scoped?.send(.edit("updated"))
        #expect(scoped?.draft == "updated")
        vm.send(.clear)
        #expect(vm.scopeIfCase(state: \.destination, case: destLens, intent: Intent.editor) == nil)
    }

    @Test("ForEachChild routes keyed intents, cancels removed row work only, and scopes per element")
    @MainActor
    func forEachChildComposition() async {
        struct State: Hashable, Sendable {
            var rows: IdentifiedList<RowChild.State> = [RowChild.State(id: 1), RowChild.State(id: 2)]
        }
        enum Intent: Hashable, Sendable {
            case row(id: Int, RowChild.Intent)
            case removeRow(Int)
        }
        enum Work: Hashable, Sendable {
            case row(id: Int, RowChild.Work)
        }

        let intentLens = CaseLens<Intent, (Int, RowChild.Intent)>(
            embed: { Intent.row(id: $0.0, $0.1) },
            extract: { if case .row(let id, let i) = $0 { (id, i) } else { nil } }
        )
        let workLens = CaseLens<Work, (Int, RowChild.Work)>(
            embed: { Work.row(id: $0.0, $0.1) },
            extract: { if case .row(let id, let w) = $0 { (id, w) } else { nil } }
        )

        let machine = Compose<State, Intent, Work>(initialState: State()) {
            Reduce { state, intent in
                if case .removeRow(let id) = intent {
                    state.rows.remove(id: id)
                }
                return []
            }
            ForEachChild(state: \.rows, intent: intentLens, work: workLens, RowChild())
        }

        let proof = machine.verify {
            allow(.row(id: 1, .refresh)).upTo(1)
            allow(.row(id: 2, .refresh)).upTo(1)
            allow(.removeRow(1)).upTo(1)

            mustReach("row 2 finished refreshing") { state in
                state.rows[id: 2]?.refreshes == 1
            }
            simulateCancelRaces()
            requireFullCoverage()
        }
        #expect(proof.passed, "\(proof.report)")

        let vm = ViewModel(machine) { work, sink in
            if case .row(let id, .fetchRow) = work {
                try? await Task.sleep(for: .milliseconds(25))
                if !Task.isCancelled {
                    await sink(.row(id: id, .refreshed))
                }
            }
        }

        let rowVMs = vm.scopeForEach(state: \.rows, intent: { Intent.row(id: $0, $1) })
        #expect(rowVMs.count == 2)
        rowVMs[0].viewModel.send(.refresh)
        rowVMs[1].viewModel.send(.refresh)
        #expect(vm.inFlightWork.count == 2)

        // Removing row 1 cancels row 1's work while row 2 completes normally!
        vm.send(.removeRow(1))
        #expect(!vm.inFlightWork.contains(.row(id: 1, .fetchRow)))
        #expect(vm.inFlightWork.contains(.row(id: 2, .fetchRow)))

        await vm.waitForWork()
        #expect(vm.rows[id: 1] == nil)
        #expect(vm.rows[id: 2]?.refreshes == 1)
    }

    @Test("ForEachStack proves pop cancels popped screen work and bridges NavigationStack path binding")
    @MainActor
    func forEachStackNavigation() async throws {
        struct State: Hashable, Sendable {
            var path = NavigationPathState<EditorChild.State>()
        }
        enum Intent: Hashable, Sendable {
            case path(StackIntent<EditorChild.State, EditorChild.Intent>)
        }
        enum Work: Hashable, Sendable {
            case path(StackElementID, EditorChild.Work)
        }

        let stackIntentLens = CaseLens<Intent, StackIntent<EditorChild.State, EditorChild.Intent>>(
            embed: Intent.path,
            extract: { if case .path(let s) = $0 { s } else { nil } }
        )
        let stackWorkLens = CaseLens<Work, (StackElementID, EditorChild.Work)>(
            embed: { Work.path($0.0, $0.1) },
            extract: { if case .path(let id, let w) = $0 { (id, w) } else { nil } }
        )

        let machine = Compose<State, Intent, Work>(initialState: State()) {
            ForEachStack(state: \.path, intent: stackIntentLens, work: stackWorkLens, EditorChild())
        }

        let proof = machine.verify {
            allow(.path(.push(EditorChild.State(draft: "detail")))).when(\.path.isEmpty).upTo(1)
            allowIntents { state in
                guard let top = state.path.top else { return [] }
                return [.path(.element(id: top.id, intent: .save))]
            }.upTo(1)
            allow(.path(.pop)).when(!\.path.isEmpty).upTo(1)

            mustReach("saved on stack") { state in state.path.top?.element.savedCount == 1 }
            mustReach("returned to empty stack", \.path.isEmpty)
            simulateCancelRaces()
        }
        #expect(proof.passed, "\(proof.report)")

        let vm = ViewModel(machine) { work, sink in
            if case .path(let id, .saveDraft) = work {
                try? await Task.sleep(for: .milliseconds(30))
                if !Task.isCancelled {
                    await sink(.path(.element(id: id, intent: .saveCompleted)))
                }
            }
        }

        vm.send(.path(.push(EditorChild.State(draft: "one"))))
        vm.send(.path(.push(EditorChild.State(draft: "two"))))
        let topID = try #require(vm.path.top?.id)
        let topVM = try #require(
            vm.scopeStackElement(id: topID, in: \.path) { id, intent in
                .path(.element(id: id, intent: intent))
            }
        )
        topVM.send(.save)
        #expect(vm.inFlightWork.contains(.path(topID, .saveDraft)))

        #if canImport(SwiftUI)
            let pathBinding = vm.stackPathBinding(state: \.path) { count in
                .path(.popToCount(count))
            }
            #expect(pathBinding.wrappedValue.count == 2)
            pathBinding.wrappedValue.removeLast()
        #else
            vm.send(.path(.pop))
        #endif

        #expect(vm.path.count == 1)
        #expect(vm.inFlightWork.isEmpty)
        await vm.waitForWork()
    }

    @Test("Sync IfPresent (Work == Never) and child observe/cancel forwarding on dynamic scopes")
    @MainActor
    func syncIfPresentAndDynamicScopeObservation() {
        struct CounterChild: StateMachine {
            struct State: Hashable, Sendable { var count = 0 }
            enum Intent: Hashable, Sendable { case inc }
            typealias Work = Never
            let initialState = State()
            func reduce(_ state: inout State, intent: Intent) -> [Work] {
                if intent == .inc { state.count += 1 }
                return []
            }

            var invariants: [Invariant<State>] {
                [Invariant("nonNegative") { $0.count >= 0 }]
            }

            func userIntents(in state: State) -> [Intent] {
                [.inc]
            }
        }
        struct ParentState: Hashable, Sendable {
            var child: CounterChild.State?
        }
        enum ParentIntent: Hashable, Sendable {
            case open, close
            case child(CounterChild.Intent)
        }
        let childLens = CaseLens<ParentIntent, CounterChild.Intent>(
            embed: ParentIntent.child,
            extract: { if case .child(let i) = $0 { i } else { nil } }
        )
        let machine = Compose<ParentState, ParentIntent, Never>(initialState: ParentState()) {
            Reduce { state, intent in
                switch intent {
                case .open: state.child = CounterChild.State()
                case .close: state.child = nil
                case .child: break
                }
                return []
            }
            IfPresent(state: \.child, intent: childLens, CounterChild())
        }

        let vm = ViewModel(machine)
        vm.send(.open)
        var observed: [Int] = []
        let scoped = vm.scopeIfPresent(state: \.child, intent: ParentIntent.child)
        let token = scoped?.observe(deliverInitial: true) { observed.append($0.count) }
        scoped?.send(.inc)
        scoped?.cancel(.inc)
        vm.send(.close)
        token?.cancel()
        #expect(observed == [0, 1])
        #expect(machine.userIntents(in: ParentState(child: CounterChild.State())).contains(.child(.inc)))
        #expect(machine.invariants.count == 1)
    }
}
