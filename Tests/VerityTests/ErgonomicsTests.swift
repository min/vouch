import Foundation
import Testing
import Verity
import VerityTesting

// MARK: - Test Service with Unimplemented Default

private struct MockFeedClient: Sendable {
    let fetchTitle: @Sendable () async throws -> String
    let streamTicks: @Sendable () -> AsyncStream<String>
    let notifyHaptic: @Sendable () -> Void
}

private enum MockFeedClientKey: ServiceKey {
    static var liveValue: MockFeedClient {
        MockFeedClient(
            fetchTitle: { "Live Title" },
            streamTicks: { AsyncStream { $0.finish() } },
            notifyHaptic: {}
        )
    }

    static var testValue: MockFeedClient {
        MockFeedClient(
            fetchTitle: { try unimplementedService("MockFeedClient.fetchTitle") },
            streamTicks: {
                unimplementedService("MockFeedClient.streamTicks", returning: AsyncStream { $0.finish() })
            },
            notifyHaptic: { unimplementedService("MockFeedClient.notifyHaptic", returning: ()) }
        )
    }
}

private extension ServiceValues {
    var mockFeedClient: MockFeedClient {
        get { self[MockFeedClientKey.self] }
        set { self[MockFeedClientKey.self] = newValue }
    }
}

// MARK: - ExecutableStateMachine with Array Branching & @dynamicMemberLookup ProofIgnored

private struct FeedItem: Equatable, Sendable {
    let id: String
    let title: String
}

private struct ExecutableFeedMachine: ExecutableStateMachine {
    struct State: Equatable, Sendable {
        var items: [FeedItem] = []
        var isLoading = false
        var isStreaming = false
        var hapticCount = 0
        var error: String?
    }

    struct ProofKey: Hashable, Sendable {
        let hasItems: Bool
        let isLoading: Bool
        let isStreaming: Bool
        let hapticCount: Int
        let hasError: Bool
    }

    enum Intent: Hashable, Sendable {
        case refresh
        case loaded(ProofIgnored<[FeedItem]>)
        case loadFailed
        case startStream
        case tick(ProofIgnored<String>)
        case streamFinished
        case tapHaptic
        case hapticDone
    }

    enum Operation: Hashable, Sendable {
        case fetchFeed
        case observeTicks
        case triggerHaptic
    }

    typealias Work = AsyncWork<Operation, Intent>

    @Service(\.mockFeedClient) var client

    let initialState = State()

    func proofKey(for state: State) -> ProofKey {
        ProofKey(
            hasItems: !state.items.isEmpty,
            isLoading: state.isLoading,
            isStreaming: state.isStreaming,
            hapticCount: state.hapticCount,
            hasError: state.error != nil
        )
    }

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .refresh:
            guard !state.isLoading else { return [] }
            state.isLoading = true
            state.error = nil
            // Uses array overload of AsyncWork.branching — no CaseIterable enum required!
            return [
                .branching(
                    .fetchFeed,
                    outcomes: [
                        .loaded(ProofIgnored([FeedItem(id: "1", title: "Proof")])),
                        .loadFailed,
                    ],
                    cancelGroup: "feed",
                    cancelsPrevious: true
                ),
            ]
        case .loaded(let items):
            state.isLoading = false
            // Uses @dynamicMemberLookup on ProofIgnored (no `.wrappedValue` needed for `.isEmpty`)
            if !items.isEmpty {
                state.items = items.wrappedValue
            }
            return []
        case .loadFailed:
            state.isLoading = false
            state.error = "Failed"
            return []
        case .startStream:
            guard !state.isStreaming else { return [] }
            state.isStreaming = true
            return [
                .stream(
                    .observeTicks,
                    emits: [.tick("chunk")],
                    onComplete: .streamFinished,
                    cancelGroup: "ticks"
                ),
            ]
        case .tick(let text):
            // Uses @dynamicMemberLookup on ProofIgnored<String>
            if !text.isEmpty {
                state.items.append(FeedItem(id: "t-\(state.items.count)", title: text.wrappedValue))
            }
            return []
        case .streamFinished:
            state.isStreaming = false
            return []
        case .tapHaptic:
            return [.mainActor(.triggerHaptic, onComplete: .hapticDone)]
        case .hapticDone:
            if state.hapticCount < 2 {
                state.hapticCount += 1
            }
            return []
        }
    }

    func execute(_ operation: Operation) async -> Intent? {
        switch operation {
        case .fetchFeed:
            do {
                let title = try await client.fetchTitle()
                return .loaded(ProofIgnored([FeedItem(id: "live-1", title: title)]))
            } catch {
                return .loadFailed
            }
        case .observeTicks, .triggerHaptic:
            return nil
        }
    }

    func stream(_ operation: Operation, send: IntentSink<Intent>) async throws {
        guard case .observeTicks = operation else { return }
        for await chunk in client.streamTicks() {
            await send(.tick(ProofIgnored(chunk)))
        }
    }

    @MainActor
    func executeOnMainActor(_ operation: Operation) async -> Intent? {
        guard case .triggerHaptic = operation else { return nil }
        client.notifyHaptic()
        return .hapticDone
    }
}

// MARK: - ComposedStateMachine (`body` + Auto-Lifted Child ProofKey)

private struct NotesChild: StateMachine {
    struct Note: Equatable, Sendable {
        let text: String
    }

    struct State: Equatable, Sendable {
        var notes: [Note] = []
        var pinned = false
    }

    struct ProofKey: Hashable, Sendable {
        let hasNotes: Bool
        let pinned: Bool
    }

    enum Intent: Hashable, Sendable {
        case addNote(ProofIgnored<String>)
        case togglePin
    }

    let initialState = State()

    func proofKey(for state: State) -> ProofKey {
        ProofKey(hasNotes: !state.notes.isEmpty, pinned: state.pinned)
    }

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        switch intent {
        case .addNote(let text):
            if !text.isEmpty {
                state.notes.append(Note(text: text.wrappedValue))
            }
            return []
        case .togglePin:
            guard !state.notes.isEmpty else { return [] }
            state.pinned.toggle()
            return []
        }
    }
}

private struct CounterChild: StateMachine {
    struct State: Hashable, Sendable {
        var count = 0
    }

    enum Intent: Hashable, Sendable {
        case increment
    }

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        if case .increment = intent, state.count < 2 {
            state.count += 1
        }
        return []
    }
}

private struct BodyComposedApp: ComposedStateMachine {
    struct State: Equatable, Sendable {
        var notes = NotesChild.State()
        var counter = CounterChild.State()
    }

    typealias ProofKey = CompositeProofKey

    enum Intent: Hashable, Sendable {
        case notes(NotesChild.Intent)
        case counter(CounterChild.Intent)
    }

    typealias Work = Never

    let initialState = State()

    var body: [StateMachineComponent<State, Intent, Work>] {
        Scope(
            state: \.notes,
            intent: CaseLens(
                embed: Intent.notes,
                extract: { if case .notes(let inner) = $0 { inner } else { nil } }
            ),
            label: "notes",
            NotesChild()
        )
        Scope(
            state: \.counter,
            intent: CaseLens(
                embed: Intent.counter,
                extract: { if case .counter(let inner) = $0 { inner } else { nil } }
            ),
            label: "counter",
            CounterChild()
        )
    }
}

// MARK: - Nested Diff Machine for TestDriver

private struct NestedDiffMachine: StateMachine {
    struct StreamBox: Equatable, Sendable {
        var isStopping = false
        var text = ""
    }

    struct Row: Equatable, Sendable {
        let id: Int
        let text: String
    }

    struct State: Equatable, Sendable {
        var stream: StreamBox?
        var rows: [Row] = []
    }

    struct ProofKey: Hashable, Sendable {
        let hasStream: Bool
    }

    enum Intent: Hashable, Sendable {
        case mutate
    }

    let initialState = State(
        stream: StreamBox(isStopping: false, text: "hello"),
        rows: [Row(id: 1, text: "alpha")]
    )

    func proofKey(for state: State) -> ProofKey {
        ProofKey(hasStream: state.stream != nil)
    }

    func reduce(_ state: inout State, intent: Intent) -> [Never] {
        if case .mutate = intent {
            state.stream?.isStopping = true
            state.rows = [Row(id: 1, text: "beta"), Row(id: 2, text: "gamma")]
        }
        return []
    }
}

// MARK: - Tests

@Suite("TCA-Grade Ergonomics (ExecutableStateMachine, ComposedStateMachine, Services, TestDriver)")
struct ErgonomicsTests {
    @Test("ExecutableStateMachine verifies purely and runs in ViewModel + TestDriver with zero factory boilerplate")
    @MainActor
    func executableStateMachineProofViewModelAndTestDriver() async throws {
        // 1. Exhaustive formal proof never touches live services.
        let proof = ExecutableFeedMachine().verify {
            allow(.refresh).unless(\.isLoading).upTo(1)
            allow(.startStream).unless(\.isStreaming).upTo(1)
            allow(.tapHaptic).upTo(1)
            eventuallyFinishes("refresh settles", \.isLoading)
            eventuallyFinishes("finite stream settles", \.isStreaming)
            mustReach("items loaded") { !$0.items.isEmpty }
            mustReach("haptic recorded", \.hapticCount == 1)
            maxStreamEmissions(1)
            requireFullCoverage()
        }
        #expect(proof.passed, "\(proof.report)")

        // 2. ViewModel(ExecutableFeedMachine()) runs execute, stream, and executeOnMainActor via @Service!
        let hapticFired = LockedFlag()
        let vm = withServices { services in
            services.mockFeedClient = MockFeedClient(
                fetchTitle: { "Injected Live" },
                streamTicks: {
                    AsyncStream { cont in
                        cont.yield("a")
                        cont.yield("b")
                        cont.finish()
                    }
                },
                notifyHaptic: { hapticFired.setTrue() }
            )
        } operation: {
            ViewModel(ExecutableFeedMachine())
        }

        await vm.send(.refresh).wait()
        #expect(vm.items.map(\.title) == ["Injected Live"])

        await vm.send(.startStream).wait()
        #expect(vm.items.map(\.title) == ["Injected Live", "a", "b"])
        #expect(!vm.isStreaming)

        await vm.send(.tapHaptic).wait()
        #expect(vm.hapticCount == 1)
        #expect(hapticFired.value)

        // 3. TestDriver(ExecutableFeedMachine()) works directly under withServices!
        try await withServices { services in
            services.mockFeedClient = MockFeedClient(
                fetchTitle: { "From TestDriver" },
                streamTicks: { AsyncStream { $0.finish() } },
                notifyHaptic: {}
            )
        } operation: {
            let driver = TestDriver(ExecutableFeedMachine())
            try await driver.send(.refresh) { state in
                state.isLoading = true
            }
            try await driver.receive(.loaded(ProofIgnored([FeedItem(
                id: "live-1",
                title: "From TestDriver"
            )]))) { state in
                state.isLoading = false
                state.items = [FeedItem(id: "live-1", title: "From TestDriver")]
            }
            try await driver.finish()
        }
    }

    @Test("unimplementedService reports via runtimeIssue and throws when a test forgets withServices")
    func unimplementedServiceTrapsInTests() {
        let issues = LockedStrings()
        withServices { services in
            services.runtimeIssue = RuntimeIssueReporter { message in
                issues.append(message)
            }
        } operation: {
            let fallback = unimplementedService("Analytics.track", returning: 42)
            #expect(fallback == 42)

            do {
                try unimplementedService("APIClient.fetch")
            } catch let error as UnimplementedServiceError {
                #expect(error.name == "APIClient.fetch")
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
        }

        let recorded = issues.values
        #expect(recorded.count == 2)
        #expect(recorded[0].contains("Analytics.track"))
        #expect(recorded[1].contains("APIClient.fetch"))
    }

    @Test("ComposedStateMachine body and Compose.autoProjected lift child ProofKeys automatically")
    func composedStateMachineAndAutoProjectedProofKey() {
        // Declarative `body`-style machine with non-Hashable child + CompositeProofKey
        let result = BodyComposedApp().verify {
            allow(.notes(.addNote("first"))).when { $0.notes.notes.isEmpty }.upTo(1)
            allow(.notes(.togglePin)).when { !$0.notes.notes.isEmpty }.upTo(1)
            allow(.counter(.increment)).upTo(2)
            mustReach("pinned with count 2") { $0.notes.pinned && $0.counter.count == 2 }
            requireFullCoverage()
        }
        #expect(result.passed, "\(result.report)")

        // Trigger a violation to verify flattened child labels in counterexample report (`notes.pinned`,
        // `counter.count`).
        let failed = BodyComposedApp().verify {
            allow(.notes(.addNote("first"))).when { $0.notes.notes.isEmpty }.upTo(1)
            allow(.notes(.togglePin)).when { !$0.notes.notes.isEmpty }.upTo(1)
            always("never pinned") { !$0.notes.pinned }
        }
        #expect(!failed.passed)
        #expect(failed.report.contains("notes.pinned: false -> true"))

        // Compose.autoProjected & Compose(initialState:parentProofKey:)
        struct ParentState: Equatable, Sendable {
            var banner = false
            var notes = NotesChild.State()
        }
        let parentComposed = Compose<ParentState, NotesChild.Intent, Never>(
            initialState: ParentState(),
            parentProofKey: { $0.banner },
            {
                Scope(state: \.notes, intent: .identity, label: "notes", NotesChild())
            }
        )
        let parentResult = parentComposed.verify {
            allow(.addNote("hi")).when { $0.notes.notes.isEmpty }.upTo(1)
            allow(.togglePin).when { !$0.notes.notes.isEmpty }.upTo(1)
            mustReach("pinned") { $0.notes.pinned }
            requireFullCoverage()
        }
        #expect(parentResult.passed, "\(parentResult.report)")

        let autoOnly = Compose<BodyComposedApp.State, BodyComposedApp.Intent, Never>.autoProjected(
            initialState: BodyComposedApp.State()
        ) {
            Scope(
                state: \.notes,
                intent: CaseLens(
                    embed: BodyComposedApp.Intent.notes,
                    extract: { if case .notes(let inner) = $0 { inner } else { nil } }
                ),
                label: "notes",
                NotesChild()
            )
        }
        let autoResult = autoOnly.verify {
            allow(.notes(.addNote("x"))).when { $0.notes.notes.isEmpty }.upTo(1)
            mustReach("has note") { !$0.notes.notes.isEmpty }
        }
        #expect(autoResult.passed, "\(autoResult.report)")
    }

    @Test("TestDriver formats recursive field-level diffs for nested structs and arrays")
    @MainActor
    func driverRecursiveMirrorDiffs() async {
        let driver = TestDriver(NestedDiffMachine())
        do {
            try await driver.send(.mutate) { state in
                // Intentionally leave stream.isStopping = false and rows wrong
                state.rows = [NestedDiffMachine.Row(id: 1, text: "alpha")]
            }
            Issue.record("Expected TestDriverFailure")
        } catch let failure as TestDriverFailure {
            #expect(failure.message.contains("stream.isStopping: expected false, got true"))
            #expect(failure.message.contains("rows.count: expected 1, got 2"))
            #expect(failure.message.contains("rows[0].text: expected alpha, got beta"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false

    var value: Bool {
        lock.withLock { _value }
    }

    func setTrue() {
        lock.withLock { _value = true }
    }
}

private final class LockedStrings: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [String] = []

    var values: [String] {
        lock.withLock { _values }
    }

    func append(_ str: String) {
        lock.withLock { _values.append(str) }
    }
}
