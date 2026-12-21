import Foundation
import Testing
import VouchCore

@Suite("VouchCore Comprehensive Coverage")
struct VouchCoreCoverageTests {
    @Test("TLAValue helpers, equality, hashing, ordering, and descriptions")
    func valueOperationsAndFormatting() {
        let seq = TLAValue.sequence([.int(10), .int(20)])
        let equivFn = TLAValue.makeFunction(pairs: [(.int(1), .int(10)), (.int(2), .int(20))])
        #expect(seq == equivFn)
        #expect(equivFn == seq)
        #expect(seq != TLAValue.makeFunction(pairs: [(.int(1), .int(10))]))
        #expect(seq != TLAValue.makeFunction(pairs: [(.int(1), .int(99)), (.int(2), .int(20))]))

        #expect(TLAValue.bool(true).boolValue == true)
        #expect(TLAValue.int(1).boolValue == nil)
        #expect(TLAValue.string("hi").stringValue == "hi")
        #expect(TLAValue.int(1).stringValue == nil)
        #expect(TLAValue.int(1).setElements == nil)
        #expect(TLAValue.int(1).sequenceElements == nil)

        #expect(seq.domain == [.int(1), .int(2)])
        #expect(TLAValue.sequence([]).domain == [])
        #expect(equivFn.domain == [.int(1), .int(2)])
        #expect(TLAValue.int(5).domain == nil)

        #expect(seq.apply(.int(2)) == .int(20))
        #expect(seq.apply(.int(3)) == nil)
        #expect(equivFn.apply(.int(99)) == nil)
        #expect(TLAValue.int(5).apply(.int(1)) == nil)

        #expect(seq.updated(at: .int(1), to: .int(99)) == .sequence([.int(99), .int(20)]))
        #expect(seq.updated(at: .int(5), to: .int(99)) == nil)
        #expect(equivFn.updated(at: .int(5), to: .int(99)) == nil)
        #expect(TLAValue.int(5).updated(at: .int(1), to: .int(2)) == nil)

        // Hashing & ordering across all value kinds
        let values: [TLAValue] = [
            .bool(false),
            .bool(true),
            .int(1),
            .int(2),
            .string("a\"\\b"),
            .modelValue("m1"),
            .modelValue("m2"),
            .makeSet([.int(1)]),
            .makeSet([.int(1), .int(2)]),
            .sequence([.int(1)]),
            .sequence([.int(1), .int(2)]),
            .makeFunction([:]),
            .makeRecord(["a": .int(1), "b": .int(2)]),
            .makeFunction([.int(1): .string("x"), .int(2): .string("y")]),
        ]
        let setOfValues = Set(values)
        #expect(setOfValues.count == values.count)
        let sorted = values.sorted()
        #expect(sorted.count == values.count)
        #expect(TLAValue.makeFunction([.int(1): .int(1)]) < TLAValue.makeFunction([.int(1): .int(2)]))
        #expect(TLAValue.makeFunction([.int(1): .int(1)]) < TLAValue.makeFunction([.int(2): .int(1)]))
        #expect(!(TLAValue.int(1) < TLAValue.int(1)))

        // Descriptions
        #expect(TLAValue.string("a\"\\b").description == "\"a\\\"\\\\b\"")
        #expect(TLAValue.makeSet([.int(1), .int(2)]).description == "{1, 2}")
        #expect(TLAValue.sequence([.int(1), .int(2)]).description == "<<1, 2>>")
        #expect(TLAValue.makeFunction([:]).description == "<<>>")
        #expect(TLAValue.makeRecord(["a": .int(1)]).description == "[a |-> 1]")
        #expect(TLAValue.makeFunction([.int(1): .int(2)]).description == "(1 :> 2)")
    }

    @Test("TLALexer & TLAParser comments, escapes, operators, CASE, record/func sets, and error messages")
    func lexerAndParserFullSurface() throws {
        let src = #"""
        ---- MODULE FullSyntax ----
        EXTENDS Integers, Sequences, FiniteSets
        CONSTANTS C1, C2
        VARIABLES x, y
        ----
        ASSUME C1 /= C2
        LOCAL Helper(a, b) == a + b
        \* line comment
        (* outer (* nested *) comment *)
        Escaped == "line\n\t\r\"\\\x"
        Init ==
            /\ x = 0
            /\ y = 0
        Next ==
            \/ /\ x = 0 /\ x' = 1 /\ UNCHANGED <<y>>
            \/ /\ x = 1 /\ y' = 1 /\ UNCHANGED x
        CaseExpr(v) ==
            CASE v = 0 -> "zero"
              [] v = 1 -> "one"
              [] OTHER -> "many"
        ComplexExpr ==
            /\ TRUE => (FALSE <=> FALSE)
            /\ 1 =< 2 /\ 2 >= 1 /\ 1 /= 2
            /\ \A a, b \in {1, 2} : a + b >= 2
            /\ \E a \in {1}, b \in {2} : a < b
            /\ {} = {} /\ <<>> = <<>>
            /\ [a : {1}, b : {2}] /= {}
            /\ [{1} -> {2, 3}] /= {}
            /\ DOMAIN <<1, 2>> = {1, 2}
            /\ SUBSET {1} /= {}
            /\ UNION {{1}, {2}} = {1, 2}
            /\ ENABLED Next
            /\ (1 :> 10 @@ 2 :> 20)[1] = 10
        ActionForm == <<Next>>_<<x, y>>
        StutterForm == [Next]_<<x, y>>
        ====
        """#
        let mod = try TLAParser.parseModule(src)
        #expect(mod.constants == ["C1", "C2"])
        #expect(mod.assumptions.count == 1)
        #expect(mod.definition(named: "Helper")?.isLocal == true)

        // parseExpression valid + trailing error
        let parsedExpr = try TLAParser.parseExpression("1 + 2")
        #expect(parsedExpr == .binary(.add, .int(1), .int(2)))
        do {
            _ = try TLAParser.parseExpression("1 2")
            Issue.record("Expected trailing token error")
        } catch let err as TLAParseError {
            #expect(err.description.contains("Unexpected trailing token"))
        }

        // Lexer error cases
        for badSrc in ["\"unterminated", "\"bad\\", "\\unknownop", "@?~"] {
            do {
                var lex = TLALexer(badSrc)
                _ = try lex.tokenize()
                Issue.record("Expected lex error for \(badSrc)")
            } catch let err as TLALexError {
                #expect(err.description.contains("TLA+ lex error"))
            }
        }

        // Parser error cases
        let badExprs = ["(1 + 2)'", "1 + )", "[1 2]"]
        for bad in badExprs {
            do {
                _ = try TLAParser.parseExpression(bad)
                Issue.record("Expected parse error for \(bad)")
            } catch let err as TLAParseError {
                #expect(err.description.contains("TLA+ parse error"))
            }
        }
        do {
            _ = try TLAParser.parseModule("---- MODULE Bad ----\n123\n====")
            Issue.record("Expected top-level parse error")
        } catch let err as TLAParseError {
            #expect(err.description.contains("Unexpected token"))
        }
    }

    @Test("TLAConfigParser covers all directives, constant formats, comments, and errors")
    func configParserFullSurface() throws {
        let cfgText = #"""
        \* comment line
        SPECIFICATION Spec
        INIT Init
        NEXT Next
        CONSTANTS
          K1 = 5
          K2 = m1
          K3 = {p1, p2}
          K4 = {}
          K5
        CONSTANT K6 = 1 + 2
        CONSTRAINTS C1
          C2
        INVARIANT
          Inv1
          Inv2
        PROPERTY
          Prop1
          Prop2
        CHECK_DEADLOCK FALSE
        CHECK_DEADLOCK TRUE
        """#
        let cfg = try TLAConfigParser.parse(cfgText)
        #expect(cfg.specification == "Spec")
        #expect(cfg.initName == "Init")
        #expect(cfg.nextName == "Next")
        #expect(cfg.constants.count == 6)
        #expect(cfg.constraints == ["C1", "C2"])
        #expect(cfg.invariants == ["Inv1", "Inv2"])
        #expect(cfg.properties == ["Prop1", "Prop2"])
        #expect(cfg.checkDeadlock == true)

        let badConfigs = [
            "SPECIFICATION",
            "INIT",
            "NEXT",
            "CHECK_DEADLOCK MAYBE",
            "UNKNOWN_THING",
            "CONSTANT = 1",
        ]
        for bad in badConfigs {
            do {
                _ = try TLAConfigParser.parse(bad)
                Issue.record("Expected config parse error for \(bad)")
            } catch let err as TLAConfigParseError {
                #expect(err.description.contains("TLA+ .cfg parse error"))
            }
        }
    }

    @Test("TLAEvaluator evaluates all standard operators, Init/Next forms, and reports clear errors")
    func evaluatorFullSurface() throws {
        let src = #"""
        ---- MODULE EvalAll ----
        EXTENDS Integers, Sequences, FiniteSets
        CONSTANTS CVal, CMod, CSet, CExpr, CDefault
        VARIABLES x, y
        Helper(a) == a * 2
        InitHelper(v) == x = v
        Init ==
            /\ LET start == 0 IN (InitHelper(start) \/ InitHelper(0))
            /\ \E y0 \in {0} : IF y0 = 0 THEN y \in {0} ELSE y = 1
            /\ x = 0
        Step(d) ==
            /\ x' \in {x + d}
            /\ UNCHANGED <<y>>
        Next ==
            \/ LET delta == 1 IN Step(delta)
            \/ ([x' = x + 1 /\ y' = y]_<<x, y>> /\ <<x' = x + 1 /\ y' = y>>_<<x, y>>)
        AllOps ==
            /\ (FALSE \/ TRUE)
            /\ (FALSE => FALSE) /\ (TRUE => TRUE)
            /\ (TRUE <=> TRUE)
            /\ (1 \in {1, 2}) /\ (3 \notin {1, 2}) /\ ({1} \subseteq {1, 2})
            /\ ({1} \X {2}) = {<<1, 2>>}
            /\ (2 ^ 3) = 8
            /\ (DOMAIN <<10, 20>>) = {1, 2}
            /\ Cardinality(SUBSET {1, 2}) = 4
            /\ UNION {{1}, {2, 3}} = {1, 2, 3}
            /\ IsFiniteSet({1, 2})
            /\ Cardinality(<<1, 2, 3>>) = 3
            /\ SubSeq(<<10, 20, 30>>, 2, 3) = <<20, 30>>
            /\ SubSeq(<<10, 20>>, 3, 1) = <<>>
            /\ Min(3, 7) = 3 /\ Max(3, 7) = 7
            /\ ToString(42) = "42"
            /\ PrintT("ok")
            /\ ENABLED Next
            /\ (CASE x = 99 -> 1 [] x = 0 -> 2 [] OTHER -> 3) = 2
            /\ (CASE x = 99 -> 1 [] OTHER -> 3) = 3
            /\ (1 :> 10 @@ <<20, 30>>)[1] = 10
            /\ [a : {1}, b : {2, 3}] = {[a |-> 1, b |-> 2], [a |-> 1, b |-> 3]}
            /\ Cardinality([{1, 2} -> {0, 1}]) = 4
            /\ ([a \in {1}, b \in {2} |-> a + b])[1, 2] = 3
            /\ ([[a \in {1}, b \in {2} |-> a + b] EXCEPT ![1, 2] = 9])[1, 2] = 9
            /\ Helper(3) = 6
            /\ \A k \in {1, 2} : k > 0
            /\ \E k \in {1, 2} : k = 2
            /\ CVal = 10 /\ CMod = CMod /\ CDefault = CDefault /\ Cardinality(CSet) = 2 /\ CExpr = 3
        ====
        """#
        let mod = try TLAParser.parseModule(src)
        var cfg = TLAConfig()
        cfg.constants["CVal"] = .value(.int(10))
        cfg.constants["CMod"] = .modelValue("m1")
        cfg.constants["CSet"] = .modelValueSet(["a", "b"])
        cfg.constants["CExpr"] = .expr(.binary(.add, .int(1), .int(2)))
        // Unassigned CONSTANT must fail loudly like TLC
        #expect(throws: TLAEvalError.self) {
            _ = try TLAEvaluator(module: mod, config: cfg)
        }
        cfg.constants["CDefault"] = .modelValue("CDefault")
        let evaluator = try TLAEvaluator(module: mod, config: cfg)

        let inits = try evaluator.enumerateInitialStates(initExpr: .identifier("Init"))
        #expect(inits.count == 1)
        let s0 = inits[0]
        #expect(try evaluator.evalBool(.identifier("AllOps"), in: evaluator.env(for: s0)) == true)

        let nexts = try evaluator.enumerateTransitions(actionExpr: .identifier("Next"), from: s0)
        #expect(!nexts.isEmpty)
        let s1 = nexts[0].nextState

        // Evaluate action predicates directly with next state
        let pairEnv = evaluator.env(for: s0, next: s1)
        #expect(try evaluator.eval(.primed("x"), in: pairEnv) == .int(1))
        #expect(try evaluator.evalBool(.unchanged(["y"]), in: pairEnv) == true)
        #expect(try evaluator.evalBool(.unchanged(["x"]), in: pairEnv) == false)
        #expect(try evaluator
            .evalBool(.stutterAction(action: .bool(false), vars: .identifier("y")), in: pairEnv) == true)
        #expect(try evaluator.evalBool(.angleAction(action: .bool(true), vars: .identifier("x")), in: pairEnv) == true)

        // Error branches in Evaluator
        let errorExprs = [
            "@",
            "UnknownIdent",
            "x'",
            "(<<1>>)[5]",
            "([a |-> 1]).missing",
            "CASE FALSE -> 1",
            "CHOOSE z : z = 1",
            "CHOOSE z \\in {1, 2} : z > 9",
            "UNCHANGED x",
            "WF_x(Next)",
            "<>TRUE",
            "TRUE ~> FALSE",
            "DOMAIN 5",
            "UNION {1}",
            "1 \\in 2",
            "1 \\notin 2",
            "1 \\subseteq 2",
            "1 \\X 2",
            "4 \\div 0",
            "4 % 0",
            "2 ^ -1",
            "1 \\o 2",
            "1 @@ 2",
            "Helper(1, 2)",
            "Cardinality(1, 2)",
            "Cardinality(1)",
            "IsFiniteSet(1)",
            "Len(1)",
            "Head(<<>>)",
            "Tail(<<>>)",
            "Append(1, 2)",
            "SubSeq(1, 1, 1)",
            "SubSeq(<<1>>, 1, 5)",
            "Min(1)",
            "Max(1)",
            "ToString(1, 2)",
            "NoSuchOp(1)",
            "[<<1>> EXCEPT ![5] = 2]",
        ]
        let baseEnv = evaluator.env(for: s0)
        for exprText in errorExprs {
            let expr = try TLAParser.parseExpression(exprText)
            do {
                _ = try evaluator.eval(expr, in: baseEnv)
                Issue.record("Expected TLAEvalError for \(exprText)")
            } catch let err as TLAEvalError {
                #expect(err.description.contains("TLA+ evaluation error"))
            }
        }
        // Type mismatch errors
        do {
            _ = try evaluator.evalBool(.int(1), in: baseEnv)
            Issue.record("Expected bool type error")
        } catch is TLAEvalError {}
        do {
            _ = try evaluator.evalInt(.bool(true), in: baseEnv)
            Issue.record("Expected int type error")
        } catch is TLAEvalError {}
        do {
            _ = try evaluator.evalSet(.int(1), in: baseEnv)
            Issue.record("Expected set type error")
        } catch is TLAEvalError {}
    }

    @Test(
        "ModelChecker, LivenessChecker, Diagnostics, and TLAFormatter cover constraints, DFS, temporal formulas, JSON, and config formatting"
    )
    func modelCheckerLivenessDiagnosticsAndFormatter() throws {
        // 1. Constraint + DFS + maxStates + initial invariant violation
        let countSpec = """
        ---- MODULE CounterSpec ----
        EXTENDS Integers
        VARIABLES x
        Init == x = 0
        Inc == x' = x + 1
        Next == Inc
        Bound == x <= 3
        BadInit == x > 0
        AlwaysSmall == [](x <= 3)
        AlwaysWithinNext == [](x <= 4)
        AlwaysFail == [](x < 2)
        InitPred == x = 1
        ====
        """
        let mod = try TLAParser.parseModule(countSpec)

        var cfgConstraint = TLAConfig()
        cfgConstraint.initName = "Init"
        cfgConstraint.nextName = "Next"
        cfgConstraint.constraints = ["Bound"]
        cfgConstraint.properties = ["AlwaysWithinNext"]
        cfgConstraint.checkDeadlock = false
        let resConstraint = try TLAModelChecker(
            module: mod,
            config: cfgConstraint,
            options: ModelCheckOptions(maxStates: 100, checkDeadlock: false, strategy: .dfs)
        ).check()
        #expect(resConstraint.passed)
        #expect(resConstraint.statistics.distinctStates == 4)

        // Like TLC, `[]P` under PROPERTY is checked on CONSTRAINT-excluded successors too.
        var cfgExcludedProp = cfgConstraint
        cfgExcludedProp.properties = ["AlwaysSmall"]
        let resExcludedProp = try TLAModelChecker(
            module: mod,
            config: cfgExcludedProp,
            options: ModelCheckOptions(maxStates: 100, checkDeadlock: false, strategy: .dfs)
        ).check()
        #expect(!resExcludedProp.passed)
        #expect(resExcludedProp.counterexample?.kind == .invariant)
        #expect(resExcludedProp.counterexample?.propertyName == "AlwaysSmall")
        #expect(resExcludedProp.counterexample?.steps.last?.state["x"] == .int(4))

        // State limit hit + Diagnostics text + JSON + coverage
        var cfgLimit = TLAConfig()
        cfgLimit.initName = "Init"
        cfgLimit.nextName = "Next"
        cfgLimit.checkDeadlock = false
        let resLimit = try TLAModelChecker(
            module: mod,
            config: cfgLimit,
            options: ModelCheckOptions(maxStates: 3, checkDeadlock: false)
        ).check()
        #expect(resLimit.statistics.hitStateLimit)
        let diagLimit = TLADiagnostics.formatText(result: resLimit, moduleName: "CounterSpec", includeCoverage: true)
        #expect(diagLimit.contains("max state limit"))
        #expect(diagLimit.contains("Coverage"))
        let jsonLimit = TLADiagnostics.formatJSON(result: resLimit, moduleName: "CounterSpec")
        #expect(jsonLimit.contains("\"hitStateLimit\" : true"))
        #expect(TLADiagnostics.formatCoverage(CoverageReport(actions: [], totalTransitions: 0))
            .contains("no actions recorded"))

        // Initial invariant violation
        var cfgBadInit = TLAConfig()
        cfgBadInit.initName = "Init"
        cfgBadInit.nextName = "Next"
        cfgBadInit.invariants = ["BadInit"]
        let resBadInit = try TLAModelChecker(module: mod, config: cfgBadInit).check()
        #expect(!resBadInit.passed)
        #expect(resBadInit.counterexample?.kind == .invariant)

        // Safety []P failing + bare initial predicate property failing
        var cfgPropFail = TLAConfig()
        cfgPropFail.initName = "Init"
        cfgPropFail.nextName = "Next"
        cfgPropFail.constraints = ["Bound"]
        cfgPropFail.properties = ["AlwaysFail"]
        cfgPropFail.checkDeadlock = false
        let resPropFail = try TLAModelChecker(module: mod, config: cfgPropFail).check()
        #expect(!resPropFail.passed)

        var cfgInitPropFail = cfgPropFail
        cfgInitPropFail.properties = ["InitPred"]
        let resInitPropFail = try TLAModelChecker(module: mod, config: cfgInitPropFail).check()
        #expect(!resInitPropFail.passed)

        // Missing definition error paths in TLAModelChecker
        var badCfgs: [TLAConfig] = []
        var c1 = TLAConfig(); c1.specification = "MissingSpec"; badCfgs.append(c1)
        var c2 = TLAConfig(); c2.initName = "MissingInit"; c2.nextName = "Next"; badCfgs.append(c2)
        var c3 = TLAConfig(); c3.initName = "Init"; c3.nextName = "MissingNext"; badCfgs.append(c3)
        var c4 = TLAConfig(); c4.initName = "Init"; c4.nextName = "Next"; c4.invariants = ["MissingInv"]; badCfgs
            .append(c4)
        var c5 = TLAConfig(); c5.initName = "Init"; c5.nextName = "Next"; c5.constraints = ["MissingCon"]; badCfgs
            .append(c5)
        var c6 = TLAConfig(); c6.initName = "Init"; c6.nextName = "Next"; c6.constraints = ["Bound"]; c6
            .properties = ["MissingProp"]; c6.checkDeadlock = false; badCfgs.append(c6)
        for badCfg in badCfgs {
            do {
                _ = try TLAModelChecker(module: mod, config: badCfg).check()
                Issue.record("Expected missing definition error")
            } catch is TLAEvalError {}
        }

        // 2. Liveness: []<>P, <>[]P, P => <>Q, conjunction of properties, failing lasso with prefix + cycle, SF_vars
        let liveSpec = """
        ---- MODULE LiveSpec ----
        EXTENDS Integers
        VARIABLES x
        Init == x = 0
        GoOne == x = 0 /\\ x' = 1
        Toggle == (x = 1 /\\ x' = 2) \\/ (x = 2 /\\ x' = 1)
        Next == GoOne \\/ Toggle
        Spec == Init /\\ [][Next]_x /\\ WF_x(GoOne) /\\ \\A p \\in {1} : SF_x(Toggle)
        AlwaysEvtOne == []<>(x = 1)
        AlwaysEvtZero == []<>(x = 0)
        EvtAlwaysOne == <>[](x = 1)
        LeadsToFail == []((x = 1) => <>(x = 9))
        Compound == AlwaysEvtOne /\\ AlwaysEvtZero
        ====
        """
        let liveMod = try TLAParser.parseModule(liveSpec)
        var liveCfg = TLAConfig()
        liveCfg.specification = "Spec"
        liveCfg.checkDeadlock = false

        liveCfg.properties = ["AlwaysEvtOne"]
        #expect(try TLAModelChecker(module: liveMod, config: liveCfg).check().passed)

        for prop in ["AlwaysEvtZero", "EvtAlwaysOne", "LeadsToFail", "Compound"] {
            liveCfg.properties = [prop]
            let r = try TLAModelChecker(module: liveMod, config: liveCfg).check()
            #expect(!r.passed)
            let formatted = TLADiagnostics.formatText(result: r, moduleName: "LiveSpec", includeCoverage: true)
            #expect(formatted.contains("loops back to State"))
            let json = TLADiagnostics.formatJSON(result: r, moduleName: "LiveSpec")
            #expect(json.contains("loopStartIndex"))
            if let ce = r.counterexample {
                let swiftTest = TLADiagnostics.formatSwiftTest(counterexample: ce, moduleName: "LiveSpec")
                #expect(swiftTest.contains("Cycle loops back"))
            }
        }

        // 3. TLAFormatter full module & config coverage
        var fullCfg = TLAConfig()
        fullCfg.initName = "Init"
        fullCfg.nextName = "Next"
        fullCfg.constants["A"] = .value(.int(1))
        fullCfg.constants["B"] = .expr(.int(2))
        fullCfg.constants["C"] = .modelValue("m")
        fullCfg.constants["D"] = .modelValueSet(["m1", "m2"])
        fullCfg.constraints = ["Bound"]
        fullCfg.invariants = ["Inv"]
        fullCfg.properties = ["Prop"]
        fullCfg.checkDeadlock = false
        let formattedCfg = TLAFormatter.format(config: fullCfg)
        #expect(formattedCfg.contains("CONSTANTS"))
        #expect(formattedCfg.contains("CONSTRAINT Bound"))
        #expect(formattedCfg.contains("CHECK_DEADLOCK FALSE"))

        let fmtMod = try TLAParser.parseModule(
            """
            ---- MODULE Fmt ----
            CONSTANTS C
            VARIABLES x
            ASSUME C = C
            D ==
                /\\ DOMAIN x = {a \\in {1, 2} : a > 0}
                /\\ {a + 1 : a \\in {1}} = {2}
                /\\ [a |-> 1].a = 1
                /\\ [a : {1}] = {[a |-> 1]}
                /\\ [{1} -> {2}] /= {}
                /\\ IF TRUE THEN 1 ELSE 2 = 1
                /\\ (CASE TRUE -> 1 [] OTHER -> 2) = 1
                /\\ (LET f(z) == z IN f(1)) = 1
                /\\ (\\A a \\in {1} : a = 1)
                /\\ (CHOOSE a \\in {1} : a = 1) = 1
                /\\ <<x' = x>>_x
                /\\ SF_x(x' = x)
            ====
            """
        )
        let formattedMod = TLAFormatter.format(module: fmtMod)
        #expect(formattedMod.contains("CONSTANTS C"))
        #expect(formattedMod.contains("ASSUME"))
        #expect(formattedMod.contains("SF_x"))
    }
}
