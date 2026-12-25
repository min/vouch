import Testing
import Vouch
import VouchTesting

private struct Deep: StateMachine {
    indirect enum Tree: Sendable, Hashable {
        case link(Tree)
        case leaf(ProofIgnored<Int>)

        init(_ i: Int) {
            self = (0..<110).reduce(Self.leaf(ProofIgnored(i))) {
                tree, _ in .link(tree)
            }
        }

        var value: Int {
            switch self {
            case .link(let tree): tree.value
            case .leaf(let n): n.wrappedValue
            }
        }
    }

    let initialState = Tree(0)

    func reduce(_ x: inout Tree, intent i: Int) -> [Never] {
        x = Tree(i)
        return []
    }
}

private struct LogMachine: StateMachine {
    struct Work: SelfDescribingWork {
        var autoOutcomes: [Int] {
            [2]
        }

        var autoExecutor: Executor {
            .background(priority: nil)
        }

        var autoCancelGroup: String? {
            nil
        }

        var cancelsSameGroupOnSpawn: Bool {
            false
        }
    }

    let initialState = 0

    func reduce(_ x: inout Int, intent i: Int) -> [Work] {
        x = i
        return i == 1 ? [Work()] : []
    }

    func outcomes(of work: Work) -> [Int] {
        []
    }
}

@Suite("What the third review found")
struct ThirdReviewTests {
    @Test("A state limit never leaves out choices without saying so")
    @MainActor
    func omittedCancellationPair() {
        let machine = Scripted(
            step: { state, intent in
                if intent < 10 {
                    state = intent
                    return ["s"]
                }
                state = intent == 12 ? 10 : (intent == 18 && state == 10 ? 99 : 11)
                return []
            },
            replies: { _ in [19] },
            cancel: { $0 < 10 ? $0 + 10 : nil },
            stops: { _, intent in intent > 10 }
        )

        let viewModel = ViewModel(machine, perform: { _ in
            try? await Task.sleep(for: .seconds(10))
            return 19
        })
        for intent in 1...8 {
            viewModel.send(intent)
        }
        viewModel.cancel(where: { $0 == 2 || $0 == 8 })
        #expect(viewModel.state == 99)

        let result = machine.verify {
            allowIntents { $0 < 8 ? [$0 + 1] : [] }
            maxStates(100)
            never("bad pair") { $0 == 99 }
        }
        #expect(!result.passed)
    }

    @Test("A stream that returned no longer comes first in a cancellation")
    @MainActor
    func returnedStreamChangesCancellationOrder() async {
        let machine = Scripted(
            step: { state, intent in
                switch (state, intent) {
                case (0, 1), (1, 2), (2, 1):
                    state += 1
                    return [String(state)]
                case (3, 5): state = 5
                case (5, 4): state = 9
                default: state = 8
                }
                return []
            },
            metadata: { _ in WorkMetadata(isStreaming: true) },
            cancel: { $0 <= 2 ? $0 + 3 : nil },
            stops: { _, intent in intent == 5 }
        )

        let viewModel = ViewModel(machine, stream: { work, _ in
            if work != "1" {
                try? await Task.sleep(for: .seconds(10))
            }
        })
        await viewModel.send(1).wait()
        viewModel.send(2)
        viewModel.send(1)
        viewModel.cancel(where: { _ in true })
        #expect(viewModel.state == 9)

        let result = machine.verify {
            allow(1).when { $0 == 0 || $0 == 2 }
            allow(2).when { $0 == 1 }
            never("reverse") { $0 == 9 }
        }
        #expect(!result.passed)
    }

    @Test("A scoped child does not claim the work of a Reduce block")
    @MainActor
    func scopedChildDoesNotConsumeParentWork() async {
        typealias W = AsyncWork<String, Int>

        let child = ScopedStateMachine(
            child: Scripted(step: { _, _ in [] }),
            initialParentState: 0,
            state: \Int.self,
            intent: CaseLens<Int, Int>(
                embed: { $0 },
                extract: { $0 < 0 ? $0 : nil }
            ),
            work: CaseLens<W, String>(
                embed: { .fireAndForget($0) },
                extract: {
                    if case .fireAndForget = $0.kind {
                        return $0.operation
                    }
                    return nil
                }
            )
        )

        let machine = Compose<Int, Int, W>(initialState: 0) {
            child
            Reduce<Int, Int, W> { state, intent in
                state = intent
                return intent == 1
                    ? [.run("save", onComplete: 2, cancelGroup: "g")]
                    : []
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

    @Test("The state limit can be the largest number")
    func unlimitedStateBudget() {
        let machine = Scripted(
            step: { _, i in i == 1 ? ["x"] : [] },
            cancel: { $0 == 1 ? 2 : nil }
        )

        let result = machine.verify {
            allow(1).upTo(1)
            maxStates(Int.max)
        }
        #expect(result.passed)
    }

    @Test("Ignored values deep inside a state are found")
    func deepIgnoredGuard() {
        let result = Deep().verify {
            allow(1)
            allow(2).when { $0.value == 1 }
            never("two") { $0.value == 2 }
        }
        #expect(!result.passed)
    }

    @Test("A composition keeps a machine's own empty list of outcomes")
    func compositionPreservesExplicitEmptyOutcomes() {
        let machine = Compose<Int, Int, LogMachine.Work>(initialState: 0) {
            LogMachine()
        }

        #expect(machine.outcomes(of: .init()).isEmpty)

        let result = machine.verify {
            allow(1).upTo(1)
            never("two") { $0 == 2 }
        }
        #expect(result.passed)
    }

    @Test("Replacing work by the same work counts as an effect")
    func replacementCountsAsEffective() {
        let machine = Scripted(
            step: { state, intent in
                if intent == 3 {
                    state = 2
                    return []
                }
                state = 1
                return ["job"]
            },
            replies: { _ in [3] },
            metadata: { _ in
                WorkMetadata(
                    cancelGroup: "j",
                    cancelsPreviousInGroup: true
                )
            }
        )

        let result = machine.verify {
            allow(1).when { $0 == 0 }
            allow(2).when { $0 == 1 }
            requireFullCoverage()
        }
        #expect(result.passed)
    }

    @Test("The order of launch counts only where a cancellation shows it")
    func indistinguishableCancellationCallbacks() {
        let machine = Scripted(
            step: { _, i in i == 9 ? [] : ["job"] },
            cancel: { $0 == 9 ? nil : 9 }
        )

        let result = machine.verify {
            allow(anyOf: 1, 2, 3).upTo(5)
            maxStates(200)
        }
        #expect(result.passed)
    }

    @Test("Step rules on merged states keep to the depth limit and the shortest trace")
    func mergedStepsRespectSearchOrder() {
        let machine = Scripted(key: { _ in 0 })

        let bounded = machine.verify {
            allow(anyOf: 1, 0)
            maxDepth(1)
            allowBoundedExploration()
            neverDecreases("step", \Int.self)
        }
        #expect(bounded.passed)
        #expect(bounded.boundsHit.contains(.maxDepth(1)))

        let bfs = machine.verify {
            allow(anyOf: 1, 0, 10)
            neverDecreases("step", \Int.self)
            never("ten") { $0 == 10 }
        }
        #expect(bfs.counterexample?.steps.count == 2)
    }

    @Test("The state that maxStates has no room for has no unknown work either")
    func dynamicWorkOnOverflowWitness() {
        let machine = Scripted(
            step: { state, intent in
                state = intent
                return intent == 1 ? ["dynamic"] : []
            },
            metadata: { _ in
                WorkMetadata(hasUnverifiedOutcomes: true)
            }
        )

        let result = machine.verify {
            allow(1).upTo(1)
            maxStates(1)
            allowBoundedExploration()
            mustReach("one") { $0 == 1 }
        }
        #expect(!result.passed)
    }

    @Test("Full coverage does not count a rule out because of a ProofKey")
    func dynamicRuleCanBecomeEffectiveAfterMerge() {
        let result = Scripted(key: { _ in 0 }).verify {
            allow(anyOf: 1, 2).when { $0 == 0 }
            allowIntents { $0 == 0 ? [] : [1, 2] }
            requireFullCoverage()
        }

        // The rule is used from the state that was merged away.
        #expect(!result.passed)
        #expect(result.counterexample?.propertyName.contains("allow rule #2 allows other intents") == true)
    }

    @Test("Code written for 0.3.1 still compiles")
    func sourceCompatibility() {
        func label(_: some Hashable) -> Int {
            1
        }
        func label(_: some CustomStringConvertible) -> Int {
            2
        }
        let make: (
            Int, VerificationEvent<Int, String>, Int, Set<String>, [String: Int]?, Int?
        ) -> VerificationStep<Scripted> = VerificationStep<Scripted>.init
        #expect(make(0, .initial, 0, ["job"], nil, nil).inFlightCounts == ["job": 1])
        #expect(label(VerificationEvent<Int, String>.initial) == 2)
    }

    @Test("A live shared box deep inside the initial state is found")
    func deepSharedBox() {
        struct Boxed: StateMachine {
            indirect enum Tree: Sendable, Hashable {
                case link(Tree)
                case leaf(SharedValue<Int>)
            }

            let initialState = (0..<110)
                .reduce(Tree.leaf(SharedValue(box: SharedBox(wrappedValue: 0)))) { tree, _ in .link(tree) }

            func reduce(_: inout Tree, intent _: Int) -> [Never] {
                []
            }
        }
        #expect(!Boxed().verify { allow(1).upTo(1) }.passed)
    }
}
