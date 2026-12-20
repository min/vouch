import Foundation
import Testing
import Verity
import VerityTesting

// MARK: - Non-Hashable Data-Heavy Production Machine

/// Intentionally conforms to `Equatable & Sendable` ONLY — NOT `Hashable`.
private struct PayloadMessage: Equatable, Sendable {
    let id: String
    let body: String
    let attachments: [String]
}

/// Data-heavy chat-like `StateMachine` whose `State` holds real production payloads (`[PayloadMessage]`,
/// `String` draft, `String?` working banner) with NO shadow booleans and NO `@ProofIgnored` wrappers.
private struct DataHeavyChatMachine: StateMachine {
    struct State: Equatable, Sendable {
        var messages: [PayloadMessage] = []
        var draft = ""
        var working: String?
        var isLoading = false
        var generation = 0
        var injectBug = false
    }

    struct ProofKey: Hashable, Sendable {
        let hasMessages: Bool
        let hasDraft: Bool
        let isWorking: Bool
        let isLoading: Bool
        let generation: Int
    }

    enum WorkingStatus: Hashable, Sendable {
        case idle
        case active(ProofIgnored<String>)
    }

    enum HistoryOutcome: CaseIterable {
        case arrivedWorking
        case arrivedIdle
        case failed
    }

    enum Intent: Hashable, Sendable {
        case editDraft(ProofIgnored<String>)
        case send
        case loadHistory
        case historyArrived(generation: Int, messages: ProofIgnored<[PayloadMessage]>, working: WorkingStatus)
        case historyFailed(generation: Int)
        case stopWorking
    }

    enum Operation: Hashable, Sendable {
        case fetchHistory(generation: Int)
    }

    typealias Work = AsyncWork<Operation, Intent>

    var initialState: State {
        State(injectBug: injectBug)
    }

    let injectBug: Bool

    init(injectBug: Bool = false) {
        self.injectBug = injectBug
    }

    func proofKey(for state: State) -> ProofKey {
        ProofKey(
            hasMessages: !state.messages.isEmpty,
            hasDraft: !state.draft.isEmpty,
            isWorking: state.working != nil,
            isLoading: state.isLoading,
            generation: state.generation
        )
    }

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .editDraft(let text):
            state.draft = text.wrappedValue
            return []

        case .send:
            guard !state.draft.isEmpty else { return [] }
            state.messages.append(
                PayloadMessage(id: "m-\(state.messages.count + 1)", body: state.draft, attachments: [])
            )
            state.draft = ""
            state.working = "Thinking..."
            return []

        case .loadHistory:
            state.generation += 1
            state.isLoading = true
            let gen = state.generation
            return [
                .branching(
                    .fetchHistory(generation: gen),
                    outcomes: HistoryOutcome.self,
                    map: { outcome in
                        switch outcome {
                        case .arrivedWorking:
                            .historyArrived(
                                generation: gen,
                                messages: ProofIgnored([
                                    PayloadMessage(id: "srv-1", body: "Hello", attachments: ["a.png"]),
                                ]),
                                working: .active("Working...")
                            )
                        case .arrivedIdle:
                            .historyArrived(
                                generation: gen,
                                messages: ProofIgnored([
                                    PayloadMessage(id: "srv-1", body: "Hello", attachments: []),
                                ]),
                                working: .idle
                            )
                        case .failed:
                            .historyFailed(generation: gen)
                        }
                    },
                    cancelGroup: "history",
                    cancelsPrevious: true
                ),
            ]

        case .historyArrived(let generation, let messages, let working):
            guard injectBug || generation == state.generation else { return [] }
            state.isLoading = false
            state.messages = messages.wrappedValue
            state.working = switch working {
            case .idle: nil
            case .active(let text): text.wrappedValue
            }
            return []

        case .historyFailed(let generation):
            guard generation == state.generation else { return [] }
            state.isLoading = false
            return []

        case .stopWorking:
            state.working = nil
            state.generation += 1
            state.isLoading = false
            return []
        }
    }

    func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        if case .stopWorking = intent, case .fetchHistory = work.operation {
            return true
        }
        return false
    }
}

/// Machine whose unprojected `State` field (`messages.count`) violates an invariant while `ProofKey`
/// stays unchanged, verifying invariants run on every successor before `ProofKey` deduplication.
private struct UnprojectedViolationMachine: StateMachine {
    struct State: Equatable, Sendable {
        var messages: [PayloadMessage] = []
    }

    struct ProofKey: Hashable, Sendable {
        let hasMessages: Bool
    }

    enum Intent: Hashable, Sendable {
        case append
    }

    let initialState = State()

    func proofKey(for state: State) -> ProofKey {
        ProofKey(hasMessages: !state.messages.isEmpty)
    }

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        switch intent {
        case .append:
            state.messages.append(PayloadMessage(id: "\(state.messages.count)", body: "msg", attachments: []))
            return []
        }
    }
}

/// Machine with unbounded `generation` in `ProofKey` for testing `StateSpaceDiagnostics`.
private struct GrowingProofKeyMachine: StateMachine {
    struct State: Equatable, Sendable {
        var generation = 0
        var items: [PayloadMessage] = []
    }

    struct ProofKey: Hashable, Sendable {
        let generation: Int
        let hasItems: Bool
    }

    enum Intent: Hashable, Sendable {
        case step
    }

    let initialState = State()

    func proofKey(for state: State) -> ProofKey {
        ProofKey(generation: state.generation, hasItems: !state.items.isEmpty)
    }

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        switch intent {
        case .step:
            state.generation += 1
            state.items.append(PayloadMessage(id: "\(state.generation)", body: "x", attachments: []))
            return []
        }
    }
}

/// Simple synchronous counter child for composition with a non-`Hashable` parent.
private struct BadgeCounterMachine: StateMachine {
    struct State: Hashable, Sendable {
        var unread = 0
    }

    enum Intent: Hashable, Sendable {
        case increment
        case clear
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        switch intent {
        case .increment:
            if state.unread < 2 { state.unread += 1 }
            return []
        case .clear:
            state.unread = 0
            return []
        }
    }
}

// MARK: - Tests

@Suite("ProofKey State Projection (Data-Heavy Models)")
struct ProofKeyTests {
    @Test("Exhaustively verifies a non-Hashable data-heavy StateMachine with custom ProofKey")
    func verifyNonHashableDataHeavyMachine() {
        let result = DataHeavyChatMachine().verify {
            allow(.editDraft(ProofIgnored("hello"))).when { $0.draft.isEmpty }.upTo(1)
            allow(.send).when { !$0.draft.isEmpty }.upTo(1)
            allow(.loadHistory).upTo(2)
            allow(.stopWorking).when { $0.working != nil || $0.isLoading }.upTo(1)

            neverDecreases("generation is monotonic", \.generation)
            whenever(\.working != nil).mustHold("working only when messages exist or loading") { state in
                !state.messages.isEmpty || state.isLoading
            }
            eventuallyFinishes("loading settles", \.isLoading)

            mustReach("has messages") { !$0.messages.isEmpty }
            mustReach("working active") { $0.working != nil }
            simulateCancelRaces()
            requireFullCoverage()
        }

        #expect(result.passed, "\(result.report)")
        #expect(result.isExhaustive)
    }

    @Test("Counterexample trace prints compact ProofKey diffs while preserving full State on each step")
    func counterexampleUsesCompactProofKeyDiffs() {
        let result = DataHeavyChatMachine(injectBug: true).verify {
            allow(.loadHistory).upTo(2)
            allow(.stopWorking).when(\.isLoading).upTo(1)

            whenever(!\.isLoading).mustHold("stopped loading never shows working banner") { state in
                state.working == nil
            }
            simulateCancelRaces()
        }

        #expect(!result.passed)
        #expect(result.counterexample != nil)
        // Compact ProofKey fields appear in the report rather than raw State payload fields.
        #expect(result.report.contains("hasMessages = false"))
        #expect(result.report.contains("* isWorking: false -> true"))
        #expect(!result.report.contains("messages = "))
        #expect(!result.report.contains("draft = "))
        // Full real State & ProofKey are both accessible programmatically on each step.
        if let lastStep = result.counterexample?.steps.last {
            #expect(lastStep.state.working != nil)
            #expect(!lastStep.state.messages.isEmpty)
            #expect(lastStep.proofKey?.isWorking == true)
            #expect(lastStep.proofKey?.hasMessages == true)
        }
    }

    @Test("Invariants reading unprojected State fields still fire before ProofKey deduplication")
    func invariantCatchesUnprojectedStateViolation() {
        let result = UnprojectedViolationMachine().verify {
            allow(.append).upTo(2)
            always("at most one message") { $0.messages.count <= 1 }
        }

        #expect(!result.passed)
        #expect(result.counterexample?.propertyName == "at most one message")
        #expect(result.counterexample?.steps.last?.state.messages.count == 2)
        #expect(result.report.contains("(proofKey unchanged; state changed)"))
    }

    @Test("StateSpaceDiagnostics inspects ProofKey fields (including unwrapped AnyProofKey)")
    func diagnosticsReflectProofKey() {
        let direct = GrowingProofKeyMachine().verify {
            allow(.step)
            maxStates(15)
        }
        #expect(!direct.passed)
        let directFields = direct.stateSpaceDiagnostics.fieldCardinalities.map(\.field)
        #expect(directFields.contains("generation"))
        #expect(directFields.contains("hasItems"))
        #expect(!directFields.contains("items"))

        let wrapped = GrowingProofKeyMachine()
            .invariant("non-negative") { $0.generation >= 0 }
            .verify {
                allow(.step)
                maxStates(15)
            }
        #expect(!wrapped.passed)
        let wrappedFields = wrapped.stateSpaceDiagnostics.fieldCardinalities.map(\.field)
        #expect(wrappedFields.contains("generation"))
        #expect(wrappedFields.contains("hasItems"))
        #expect(!wrappedFields.contains("box"))
    }

    @Test("Compose, Scope, AnyStateMachine, LoggingStateMachine, and SignpostStateMachine preserve ProofKey")
    func compositionAndWrappersPreserveProofKey() {
        struct ParentState: Equatable, Sendable {
            var chat = DataHeavyChatMachine.State()
            var badge = BadgeCounterMachine.State()
        }

        struct ParentProofKey: Hashable, Sendable {
            let chat: DataHeavyChatMachine.ProofKey
            let badge: BadgeCounterMachine.State
        }

        enum ParentIntent: Hashable, Sendable {
            case chat(DataHeavyChatMachine.Intent)
            case badge(BadgeCounterMachine.Intent)
        }

        let chat = DataHeavyChatMachine()
        let badge = BadgeCounterMachine()

        let chatIntentLens = CaseLens<ParentIntent, DataHeavyChatMachine.Intent>(
            embed: ParentIntent.chat,
            extract: { if case .chat(let inner) = $0 { inner } else { nil } }
        )
        let badgeIntentLens = CaseLens<ParentIntent, BadgeCounterMachine.Intent>(
            embed: ParentIntent.badge,
            extract: { if case .badge(let inner) = $0 { inner } else { nil } }
        )

        let composed = Compose<ParentState, ParentIntent, DataHeavyChatMachine.Work>(
            initialState: ParentState(),
            proofKey: { state in
                ParentProofKey(chat: chat.proofKey(for: state.chat), badge: state.badge)
            },
            {
                Scope(state: \.chat, intent: chatIntentLens, work: .identity, chat)
                Scope(state: \.badge, intent: badgeIntentLens, badge)
            }
        )
        .invariant("badge bounded") { $0.badge.unread <= 2 }
        .printChanges("ComposedChat", logger: { _ in })
        .signpost(subsystem: "com.verity.tests", category: "ProofKey")

        let result = composed.verify {
            allow(.chat(.editDraft(ProofIgnored("hi")))).when { $0.chat.draft.isEmpty }.upTo(1)
            allow(.chat(.send)).when { !$0.chat.draft.isEmpty }.upTo(1)
            allow(.badge(.increment)).upTo(2)
            allow(.badge(.clear)).when { $0.badge.unread > 0 }.upTo(1)
            mustReach("chat sent and badge set") { !$0.chat.messages.isEmpty && $0.badge.unread == 2 }
            requireFullCoverage()
        }

        #expect(result.passed, "\(result.report)")
    }

    @Test("ViewModel per-field observeState, ScopedViewModel, and TestDriver work on non-Hashable State")
    @MainActor
    func runtimeObservationAndTestDriverWithNonHashableState() async throws {
        let vm = ViewModel(DataHeavyChatMachine()) { op in
            switch op {
            case .fetchHistory(let gen):
                .historyArrived(
                    generation: gen,
                    messages: ProofIgnored([
                        PayloadMessage(id: "m1", body: "from server", attachments: ["img.jpg"]),
                    ]),
                    working: .idle
                )
            }
        }

        var draftReads = 0
        var messageReads = 0
        let draftToken = observeState {
            _ = vm.draft
            draftReads += 1
        }
        let messagesToken = observeState {
            _ = vm.messages
            messageReads += 1
        }
        defer {
            draftToken.cancel()
            messagesToken.cancel()
        }

        #expect(draftReads == 1)
        #expect(messageReads == 1)

        // Mutating `draft` notifies only the `draft` observer, not the `messages` observer.
        vm.send(.editDraft(ProofIgnored("hello")))
        await Task.yield()
        #expect(draftReads == 2)
        #expect(messageReads == 1)

        // Loading history mutates `messages` (real Equatable array), NOT `draft`.
        let handle = vm.send(.loadHistory)
        await handle.wait()
        await Task.yield()
        #expect(vm.messages.count == 1)
        #expect(vm.messages[0].body == "from server")
        #expect(draftReads == 2)
        #expect(messageReads == 2)

        // ScopedViewModel works on non-Hashable child State.
        let scoped = vm.scope(state: \.messages, intent: { $0 })
        #expect(scoped.state.count == 1)

        // TestDriver asserts full non-Hashable State equality cleanly.
        let driver = TestDriver(DataHeavyChatMachine()) { op in
            switch op {
            case .fetchHistory(let gen):
                .historyArrived(
                    generation: gen,
                    messages: ProofIgnored([PayloadMessage(id: "m2", body: "ok", attachments: [])]),
                    working: .idle
                )
            }
        }
        try await driver.send(.editDraft(ProofIgnored("hi"))) { state in
            state.draft = "hi"
        }
        try await driver.send(.send) { state in
            state.messages = [PayloadMessage(id: "m-1", body: "hi", attachments: [])]
            state.draft = ""
            state.working = "Thinking..."
        }
        try await driver.finish()
    }
}
