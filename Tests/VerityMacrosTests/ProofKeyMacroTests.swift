import Testing
import Verity
import VerityMacros
import VerityTesting

private struct NonHashableRecord: Equatable, Sendable {
    let id: String
    let body: String
}

private struct MacroChatMachine: StateMachine {
    @ProofKey
    struct StreamState: Equatable, Sendable {
        let turnId: Int
        @ProofProjected(.isNonEmpty, as: "hasVisibleText") var text = ""
        var isFinished = false
    }

    @ProofKey
    struct State: Equatable, Sendable {
        @ProofExcluded var conversationId = "cnv_macro"
        var isLoading = false
        var generation = 0
        var signedOffset = -1
        var progress = 0.0
        @ProofProjected(.isNonEmpty, as: "hasMessages") var messages: [NonHashableRecord] = []
        @ProofProjected(.isNonEmpty) var draft = ""
        @ProofProjected(.isPresent, as: "isWorking") var workingLine: String?
        @ProofProjected(.count, as: "tagCount") var tags: [String] = []
        @ProofProjected(.proofKey) var stream: StreamState?
        @ProofProjected(as: "bucket", type: Int.self, { (items: [NonHashableRecord]) in min(items.count, 2) })
        var archived: [NonHashableRecord] = []

        var canSend: Bool {
            !draft.isEmpty && !isLoading
        }

        static let maxTags = 2
    }

    typealias ProofKey = State.ProofKey

    enum Intent: Hashable, Sendable {
        case editDraft(ProofIgnored<String>)
        case send
        case delta(ProofIgnored<String>)
        case finish
        case addTag
        case archiveOne
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        switch intent {
        case .editDraft(let text):
            state.draft = text.wrappedValue
        case .send:
            guard state.canSend else { return [] }
            state.messages.append(NonHashableRecord(id: "m1", body: state.draft))
            state.draft = ""
            state.workingLine = "Thinking..."
            state.stream = StreamState(turnId: 1)
            state.generation += 1
        case .delta(let chunk):
            state.stream?.text += chunk.wrappedValue
        case .finish:
            state.stream?.isFinished = true
            state.workingLine = nil
        case .addTag:
            if state.tags.count < State.maxTags {
                state.tags.append("t\(state.tags.count)")
            }
        case .archiveOne:
            state.archived.append(NonHashableRecord(id: "a\(state.archived.count)", body: "old"))
        }
        return []
    }
}

@Suite("VerityMacros (@ProofKey)")
struct ProofKeyMacroTests {
    @Test("@ProofKey synthesizes nested ProofKey, proofKey getter, and ProofKeyProjectable for StateMachine")
    func proofKeyMacroEndToEnd() {
        var s = MacroChatMachine.State()
        #expect(s.proofKey.hasMessages == false)
        #expect(s.proofKey.draft == false)
        #expect(s.proofKey.isWorking == false)
        #expect(s.proofKey.tagCount == 0)
        #expect(s.proofKey.stream == nil)
        #expect(s.proofKey.bucket == 0)

        s.draft = "hello"
        s.workingLine = "Working..."
        s.stream = MacroChatMachine.StreamState(turnId: 7, text: "hi")
        s.archived = [
            NonHashableRecord(id: "1", body: "a"),
            NonHashableRecord(id: "2", body: "b"),
            NonHashableRecord(id: "3", body: "c"),
        ]
        #expect(s.proofKey.draft == true)
        #expect(s.proofKey.isWorking == true)
        #expect(s.proofKey.stream?.turnId == 7)
        #expect(s.proofKey.stream?.hasVisibleText == true)
        #expect(s.proofKey.bucket == 2)

        // Works directly in exhaustive VerityTesting `.verify { ... }` with ZERO handwritten `proofKey(for:)`.
        let result = MacroChatMachine().verify {
            allow(.editDraft("hello")).when { $0.draft.isEmpty }.upTo(1)
            allow(.send).when(\.canSend).upTo(1)
            allow(.delta("chunk")).when { $0.stream != nil && $0.stream?.isFinished == false }.upTo(1)
            allow(.finish).when { $0.stream?.isFinished == false }.upTo(1)
            allow(.addTag).upTo(2)
            allow(.archiveOne).upTo(3)

            neverDecreases("generation is monotonic", \.generation)
            mustReach("finished with visible text") { state in
                state.stream?.isFinished == true && state.stream?.text == "chunk"
            }
            mustReach("archived capped bucket") { $0.archived.count == 3 }
            requireFullCoverage()
        }
        #expect(result.passed, "\(result.report)")
    }
}
