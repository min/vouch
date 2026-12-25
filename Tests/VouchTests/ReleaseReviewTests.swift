import Foundation
import Testing
import Vouch
import VouchTesting

// Each scenario used to get a wrong answer. They come from the review of the fixes for 0.3.2.

@Suite("What the review of 0.3.2 found")
struct ReleaseReviewTests {
    // MARK: - Work that ends

    @Test("Copies of the same stream can be replaced forever without any of them being kept from ending")
    func overlappingStreams() {
        let machine = Scripted(
            step: { state, intent in
                guard state != 9 else { return [] }
                switch intent {
                case 1:
                    state += 1
                    return ["stream"]
                case 2 where state == 2:
                    state = 3
                    return ["timeout"]
                case 3 where state == 3:
                    state = 1
                default:
                    state = 9
                }
                return []
            },
            replies: { $0 == "stream" ? [3] : [4] },
            terminals: { $0 == "stream" ? [4] : [] },
            metadata: { WorkMetadata(isStreaming: $0 == "stream") },
            cancel: { $0 == 1 ? 2 : nil },
            stops: { work, intent in work == "timeout" && intent == 3 }
        )
        let result = machine.verify {
            allow(1).when { $0 == 0 || $0 == 1 }
            alwaysEventually("settled") { $0 == 0 || $0 == 9 }
        }
        #expect(result.counterexample?.kind == .liveness)
    }

    @Test("The end of one task does not stand for the end of another that does the same work")
    func starvedStream() {
        let machine = Scripted(
            step: { state, intent in
                guard state != 9 else { return [] }
                switch intent {
                case 1, 2:
                    state = intent
                    return ["stream"]
                case 3: state = 3
                case 4: state = state == 3 ? 1 : 9
                default: state = 9
                }
                return []
            },
            replies: { _ in [4] },
            terminals: { _ in [5] },
            metadata: { _ in WorkMetadata(isStreaming: true) },
            cancel: { $0 == 2 ? 3 : nil }
        )
        let result = machine.verify {
            allow(1).when { $0 == 0 }
            allow(2).when { $0 == 1 }
            simulateCancelRaces()
            alwaysEventually("settled") { $0 == 0 || $0 == 9 }
        }
        #expect(result.passed, "\(result.report)")
    }

    // MARK: - Cancelling several intents

    /// Intents 1 to 8 start a request each. Cancelling the request of `n` sends `10 + n`.
    private func requests(
        stops: @escaping @Sendable (String, Int) -> Bool = { _, _ in false },
        then: @escaping @Sendable (inout Int, Int) -> Void
    ) -> Scripted {
        Scripted(step: { state, intent in
            guard intent < 9 else {
                then(&state, intent)
                return []
            }
            state = intent
            return ["request"]
        }, cancel: { $0 < 9 ? 10 + $0 : nil }, stops: stops)
    }

    @Test("One cancellation sends its intents in the order of launch")
    @MainActor
    func launchOrder() {
        let machine = requests(stops: { _, intent in intent > 8 }, then: { state, intent in
            state = intent == 11 && state == 12 ? 99 : intent
        })
        let result = machine.verify {
            allow(1).when { $0 == 0 }
            allow(2).when { $0 == 1 }
            never("reversed") { $0 == 99 }
        }
        #expect(result.passed, "\(result.report)")
        let other = machine.verify {
            allow(2).when { $0 == 0 }
            allow(1).when { $0 == 2 }
            never("reversed") { $0 == 99 }
        }
        #expect(other.counterexample?.kind == .invariant)
    }

    @Test("A cancellation of several requests does not multiply the states")
    func manyRequests() {
        let result = requests(stops: { _, intent in intent > 8 }, then: { state, intent in
            state = 10 * state + intent - 10
        }).verify {
            allowIntents { state in state < 8 ? [state + 1] : [] }
            always("not negative") { $0 >= 0 }
        }
        #expect(result.passed)
        #expect(result.statistics.distinctStates < 5000)
    }

    @Test("Nothing stops in the middle of a cancellation")
    func cancellationIsFinished() {
        let result = Scripted(
            step: { state, intent in
                switch intent {
                case 1, 2:
                    state = intent
                    return ["request"]
                case 3: state = state == 2 ? 3 : 9
                default: state = 9
                }
                return []
            },
            replies: { _ in [5] },
            cancel: { $0 == 1 ? 3 : $0 == 2 ? 4 : nil }
        ).verify {
            allow(1).when { $0 == 0 }
            allow(2).when { $0 == 1 }
            eventuallyFinishes("cancelling") { $0 == 3 }
        }
        #expect(result.passed, "\(result.report)")
    }

    // MARK: - Size

    @Test("Streams that nothing can tell apart are counted, not listed")
    func equalStreams() {
        let result = Scripted(
            step: { state, intent in
                guard intent <= 8 else { return [] }
                state = intent
                return ["stream"]
            },
            replies: { _ in [9] },
            metadata: { _ in WorkMetadata(isStreaming: true) }
        ).verify {
            allowIntents { state in state < 8 ? [state + 1] : [] }
            maxStreamEmissions(4)
            always("small") { $0 <= 8 }
        }
        #expect(result.passed, "\(result.report)")
        #expect(result.statistics.distinctStates < 2000)
    }

    @Test("Work without a result cannot be late")
    func lateLog() {
        let result = Scripted(
            step: { state, intent in
                state = intent
                return ["log"]
            },
            metadata: { _ in WorkMetadata(cancelGroup: "log", cancelsPreviousInGroup: true) }
        ).verify {
            allow(1).upTo(2)
            simulateCancelRaces()
            maxInFlightWork(1)
        }
        #expect(result.passed, "\(result.report)")
    }

    // MARK: - ProofKey

    @Test("Which rule allows an intent does not matter")
    func rulesTogether() {
        let result = Scripted(key: { _ in 0 }).verify {
            allow(1).when { $0 == 0 }
            allow(1).when { $0 == 1 }
            always("small") { $0 <= 1 }
        }
        #expect(result.passed, "\(result.report)")
    }

    private struct Hidden: StateMachine {
        struct Payload: Sendable, CustomStringConvertible {
            let number: Int
            var description: String {
                "payload"
            }
        }

        struct State: Hashable, Sendable {
            @ProofIgnored var payload = Payload(number: 0)
            var isBad = false
        }

        let initialState = State()

        func reduce(_ state: inout State, intent: Int) -> [Never] {
            if intent == 1 { state.payload = Payload(number: 1) }
            if intent == 2 { state.isBad = true }
            return []
        }
    }

    @Test("Ignored values that print the same are not taken to be the same")
    func equalDescriptions() {
        let result = Hidden().verify {
            allow(1)
            allow(2).when { $0.payload.number == 1 }
            never("bad") { $0.isBad }
        }
        #expect(!result.passed)
    }

    @Test("A state counts for mustReach also when another stands for it, or when there is no room for it")
    func mustReachSeesEveryState() {
        let merged = Scripted(key: { _ in 0 }).verify {
            allow(1)
            mustReach("one") { $0 == 1 }
        }
        #expect(merged.passed, "\(merged.report)")
        let full = Scripted().verify {
            allow(1).upTo(1)
            maxStates(1)
            allowBoundedExploration()
            mustReach("one") { $0 == 1 }
        }
        #expect(full.passed, "\(full.report)")
    }

    // MARK: - What a report says

    @Test("Each declared example of an intent must be used, also when they differ only in what is ignored")
    func coverageOfExamples() {
        struct Edit: StateMachine {
            enum Intent: Hashable, Sendable {
                case text(ProofIgnored<String>)
            }

            let initialState = ""
            func reduce(_ state: inout String, intent: Intent) -> [Never] {
                if case .text(let text) = intent { state = text.wrappedValue }
                return []
            }
        }
        let result = Edit().verify {
            allow(.text("hello"))
            allow(.text("goodbye")).when { _ in false }
            requireFullCoverage()
        }
        #expect(result.counterexample?.kind == .coverage)
        #expect(result.coverage.userIntents.count == 2)
    }

    @Test("A change of an ignored value is an effect")
    func ignoredEffect() {
        struct Title: StateMachine {
            struct State: Hashable, Sendable {
                @ProofIgnored var title = ""
            }

            let initialState = State()
            func reduce(_ state: inout State, intent _: Int) -> [Never] {
                state.title = "Saved"
                return []
            }
        }
        let result = Title().verify {
            allow(1).upTo(1)
            requireFullCoverage()
        }
        #expect(result.passed, "\(result.report)")
    }

    @Test("A limit that is met together with work that cannot be checked is reported")
    func limitBesideUnusableWork() {
        let result = Scripted(
            step: { state, intent in
                state = intent
                return intent == 1 ? ["dynamic"] : ["extra"]
            },
            metadata: { WorkMetadata(hasUnverifiedOutcomes: $0 == "dynamic") }
        ).verify {
            allow(1).when { $0 == 0 }
            allow(2).when { $0 == 1 }
            maxInFlightWork(1)
        }
        #expect(!result.passed)
        #expect(result.boundsHit == [.maxInFlightWork(1)])
    }

    @Test("A loop through states that stand for others says so")
    func projectedLoop() {
        let result = Scripted(
            step: { state, _ in
                state = min(state + 1, 3)
                return ["again"]
            },
            replies: { _ in [1] },
            key: { min($0, 1) }
        ).verify {
            allow(1).when { $0 == 0 }
            alwaysEventually("idle") { $0 == 0 }
        }
        #expect(result.counterexample?.kind == .liveness)
        #expect(result.projectedStatesMerged > 0)
        #expect(result.report.contains("may stand for others with the same ProofKey"))
    }

    @Test("A generated test writes numbers and texts as Swift does")
    func literalsInSnippet() {
        struct Words: StateMachine {
            let initialState = ""
            func reduce(_ state: inout String, intent: String) -> [Never] {
                state = intent
                return []
            }
        }
        let numbers = Scripted().verify {
            allow(1)
            never("one") { $0 == 1 }
        }
        #expect(numbers.swiftTestSnippet?.contains("intent: 1)") == true)
        let words = Words().verify {
            allow("a \"b\"")
            always("empty", \.isEmpty)
        }
        #expect(words.swiftTestSnippet?.contains(#"intent: "a \"b\"")"#) == true)
    }
}
