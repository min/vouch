import Testing
import Vouch
import VouchTesting

@Suite("What the last review of 0.3.2 found")
struct FourthReviewTests {
    @Test("A child's lens does not hide what the work of a Reduce block sends")
    @MainActor
    func overlappingWork() async {
        typealias Job = AsyncWork<String, Int>

        let child = ScopedStateMachine(
            child: Scripted(step: { _, _ in [] }),
            initialParentState: 0,
            state: \Int.self,
            intent: CaseLens<Int, Int>.identity,
            work: CaseLens<Job, String>(
                embed: { .run($0, onComplete: 2) },
                extract: { job in
                    job == .run(job.operation, onComplete: 2)
                        ? job.operation : nil
                }
            )
        )

        let machine = Compose<Int, Int, Job>(initialState: 0) {
            child
            Reduce<Int, Int, Job> { state, intent in
                state = intent
                return intent == 1 ? [.run("save", onComplete: 2)] : []
            }
        }

        let viewModel = ViewModel(machine, run: { _ in })
        await viewModel.send(1).wait()
        #expect(viewModel.state == 2)

        let result = machine.verify {
            allow(1).upTo(1)
            never("two") { $0 == 2 }
        }
        #expect(!result.passed)
    }

    @Test("Step rules are checked again after a shorter way to a merged state")
    func shorterRoute() {
        let machine = Scripted(key: { $0 == 5 ? 4 : $0 })

        let result = machine.verify {
            allowIntents { state in
                switch state {
                case 0: [1, 2]
                case 2: [3]
                case 1, 3: [4]
                case 4, 5: [5, 6]
                default: []
                }
            }
            searchStrategy(.dfs)
            maxDepth(4)
            allowBoundedExploration()

            onEveryTransition("5 to 6") { a, _, b in
                a != 5 || b != 6
            }
        }

        #expect(result.counterexample?.steps.map(\.state)
            == [0, 1, 4, 5, 6])
    }

    @Test("A large deep value does not hide what is next to it")
    func exhaustedWalk() {
        struct DeepPair: StateMachine {
            indirect enum Tree: Hashable, Sendable {
                case next(Self)
                case leaves([[Int]])
            }

            struct State: Hashable, Sendable {
                var box: SharedValue<Int>
                @ProofIgnored var n = 0

                let tree: Tree = (0..<105).reduce(
                    .leaves(Array(repeating: [0], count: 10001))
                ) { t, _ in .next(t) }
            }

            let initialState: State

            func reduce(_ s: inout State, intent: Int) -> [Never] {
                s.n = intent
                return []
            }
        }

        let live = DeepPair(initialState: .init(
            box: SharedValue(box: SharedBox(wrappedValue: 0))
        ))
        let safe = DeepPair(initialState: .init(
            box: SharedValue(wrappedValue: 0)
        ))

        #expect(!live.verify { allow(1) }.passed)
        #expect(safe.verify {
            allow(1)
            requireFullCoverage()
        }.passed)
        #expect(safe.verify { allow(1) }.projectedStatesMerged == 1)
    }

    @Test("Streams that return add no states when the order cannot change")
    func pinnedStream() {
        let machine = Scripted(
            step: { state, intent in
                if intent > 2 {
                    state = 9
                    return []
                }
                state += 1
                return state == 1
                    ? ["gate", "a", "b", "c", "d", "e"]
                    : ["s"]
            },
            replies: { $0 == "gate" ? [7] : [] },
            metadata: { WorkMetadata(isStreaming: $0 != "gate") },
            cancel: { $0 <= 2 ? $0 + 2 : nil },
            stops: { _, intent in intent > 2 }
        )

        let result = machine.verify {
            allow(1).when { $0 == 0 || $0 == 2 }
            allow(2).when { $0 == 1 }
            maxStates(20)
            always("small") { $0 < 10 }
        }

        #expect(result.passed)
    }

    @Test("Rules about states only do not make the order of launch count")
    func remainingPermutations() {
        let machine = Scripted(
            step: { _, i in i == 9 ? [] : ["job"] },
            cancel: { $0 == 9 ? nil : 9 }
        )

        let result = machine.verify {
            allow(anyOf: 1, 2, 3).upTo(5)
            neverDecreases("flat", \Int.self)
            maxStates(200)
        }

        #expect(result.passed)
    }

    @Test("A merged state found again deeper is not cut off")
    func duplicateMerge() {
        let result = Scripted(key: { $0 == 1 ? 0 : $0 }).verify {
            allowIntents { $0 == 2 ? [1] : [1, 2] }
            maxDepth(2)

            onEveryTransition("small") { a, _, b in
                abs(b - a) < 3
            }
        }

        #expect(result.passed)
    }

    @Test("Choices that were left out are named also when a rule is broken")
    func choiceLimit() {
        let machine = Scripted(
            step: { state, intent in
                state = intent
                return intent == 1 ? (1...14).map(String.init) : []
            },
            replies: { _ in [3] },
            stops: { _, intent in intent == 2 }
        )

        let result = machine.verify {
            allowIntents { $0 < 2 ? [$0 + 1] : [] }
            maxStates(3)
            maxInFlightWork(14)
            simulateCancelRaces()
            never("bad") { $0 == 2 }
        }

        #expect(!result.isExhaustive)
    }

    @Test("Looking up outcomes stays cheap in nested compositions")
    func layeredLookup() {
        struct Counted: StateMachine {
            let initialState = 0
            let calls: SharedBox<Int>

            func reduce(_: inout Int, intent: Int) -> [String] {
                ["save"]
            }

            func outcomes(of work: String) -> [Int] {
                calls.mutate { $0 += 1 }
                return []
            }
        }

        let calls = SharedBox(wrappedValue: 0)

        var machine = Compose<Int, Int, String>(initialState: 0) {
            Counted(calls: calls)
        }

        for _ in 1...8 {
            machine = Compose<Int, Int, String>(initialState: 0) {
                machine
                Reduce<Int, Int, String> { _, _ in [] }
            }
        }

        _ = machine.outcomes(of: "save")
        #expect(calls.value <= 16)
    }

    @Test("Full coverage does not lose an example because of a ProofKey")
    func staticExamples() {
        struct Pick: StateMachine {
            enum Intent: Hashable, Sendable {
                case pick(ProofIgnored<Int>)
            }

            let initialState = 0

            func reduce(_ s: inout Int, intent: Intent) -> [Never] {
                s = 1 - s
                return []
            }

            func proofKey(for s: Int) -> Int {
                0
            }
        }

        let result = Pick().verify {
            allow(.pick(1)).when { $0 == 0 }
            allow(.pick(2)).when { $0 == 1 }
            requireFullCoverage()
        }

        #expect(result.passed || result.counterexample?.kind == .invariant)
    }
}
