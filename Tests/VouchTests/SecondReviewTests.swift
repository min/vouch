import Foundation
import os
import Testing
@testable import Vouch
@testable import VouchTesting

// Each scenario used to get a wrong answer. They come from the second review of these fixes.

@Suite("What the second review found")
struct SecondReviewTests {
    // MARK: - Streams that end

    @Test("A stream that ends without a word can leave nothing to happen")
    func streamEndsInDeadlock() {
        let machine = Scripted(
            step: { state, intent in
                state = intent == 1 ? 1 : 2
                return intent == 1 ? ["socket"] : []
            },
            metadata: { _ in WorkMetadata(isStreaming: true) },
            cancel: { $0 == 1 ? 2 : nil }
        )
        let result = machine.verify {
            allow(1).when { $0 == 0 }
            allow(3).when { $0 == 2 }
            checkDeadlock()
        }
        #expect(result.counterexample?.kind == .deadlock)
        #expect(result.counterexample?.steps.last?.state == 1)
    }

    // MARK: - Cancelling several intents

    /// Intents 1 and 2 start work of the same name. Cancelling them sends 3 and 4.
    private func twoRequests(
        cancel: @escaping @Sendable (Int) -> Int? = { $0 == 1 ? 3 : $0 == 2 ? 4 : nil },
        stops: @escaping @Sendable (String, Int) -> Bool = { _, _ in false },
        then: @escaping @Sendable (inout Int, Int) -> Void
    ) -> Scripted {
        Scripted(step: { state, intent in
            if intent == 1 || intent == 2 { return [String(intent)] }
            then(&state, intent)
            return []
        }, cancel: cancel, stops: stops)
    }

    @Test("One cancellation can end work with and work without a cancellation intent")
    @MainActor
    func mixedCancellation() {
        let machine = twoRequests(cancel: { $0 == 1 ? 3 : nil }, then: { state, _ in state = 1 })
        let viewModel = ViewModel(machine, perform: { _ in
            try? await Task.sleep(for: .seconds(60))
            return nil
        })
        viewModel.send(1)
        viewModel.send(2)
        #expect(viewModel.inFlightWork.count == 2)
        let seen = OSAllocatedUnfairLock(initialState: [[Int]]())
        let token = viewModel.observe(deliverInitial: false) { [weak viewModel] state in
            let running = viewModel?.inFlightWork.count ?? 0
            seen.withLock { $0.append([state, running]) }
        }
        viewModel.cancel(where: { _ in true })
        token.cancel()
        #expect(seen.withLock { $0 } == [[1, 0]])
    }

    @Test("A cancellation that began is always finished")
    func cancellationDoesNotStop() {
        let machine = Scripted(
            step: { state, intent in
                if intent == 1 || intent == 2 {
                    state += 1
                    return [String(intent)]
                }
                state -= 1
                return []
            },
            replies: { _ in [3] },
            cancel: { $0 == 1 || $0 == 2 ? 3 : nil }
        )
        let result = machine.verify {
            allow(1).upTo(1)
            allow(2).upTo(1)
            alwaysEventually("idle") { $0 == 0 }
        }
        #expect(result.passed, "\(result.report)")
    }

    @Test("The intents of one cancellation come in the order of launch")
    func impossibleOrder() {
        let machine = Scripted(
            step: { state, intent in
                switch intent {
                case 1, 2:
                    state = intent
                    return [String(intent)]
                case 3: state = state == 4 ? 5 : 3
                default: state = intent
                }
                return []
            },
            cancel: { $0 == 1 ? 3 : $0 == 2 ? 4 : nil },
            stops: { _, intent in intent == 4 }
        )
        func result(_ goal: Int) -> VerificationResult<Scripted> {
            machine.verify {
                allow(1).when { $0 == 0 }.upTo(1)
                allow(2).when { $0 == 1 }.upTo(1)
                mustReach("goal") { $0 == goal }
            }
        }
        #expect(result(5).counterexample?.kind == .reachability)
        #expect(result(4).passed)
    }

    // MARK: - Late results

    @Test("A cancelled stream does not send more than its limit")
    func lateStreamKeepsItsLimit() {
        func passes(_ limit: Int) -> Bool {
            Scripted(
                step: { state, intent in
                    if intent == 1 { return ["socket"] }
                    if intent == 3 { state += 1 }
                    return []
                },
                replies: { _ in [3] },
                metadata: { _ in WorkMetadata(isStreaming: true) },
                stops: { _, intent in intent == 2 }
            ).verify {
                allow(1).upTo(1)
                allow(2).upTo(1)
                maxStreamEmissions(limit)
                simulateCancelRaces()
                mustReach("two") { $0 == 2 }
            }.passed
        }
        #expect(!passes(1))
        #expect(passes(2))
    }

    @Test("A cancelled request does not deliver what only a stream ends with")
    func lateRequestHasNoEnd() {
        let result = Scripted(
            step: { state, intent in
                if intent == 1 { return ["request"] }
                state = intent
                return []
            },
            replies: { _ in [3] },
            stops: { _, intent in intent == 2 }
        ).verify {
            allow(1).upTo(1)
            allow(2).upTo(1)
            sliceTerminalWork { _ in [9] }
            simulateCancelRaces()
            never("nine") { $0 == 9 }
        }
        #expect(result.passed, "\(result.report)")
    }

    @Test("Many ways to be late do not fill the memory", .timeLimit(.minutes(1)))
    func manyLateResults() {
        let machine = Scripted(
            step: { state, intent in
                guard intent == 1 else { return [] }
                state = 1
                return (0..<40).map(String.init)
            },
            replies: { _ in [3] },
            stops: { _, intent in intent == 2 }
        )
        let result = machine.verify {
            allow(1).upTo(1)
            allow(2).when { $0 == 1 }
            simulateCancelRaces()
            maxInFlightWork(40)
            maxStates(2)
            maxDepth(1)
            allowBoundedExploration()
        }
        #expect(result.boundsHit.contains(.maxDepth(1)))
    }

    @Test("A trace tells late results from work that runs")
    func lateResultsInTrace() throws {
        let result = Scripted(
            step: { state, intent in
                state = intent
                return intent == 1 ? ["request"] : []
            },
            replies: { _ in [3] },
            stops: { _, intent in intent == 2 }
        ).verify {
            allow(1).upTo(1)
            allow(2).when { $0 == 1 }
            simulateCancelRaces()
            onEveryTransition("no late reply") { before, _, after in !(before == 2 && after == 3) }
        }
        let steps = try #require(result.counterexample?.steps)
        #expect(steps.map(\.inFlight) == [[], ["request"], [], []])
        #expect(steps.map(\.lateCounts) == [[:], [:], ["request": 1], [:]])
        #expect(result.report.contains("cancelled, result still on its way = [request]"))
    }

    // MARK: - ProofKey

    private struct Hidden: StateMachine {
        enum State: Hashable, Sendable {
            case idle
            case loaded(ProofIgnored<Int>)
            case bad
        }

        let initialState = State.idle

        func reduce(_ state: inout State, intent: Int) -> [Never] {
            state = intent == 2 ? .bad : .loaded(ProofIgnored(wrappedValue: intent))
            return []
        }
    }

    @Test("An ignored value that only appears later is looked at too")
    func laterIgnoredValue() {
        let result = Hidden().verify {
            allow(anyOf: 0, 1).when { $0 == .idle }
            allow(2).when { state in
                guard case .loaded(let value) = state else { return false }
                return value.wrappedValue == 1
            }
        }
        #expect(result.counterexample?.propertyName.contains("allow rule #2 allows other intents") == true)
    }

    @Test("A step out of a state that another one stands for can break a step rule")
    func hiddenStep() throws {
        let result = Scripted(key: { _ in 0 }).verify {
            allow(1)
            allow(0)
            onEveryTransition("does not go down") { before, _, after in after >= before }
        }
        let trace = try #require(result.counterexample)
        #expect(trace.kind == .transition)
        #expect(trace.steps.map(\.state) == [0, 1, 0])
    }

    // MARK: - What a report says

    @Test("A counterexample is shown with the limits of the search")
    func limitsInReport() {
        let machine = Scripted(step: { state, intent in
            if intent == 1 { return ["request"] }
            state = intent
            return []
        })
        let broken = machine.verify {
            allow(1)
            allow(2)
            maxInFlightWork(0)
            always("small") { $0 < 2 }
        }
        #expect(broken.counterexample != nil)
        #expect(broken.report.contains("maxInFlightWork limit (0)"), "\(broken.report)")

        let unreached = Scripted().verify {
            allow(1)
            maxDepth(0)
            allowBoundedExploration()
            mustReach("one") { $0 == 1 }
        }
        #expect(unreached.report.contains("NOT checked"), "\(unreached.report)")
        #expect(unreached.statistics.hitDepthLimit)
        #expect(!unreached.statistics.isComplete)
    }

    @Test("Work without declared outcomes is refused at maxStates too")
    func undeclaredWorkAtMaxStates() {
        let result = Scripted(
            step: { state, intent in
                state = intent
                return intent == 1 ? ["request"] : []
            },
            metadata: { _ in WorkMetadata(hasUnverifiedOutcomes: true) }
        ).verify {
            allow(anyOf: 1, 2)
            maxStates(2)
            allowBoundedExploration()
        }
        #expect(!result.passed)
        #expect(result.counterexample?.propertyName.contains("has no declared outcomes") == true)
    }

    @Test("Liveness that was not checked is not reported as checked")
    func livenessNotChecked() {
        let off = Scripted().verify {
            allow(1).upTo(1)
            eventually("impossible") { _ in false }
            checkLiveness(false)
        }
        #expect(off.passed)
        #expect(!off.livenessChecked)
        #expect(off.report.contains("this proof turns them off"))

        let stopped = Scripted().verify {
            allow(1).upTo(1)
            always("zero") { $0 == 0 }
            eventually("one") { $0 == 1 }
        }
        #expect(!stopped.livenessChecked)
        #expect(Scripted().verify { allow(1).upTo(1) }.livenessChecked)
    }

    @Test("No two intents share a coverage label")
    func coverageLabels() {
        struct Names: StateMachine {
            enum Intent: Int, Sendable, CustomStringConvertible {
                case first, second, third
                var description: String {
                    self == .third ? "save (2)" : "save"
                }
            }

            let initialState = 0
            func reduce(_ state: inout Int, intent: Intent) -> [Never] {
                state = intent.rawValue + 1
                return []
            }
        }
        let result = Names().verify {
            allow(anyOf: .first, .second)
            allow(.third).when { _ in false }
        }
        #expect(Set(result.coverage.userIntents.map(\.action)).count == 3)
        #expect(result.coverage.deadUserIntents == ["save (2)"])
    }

    @Test("A state that describes itself as holding itself can be checked")
    func recursiveState() {
        struct Loop: Hashable, Sendable, CustomReflectable, CustomStringConvertible {
            var description: String {
                "loop"
            }

            var customMirror: Mirror {
                Mirror(self, children: ["again": self], displayStyle: .struct)
            }
        }
        struct Recursive: StateMachine {
            let initialState = Loop()
            func reduce(_: inout Loop, intent _: Int) -> [Never] {
                []
            }
        }
        #expect(Recursive().verify { allow(1).upTo(1) }.passed)
    }

    @Test("Rules about time keep their own condition, also when names are the same")
    func sameNamesOverTime() {
        let result = Scripted().verify {
            allow(1).upTo(1)
            alwaysEventually("same") { _ in true }
            alwaysEventually("same") { _ in false }
        }
        #expect(result.counterexample?.kind == .liveness)
    }
}
