import Testing
import Verity
import VerityMacros
import VerityTesting

private struct DetailMachine: StateMachine {
    struct State: Identifiable, Hashable, Sendable {
        let id: Int
        var title: String
        var count: Int = 0
    }

    enum Intent: Hashable, Sendable {
        case increment
    }

    typealias Work = Never
    let initialState = State(id: 0, title: "")

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .increment:
            state.count += 1
            return []
        }
    }
}

@CaseLenses
private enum SampleDestination: Hashable, Sendable {
    case empty
    case detail(DetailMachine.State)
    case labeled(tag: String)
    case keyed(id: Int, DetailMachine.Intent)
}

@CaseLenses
private enum TrickyCases: Hashable, Sendable {
    case `default`
    case `switch`(Int)
    case pair(left: Int, String)
}

@Suite("VerityMacros (@CaseLenses)")
struct CaseLensesMacroTests {
    @Test("@CaseLenses synthesizes lenses for single, labeled, and multi-payload cases plus is<Case> predicates")
    func caseLensesSynthesis() {
        let empty = SampleDestination.empty
        #expect(empty.isEmpty)
        #expect(!empty.isDetail)
        #expect(SampleDestination.detailLens.extract(empty) == nil)

        let detail = DetailMachine.State(id: 7, title: "Hello")
        let embedded = SampleDestination.detailLens.embed(detail)
        #expect(embedded.isDetail)
        #expect(!embedded.isEmpty)
        #expect(SampleDestination.detailLens.extract(embedded) == detail)

        let labeled = SampleDestination.labeledLens.embed("v1")
        #expect(labeled.isLabeled)
        #expect(SampleDestination.labeledLens.extract(labeled) == "v1")

        let keyed = SampleDestination.keyedLens.embed((42, .increment))
        #expect(keyed.isKeyed)
        let extracted = SampleDestination.keyedLens.extract(keyed)
        #expect(extracted?.0 == 42)
        #expect(extracted?.1 == .increment)
    }

    @Test("@CaseLenses plugs directly into IfCase and zero-$0 KeyPath predicates")
    func caseLensesInComposeAndProof() {
        @CaseLenses
        enum ParentIntent: Hashable, Sendable {
            case open
            case close
            case detail(DetailMachine.Intent)
        }

        struct ParentState: Hashable, Sendable {
            var destination: SampleDestination = .empty
        }

        let machine = Compose<ParentState, ParentIntent, Never>(initialState: ParentState()) {
            Reduce { state, intent in
                switch intent {
                case .open:
                    state.destination = .detail(DetailMachine.State(id: 1, title: "A"))
                    return []
                case .close:
                    state.destination = .empty
                    return []
                case .detail:
                    return []
                }
            }
            IfCase(
                state: \.destination,
                case: SampleDestination.detailLens,
                intent: ParentIntent.detailLens,
                work: CaseLens<Never, Never>.identity,
                DetailMachine()
            )
        }

        let proof = machine.verify {
            allow(.open).when(\.destination.isEmpty).upTo(1)
            allow(.detail(.increment)).when(\.destination.isDetail).upTo(2)
            allow(.close).when(\.destination.isDetail).upTo(1)

            mustReach("opened detail", \.destination.isDetail)
            mustReach("closed back to empty", \.destination.isEmpty)
            requireFullCoverage()
        }
        #expect(proof.passed, "\(proof.report)")
    }

    @Test("@CaseLenses handles backticked case names and mixed labeled/unlabeled payloads")
    func backtickedCaseNames() {
        #expect(TrickyCases.default.isDefault)
        #expect(!TrickyCases.default.isSwitch)

        let switched = TrickyCases.switchLens.embed(4)
        #expect(switched == .switch(4))
        #expect(switched.isSwitch)
        #expect(TrickyCases.switchLens.extract(switched) == 4)
        #expect(TrickyCases.switchLens.extract(.default) == nil)

        let pair = TrickyCases.pairLens.embed((1, "one"))
        #expect(pair == .pair(left: 1, "one"))
        #expect(TrickyCases.pairLens.extract(pair)?.0 == 1)
        #expect(TrickyCases.pairLens.extract(pair)?.1 == "one")
    }
}
