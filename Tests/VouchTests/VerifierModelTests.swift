import Foundation
import Testing
import Vouch
import VouchTesting

// Each scenario used to get the wrong answer: the verifier left out something the runtime does, or a limit on the
// search hid a result it had already seen.

/// A machine put together from closures, so that each test shows all of its behavior.
private struct Scripted: StateMachine {
    var step: @Sendable (inout Int, Int) -> [String] = { state, intent in
        state = intent
        return []
    }

    var replies: @Sendable (String) -> [Int] = { _ in [] }
    var terminals: @Sendable (String) -> [Int] = { _ in [] }
    var metadata: @Sendable (String) -> WorkMetadata = { _ in .none }
    var cancel: @Sendable (Int) -> Int? = { _ in nil }
    var stops: @Sendable (String, Int) -> Bool = { _, _ in false }
    var key: @Sendable (Int) -> Int = { $0 }
    let initialState = 0

    func reduce(_ state: inout Int, intent: Int) -> [String] {
        step(&state, intent)
    }

    func outcomes(of work: String) -> [Int] {
        replies(work)
    }

    func terminalOutcomes(of work: String) -> [Int] {
        terminals(work)
    }

    func workMetadata(for work: String) -> WorkMetadata {
        metadata(work)
    }

    func cancellationIntent(for intent: Int) -> Int? {
        cancel(intent)
    }

    func shouldCancel(_ work: String, on intent: Int, state _: Int) -> Bool {
        stops(work, intent)
    }

    func proofKey(for state: Int) -> Int {
        key(state)
    }
}

/// Two texts that the reports shorten to the same label.
private struct Labels: StateMachine {
    let initialState = 0

    func reduce(_ state: inout Int, intent: String) -> [Never] {
        if intent == "save" {
            state = 1
        }
        return []
    }
}

@Suite("What the verifier explores")
struct VerifierModelTests {
    // MARK: - Limits

    @Test("A deadlock exactly at maxDepth is found", arguments: [SearchStrategy.bfs, .dfs])
    func deadlockAtMaxDepth(strategy: SearchStrategy) {
        for depth in 0...1 {
            let result = Scripted().verify {
                allow(1).upTo(depth)
                checkDeadlock()
                ProofRule<Scripted>.configureOptions { $0.strategy = strategy }
                maxDepth(depth)
            }
            #expect(!result.passed)
            #expect(result.counterexample?.kind == .deadlock)
            #expect(result.counterexample?.steps.count == depth + 1)
        }
    }

    @Test("Work without declared outcomes is refused at maxDepth too")
    func undeclaredWorkAtMaxDepth() {
        let machine = Scripted(
            step: { _, _ in ["request"] },
            metadata: { _ in WorkMetadata(hasUnverifiedOutcomes: true) }
        )
        let result = machine.verify {
            allow(1).upTo(1)
            maxDepth(1)
        }
        #expect(!result.passed)
        #expect(result.counterexample?.propertyName.contains("has no declared outcomes") == true)
    }

    @Test("A stream limit reached at maxDepth is reported")
    func streamLimitAtMaxDepth() {
        let machine = Scripted(
            step: { _, intent in intent == 1 ? ["socket"] : [] },
            replies: { _ in [2] },
            metadata: { _ in WorkMetadata(isStreaming: true) }
        )
        let result = machine.verify {
            allow(1).upTo(1)
            maxDepth(2)
            maxStreamEmissions(1)
        }
        #expect(result.boundsHit.contains(.maxStreamEmissions(1)))
    }

    @Test("A failure still says which limits had been reached")
    func failureKeepsLimits() {
        let machine = Scripted(step: { state, intent in
            if intent == 1 {
                return ["request"]
            }
            state = intent
            return []
        })
        let result = machine.verify {
            allow(1)
            allow(2)
            maxInFlightWork(0)
            always("small") { $0 < 2 }
        }
        #expect(result.counterexample?.propertyName == "small")
        #expect(result.boundsHit == [.maxInFlightWork(0)])
        #expect(!result.isExhaustive)
    }

    @Test("The largest stream limit does not overflow")
    func largestStreamLimit() {
        let machine = Scripted(
            step: { _, intent in intent == 1 ? ["socket", "socket"] : [] },
            replies: { _ in [2] },
            metadata: { _ in WorkMetadata(isStreaming: true) }
        )
        let result = machine.verify {
            allow(1).upTo(1)
            maxStates(50)
            maxStreamEmissions(Int.max)
        }
        #expect(result.boundsHit == [.maxStates(50)])
    }

    // MARK: - Cancellation

    /// Intents 1 and 2 start work, and cancelling them sends 3 and 4, which count.
    private static let countsCancellations = Scripted(
        step: { state, intent in
            switch intent {
            case 1: return ["a"]
            case 2: return ["b"]
            default:
                state += 1
                return []
            }
        },
        cancel: { $0 == 1 ? 3 : $0 == 2 ? 4 : nil },
        stops: { _, intent in intent == 3 || intent == 4 }
    )

    @Test("Cancelling two intents at once sends both cancellations")
    @MainActor
    func cancellingSeveralIntents() {
        let viewModel = ViewModel(Self.countsCancellations, perform: { _ in
            try? await Task.sleep(for: .seconds(60))
            return nil
        })
        viewModel.send(1)
        viewModel.send(2)
        viewModel.cancel(where: { _ in true })
        #expect(viewModel.state == 2)

        let result = Self.countsCancellations.verify {
            allow(1).when { $0 == 0 }.upTo(1)
            allow(2).when { $0 == 0 }.upTo(1)
            always("at most one cancellation") { $0 <= 1 }
        }
        #expect(result.counterexample?.propertyName == "at most one cancellation")
    }

    @Test("Nothing else happens between the cancellations of one call")
    func cancellationsAreNotInterrupted() {
        let machine = Scripted(
            step: { state, intent in
                switch intent {
                case 1: return ["a"]
                case 2: return ["b"]
                case 3: state = 3
                case 4: if state == 3 {
                        state = 4
                    }
                default: if state == 3 {
                        state = 5
                    }
                }
                return []
            },
            cancel: { $0 == 1 ? 3 : $0 == 2 ? 4 : nil },
            stops: { _, intent in intent == 3 || intent == 4 }
        )
        let result = machine.verify {
            allow(1).when { $0 == 0 }.upTo(1)
            allow(2).when { $0 == 0 }.upTo(1)
            mustReach("both") { $0 == 4 }
            onEveryTransition("4 follows 3 at once") { before, event, after in
                guard after == 4, before == 3, case .cancelled = event else { return after != 4 }
                return true
            }
        }
        #expect(result.passed, "\(result.report)")
    }

    /// One dispatch starts both `a` and `b`. Cancelling it sends 2, and a reply afterwards would be 3.
    private static let twoFromOne = Scripted(
        step: { state, intent in
            switch intent {
            case 1: return ["a", "b"]
            case 2: state = 2
            case 3: if state == 2 {
                    state = 3
                }
            default: break
            }
            return []
        },
        replies: { _ in [3] },
        cancel: { $0 == 1 ? 2 : nil }
    )

    @Test("Cancelling a dispatch cancels all the work it started")
    func cancellingOneDispatch() {
        let result = Self.twoFromOne.verify {
            allow(1).upTo(1)
            always("no reply after cancellation") { $0 != 3 }
        }
        #expect(result.passed, "\(result.report)")
    }

    @Test("Cancelling one of two equal dispatches leaves the other running")
    func cancellingOneOfTwoDispatches() {
        let result = Self.twoFromOne.verify {
            allow(1).when { $0 == 0 }.upTo(2)
            always("no reply after cancellation") { $0 != 3 }
        }
        #expect(result.counterexample?.propertyName == "no reply after cancellation")
    }

    @Test("Any part of the cancelled work can deliver late")
    func partOfTheWorkIsLate() {
        let machine = Scripted(
            step: { state, intent in
                switch intent {
                case 1:
                    state = 1
                    return ["a", "b"]
                case 2: state = 2
                case 3: state = state == 2 ? 3 : state == 1 ? 4 : state
                default: state = 4
                }
                return []
            },
            replies: { $0 == "a" ? [3] : [4] },
            stops: { _, intent in intent == 2 }
        )
        let result = machine.verify {
            allow(1).upTo(1)
            allow(2).when { $0 == 1 }.upTo(1)
            simulateCancelRaces()
            alwaysEventually("not stuck") { $0 != 3 }
        }
        #expect(result.counterexample?.propertyName == "not stuck")
    }

    // MARK: - Work

    @Test("Each of two identical streams has its own limit")
    func identicalStreams() {
        let machine = Scripted(
            step: { state, intent in
                if intent == 1 {
                    return ["download", "download"]
                }
                state = state * 10 + intent
                return []
            },
            replies: { _ in [2] },
            terminals: { _ in [3] },
            metadata: { _ in WorkMetadata(isStreaming: true) }
        )
        func check(_ name: String, _ forbidden: Int) -> VerificationResult<Scripted> {
            machine.verify {
                allow(1).upTo(1)
                maxStreamEmissions(1)
                never(name) { $0 == forbidden }
            }
        }
        #expect(!check("the second stream sends after the first ended", 232).passed)
        #expect(!check("both send", 22).passed)
        #expect(check("one stream sends twice", 222).passed)
        #expect(check("the stream that sent ends, and the other sends twice", 2322).passed)
    }

    @Test("Outcomes for the end of a stream do not stand in for a request's outcomes")
    func terminalOutcomesOfRequest() {
        let machine = Scripted(
            step: { state, intent in
                if intent == 1 {
                    return ["request"]
                }
                state = intent
                return []
            },
            metadata: { _ in WorkMetadata(hasUnverifiedOutcomes: true) }
        )
        let result = machine.verify {
            allow(1).upTo(1)
            sliceTerminalWork { _ in [2] }
        }
        #expect(!result.passed)
        #expect(result.counterexample?.propertyName.contains("has no declared outcomes") == true)
    }

    // MARK: - Reports

    @Test("Coverage tells intents with the same label apart")
    func coverageOfEqualLabels() {
        let result = Labels().verify {
            allow("save")
            allow("Labels.save").when { _ in false }
            requireFullCoverage()
        }
        #expect(!result.passed)
        #expect(result.counterexample?.kind == .coverage)
        #expect(result.coverage.deadUserIntents == ["Labels.save"])
    }

    @Test("A key of the state's own type that merges states is reported")
    func projectionOfEqualType() {
        let result = Scripted(key: { _ in 0 }).verify {
            allow(1)
        }
        #expect(result.passed)
        #expect(result.projectedStatesMerged > 0)
        #expect(result.report.contains("ProofKey"))
    }

    @Test("The loop shown for a rule about time is one that can go on")
    func shownLoopIsFair() throws {
        let machine = Scripted(
            step: { state, intent in
                switch intent {
                case 1:
                    state = 1
                    return ["a"]
                case 2: return ["b"]
                case 3: return ["a"]
                default: return []
                }
            },
            replies: { $0 == "a" ? [2] : [3] }
        )
        let result = machine.verify {
            allow(1).when { $0 == 0 }
            allow(4).when { $0 == 1 }
            alwaysEventually("idle") { $0 == 0 }
        }
        let trace = try #require(result.counterexample)
        let start = try #require(trace.loopStartIndex)
        let loop = trace.steps[start...]
        // Work that is running all through the loop has to finish in it.
        let always = loop.dropFirst().reduce(trace.steps[start].inFlight) { $0.intersection($1.inFlight) }
        let finished = Set(loop.dropFirst().compactMap { step -> String? in
            if case .workCompleted(let work, _) = step.event {
                return work
            }
            return nil
        })
        #expect(always.isSubset(of: finished), "\(result.report)")
        #expect(trace.steps.last?.inFlight == trace.steps[start].inFlight)
    }

    // MARK: - ProofKey

    @Test("A key that hides what an allow rule depends on is refused")
    func hiddenGuard() {
        let machine = Scripted(key: { $0 / 2 })
        let guarded = machine.verify {
            allow(1)
            allow(2).when { $0 == 1 }
            never("two") { $0 == 2 }
        }
        #expect(!guarded.passed)
        #expect(guarded.counterexample?.propertyName.contains("allow rule #2 allows other intents") == true)
        #expect(guarded.counterexample?.steps.map(\.state) == [0, 1])
        let computed = machine.verify {
            allow(1)
            allowIntents { $0 == 1 ? [2] : [] }
            never("two") { $0 == 2 }
        }
        #expect(computed.counterexample?.propertyName.contains("allow rule #2") == true)
    }

    @Test("A key that hides the condition of a liveness rule is refused")
    func hiddenLiveness() {
        let result = Scripted(key: { $0 / 2 }).verify {
            allow(1).upTo(1)
            allow(0)
            eventuallyFinishes("odd ends") { $0 == 1 }
        }
        #expect(result.counterexample?.propertyName.contains("liveness rule \"odd ends\"") == true)
    }

    @Test("A key may leave out what only a used-up allow rule depends on")
    func hiddenGuardOfUsedUpRule() {
        // 2 leads to 0 or 1, which have the same key and which only the first rule tells apart.
        let machine = Scripted(step: { state, intent in
            if intent == 2 { state = 2 } else if state == 2 { state = intent }
            return []
        }, key: { $0 / 2 })
        let result = machine.verify {
            allow(2).when { $0 == 0 }.upTo(1)
            allow(anyOf: 0, 1)
        }
        #expect(result.passed, "\(result.report)")
        #expect(result.projectedStatesMerged > 0)
        let usable = machine.verify {
            allow(2).when { $0 == 0 }.upTo(2)
            allow(anyOf: 0, 1)
        }
        #expect(usable.counterexample?.propertyName.contains("allow rule #1 allows other intents") == true)
    }

    @Test("A key that only leaves out what nothing asks about is fine")
    func harmlessKey() {
        let result = Scripted(key: { min($0, 1) }).verify {
            allow(anyOf: 1, 2)
            allow(0).when { $0 > 0 }
            eventually("anything") { $0 >= 0 }
        }
        #expect(result.passed, "\(result.report)")
        #expect(result.projectedStatesMerged > 0)
    }
}
