import Testing
@testable import VouchCore

@Suite("VouchCore Tests")
struct VouchCoreTests {
    @Test("Evaluates sets, functions, records, EXCEPT, CHOOSE, and standard ops")
    func evaluatorBasics() throws {
        let src = """
        ---- MODULE EvalTest ----
        EXTENDS Integers, Sequences, FiniteSets, TLC
        VARIABLES x
        Init == x = 0
        Next == x' = x
        SetOps ==
          /\\ Cardinality({1, 2, 3} \\cup {3, 4}) = 4
          /\\ ({1, 2, 3} \\cap {2, 3, 4}) = {2, 3}
          /\\ ({1, 2, 3} \\ {2}) = {1, 3}
          /\\ {n \\in 1..5 : n % 2 = 0} = {2, 4}
          /\\ {n * 2 : n \\in 1..3} = {2, 4, 6}
        SeqOps ==
          /\\ Len(<<10, 20, 30>>) = 3
          /\\ Head(<<10, 20, 30>>) = 10
          /\\ Tail(<<10, 20, 30>>) = <<20, 30>>
          /\\ Append(<<1, 2>>, 3) = <<1, 2, 3>>
          /\\ (<<1, 2>> \\o <<3, 4>>) = <<1, 2, 3, 4>>
        FuncRecOps ==
          LET f == [i \\in 1..3 |-> i * 10]
              g == [f EXCEPT ![2] = @ + 5]
              r == [a |-> 1, b |-> "ok"]
              r2 == [r EXCEPT !.a = 42]
          IN  /\\ g[2] = 25
              /\\ g[1] = 10
              /\\ r2.a = 42
              /\\ r2.b = "ok"
              /\\ (CHOOSE n \\in 1..5 : n > 3) = 4
              /\\ ((-7) \\div 2) = -4
              /\\ ((-7) % 2) = 1
              /\\ (-7 \\div 2) = -3
              /\\ (-7 % 2) = -1
        ====
        """
        let module = try TLAParser.parseModule(src)
        let eval = try TLAEvaluator(module: module)
        let env = eval.env(for: TLAState(["x": .int(0)]))
        #expect(try eval.evalBool(.identifier("SetOps"), in: env))
        #expect(try eval.evalBool(.identifier("SeqOps"), in: env))
        #expect(try eval.evalBool(.identifier("FuncRecOps"), in: env))
    }

    @Test("Solves classic DieHard water jug TLA+ spec with shortest BFS trace")
    func dieHardClassic() throws {
        let tla = """
        ---- MODULE DieHard ----
        EXTENDS Integers
        VARIABLES small, big

        Init ==
          /\\ small = 0
          /\\ big = 0

        FillSmall == /\\ small' = 3 /\\ UNCHANGED big
        FillBig == /\\ big' = 5 /\\ UNCHANGED small
        EmptySmall == /\\ small' = 0 /\\ UNCHANGED big
        EmptyBig == /\\ big' = 0 /\\ UNCHANGED small

        SmallToBig ==
          IF small + big <= 5
          THEN /\\ big' = small + big
               /\\ small' = 0
          ELSE /\\ big' = 5
               /\\ small' = small - (5 - big)

        BigToSmall ==
          IF small + big <= 3
          THEN /\\ small' = small + big
               /\\ big' = 0
          ELSE /\\ small' = 3
               /\\ big' = big - (3 - small)

        Next ==
          \\/ FillSmall
          \\/ FillBig
          \\/ EmptySmall
          \\/ EmptyBig
          \\/ SmallToBig
          \\/ BigToSmall

        NotSolved == big # 4
        ====
        """
        let cfg = """
        INIT Init
        NEXT Next
        INVARIANT NotSolved
        """
        let module = try TLAParser.parseModule(tla)
        let config = try TLAConfigParser.parse(cfg)
        let checker = TLAModelChecker(module: module, config: config)
        let result = try checker.check()

        #expect(!result.passed)
        let ce = try #require(result.counterexample)
        #expect(ce.kind == .invariant)
        #expect(ce.propertyName == "NotSolved")
        // Minimal solution takes 6 transitions (7 states including Init)
        #expect(ce.steps.count == 7)
        #expect(ce.steps.last?.state["big"] == .int(4))
    }

    @Test("Detects deadlock when no transitions are enabled")
    func deadlockDetection() throws {
        let tla = """
        ---- MODULE DeadlockTest ----
        EXTENDS Integers
        VARIABLES n
        Init == n = 0
        Next == n < 2 /\\ n' = n + 1
        ====
        """
        let module = try TLAParser.parseModule(tla)
        let checker = TLAModelChecker(module: module, config: TLAConfig(initName: "Init", nextName: "Next"))
        let result = try checker.check()

        #expect(!result.passed)
        #expect(result.counterexample?.kind == .deadlock)
        #expect(result.counterexample?.steps.last?.state["n"] == .int(2))
    }

    @Test("Verifies liveness <>P fails without fairness and passes with WF")
    func weakFairnessLiveness() throws {
        let base = """
        ---- MODULE LiveCounter ----
        EXTENDS Integers
        VARIABLES x
        vars == <<x>>
        Init == x = 0
        Step == x < 3 /\\ x' = x + 1
        Done == x = 3 /\\ UNCHANGED x
        Next == Step \\/ Done
        ReachesThree == <>(x = 3)
        """
        let unfairSpec = base + "\nSpec == Init /\\ [][Next]_vars\n====\n"
        let fairSpec = base + "\nSpec == Init /\\ [][Next]_vars /\\ WF_vars(Step)\n====\n"
        let cfg = try TLAConfigParser.parse("SPECIFICATION Spec\nPROPERTY ReachesThree\n")

        let unfairResult = try TLAModelChecker(module: TLAParser.parseModule(unfairSpec), config: cfg).check()
        #expect(!unfairResult.passed)
        #expect(unfairResult.counterexample?.kind == .liveness)
        #expect(unfairResult.counterexample?.loopStartIndex != nil)

        let fairResult = try TLAModelChecker(module: TLAParser.parseModule(fairSpec), config: cfg).check()
        #expect(fairResult.passed)
    }

    @Test("Distinguishes Strong Fairness (SF) from Weak Fairness (WF)")
    func strongVsWeakFairness() throws {
        // Classic SF vs WF benchmark:
        // State toggles between 0 and 1 via Toggle; Finish is only enabled at state 1 (goes to 2).
        // Under WF(Finish), cycling 0 <-> 1 forever is fair because Finish is disabled at 0!
        // Under SF(Finish), cycling 0 <-> 1 is unfair because Finish is enabled infinitely often!
        let common = """
        ---- MODULE SFvsWF ----
        EXTENDS Integers
        VARIABLES s
        vars == <<s>>
        Init == s = 0
        Toggle == (s = 0 /\\ s' = 1) \\/ (s = 1 /\\ s' = 0)
        Finish == s = 1 /\\ s' = 2
        Stay == s = 2 /\\ UNCHANGED s
        Next == Toggle \\/ Finish \\/ Stay
        EventuallyDone == <>(s = 2)
        """
        let wfMod = try TLAParser.parseModule(
            common + "\nSpec == Init /\\ [][Next]_vars /\\ WF_vars(Toggle) /\\ WF_vars(Finish)\n====\n"
        )
        let sfMod = try TLAParser.parseModule(
            common + "\nSpec == Init /\\ [][Next]_vars /\\ WF_vars(Toggle) /\\ SF_vars(Finish)\n====\n"
        )
        let cfg = try TLAConfigParser.parse("SPECIFICATION Spec\nPROPERTY EventuallyDone\n")

        let wfRes = try TLAModelChecker(module: wfMod, config: cfg).check()
        #expect(!wfRes.passed)
        #expect(wfRes.counterexample?.kind == .liveness)

        let sfRes = try TLAModelChecker(module: sfMod, config: cfg).check()
        #expect(sfRes.passed)
    }

    @Test("Verifies Mutex safety and starvation-freedom (P ~> Q) under quantized WF")
    func mutexLiveness() throws {
        let tla = """
        ---- MODULE Mutex ----
        EXTENDS Integers
        VARIABLES pc, turn
        Procs == {1, 2}
        vars == <<pc, turn>>
        Init == /\\ pc = [p \\in Procs |-> "idle"]
                /\\ turn = 1
        Request(p) == /\\ pc[p] = "idle"
                      /\\ pc' = [pc EXCEPT ![p] = "wait"]
                      /\\ UNCHANGED turn
        Enter(p) == /\\ pc[p] = "wait"
                    /\\ turn = p
                    /\\ pc' = [pc EXCEPT ![p] = "crit"]
                    /\\ UNCHANGED turn
        Exit(p) == /\\ pc[p] = "crit"
                   /\\ pc' = [pc EXCEPT ![p] = "idle"]
                   /\\ turn' = IF p = 1 THEN 2 ELSE 1
        PassTurn(p) == /\\ pc[p] = "idle"
                       /\\ turn = p
                       /\\ turn' = IF p = 1 THEN 2 ELSE 1
                       /\\ UNCHANGED pc
        Next == \\E p \\in Procs : Request(p) \\/ Enter(p) \\/ Exit(p) \\/ PassTurn(p)
        Spec ==
          /\\ Init
          /\\ [][Next]_vars
          /\\ \\A p \\in Procs : WF_vars(Enter(p))
          /\\ \\A p \\in Procs : WF_vars(Exit(p))
          /\\ \\A p \\in Procs : WF_vars(PassTurn(p))
        MutualExclusion == ~(pc[1] = "crit" /\\ pc[2] = "crit")
        StarvationFree == \\A p \\in Procs : (pc[p] = "wait") ~> (pc[p] = "crit")
        ====
        """
        let cfg = try TLAConfigParser.parse("SPECIFICATION Spec\nINVARIANT MutualExclusion\nPROPERTY StarvationFree\n")
        let result = try TLAModelChecker(module: TLAParser.parseModule(tla), config: cfg).check()
        #expect(result.passed)
        #expect(result.statistics.distinctStates > 4)
    }

    @Test("Round-trips formatted TLA+ module cleanly back through TLAParser")
    func formatterRoundTrip() throws {
        let module = TLAModule(
            name: "RoundTrip",
            extends: ["Integers"],
            variables: ["x"],
            definitions: [
                TLADefinition(name: "Init", body: .binary(.eq, .identifier("x"), .int(0))),
                TLADefinition(
                    name: "Next",
                    body: .conj([
                        .binary(.lt, .identifier("x"), .int(5)),
                        .binary(.eq, .primed("x"), .binary(.add, .identifier("x"), .int(1))),
                    ])
                ),
                TLADefinition(name: "Safe", body: .binary(.lte, .identifier("x"), .int(5))),
            ]
        )
        let formatted = TLAFormatter.format(module: module)
        let reparsed = try TLAParser.parseModule(formatted)
        let cfg = TLAConfig(initName: "Init", nextName: "Next", invariants: ["Safe"], checkDeadlock: false)
        let res = try TLAModelChecker(module: reparsed, config: cfg).check()
        #expect(res.passed)
        #expect(res.statistics.distinctStates == 6)
    }

    @Test("Coverage report tracks action hits and flags unreachable dead actions")
    func coverageTracksHitsAndDeadActions() throws {
        let tla = """
        ---- MODULE CoverageSpec ----
        EXTENDS Integers
        VARIABLES x
        Init == x = 0
        Inc == x < 3 /\\ x' = x + 1
        Unreachable == x = 99 /\\ x' = 100
        Next == Inc \\/ Unreachable
        ====
        """
        let module = try TLAParser.parseModule(tla)
        let cfg = TLAConfig(initName: "Init", nextName: "Next", checkDeadlock: false)
        let res = try TLAModelChecker(module: module, config: cfg).check()

        #expect(res.passed)
        #expect(res.coverage.deadActions == ["Unreachable"])
        #expect(res.coverage.coveredCount == 1)
        #expect(res.coverage.coveragePercentage == 50.0)
        let report = TLADiagnostics.formatText(result: res, moduleName: "CoverageSpec", includeCoverage: true)
        #expect(report.contains("Unreachable"))
        #expect(report.contains("UNREACHABLE (0 hits)"))
    }
}
