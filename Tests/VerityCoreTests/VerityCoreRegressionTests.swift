import Foundation
import Testing
@testable import VerityCore

/// Regression tests for soundness bugs in the TLA+ engine: each of these used to report PASS (or crash) on a
/// spec whose property does not hold, or mis-evaluate a standard TLA+ construct.
@Suite("VerityCore Regression Tests")
struct VerityCoreRegressionTests {
    private func check(
        _ body: String,
        config: TLAConfig,
        options: ModelCheckOptions = ModelCheckOptions()
    ) throws -> ModelCheckResult {
        let module = try TLAParser.parseModule(
            "---- MODULE R ----\nEXTENDS Naturals, Sequences, FiniteSets\n\(body)\n===="
        )
        return try TLAModelChecker(module: module, config: config, options: options).check()
    }

    private func evalBool(_ expr: String) throws -> Bool {
        let module = try TLAParser.parseModule("---- MODULE E ----\nVARIABLES x\nInit == x = 0\nNext == x' = x\n====")
        let evaluator = try TLAEvaluator(module: module)
        return try evaluator.evalBool(TLAParser.parseExpression(expr), in: evaluator.baseEnv)
    }

    // MARK: - Truncated exploration is never a pass

    @Test("Hitting maxStates is INCOMPLETE (not passed) and skips liveness")
    func maxStatesIsIncomplete() throws {
        let spec = """
        VARIABLES x
        Init == x = 0
        Next == x' = x + 1
        Spec == Init /\\ [][Next]_x /\\ WF_x(Next)
        Live == <>(x < 0)
        """
        let res = try check(
            spec, config: TLAConfig(specification: "Spec", properties: ["Live"]),
            options: ModelCheckOptions(maxStates: 50)
        )
        #expect(!res.passed)
        #expect(res.outcome == .incomplete)
        #expect(!res.isComplete)
        #expect(res.statistics.hitStateLimit)
        #expect(res.counterexample == nil)

        let text = TLADiagnostics.formatText(result: res, moduleName: "R")
        #expect(text.hasPrefix("INCOMPLETE"))
        #expect(!text.contains("PASS"))
        let json = TLADiagnostics.formatJSON(result: res, moduleName: "R")
        #expect(json.contains("\"passed\" : false"))
        #expect(json.contains("\"complete\" : false"))
        #expect(json.contains("\"outcome\" : \"incomplete\""))
    }

    @Test("A depth cut is recorded and reported as INCOMPLETE instead of a silent pass")
    func maxDepthIsIncomplete() throws {
        let spec = """
        VARIABLES x
        Init == x = 0
        Next == x' = x + 1
        Spec == Init /\\ [][Next]_x /\\ WF_x(Next)
        Live == <>(x < 0)
        """
        let res = try check(
            spec, config: TLAConfig(specification: "Spec", properties: ["Live"]),
            options: ModelCheckOptions(maxDepth: 10)
        )
        #expect(!res.passed)
        #expect(res.outcome == .incomplete)
        #expect(res.statistics.hitDepthLimit)
        #expect(!res.statistics.hitStateLimit)
        #expect(TLADiagnostics.formatText(result: res, moduleName: "R").contains("max depth limit"))
        #expect(TLADiagnostics.formatJSON(result: res, moduleName: "R").contains("\"hitDepthLimit\" : true"))
    }

    @Test("Limits that are not actually reached still give a complete PASS")
    func untouchedLimitsStillPass() throws {
        let spec = """
        VARIABLES x
        Init == x = 0
        Next == x' = (x + 1) % 4
        Inv == x < 4
        """
        // Exactly 4 states with maxStates 4, and depth 3 < maxDepth 10: nothing was cut.
        let res = try check(
            spec, config: TLAConfig(initName: "Init", nextName: "Next", invariants: ["Inv"]),
            options: ModelCheckOptions(maxStates: 4, maxDepth: 10)
        )
        #expect(res.passed)
        #expect(res.outcome == .passed)
        #expect(res.isComplete)
        #expect(res.statistics.distinctStates == 4)
        #expect(TLADiagnostics.formatText(result: res, moduleName: "R").hasPrefix("PASS"))
    }

    @Test("A violation found before the limit is still a FAIL with a counterexample")
    func violationBeatsTruncation() throws {
        let spec = """
        VARIABLES x
        Init == x = 0
        Next == x' = x + 1
        Inv == x < 5
        """
        let res = try check(
            spec, config: TLAConfig(initName: "Init", nextName: "Next", invariants: ["Inv"]),
            options: ModelCheckOptions(maxStates: 1000)
        )
        #expect(res.outcome == .failed)
        #expect(res.counterexample?.propertyName == "Inv")
    }

    // MARK: - DFS + maxDepth

    @Test("DFS with maxDepth explores every state within the bound (tracks minimum depth)")
    func dfsRespectsMinimumDepth() throws {
        // 99 is reachable in 3 steps (0 -> 1 -> 4 -> 99) but DFS first reaches 4 via the long path 0 -> 2 -> 3 -> 4.
        let spec = """
        VARIABLES x
        Init == x = 0
        A == (x = 0 /\\ x' \\in {1, 2}) \\/ (x = 2 /\\ x' = 3) \\/ (x = 3 /\\ x' = 4)
        Next == A \\/ (x = 1 /\\ x' = 4) \\/ (x = 4 /\\ x' = 99)
        Inv == x # 99
        """
        let config = TLAConfig(initName: "Init", nextName: "Next", invariants: ["Inv"], checkDeadlock: false)
        for strategy in [SearchStrategy.bfs, .dfs] {
            let res = try check(spec, config: config, options: ModelCheckOptions(maxDepth: 3, strategy: strategy))
            #expect(res.outcome == .failed, "strategy \(strategy)")
            #expect(res.counterexample?.propertyName == "Inv")
        }
        // The DFS counterexample uses the re-discovered shortest path, so it is consistent with the depth bound.
        let dfs = try check(spec, config: config, options: ModelCheckOptions(maxDepth: 3, strategy: .dfs))
        #expect((dfs.counterexample?.steps.count ?? 0) <= 4)
    }

    // MARK: - CONSTRAINT

    @Test("Invariants are checked on initial states that violate a CONSTRAINT (TLC semantics)")
    func constraintDoesNotHideInitialInvariantViolation() throws {
        let spec = """
        VARIABLES x
        Init == x \\in {0, 5}
        Next == x' = x
        Bound == x < 3
        Inv == x < 5
        """
        let res = try check(
            spec,
            config: TLAConfig(
                initName: "Init", nextName: "Next", invariants: ["Inv"], constraints: ["Bound"], checkDeadlock: false
            )
        )
        #expect(res.outcome == .failed)
        #expect(res.counterexample?.propertyName == "Inv")
    }

    @Test("Invariants are checked on successors that violate a CONSTRAINT (TLC semantics)")
    func constraintDoesNotHideInvariantViolation() throws {
        let spec = """
        VARIABLES x
        Init == x = 0
        Next == x' = x + 1
        Bound == x < 3
        Inv == x < 3
        """
        let res = try check(
            spec,
            config: TLAConfig(
                initName: "Init", nextName: "Next", invariants: ["Inv"], constraints: ["Bound"], checkDeadlock: false
            )
        )
        #expect(res.outcome == .failed)
        #expect(res.counterexample?.kind == .invariant)
        #expect(res.counterexample?.steps.last?.state["x"] == .int(3))
        // The constraint still bounds exploration: the violating state is reported, not expanded.
        #expect(res.statistics.distinctStates == 3)

        // A constraint that does not exclude any invariant-violating state still passes.
        let ok = try check(
            spec.replacingOccurrences(of: "Inv == x < 3", with: "Inv == x < 4"),
            config: TLAConfig(
                initName: "Init", nextName: "Next", invariants: ["Inv"], constraints: ["Bound"], checkDeadlock: false
            )
        )
        #expect(ok.passed)
    }

    // MARK: - Value canonicalisation

    @Test("Sets mixing sequences and sequence-shaped functions compare, hash and sort canonically")
    func sequenceShapedFunctionsCanonicalise() throws {
        #expect(try evalBool("{[i \\in 1..1 |-> 1], <<2>>} = {<<1>>, <<2>>}"))
        #expect(try !evalBool("{[i \\in 1..1 |-> 1], <<2>>} # {<<1>>, <<2>>}"))
        #expect(try evalBool("{<<2>>, [i \\in 1..1 |-> 1]} = {<<2>>, <<1>>}"))
        #expect(try evalBool("Cardinality({<<1, 2>>, [i \\in 1..2 |-> i]}) = 1"))

        let seq = TLAValue.sequence([.int(1)])
        let fn = TLAValue.function([(.int(1), .int(1))])
        let other = TLAValue.sequence([.int(2)])
        #expect(seq == fn)
        #expect(seq.hashValue == fn.hashValue)
        #expect(!(seq < fn) && !(fn < seq))
        #expect((fn < other) == (seq < other))
        #expect((other < fn) == (other < seq))
        #expect(TLAValue.makeSet([fn, other]) == TLAValue.makeSet([seq, other]))
        #expect(TLAValue.makeSet([other, fn]) == TLAValue.makeSet([other, seq]))
        // A genuine (non sequence-shaped) function still sorts as a function.
        let record = TLAValue.makeRecord(["a": .int(1)])
        #expect(seq < record)
    }

    // MARK: - Cartesian product

    @Test("A \\X B \\X C yields flat triples; explicit parentheses keep nested pairs")
    func cartesianProductIsNary() throws {
        #expect(try evalBool("<<1, 2, 3>> \\in ({1} \\X {2} \\X {3})"))
        #expect(try !evalBool("<<<<1, 2>>, 3>> \\in ({1} \\X {2} \\X {3})"))
        #expect(try evalBool("Cardinality({1, 2} \\X {3, 4} \\X {5, 6}) = 8"))
        #expect(try evalBool("<<1, 2>> \\in ({1} \\X {2})"))
        // Parenthesised sub-product is a pair whose first component is a pair.
        #expect(try evalBool("<<<<1, 2>>, 3>> \\in (({1} \\X {2}) \\X {3})"))
        #expect(try !evalBool("<<1, 2, 3>> \\in (({1} \\X {2}) \\X {3})"))
        #expect(throws: TLAEvalError.self) { try evalBool("<<1, 2>> \\in ({1} \\X 2)") }

        // Formatting keeps the grouping so the emitted TLA+ round-trips.
        let grouped = try TLAParser.parseExpression("({1} \\X {2}) \\X {3}")
        let printed = TLAFormatter.format(
            module: TLAModule(
                name: "F", extends: [], constants: [], variables: [],
                definitions: [TLADefinition(name: "P", body: grouped)]
            )
        )
        #expect(printed.contains("(({1} \\X {2})) \\X {3}") || printed.contains("({1} \\X {2}) \\X {3}"))
    }

    // MARK: - Deep graphs

    @Test("Liveness checking a 60,000-state chain does not overflow the stack (iterative Tarjan)")
    func deepChainLiveness() throws {
        let spec = """
        VARIABLES x
        Init == x = 0
        Next == x < 60000 /\\ x' = x + 1
        Spec == Init /\\ [][Next]_x /\\ WF_x(Next)
        Live == <>(x = 60000)
        Never == <>(x = 60001)
        """
        let ok = try check(
            spec, config: TLAConfig(specification: "Spec", properties: ["Live"], checkDeadlock: false)
        )
        #expect(ok.passed)
        #expect(ok.statistics.distinctStates == 60001)

        let bad = try check(
            spec, config: TLAConfig(specification: "Spec", properties: ["Never"], checkDeadlock: false)
        )
        #expect(bad.outcome == .failed)
        #expect(bad.counterexample?.kind == .liveness)
    }

    @Test("Iterative Tarjan still finds multi-node cycles and separates components")
    func tarjanFindsCycles() throws {
        // 0 -> 1 -> 2 -> 1 (cycle {1,2} never reaches 3), plus an escape 2 -> 3 that weak fairness on Next
        // cannot force, so <>(x = 3) is violated by the fair cycle 1 <-> 2.
        let spec = """
        VARIABLES x
        Init == x = 0
        Next == (x = 0 /\\ x' = 1) \\/ (x = 1 /\\ x' = 2) \\/ (x = 2 /\\ x' \\in {1, 3}) \\/ (x = 3 /\\ x' = 3)
        Spec == Init /\\ [][Next]_x /\\ WF_x(Next)
        Reach == <>(x = 3)
        Leave == <>(x # 0)
        """
        let bad = try check(spec, config: TLAConfig(specification: "Spec", properties: ["Reach"]))
        #expect(bad.outcome == .failed)
        #expect(bad.counterexample?.kind == .liveness)
        #expect(bad.counterexample?.loopStartIndex != nil)

        let ok = try check(spec, config: TLAConfig(specification: "Spec", properties: ["Leave"]))
        #expect(ok.passed)
    }

    // MARK: - Common TLA+ idioms

    @Test("UNCHANGED vars resolves a defined tuple operator")
    func unchangedDefinedTuple() throws {
        let spec = """
        VARIABLES x, y
        vars == <<x, y>>
        Init == x = 0 /\\ y = 0
        Next == (x < 2 /\\ x' = x + 1 /\\ UNCHANGED y) \\/ (x = 2 /\\ UNCHANGED vars)
        Inv == x < 3 /\\ y = 0
        """
        let res = try check(spec, config: TLAConfig(initName: "Init", nextName: "Next", invariants: ["Inv"]))
        #expect(res.passed)
        #expect(res.statistics.distinctStates == 3)

        // An unknown name is still an error rather than being ignored.
        let bad = "VARIABLES x\nInit == x = 0\nNext == UNCHANGED nope"
        #expect(throws: TLAEvalError.self) {
            _ = try check(bad, config: TLAConfig(initName: "Init", nextName: "Next"))
        }
    }

    @Test("Quantified fairness over a set of model values is evaluated per model value")
    func quantifiedFairnessOverModelValues() throws {
        let spec = """
        CONSTANT Procs
        VARIABLES pc
        vars == <<pc>>
        Init == pc = [p \\in Procs |-> "a"]
        Step(p) == pc[p] = "a" /\\ pc' = [pc EXCEPT ![p] = "b"]
        Next == \\E p \\in Procs : Step(p)
        Spec == Init /\\ [][Next]_vars /\\ \\A p \\in Procs : WF_vars(Step(p))
        Unfair == Init /\\ [][Next]_vars
        Live == \\A p \\in Procs : <>(pc[p] = "b")
        """
        let constants: [String: TLAConstantValue] = ["Procs": .modelValueSet(["p1", "p2"])]
        let fair = try check(
            spec,
            config: TLAConfig(
                specification: "Spec", properties: ["Live"], constants: constants, checkDeadlock: false
            )
        )
        #expect(fair.passed)
        #expect(fair.statistics.distinctStates == 4)

        // Without the fairness conjuncts the same property fails, so the quantified WF really was applied.
        let unfair = try check(
            spec,
            config: TLAConfig(
                specification: "Unfair", properties: ["Live"], constants: constants, checkDeadlock: false
            )
        )
        #expect(unfair.outcome == .failed)
    }

    // MARK: - Formatter

    @Test("IF used as an operand is parenthesised so emitted TLA+ re-parses to the same expression")
    func formatterParenthesisesConditionalOperands() throws {
        let expr = TLAExpr.binary(
            .add, .ifThenElse(condition: .bool(true), thenBranch: .int(1), elseBranch: .int(2)), .int(3)
        )
        let module = TLAModule(
            name: "F", extends: ["Integers"], constants: [], variables: ["x"],
            definitions: [
                TLADefinition(name: "Init", body: .binary(.eq, .identifier("x"), .int(0))),
                TLADefinition(name: "Next", body: .binary(.eq, .primed("x"), .identifier("x"))),
                TLADefinition(name: "V", body: expr),
            ]
        )
        let text = TLAFormatter.format(module: module)
        #expect(text.contains("(IF TRUE THEN 1 ELSE 2) + 3"))
        let reparsed = try TLAParser.parseModule(text)
        let evaluator = try TLAEvaluator(module: reparsed)
        #expect(try evaluator.eval(.identifier("V"), in: evaluator.baseEnv) == .int(4))
    }

    @Test("Regression test skeleton does not claim a minimal trace unconditionally")
    func swiftTestSkeletonWording() {
        let ce = Counterexample(
            kind: .invariant, propertyName: "Inv",
            steps: [TraceStep(stepIndex: 0, action: "Init", state: TLAState(["x": .int(0)]))]
        )
        let text = TLADiagnostics.formatSwiftTest(counterexample: ce, moduleName: "M")
        #expect(!text.contains("Minimal counterexample"))
        #expect(text.contains("shortest under the default BFS strategy"))
    }
}
