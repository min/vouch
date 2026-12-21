import Clocks
import ComposableArchitecture
import Foundation
import os
import Testing
import Vouch
@testable import VouchTCA
import VouchTesting

// MARK: - Fixtures

private struct FeedMachine: StateMachine {
    enum Phase: Hashable, Sendable { case idle, loading, loaded, failed }
    struct State: Hashable, Sendable {
        var phase = Phase.idle
        var query = ""
        var suggestions = 0
        var hapticsPlayed = 0
    }

    enum Intent: Hashable, Sendable {
        case refresh, loaded, failed
        case typed(String), suggested
        case celebrate, celebrated
    }

    enum Operation: Hashable, Sendable { case fetch, suggest, haptic }
    typealias Work = AsyncWork<Operation, Intent>

    let initialState = State()

    func reduce(_ state: inout State, intent: Intent) -> [Work] {
        switch intent {
        case .refresh:
            guard state.phase != .loading else { return [] }
            state.phase = .loading
            return [.throwing(.fetch, onSuccess: .loaded, onFailure: .failed)]
        case .loaded:
            state.phase = .loaded
            return []
        case .failed:
            state.phase = .failed
            return []
        case .typed(let text):
            state.query = text
            return [.debounced(.suggest, for: .milliseconds(300), onComplete: .suggested, cancelGroup: "suggest")]
        case .suggested:
            state.suggestions += 1
            return []
        case .celebrate:
            return [.mainActor(.haptic, onComplete: .celebrated)]
        case .celebrated:
            state.hapticsPlayed += 1
            return []
        }
    }
}

private struct FetchError: Error {}

/// The identifier `UUIDGenerator.incrementing` produces for its `index`-th call.
private func incrementing(_ index: Int) -> UUID {
    var bytes = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)).uuid
    bytes.15 = UInt8(index)
    return UUID(uuid: bytes)
}

// MARK: - Tests

extension AdapterTests {
    @Suite("StateMachineFeature hosts a StateMachine in TCA")
    @MainActor
    struct StateMachineFeatureTests {
        private typealias Feature = StateMachineFeature<FeedMachine>

        @Test("An exhaustive TestStore sees the machine state, the in-flight work and the outcome")
        func storeFlow() async {
            let store = TestStore(initialState: Feature.State(FeedMachine())) {
                Feature(FeedMachine(), run: { _ in })
            } withDependencies: { dependencies in
                dependencies.uuid = .incrementing
            }

            let work = Feature.InFlightWork(
                id: incrementing(0),
                work: .throwing(.fetch, onSuccess: .loaded, onFailure: .failed),
                origin: .refresh
            )
            await store.send(.intent(.refresh)) { state in
                state.machine.phase = .loading
                state.inFlight = [work]
            }
            await store.receive(\.work) { state in
                state.machine.phase = .loaded
                state.inFlight = []
            }
        }

        @Test("A throwing handler delivers the declared failure outcome")
        func failureOutcome() async {
            let store = TestStore(initialState: Feature.State(FeedMachine())) {
                Feature(FeedMachine(), run: { _ in throw FetchError() })
            } withDependencies: { dependencies in
                dependencies.uuid = .incrementing
            }
            store.exhaustivity = .off

            await store.send(.intent(.refresh))
            await store.receive(\.work)
            #expect(store.state.machine.phase == .failed)
            #expect(store.state.inFlight.isEmpty)
        }

        @Test("Debounced work sleeps on TCA's clock and is superseded by newer work in its group")
        func debounce() async {
            let clock = TestClock<Duration>()
            let store = TestStore(initialState: Feature.State(FeedMachine())) {
                Feature(FeedMachine(), run: { _ in })
            } withDependencies: { dependencies in
                dependencies.uuid = .incrementing
                dependencies.continuousClock = clock
            }
            store.exhaustivity = .off

            await store.send(.intent(.typed("a")))
            await clock.advance(by: .milliseconds(200))
            await store.send(.intent(.typed("ab")))
            #expect(store.state.inFlight.count == 1)

            // 300ms after the first keystroke: its work was superseded, so nothing is delivered.
            await clock.advance(by: .milliseconds(200))
            #expect(store.state.machine.suggestions == 0)

            await clock.advance(by: .milliseconds(100))
            await store.receive(\.work)
            #expect(store.state.machine.suggestions == 1)
            #expect(store.state.inFlight.isEmpty)
        }

        @Test("Background work runs off the main thread; .mainActor work runs on it")
        func executors() async {
            // A live `Store`: `TestStore` deliberately runs every effect serially on the main thread.
            let threads = OSAllocatedUnfairLock(initialState: [FeedMachine.Operation: Bool]())
            let store = Store(initialState: Feature.State(FeedMachine())) {
                Feature(
                    FeedMachine(),
                    onMainActor: { operation in threads.withLock { seen in seen[operation] = Thread.isMainThread } },
                    run: { operation in threads.withLock { seen in seen[operation] = Thread.isMainThread } }
                )
            } withDependencies: { dependencies in
                dependencies.uuid = UUIDGenerator { UUID() }
                dependencies.continuousClock = ContinuousClock()
            }

            await store.send(.intent(.refresh)).finish()
            await store.send(.intent(.celebrate)).finish()

            #expect(threads.withLock { $0 } == [.fetch: false, .haptic: true])
            #expect(store.machine.phase == .loaded)
            #expect(store.machine.hapticsPlayed == 1)
            #expect(store.inFlight.isEmpty)
        }

        @Test("Cancelling an intent stops its work and nothing it sends afterwards is reduced")
        func cancelDropsLateDelivery() async {
            let controller = WorkController<FeedMachine.Work, FeedMachine.Intent>()
            let store = TestStore(initialState: Feature.State(FeedMachine())) {
                Feature(FeedMachine(), stream: { work, sink in await controller.run(work, sink) })
            } withDependencies: { dependencies in
                dependencies.uuid = .incrementing
            }
            store.exhaustivity = .off

            await store.send(.intent(.refresh))
            let fetch = FeedMachine.Work.throwing(.fetch, onSuccess: .loaded, onFailure: .failed)
            while controller.workCounts[fetch] != 1 {
                await Task.yield()
            }

            await store.send(.cancel(.refresh))
            #expect(store.state.inFlight.isEmpty)

            // A stale event for work that is no longer registered changes nothing.
            await store.send(.work(Feature.WorkEvent(id: incrementing(0), delivery: .finished(.loaded))))
            #expect(store.state.machine.phase == .loading)
        }

        @Test("A handler that breaks the work's declared contract is reported through TCA's issue reporting")
        func contractViolationIsReported() async {
            let store = TestStore(initialState: Feature.State(FeedMachine())) {
                Feature(FeedMachine(), execute: { _ -> FeedMachine.Intent? in nil })
            } withDependencies: { dependencies in
                dependencies.uuid = .incrementing
            }
            store.exhaustivity = .off

            await withKnownIssue {
                await store.send(.intent(.refresh))
                await store.receive(\.work)
            } matching: { issue in
                issue.description.contains("execute returned nil")
            }
            #expect(store.state.machine.phase == .loading)
            #expect(store.state.inFlight.isEmpty)
        }

        @Test("A machine with no work needs no handler")
        func workFreeMachine() async {
            struct Counter: StateMachine {
                struct State: Hashable, Sendable { var count = 0 }
                enum Intent: Hashable, Sendable { case increment }
                let initialState = State()
                func reduce(_ state: inout State, intent _: Intent) -> [Never] {
                    state.count += 1
                    return []
                }
            }
            let store = TestStore(initialState: StateMachineFeature<Counter>.State(Counter())) {
                StateMachineFeature(Counter())
            }
            await store.send(.intent(.increment)) { $0.machine.count = 1 }
        }

        @Test("H12: Externally cancelling a TCA effect deregisters inFlight and dispatches cancellationIntent")
        func externalEffectCancellationReconcilesAndNotifiesMachine() async {
            struct CancellableMachine: StateMachine {
                struct State: Hashable, Sendable {
                    var loading = false
                    var wasCancelled = false
                }

                enum Intent: Hashable, Sendable { case load, loaded, cancelled }
                enum Operation: Hashable, Sendable { case fetch }
                typealias Work = AsyncWork<Operation, Intent>
                let initialState = State()

                func reduce(_ state: inout State, intent: Intent) -> [Work] {
                    switch intent {
                    case .load:
                        state.loading = true
                        return [.run(.fetch, onComplete: .loaded)]
                    case .loaded:
                        state.loading = false
                        return []
                    case .cancelled:
                        state.loading = false
                        state.wasCancelled = true
                        return []
                    }
                }

                func cancellationIntent(for intent: Intent) -> Intent? {
                    intent == .load ? .cancelled : nil
                }
            }

            let started = LockIsolated(false)
            let store = Store(initialState: StateMachineFeature<CancellableMachine>.State(CancellableMachine())) {
                StateMachineFeature(CancellableMachine(), run: { _ in
                    started.setValue(true)
                    try await Task.sleep(for: .seconds(60))
                })
            } withDependencies: { dependencies in
                dependencies.uuid = UUIDGenerator { UUID() }
                dependencies.continuousClock = ContinuousClock()
            }

            let task = store.send(.intent(.load))
            while !started.value {
                await Task.yield()
            }
            #expect(store.machine.loading)
            #expect(store.inFlight.count == 1)

            // Cancel externally via the StoreTask (not via `.cancel(.load)`).
            task.cancel()
            await task.finish()

            // Wait briefly for the MainActor reconciliation task to process `.externallyCancelled`.
            for _ in 0..<50 where !store.inFlight.isEmpty || !store.machine.wasCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
            #expect(store.inFlight.isEmpty)
            #expect(!store.machine.loading)
            #expect(store.machine.wasCancelled)
        }
    }
}
