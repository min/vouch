import Foundation
import os
import Testing
import Verity
import VerityTesting

private struct TickerMachine: StateMachine {
    enum StreamEvent: CaseIterable, Hashable, Sendable {
        case tick
        case heartbeat
    }

    struct State: Hashable, Sendable {
        var isSubscribed = false
        var ticks = 0
        var heartbeats = 0
    }

    enum Intent: Hashable, Sendable {
        case subscribe
        case unsubscribe
        case streamEvent(StreamEvent)
    }

    enum Operation: Hashable, Sendable {
        case tickerStream
    }

    typealias Work = AsyncWork<Operation, Intent>
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .subscribe:
            guard !state.isSubscribed else { return [] }
            state.isSubscribed = true
            return [
                .stream(
                    .tickerStream,
                    emits: StreamEvent.self,
                    map: Intent.streamEvent,
                    cancelGroup: "ticker",
                    cancelsPrevious: true
                ),
            ]
        case .unsubscribe:
            state.isSubscribed = false
            return []
        case .streamEvent(let event):
            guard state.isSubscribed else { return [] }
            switch event {
            case .tick: state.ticks += 1
            case .heartbeat: state.heartbeats += 1
            }
            return []
        }
    }

    func shouldCancel(_ work: Work, on intent: Intent, state: State) -> Bool {
        intent == .unsubscribe && work.operation == .tickerStream
    }
}

private struct DebouncedSearchMachine: StateMachine {
    struct State: Hashable, Sendable {
        var query = ""
        var searchToken = 0
        var isSearching = false
        var completedQuery: String?
        var failed = false
    }

    enum Intent: Hashable, Sendable {
        case queryChanged(String)
        case searchSucceeded(query: String, token: Int)
        case searchFailed(token: Int)
    }

    enum Operation: Hashable, Sendable {
        case search(query: String, token: Int)
    }

    typealias Work = AsyncWork<Operation, Intent>
    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .queryChanged(let query):
            state.query = query
            state.searchToken += 1
            state.isSearching = true
            state.failed = false
            return [
                .debounced(
                    .search(query: query, token: state.searchToken),
                    for: .milliseconds(300),
                    onSuccess: .searchSucceeded(query: query, token: state.searchToken),
                    onFailure: .searchFailed(token: state.searchToken),
                    cancelGroup: "search"
                ),
            ]
        case .searchSucceeded(let query, let token):
            guard token == state.searchToken else { return [] }
            state.isSearching = false
            state.completedQuery = query
            return []
        case .searchFailed(let token):
            guard token == state.searchToken else { return [] }
            state.isSearching = false
            state.completedQuery = nil
            state.failed = true
            return []
        }
    }
}

@Suite("Streaming Work, Debounce & TestClock")
struct StreamingAndClockTests {
    @Test("Verifier explores multi-emission AsyncWork.stream up to maxStreamEmissions and respects unsubscribe cancel")
    func verifyStreamingWork() {
        let result = TickerMachine().verify {
            allow(.subscribe).unless(\.isSubscribed).upTo(1)
            allow(.unsubscribe).when(\.isSubscribed).upTo(1)

            always("ticks bounded by stream emission cap", \.ticks <= 3)
            neverDecreases(\.ticks)
            mustReach("multiple ticks emitted", \.ticks == 3)
            mustReach("heartbeat emitted", \.heartbeats >= 1)

            maxStreamEmissions(3)
            simulateCancelRaces()
            requireFullCoverage()
        }

        #expect(result.passed, "\(result.report)")
    }

    @Test("ViewModel runs AsyncWork.stream via onStream and cancels cleanly on unsubscribe")
    @MainActor
    func liveViewModelStreamingWork() async {
        let vm = ViewModel(
            TickerMachine(),
            onStream: { op, sink in
                guard op == .tickerStream else { return }
                await sink(.streamEvent(.tick))
                await sink(.streamEvent(.heartbeat))
                await sink(.streamEvent(.tick))
                try? await Task.sleep(for: .seconds(5))
            },
            run: { _ in }
        )

        vm.send(.subscribe)
        for _ in 0..<50 {
            if vm.ticks == 2, vm.heartbeats == 1 { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(vm.ticks == 2)
        #expect(vm.heartbeats == 1)
        #expect(vm.inFlightWork.count == 1)

        vm.send(.unsubscribe)
        #expect(vm.inFlightWork.isEmpty)
        await vm.waitForWork()
        #expect(vm.ticks == 2)
    }

    @Test("Debounced AsyncWork + TestClock cancels superseded keystrokes and executes only the latest query")
    @MainActor
    func debouncedWorkWithTestClock() async {
        let clock = TestClock()
        let executedQueries = OSAllocatedUnfairLock(initialState: [String]())

        let vm = ViewModel(
            DebouncedSearchMachine(),
            clock: clock,
            run: { op in
                if case .search(let query, _) = op {
                    executedQueries.withLock { $0.append(query) }
                }
            }
        )

        vm.send(.queryChanged("s"))
        await clock.advance(by: .milliseconds(100))
        #expect(executedQueries.withLock { $0 }.isEmpty)

        vm.send(.queryChanged("sw"))
        await clock.advance(by: .milliseconds(100))
        #expect(executedQueries.withLock { $0 }.isEmpty)

        vm.send(.queryChanged("swift"))
        await clock.advance(by: .milliseconds(250))
        #expect(executedQueries.withLock { $0 }.isEmpty)

        await clock.advance(by: .milliseconds(60))
        await vm.waitForWork()

        #expect(executedQueries.withLock { $0 } == ["swift"])
        #expect(vm.completedQuery == "swift")
        #expect(!vm.isSearching)
        #expect(clock.now == .milliseconds(510))
        #expect(clock.pendingSleepCount == 0)
    }

    @Test("TestClock.run(), ImmediateClock, and formal verification of debounced search")
    @MainActor
    func clockRunImmediateAndFormalProof() async throws {
        // Formal proof of debounced search across all cancel-race interleavings
        let proof = DebouncedSearchMachine().verify {
            allow(.queryChanged("a")).upTo(1)
            allow(.queryChanged("ab")).upTo(1)

            whenever(!\.isSearching && \.completedQuery != nil)
                .mustHold("settled result matches latest query", \.completedQuery == \.query)
            eventuallyFinishes("search settles", \.isSearching)

            simulateCancelRaces()
            requireFullCoverage()
        }
        #expect(proof.passed, "\(proof.report)")

        // ImmediateClock completes immediately
        let immediate = ImmediateClock()
        try await immediate.sleep(for: .seconds(10))

        // TestClock.run() drains all scheduled debounces
        let clock = TestClock()
        let vm = ViewModel(DebouncedSearchMachine(), clock: clock) { _ in }
        vm.send(.queryChanged("hello"))
        for _ in 0..<20 where clock.pendingSleepCount == 0 {
            await Task.yield()
        }
        await clock.run()
        await vm.waitForWork()
        #expect(vm.completedQuery == "hello")
    }
}
