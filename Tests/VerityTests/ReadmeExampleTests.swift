import Testing
import Verity
import VerityTesting

/// The machine from README "How a proof is generated from your code". Keep the two in sync.
private struct ReadmeFeedMachine: StateMachine {
    enum Phase: Hashable, Sendable {
        case idle, loading, loaded, failed
    }

    struct State: Hashable, Sendable {
        var phase = Phase.idle
    }

    enum Intent: Hashable, Sendable {
        case refresh, loaded, failed
    }

    typealias Work = AsyncWork<String, Intent>
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .refresh:
            state.phase = .loading
            return [.throwing("fetch", onSuccess: .loaded, onFailure: .failed)]
        case .loaded:
            state.phase = .loaded
            return []
        case .failed:
            state.phase = .failed
            return []
        }
    }
}

@Suite("README examples")
struct ReadmeExampleTests {
    @Test("The README walkthrough machine produces exactly the four snapshots the README draws")
    func walkthroughGraphMatchesReadme() {
        let result = ReadmeFeedMachine().verify {
            allow(.refresh).unless(\.phase == .loading).upTo(1)
            whenever(\.phase == .loading).mustEventually("loading settles", \.phase != .loading)
            mustReach("loaded", \.phase == .loaded)
            mustReach("failed", \.phase == .failed)
            requireFullCoverage()
        }
        #expect(result.passed, "\(result.report)")
        #expect(result.isExhaustive)
        #expect(result.statistics.distinctStates == 4)
        #expect(result.statistics.transitionsExplored == 3)
    }
}
