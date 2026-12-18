import Testing
import VerityChecker

struct TrafficLightModel: TLAModel {
    enum State: String, Hashable, Sendable, CustomStringConvertible {
        case red, green, yellow
        var description: String {
            rawValue
        }
    }

    enum Action: String, Hashable, Sendable, CustomStringConvertible {
        case advance
        var description: String {
            rawValue
        }
    }

    let initialStates: [State] = [.red]

    func transitions(from state: State) -> [(action: Action, nextState: State)] {
        switch state {
        case .red: [(.advance, .green)]
        case .green: [(.advance, .yellow)]
        case .yellow: [(.advance, .red)]
        }
    }

    var livenessProperties: [EmbeddedLivenessProperty<State>] {
        [
            .leadsTo(name: "RedEventuallyGreen", from: { $0 == .red }, to: { $0 == .green }),
            .alwaysEventually(name: "AlwaysEventuallyRed", predicate: { $0 == .red }),
        ]
    }
}

struct BuggyQueueModel: TLAModel {
    struct State: Hashable, Sendable, CustomStringConvertible {
        var count: Int
        var description: String {
            "count=\(count)"
        }
    }

    enum Action: String, Hashable, Sendable, CustomStringConvertible {
        case enqueue, dequeue
        var description: String {
            rawValue
        }
    }

    let initialStates = [State(count: 0)]

    func transitions(from state: State) -> [(action: Action, nextState: State)] {
        var out: [(Action, State)] = []
        if state.count < 5 {
            out.append((.enqueue, State(count: state.count + 1)))
        }
        // Bug: allows dequeueing below 0!
        out.append((.dequeue, State(count: state.count - 1)))
        return out
    }

    var invariants: [(name: String, check: @Sendable (State) -> Bool)] {
        [("NonNegativeCount", { $0.count >= 0 })]
    }
}

@Suite("VerityChecker & Embedded Model Checker Tests")
struct VerityCheckerTests {
    @Test("Embedded Hashable model checker verifies safety & liveness")
    func embeddedTrafficLight() {
        let checker = EmbeddedModelChecker(model: TrafficLightModel())
        let res = checker.check()
        #expect(res.passed)
        #expect(res.statistics.distinctStates == 3)
    }

    @Test("Embedded Hashable model checker finds shortest invariant violation")
    func embeddedBuggyQueue() throws {
        let checker = EmbeddedModelChecker(model: BuggyQueueModel())
        let res = checker.check()
        #expect(!res.passed)
        let ce = try #require(res.counterexample)
        #expect(ce.kind == .invariant)
        #expect(ce.propertyName == "NonNegativeCount")
        #expect(ce.steps.count == 2)
        #expect(ce.steps.last?.state.count == -1)
    }

    @Test("High-level TLA.checkSwift API verifies inline Swift spec and formats diagnostics")
    func highLevelAPI() throws {
        let source = """
        var n = 0
        func step() {
            guard n < 4 else { return }
            n += 1
        }
        func underThree() -> Bool {
            n < 3
        }
        """
        let (result, transpiled) = try VerityCheck.checkSwift(source: source, moduleName: "InlineCounter")
        #expect(!result.passed)
        let text = TLADiagnostics.formatText(result: result, moduleName: transpiled.module.name)
        #expect(text.contains("INVARIANT VIOLATED: underThree"))
        let ce = try #require(result.counterexample)
        let swiftTest = TLADiagnostics.formatSwiftTest(counterexample: ce, moduleName: transpiled.module.name)
        #expect(swiftTest.contains("@Test func regression_InlineCounter_underThree()"))
    }
}
