import Testing
import Vouch
import VouchTesting

@Suite("Work that a Reduce block starts")
struct ReduceBlockTests {
    @Test("What a block of a composition starts can finish")
    @MainActor
    func workOfReduceBlock() async {
        typealias Work = AsyncWork<String, Int>
        let machine = Compose<Int, Int, Work>(initialState: 0) {
            Reduce<Int, Int, Work> { state, intent in
                state = intent
                return switch intent {
                case 1: [.run("save", onComplete: 3)]
                case 2: [.stream("upload", emits: [4], onComplete: 5)]
                default: []
                }
            }
        }
        let viewModel = ViewModel(machine, run: { _ in })
        viewModel.send(1)
        await viewModel.waitForWork()
        #expect(viewModel.state == 3)
        let request = machine.verify {
            allow(1).upTo(1)
            mustReach("done") { $0 == 3 }
            eventuallyFinishes("saving") { $0 == 1 }
        }
        #expect(request.passed, "\(request.report)")
        let stream = machine.verify {
            allow(2).upTo(1)
            mustReach("progress") { $0 == 4 }
            mustReach("done") { $0 == 5 }
            eventuallyFinishes("uploading") { $0 == 2 || $0 == 4 }
        }
        #expect(stream.passed, "\(stream.report)")
    }
}
