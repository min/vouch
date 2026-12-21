import Foundation
import Testing
import VouchChecker
import VouchCore

// Regression tests for `EmbeddedModelChecker`: truncated runs are not proofs, `maxDepth` is honoured by
// minimum depth, liveness counterexamples include the cycle, and deep graphs do not overflow the stack.

private struct Node: Hashable, Sendable, CustomStringConvertible {
    var id: Int

    var description: String {
        "n\(id)"
    }
}

/// Explicit successor-list graph over integer nodes.
private struct GraphModel: TLAModel {
    let successors: @Sendable (Int) -> [Int]
    var invariants: [(name: String, check: @Sendable (Node) -> Bool)] = []
    var livenessProperties: [EmbeddedLivenessProperty<Node>] = []

    var initialStates: [Node] {
        [Node(id: 0)]
    }

    func transitions(from state: Node) -> [(action: String, nextState: Node)] {
        successors(state.id).map { ("to\($0)", Node(id: $0)) }
    }
}

@Suite("EmbeddedModelChecker Soundness Regressions")
struct EmbeddedSoundnessRegressionTests {
    private static let noDeadlock = ModelCheckOptions(checkDeadlock: false)

    @Test("Hitting maxStates is not a pass and skips liveness explicitly")
    func maxStatesTruncation() {
        var model = GraphModel(successors: { [$0 + 1] })
        model.livenessProperties = [.eventually(name: "neverTrue", predicate: { _ in false })]
        let options = ModelCheckOptions(maxStates: 10, checkDeadlock: false)

        let strict = EmbeddedModelChecker(model: model, options: options).check()
        #expect(!strict.passed)
        #expect(strict.counterexample == nil)
        #expect(strict.boundsHit == [.maxStates(10)])
        #expect(!strict.livenessChecked)

        let bounded = EmbeddedModelChecker(model: model, options: options, allowBoundedExploration: true).check()
        #expect(bounded.passed)
        #expect(!bounded.isExhaustive)
        #expect(!bounded.livenessChecked)
    }

    @Test("A state space that exactly fits maxStates is exhaustive")
    func exactFit() {
        let model = GraphModel(successors: { $0 < 4 ? [$0 + 1] : [] })
        let result = EmbeddedModelChecker(
            model: model, options: ModelCheckOptions(maxStates: 5, checkDeadlock: false)
        ).check()
        #expect(result.passed)
        #expect(result.isExhaustive)
        #expect(!result.statistics.hitStateLimit)
    }

    @Test("maxDepth truncation never fabricates a liveness violation")
    func maxDepthTruncation() {
        // Six-node ring: `alwaysEventually(id == 5)` holds on the full graph.
        var model = GraphModel(successors: { [($0 + 1) % 6] })
        model.livenessProperties = [.alwaysEventually(name: "visitsFive", predicate: { $0.id == 5 })]

        let full = EmbeddedModelChecker(model: model, options: Self.noDeadlock).check()
        #expect(full.passed)
        #expect(full.isExhaustive)

        let cut = EmbeddedModelChecker(
            model: model, options: ModelCheckOptions(maxDepth: 3, checkDeadlock: false)
        ).check()
        #expect(!cut.passed)
        #expect(cut.counterexample == nil)
        #expect(cut.boundsHit == [.maxDepth(3)])
        #expect(!cut.livenessChecked)
    }

    @Test(
        "maxDepth explores every state within the bound under both search strategies",
        arguments: [SearchStrategy.bfs, .dfs]
    )
    func depthBoundUsesMinimumDepth(strategy: SearchStrategy) {
        // Node 4 is at depth 2 via node 1, but DFS can discover it first at depth 3 via 2 -> 3.
        let graph: [Int: [Int]] = [0: [1, 2], 1: [4], 2: [3], 3: [4], 4: [99]]
        var model = GraphModel(successors: { graph[$0] ?? [] })
        let neverReaches99: @Sendable (Node) -> Bool = { $0.id != 99 }
        model.invariants = [("neverReaches99", neverReaches99)]

        let result = EmbeddedModelChecker(
            model: model,
            options: ModelCheckOptions(maxDepth: 3, checkDeadlock: false, strategy: strategy)
        ).check()
        #expect(!result.passed)
        #expect(result.counterexample?.kind == .invariant)
    }

    @Test("Liveness counterexamples include the cycle")
    func livenessLasso() throws {
        // 0 -> 1 -> 2 -> 3 -> 1: never reaches node 9.
        let graph: [Int: [Int]] = [0: [1], 1: [2], 2: [3], 3: [1]]
        var model = GraphModel(successors: { graph[$0] ?? [] })
        model.livenessProperties = [.eventually(name: "reachesNine", predicate: { $0.id == 9 })]

        let result = EmbeddedModelChecker(model: model, options: Self.noDeadlock).check()
        let trace = try #require(result.counterexample)
        #expect(trace.kind == .liveness)
        let loopStart = try #require(trace.loopStartIndex)
        #expect(trace.steps.map(\.state.id) == [0, 1, 2, 3, 1])
        #expect(trace.steps[loopStart].state == trace.steps.last?.state)
    }

    @Test("Liveness checking handles a 50,000-state chain without recursion")
    func deepGraphDoesNotOverflow() {
        let length = 50000
        var model = GraphModel(successors: { $0 < length ? [$0 + 1] : [length] })
        // Violated: the chain ends in a self-loop at `length` and never reaches -1. Finding that loop
        // requires walking the whole chain inside one SCC search.
        model.livenessProperties = [.eventually(name: "reachesMinusOne", predicate: { $0.id == -1 })]

        let result = EmbeddedModelChecker(model: model, options: Self.noDeadlock).check()
        #expect(!result.passed)
        #expect(result.counterexample?.kind == .liveness)
        #expect(result.statistics.distinctStates == length + 1)
    }

    @Test("A model with zero initial states fails instead of passing vacuously")
    func emptyInitialStatesFails() {
        struct EmptyInitModel: TLAModel {
            typealias State = Node
            typealias Action = String
            var initialStates: [Node] {
                []
            }

            func transitions(from state: Node) -> [(action: String, nextState: Node)] {
                []
            }
        }
        let result = EmbeddedModelChecker(model: EmptyInitModel(), options: Self.noDeadlock).check()
        #expect(!result.passed)
        #expect(result.counterexample?.propertyName == "Init")
    }
}
