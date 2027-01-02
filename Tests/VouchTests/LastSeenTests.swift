import Observation
import Testing
import Vouch

/// An equal copy of a list is put in the place of the one there, as when a list is read again. What observes it must
/// not compare the two in full from then on.
@Suite("Observers and equal copies")
@MainActor
struct LastSeenTests {
    /// How often two items were compared.
    private final class Tally: @unchecked Sendable {
        var count = 0
    }

    private struct Item: Hashable, Sendable {
        let id: Int
        @ProofIgnored var detail: String
        let tally: Tally

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.tally.count += 1
            return lhs.id == rhs.id
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(id)
        }
    }

    private struct Row: Hashable, Identifiable, Sendable {
        let id: Int
        var items: [Item]
    }

    private struct Child: Hashable, Sendable {
        var items: [Item]
        var row: Row
        var shownRow: Row?
    }

    private struct ReloadingMachine: StateMachine {
        struct State: Hashable, Sendable {
            var child: Child
            var items: [Item]
            var path: NavigationPathState<Row>
            var rows: IdentifiedList<Row>
            var shownRow: Row?
            var ticks = 0

            init(items: [Item], ticks: Int) {
                let row = Row(id: 1, items: items)
                child = Child(items: items, row: row, shownRow: row)
                self.items = items
                path = NavigationPathState([row])
                rows = [row]
                shownRow = row
                self.ticks = ticks
            }
        }

        enum Intent: Hashable, Sendable {
            /// Puts items with these ids and this detail everywhere, in lists of their own.
            case load(ids: [Int], detail: ProofIgnored<String>)
            case tick
        }

        let initialState: State
        let tally: Tally

        init(tally: Tally) {
            self.tally = tally
            initialState = State(items: Self.items(ids: [1, 2], detail: "a", tally: tally), ticks: 0)
        }

        static func items(ids: [Int], detail: String, tally: Tally) -> [Item] {
            ids.map { Item(id: $0, detail: detail, tally: tally) }
        }

        func reduce(_ state: inout State, intent: Intent) -> [Never] {
            switch intent {
            case .load(let ids, let detail):
                let path = state.path
                state = State(
                    items: Self.items(ids: ids, detail: detail.wrappedValue, tally: tally), ticks: state.ticks + 1
                )
                // The same element of the stack, with other items.
                let row = state.child.row
                state.path = path
                for id in path.ids {
                    state.path[id: id] = row
                }
            case .tick:
                state.ticks += 1
            }
            return []
        }
    }

    enum Reader: CaseIterable, Sendable {
        case childSlice
        case element
        case field
        case grandchild
        case presented
        case presentedInChild
        case slice
        case stackElement
    }

    private typealias Model = ViewModel<ReloadingMachine>

    /// Counts what `reader` is told of.
    private final class Deliveries: @unchecked Sendable {
        var count = 0
        var token: ObservationToken?
    }

    private static func track(model: Model, deliveries: Deliveries) {
        withObservationTracking {
            _ = model.items
        } onChange: {
            MainActor.assumeIsolated {
                deliveries.count += 1
                track(model: model, deliveries: deliveries)
            }
        }
    }

    private static func observe(reader: Reader, model: Model) throws -> Deliveries {
        let deliveries = Deliveries()
        let row: @MainActor @Sendable (Row) -> Void = { _ in deliveries.count += 1 }
        let items: @MainActor @Sendable ([Item]) -> Void = { _ in deliveries.count += 1 }
        let child = model.scope(state: \.child) { (intent: ReloadingMachine.Intent) in intent }
        switch reader {
        case .childSlice:
            deliveries.token = child.observe(\.items, deliverInitial: false, items)
        case .element:
            let element = try #require(model.scopeElement(id: 1, in: \.rows) { _, intent in intent })
            deliveries.token = element.observe(deliverInitial: false, row)
        case .field:
            track(model: model, deliveries: deliveries)
        case .grandchild:
            deliveries.token = child.scope(state: \.row) { (intent: ReloadingMachine.Intent) in intent }
                .observe(deliverInitial: false, row)
        case .presented:
            let presented = try #require(
                model.scopeIfPresent(state: \.shownRow) { (intent: ReloadingMachine.Intent) in intent }
            )
            deliveries.token = presented.observe(deliverInitial: false, row)
        case .presentedInChild:
            let presented = try #require(
                child.scopeIfPresent(state: \.shownRow) { (intent: ReloadingMachine.Intent) in intent }
            )
            deliveries.token = presented.observe(deliverInitial: false, row)
        case .slice:
            deliveries.token = model.observe(\.items, deliverInitial: false, items)
        case .stackElement:
            let id = try #require(model.path.ids.first)
            let element = try #require(model.scopeStackElement(id: id, in: \.path) { _, intent in intent })
            deliveries.token = element.observe(deliverInitial: false, row)
        }
        return deliveries
    }

    @Test("An equal copy is compared once, and what changes after it is still told", arguments: Reader.allCases)
    func equalCopies(reader: Reader) throws {
        let tally = Tally()
        let model = Model(ReloadingMachine(tally: tally))
        let deliveries = try Self.observe(reader: reader, model: model)

        model.send(.load(ids: [1, 2], detail: ProofIgnored("a")))
        #expect(tally.count > 0, "the copy has to be compared as it comes")
        tally.count = 0
        for _ in 0..<3 {
            model.send(.tick)
        }
        #expect(tally.count == 0, "nothing was put in its place since")
        #expect(deliveries.count == 0)

        model.send(.load(ids: [1, 2], detail: ProofIgnored("b")))
        #expect(deliveries.count == 1, "== does not see the detail, and it is told all the same")
        model.send(.load(ids: [1, 3], detail: ProofIgnored("b")))
        #expect(deliveries.count == 2)
        model.send(.tick)
        #expect(deliveries.count == 2)
    }
}
