import Foundation
import Testing
import Vouch

@Suite("PresentationDiff Fast-Path & Cache Soundness")
struct PresentationDiffSoundnessTests {
    private struct LeafItem: Equatable, Hashable, Sendable {
        let id: Int
        let title: String
        let createdAt: Date
    }

    private struct WrappedPayload: Equatable, Hashable, Sendable {
        @ProofIgnored var detail: String
    }

    private enum ModeWithIgnored: Equatable, Hashable, Sendable {
        case idle
        case active(ProofIgnored<String>)
    }

    private struct ContiguousMachine: StateMachine {
        struct State: Hashable, Sendable {
            var items: ContiguousArray<WrappedPayload> = []
        }

        enum Intent: Hashable, Sendable {
            case noop
            case push(ProofIgnored<String>)
            case mutateFirst(ProofIgnored<String>)
        }

        let initialState = State()

        func reduce(_ state: inout State, intent: Intent) -> [Never] {
            switch intent {
            case .noop: break
            case .push(let text): state.items.append(WrappedPayload(detail: text.wrappedValue))
            case .mutateFirst(let text): state.items[0] = WrappedPayload(detail: text.wrappedValue)
            }
            return []
        }
    }

    private struct Selection: Hashable, @unchecked Sendable {
        var base: AnyHashable
    }

    private struct ErasedSelectionMachine: StateMachine {
        struct State: Hashable, Sendable {
            var selection = Selection(base: 0)
        }

        enum Intent: Hashable, Sendable {
            case selectPlain
            case select(ProofIgnored<String>)
        }

        let initialState = State()

        func reduce(_ state: inout State, intent: Intent) -> [Never] {
            switch intent {
            case .selectPlain: state.selection = Selection(base: 1)
            case .select(let text): state.selection = Selection(base: WrappedPayload(detail: text.wrappedValue))
            }
            return []
        }
    }

    private protocol Row: Sendable {
        var key: Int { get }
    }

    private struct PlainRow: Row {
        let key: Int
    }

    private struct DetailRow: Row {
        let key: Int
        @ProofIgnored var detail: String
    }

    private struct ExistentialRowsMachine: StateMachine {
        /// Equal when the keys match, so a changed `detail` is visible only to the presentation walk.
        struct State: Hashable, Sendable {
            var rows: [any Row] = [PlainRow(key: 0), DetailRow(key: 1, detail: "v1")]

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.rows.map(\.key) == rhs.rows.map(\.key)
            }

            func hash(into hasher: inout Hasher) {
                hasher.combine(rows.map(\.key))
            }
        }

        enum Intent: Hashable, Sendable {
            case noop
            case setDetail(ProofIgnored<String>)
        }

        let initialState = State()

        func reduce(_ state: inout State, intent: Intent) -> [Never] {
            switch intent {
            case .noop: break
            case .setDetail(let text): state.rows[1] = DetailRow(key: 1, detail: text.wrappedValue)
            }
            return []
        }
    }

    private struct DeferredOptionalMachine: StateMachine {
        struct State: Hashable, Sendable {
            var item: WrappedPayload?
        }

        enum Intent: Hashable, Sendable {
            case noop
            case set(ProofIgnored<String>)
        }

        let initialState = State()

        func reduce(_ state: inout State, intent: Intent) -> [Never] {
            switch intent {
            case .noop: break
            case .set(let text): state.item = WrappedPayload(detail: text.wrappedValue)
            }
            return []
        }
    }

    private struct DeferredArrayMachine: StateMachine {
        struct State: Hashable, Sendable {
            var items: [WrappedPayload] = []
        }

        enum Intent: Hashable, Sendable {
            case noop
            case push(ProofIgnored<String>)
            case mutateFirst(ProofIgnored<String>)
        }

        let initialState = State()

        func reduce(_ state: inout State, intent: Intent) -> [Never] {
            switch intent {
            case .noop: break
            case .push(let text): state.items.append(WrappedPayload(detail: text.wrappedValue))
            case .mutateFirst(let text): state.items[0] = WrappedPayload(detail: text.wrappedValue)
            }
            return []
        }
    }

    private struct EnumPayloadMachine: StateMachine {
        struct State: Hashable, Sendable {
            var mode: ModeWithIgnored = .idle
        }

        enum Intent: Hashable, Sendable {
            case noop
            case activate(ProofIgnored<String>)
        }

        let initialState = State()

        func reduce(_ state: inout State, intent: Intent) -> [Never] {
            switch intent {
            case .noop: break
            case .activate(let text): state.mode = .active(text)
            }
            return []
        }
    }

    private struct SharedBoxMachine: StateMachine {
        struct State: Hashable, Sendable {
            var leaves: [LeafItem]
            @SharedValue var counter: Int

            init(leaves: [LeafItem], box: SharedBox<Int>) {
                self.leaves = leaves
                _counter = SharedValue(box: box)
            }
        }

        enum Intent: Hashable, Sendable {
            case noop
        }

        let initialState: State

        init(box: SharedBox<Int>) {
            initialState = State(
                leaves: (0..<20).map { LeafItem(id: $0, title: "L\($0)", createdAt: Date(timeIntervalSince1970: 0)) },
                box: box
            )
        }

        func reduce(_ state: inout State, intent: Intent) -> [Never] {
            []
        }
    }

    /// Values that a cast to a protocol would look inside of, so one of a type says nothing about the next.
    private struct NestedOptionalsMachine: StateMachine {
        struct State: Hashable, Sendable {
            var deep: WrappedPayload??
            var erased: Selection?
            var list: [WrappedPayload?] = [nil]
        }

        enum Intent: Hashable, Sendable {
            case noop
            case setDeep(ProofIgnored<String>)
            case setErased(ProofIgnored<String>)
            case setErasedPlain
            case setListed(ProofIgnored<String>)
        }

        let initialState = State()

        func reduce(_ state: inout State, intent: Intent) -> [Never] {
            switch intent {
            case .noop: break
            case .setDeep(let text): state.deep = .some(.some(WrappedPayload(detail: text.wrappedValue)))
            case .setErased(let text): state.erased = Selection(base: [WrappedPayload(detail: text.wrappedValue)])
            case .setErasedPlain: state.erased = Selection(base: 1)
            case .setListed(let text): state.list[0] = WrappedPayload(detail: text.wrappedValue)
            }
            return []
        }
    }

    /// A payload that cannot be compared, in an optional.
    private struct IncomparablePayloadMachine: StateMachine {
        struct State: Hashable, Sendable {
            @ProofIgnored var rows: [any Row]?
        }

        enum Intent: Hashable, Sendable {
            case noop
            case setRow(ProofIgnored<Int>)
        }

        let initialState = State(rows: nil)

        func reduce(_ state: inout State, intent: Intent) -> [Never] {
            switch intent {
            case .noop: break
            case .setRow(let key): state.rows = [PlainRow(key: key.wrappedValue)]
            }
            return []
        }
    }

    @Test("Nil optional becoming populated with ProofIgnored is never skipped by wrapper-free cache")
    @MainActor
    func deferredOptionalWithProofIgnored() {
        let vm = ViewModel(DeferredOptionalMachine())
        var observed: [String?] = []
        let token = vm.observe(\.item) { observed.append($0?.detail) }
        defer { token.cancel() }

        // First dispatch while `item == nil` (must stay indeterminate, NOT cache State as wrapper-free).
        vm.send(.noop)
        vm.send(.set("first"))
        vm.send(.set("second"))

        #expect(observed == [nil, "first", "second"])
    }

    @Test("Empty array later populated with ProofIgnored elements still notifies on in-place ProofIgnored edits")
    @MainActor
    func deferredArrayWithProofIgnored() {
        let vm = ViewModel(DeferredArrayMachine())
        var observed: [[String]] = []
        let token = vm.observe(\.items) { observed.append($0.map(\.detail)) }
        defer { token.cancel() }

        // Dispatch while `items == []` (must NOT poison cache).
        vm.send(.noop)
        vm.send(.push("v1"))
        vm.send(.mutateFirst("v2"))
        vm.send(.mutateFirst("v2")) // unchanged -> deduplicated
        vm.send(.mutateFirst("v3"))

        #expect(observed == [[], ["v1"], ["v2"], ["v3"]])
    }

    @Test("Enum starting in payload-free case still detects ProofIgnored changes in payload case")
    @MainActor
    func enumPayloadWithProofIgnored() {
        let vm = ViewModel(EnumPayloadMachine())
        var observed: [String] = []
        let token = vm.observe(\.mode) { mode in
            switch mode {
            case .idle: observed.append("idle")
            case .active(let text): observed.append(text.wrappedValue)
            }
        }
        defer { token.cancel() }

        vm.send(.noop)
        vm.send(.activate("alpha"))
        vm.send(.activate("beta"))
        vm.send(.activate("beta")) // unchanged -> deduplicated
        vm.send(.activate("gamma"))

        #expect(observed == ["idle", "alpha", "beta", "gamma"])
    }

    @Test("External SharedBox mutation still notifies observers alongside cached wrapper-free leaf arrays")
    @MainActor
    func sharedBoxAlongsideWrapperFreeArray() async {
        let box = SharedBox(wrappedValue: 0)
        let vm = ViewModel(SharedBoxMachine(box: box))
        var seen: [Int] = []
        let token = vm.observe { state in seen.append(state.counter) }
        defer { token.cancel() }

        vm.send(.noop)
        box.value = 1
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        box.value = 2
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))

        #expect(seen.contains(0))
        #expect(seen.contains(1))
        #expect(seen.contains(2))
    }

    @Test("A collection type without a fast path is never cached as wrapper-free while it is empty")
    @MainActor
    func contiguousArrayStartingEmpty() {
        let vm = ViewModel(ContiguousMachine())
        var observed: [[String]] = []
        let token = vm.observe(\.items) { observed.append($0.map(\.detail)) }
        defer { token.cancel() }

        vm.send(.noop)
        vm.send(.push("v1"))
        vm.send(.mutateFirst("v2"))
        vm.send(.mutateFirst("v3"))

        #expect(observed == [[], ["v1"], ["v2"], ["v3"]])
    }

    @Test("A type-erased field is not classified from the first payload it happens to hold")
    @MainActor
    func anyHashableFieldChangingPayloadType() {
        let vm = ViewModel(ErasedSelectionMachine())
        var observed: [String] = []
        let token = vm.observe(\.selection) { selection in
            observed.append((selection.base.base as? WrappedPayload)?.detail ?? "plain")
        }
        defer { token.cancel() }

        // Two equal plain selections in a row make the walk classify the field while it is wrapper-free.
        vm.send(.selectPlain)
        vm.send(.selectPlain)
        vm.send(.select("a"))
        vm.send(.select("b"))
        vm.send(.select("c"))

        #expect(observed == ["plain", "plain", "a", "b", "c"])
    }

    @Test("An array of existentials is not classified from its first element")
    @MainActor
    func existentialArrayWithMixedElements() {
        let vm = ViewModel(ExistentialRowsMachine())
        var observed: [String] = []
        let token = vm.observe(\.self) { state in
            observed.append((state.rows[1] as? DetailRow)?.detail ?? "?")
        }
        defer { token.cancel() }

        vm.send(.noop)
        vm.send(.setDetail("v2"))
        vm.send(.setDetail("v3"))

        #expect(observed == ["v1", "v2", "v3"])
    }

    @Test("Optionals in optionals, in a list and round an erased value are looked into each time")
    @MainActor
    func nestedOptionals() {
        let vm = ViewModel(NestedOptionalsMachine())
        var observed: [String] = []
        let token = vm.observe(\.self) { state in
            let erased = (state.erased?.base.base as? [WrappedPayload])?.first?.detail
            observed.append([state.deep??.detail, erased, state.list[0]?.detail].map { $0 ?? "-" }.joined())
        }
        defer { token.cancel() }

        vm.send(.noop)
        vm.send(.setDeep("a"))
        vm.send(.setDeep("b"))
        vm.send(.setErasedPlain)
        vm.send(.setErasedPlain) // unchanged -> deduplicated
        vm.send(.setErased("c"))
        vm.send(.setErased("d"))
        vm.send(.setListed("e"))
        vm.send(.setListed("f"))
        vm.send(.setListed("f")) // unchanged -> deduplicated

        #expect(observed == ["---", "a--", "b--", "b--", "bc-", "bd-", "bde", "bdf"])
    }

    @Test("An optional payload that cannot be compared is unchanged for as long as it is the same one")
    @MainActor
    func incomparableOptionalPayload() {
        let vm = ViewModel(IncomparablePayloadMachine())
        var observed: [Int?] = []
        let token = vm.observe(\.self) { observed.append($0.rows?.first?.key) }
        defer { token.cancel() }

        vm.send(.noop) // still nil -> deduplicated
        vm.send(.setRow(1))
        vm.send(.noop) // the same storage -> deduplicated
        vm.send(.setRow(2))

        #expect(observed == [nil, 1, 2])
    }
}
