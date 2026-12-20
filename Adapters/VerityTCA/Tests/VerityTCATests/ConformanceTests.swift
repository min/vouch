import ComposableArchitecture
import Foundation
import Testing
import Verity
@testable import VerityTCA
import VerityTesting

/// One thing that can happen to a hosted machine.
private enum Event: CustomStringConvertible {
    typealias Machine = KitchenSinkMachine

    case send(Machine.Intent)
    case emit(Machine.Work, Machine.Intent)
    case finish(Machine.Work, Machine.Intent)
    case cancel(Machine.Intent)
    case cancelAll

    var description: String {
        switch self {
        case .send(let intent): "send(\(intent))"
        case .emit(let work, let intent): "emit(\(work.operation) -> \(intent))"
        case .finish(let work, let intent): "finish(\(work.operation) -> \(intent))"
        case .cancel(let origin): "cancel(\(origin))"
        case .cancelAll: "cancelAll"
        }
    }
}

extension AdapterTests {
    @Suite("ViewModel and the TCA reducer follow the same rules")
    @MainActor
    struct ConformanceTests {
        typealias Machine = KitchenSinkMachine
        typealias Feature = StateMachineFeature<Machine>

        /// Picks the next event from what the reference model says is possible.
        private func nextEvent(_ model: ReferenceModel<Machine>, _ rng: inout SplitMix64) -> Event {
            let roll = Int.random(in: 0..<100, using: &rng)
            if roll < 45, let entry = model.inFlight.randomElement(using: &rng) {
                let work = entry.work
                if work.isStreaming {
                    let endsNow = Bool.random(using: &rng)
                    if endsNow, let terminal = work.autoTerminalOutcomes.randomElement(using: &rng) {
                        return .finish(work, terminal)
                    }
                    if let emission = work.autoOutcomes.randomElement(using: &rng) {
                        return .emit(work, emission)
                    }
                } else if let outcome = work.autoOutcomes.randomElement(using: &rng) {
                    return .finish(work, outcome)
                }
            }
            if roll < 58, let entry = model.inFlight.randomElement(using: &rng) {
                return .cancel(entry.origin)
            }
            if roll < 61 {
                return .cancelAll
            }
            return .send(Machine.userIntents.randomElement(using: &rng) ?? .reset)
        }

        /// Waits until exactly the expected work is parked in `controller`: launches have started and
        /// cancellations have landed.
        private func settle(
            _ controller: WorkController<Machine.Work, Machine.Intent>,
            expecting expected: [Machine.Work: Int]
        ) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            var spins = 0
            while controller.workCounts != expected {
                if ContinuousClock.now > deadline { return false }
                spins += 1
                if spins < 200 {
                    await Task.yield()
                } else {
                    try? await Task.sleep(for: .microseconds(200))
                }
            }
            return true
        }

        @Test("Random event scripts leave ViewModel, the TCA reducer and the reference model in the same state")
        func randomScriptsAgree() async {
            let scripts = 150
            let stepsPerScript = 60
            var eventsRun = 0
            var kindsSeen: Set<String> = []

            for seed in 0..<scripts {
                var rng = SplitMix64(seed: UInt64(seed) &* 7919 &+ 1)
                let machine = Machine()
                var model = ReferenceModel(machine)

                let viewModelWork = WorkController<Machine.Work, Machine.Intent>()
                let viewModel = ViewModel(machine, stream: { work, sink in await viewModelWork.run(work, sink) })

                let storeWork = WorkController<Machine.Work, Machine.Intent>()
                let store = Store(initialState: Feature.State(machine)) {
                    Feature(machine, stream: { work, sink in await storeWork.run(work, sink) })
                } withDependencies: { dependencies in
                    dependencies.uuid = UUIDGenerator { UUID() }
                    dependencies.continuousClock = ContinuousClock()
                }

                var history: [String] = []
                for step in 0..<stepsPerScript {
                    let event = nextEvent(model, &rng)
                    history.append("\(event)")
                    kindsSeen.insert(String("\(event)".prefix { $0 != "(" }))
                    eventsRun += 1

                    switch event {
                    case .send(let intent):
                        model.dispatch(intent)
                        viewModel.send(intent)
                        store.send(.intent(intent))
                    case .emit(let work, let intent):
                        model.emit(work, intent)
                        await viewModelWork.emit(work, intent)
                        await storeWork.emit(work, intent)
                    case .finish(let work, let intent):
                        model.finish(work, intent)
                        await viewModelWork.finish(work, intent)
                        await storeWork.finish(work, intent)
                    case .cancel(let origin):
                        model.cancel(origin)
                        viewModel.cancel(origin)
                        store.send(.cancel(origin))
                    case .cancelAll:
                        model.cancelAll()
                        viewModel.cancelAllWork()
                        store.send(.cancelAllWork)
                    }

                    let context = "seed \(seed), step \(step): \(history.suffix(8).joined(separator: ", "))"
                    let expectedWork = model.workCounts
                    let viewModelSettled = await settle(viewModelWork, expecting: expectedWork)
                    let storeSettled = await settle(storeWork, expecting: expectedWork)
                    #expect(
                        viewModelSettled,
                        "ViewModel work \(viewModelWork.workCounts) != \(expectedWork) — \(context)"
                    )
                    #expect(storeSettled, "TCA work \(storeWork.workCounts) != \(expectedWork) — \(context)")

                    #expect(viewModel.state == model.state, "ViewModel state — \(context)")
                    #expect(store.machine == model.state, "TCA state — \(context)")
                    #expect(viewModel.inFlightWork == Set(expectedWork.keys), "ViewModel inFlightWork — \(context)")
                    let storeEntries = store.inFlight
                        .map { ReferenceModel<Machine>.Entry(work: $0.work, origin: $0.origin) }
                    #expect(storeEntries == model.inFlight, "TCA in-flight entries — \(context)")

                    guard viewModelSettled, storeSettled, viewModel.state == model.state,
                          store.machine == model.state else { return }
                }

                viewModel.cancelAllWork()
                store.send(.cancelAllWork)
            }

            // The scripts must actually have exercised every kind of event.
            #expect(kindsSeen == ["send", "emit", "finish", "cancel", "cancelAll"])
            #expect(eventsRun == scripts * stepsPerScript)
        }

        @Test("The machine the runtimes host is the machine that was proved")
        func hostedMachineIsProved() {
            let result = KitchenSinkMachine().verify {
                allow(anyOf: [.search(1), .search(2)]).upTo(2)
                allow(.startLive).upTo(1)
                allow(.stopLive).upTo(1)
                allow(.save).upTo(1)
                allow(.reset).upTo(1)
                maxStreamEmissions(1)

                always("saves in flight is never negative") { $0.savesInFlight >= 0 }
                whenever(\.results != nil).mustHold("a result is one of the queries asked") { state in
                    (0...2).contains(state.results ?? -1)
                }
                eventuallyFinishes("a search ends", \.isSearching)
            }
            #expect(result.passed, "\(result.report)")
            #expect(result.truncatingBounds.isEmpty)
        }
    }
}
