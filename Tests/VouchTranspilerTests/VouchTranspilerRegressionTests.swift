import Testing
import VouchCore
@testable import VouchTranspiler

/// Regression tests for the Swift-to-TLA+ transpiler: every case here used to produce a spec that meant something
/// different from the Swift source (and so could report a wrong PASS), or was accepted and then failed obscurely.
@Suite("VouchTranspiler Regression Tests")
struct VouchTranspilerRegressionTests {
    private func check(_ swift: String, tasks: Int = 2) throws -> ModelCheckResult {
        let out = try SwiftToTLATranspiler(options: TranspileOptions(defaultActorTasks: tasks))
            .transpile(source: swift, moduleName: "R")
        return try TLAModelChecker(module: out.module, config: out.config).check()
    }

    /// Asserts that transpiling `swift` is rejected, and that the message mentions every fragment in `mentioning`.
    private func expectRejected(
        _ swift: String,
        mentioning fragments: String...,
        sourceLocation: Testing.SourceLocation = #_sourceLocation
    ) {
        do {
            _ = try SwiftToTLATranspiler().transpile(source: swift, moduleName: "R")
            Issue.record("Expected the spec to be rejected, but it transpiled", sourceLocation: sourceLocation)
        } catch {
            let message = "\(error)"
            for fragment in fragments {
                #expect(message.contains(fragment), "\(message)", sourceLocation: sourceLocation)
            }
        }
    }

    // MARK: - Statements are never silently dropped

    @Test("Unmodelled statements (Task {}, do/catch, defer, unknown calls) are rejected, not dropped")
    func unmodelledStatementsAreRejected() {
        let template = { (stmt: String) in
            "var x = 0\nvar y = 0\nfunc step() {\n    y = 1\n    \(stmt)\n}\nfunc inv() -> Bool { x == 0 }"
        }
        expectRejected(template("Task { x = 8 }"), mentioning: "Unsupported statement", "'step'", "line 3")
        expectRejected(template("do { x = 99 } catch { x = 50 }"), mentioning: "'do { ... }'", "5:5")
        expectRejected(template("defer { x = 7 }"), mentioning: "'defer { ... }'")
        expectRejected(template("repeat { x = 7 }"), mentioning: "'repeat { ... }'")
        expectRejected(template("logSomething()"), mentioning: "Unsupported statement", "logSomething")
        expectRejected(template("x.frobnicate()"), mentioning: "Unsupported statement")
        expectRejected(template("x"), mentioning: "Unsupported statement")
        expectRejected(template("_ = compute()"), mentioning: "Unsupported statement", "compute")
        expectRejected(template("continue"), mentioning: "'continue'")
        expectRejected(template("fallthrough"), mentioning: "'fallthrough'")
        expectRejected(template("break\n    x = 1"), mentioning: "'break'")
    }

    @Test("self.-prefixed mutations and toggle() are modelled")
    func selfPrefixedMutationsAndToggle() throws {
        let spec = """
        struct S {
            var items: [Int] = []
            var bag: Set<Int> = []
            var flag = false
            mutating func go() {
                guard !flag else { return }
                self.items.append(1)
                self.bag.insert(2)
                self.flag.toggle()
            }
            var untouched: Bool { flag == false && items.isEmpty && bag.isEmpty }
        }
        """
        let res = try check(spec)
        #expect(res.outcome == .failed)
        #expect(res.counterexample?.propertyName == "untouched")
        let last = res.counterexample?.steps.last?.state
        #expect(last?["flag"] == .bool(true))
        #expect(last?["items"] == .sequence([.int(1)]))
        #expect(last?["bag"] == .set([.int(2)]))
    }

    @Test("Calls to the spec's own actions are rejected instead of losing their effect")
    func ownMethodCallsAreRejected() {
        expectRejected(
            """
            struct S {
                var n = 0
                mutating func reset() { n = 0 }
                mutating func go() { n = 1; reset() }
                var inv: Bool { n == 0 }
            }
            """,
            mentioning: "calls 'reset()'", "'go'"
        )
        expectRejected(
            """
            actor A {
                var n = 0
                func reset() async { n = 0 }
                func go() async { n = 1; await self.reset() }
            }
            """,
            mentioning: "calls 'reset()'"
        )
    }

    @Test("Calls to unknown functions in expressions are rejected at transpile time")
    func unknownFunctionCallsAreRejected() {
        expectRejected(
            "var x = 0\nfunc step() { x = compute(x) }",
            mentioning: "unknown function 'compute", "'step'"
        )
    }

    // MARK: - await splitting

    /// A classic lost update: both tasks read `value`, suspend, then write `old + 1`.
    private func lostUpdateActor(suspension: String) -> String {
        """
        @Tasks(2)
        @NoDeadlock
        actor Counter {
            var value = 0
            var done = 0
            var mode = 0
            func bump() async throws {
                guard done < 2 else { return }
                let old = value
                \(suspension)
                value = old + 1
                done += 1
            }
            var noLostUpdate: Bool { value == done }
        }
        """
    }

    @Test(
        "Every supported await shape is a real suspension point (lost update is found)",
        arguments: [
            "await compute()",
            "try await compute()",
            "_ = await compute()",
            "_ = try await compute()",
            "let extra = await choose(in: 0...0)",
            "mode = await choose(in: 0...0)",
            "if mode == 0 { await compute() }",
            "if mode == 1 { mode = 0 } else { await compute() }",
            "switch mode {\ncase 0:\n    await compute()\ndefault:\n    mode = 0\n}",
            "switch mode {\ncase 1, 2:\n    mode = 0\ndefault:\n    try await compute()\n    break\n}",
            "either({ await compute() }, { try await other() })",
        ]
    )
    func awaitShapesSplit(suspension: String) throws {
        let res = try check(lostUpdateActor(suspension: suspension))
        #expect(res.outcome == .failed, "\(suspension)")
        #expect(res.counterexample?.propertyName == "noLostUpdate")
    }

    @Test("Without a suspension between read and write the same actor is safe (control)")
    func noAwaitNoLostUpdate() throws {
        let res = try check(lostUpdateActor(suspension: "mode = 0"))
        #expect(res.passed)
    }

    @Test("await inside a guard-else body is a suspension point and the else branch ends the call")
    func awaitInGuardElse() throws {
        let spec = """
        @Tasks(2)
        @NoDeadlock
        actor A {
            var ok = false
            var cleaned = 0
            var after = 0
            func run() async {
                guard after + cleaned < 2 else { return }
                guard ok else {
                    await cleanup()
                    cleaned += 1
                    return
                }
                after += 1
            }
            var neverPastGuard: Bool { after == 0 }
            var cleanedBounded: Bool { cleaned <= 3 }
        }
        """
        let res = try check(spec)
        #expect(res.passed)
        // Because the else body suspends, a second task can enter before `cleaned` is bumped: the bound of 2 that
        // an atomic (unsplit) translation would satisfy is exceeded.
        let tight = try check(spec.replacingOccurrences(of: "cleaned <= 3", with: "cleaned <= 2"))
        #expect(tight.counterexample?.propertyName == "cleanedBounded")
        let out = try SwiftToTLATranspiler().transpile(source: spec, moduleName: "R")
        #expect(out.tlaSource.contains("run_await_"))
    }

    @Test("`return await f()` suspends and then ends the call")
    func returnAwait() throws {
        let spec = """
        @Tasks(1)
        @NoDeadlock
        actor A {
            var n = 0
            func run() async {
                guard n == 0 else { return }
                n = 1
                return await finish()
            }
            var bounded: Bool { n <= 1 }
        }
        """
        let out = try SwiftToTLATranspiler().transpile(source: spec, moduleName: "R")
        #expect(out.tlaSource.contains("run_await_1_return"))
        #expect(try check(spec, tasks: 1).passed)
    }

    @Test("await in a position that cannot be split is rejected with an explicit message")
    func awaitInUnsupportedPositionIsRejected() {
        let actor = { (body: String) in
            "@Tasks(2)\nactor A {\n    var v = 0\n    func f() async {\n        \(body)\n    }\n}"
        }
        expectRejected(actor("if await check() { v = 1 }"), mentioning: "await in unsupported position", "'f'")
        expectRejected(actor("guard await check() else { return }"), mentioning: "await in unsupported position")
        expectRejected(
            actor("switch await mode() {\ndefault:\n    v = 1\n}"),
            mentioning: "await in unsupported position"
        )
        expectRejected(actor("v = 1 + await choose(in: 0...1)"), mentioning: "await in unsupported position")
        expectRejected(actor("v = id(await choose(in: 0...1))"), mentioning: "await in unsupported position")
        expectRejected(actor("await send(await choose(in: 0...1))"), mentioning: "await in unsupported position")
        expectRejected(actor("v = [await choose(in: 0...1)].count"), mentioning: "await in unsupported position")
        // The value of an arbitrary awaited call has no model.
        expectRejected(actor("v = await compute(v)"), mentioning: "no model", "choose(in:")
        expectRejected(actor("let r = await compute()"), mentioning: "no model")
    }

    @Test("A nested await in a non-actor spec is rejected too (never lowered as a plain call)")
    func nestedAwaitOutsideActorIsRejected() {
        expectRejected(
            "var x = 0\nfunc step() async { x = 1 + await choose(in: 0...1) }",
            mentioning: "await in unsupported position"
        )
    }

    @Test("`x = await choose(in:)` binds a nondeterministic result after the suspension")
    func awaitChooseAssignment() throws {
        let spec = """
        @Tasks(1)
        @NoDeadlock
        actor A {
            var v = 0
            func f() async {
                guard v == 0 else { return }
                v = await choose(in: 1...2)
            }
            var notTwo: Bool { v != 2 }
        }
        """
        let res = try check(spec, tasks: 1)
        #expect(res.outcome == .failed)
        #expect(res.counterexample?.steps.last?.state["v"] == .int(2))
    }

    // MARK: - throw / guard

    @Test("throw terminates the path: guard-else-throw does not fall through")
    func throwTerminatesPath() throws {
        let spec = """
        @NoDeadlock
        struct Bank {
            var balance = 1
            mutating func withdraw() throws {
                guard balance >= 1 else { throw BankError.insufficient }
                balance -= 1
            }
            var nonNegative: Bool { balance >= 0 }
        }
        """
        let res = try check(spec)
        #expect(res.passed)
        #expect(res.statistics.distinctStates == 2)
    }

    @Test("throw in the middle of an action keeps earlier mutations and skips later ones")
    func throwMidAction() throws {
        let spec = """
        @NoDeadlock
        struct S {
            var a = 0
            var b = 0
            mutating func go() throws {
                guard a == 0 else { return }
                a = 1
                if a == 1 {
                    throw Failure.boom
                }
                b = 1
            }
            var bUntouched: Bool { b == 0 }
            var aStays: Bool { a == 0 }
        }
        """
        let res = try check(spec)
        // `a = 1` happened (aStays is violated) but `b = 1` after the throw never runs.
        #expect(res.counterexample?.propertyName == "aStays")
        let relaxed = try check(spec.replacingOccurrences(of: "var aStays: Bool { a == 0 }", with: ""))
        #expect(relaxed.passed)
    }

    @Test("guard-else-return after earlier mutations keeps them instead of disabling the action")
    func guardAfterMutationKeepsEffects() throws {
        let spec = """
        @NoDeadlock
        struct S {
            var x = 0
            var z = 0
            mutating func go() {
                guard x == 0 else { return }
                x = 1
                guard z == 5 else { return }
                z = 9
            }
            var xStays: Bool { x == 0 }
        }
        """
        let res = try check(spec)
        #expect(res.outcome == .failed)
        #expect(res.counterexample?.propertyName == "xStays")
    }

    @Test("guard-else-return after an await returns the task to idle instead of blocking it")
    func guardAfterAwaitReturnsToIdle() throws {
        let spec = """
        @Tasks(1)
        actor A {
            var closed = false
            var n = 0
            var calls = 0
            func work() async {
                calls = 1
                closed = true
                await net()
                guard !closed else { return }
                n += 1
            }
            var neverIncrements: Bool { n == 0 }
        }
        """
        // Deadlock detection is ON: the old translation left the task stuck at its pc (spurious DEADLOCK).
        let res = try check(spec, tasks: 1)
        #expect(res.passed)
        let out = try SwiftToTLATranspiler(options: TranspileOptions(defaultActorTasks: 1))
            .transpile(source: spec, moduleName: "R")
        let checker = TLAModelChecker(module: out.module, config: out.config)
        _ = try checker.check()
        // The resume step has a branch that sends pc back to "idle" when the guard fails.
        #expect(out.tlaSource.contains("\"idle\""))
    }

    // MARK: - One spec per file

    @Test("A file with several types, or a type plus top-level declarations, is rejected")
    func multipleSpecsPerFileAreRejected() {
        expectRejected(
            """
            struct A { var x = 0
                mutating func a() { x = 1 } }
            actor B { var y = 0
                func b() { y = 5 }
                var bad: Bool { y == 0 } }
            """,
            mentioning: "2 types", "'A'", "'B'"
        )
        expectRejected(
            "struct A { var x = 0\n mutating func a() { x = 1 } }\nfunc topInv() -> Bool { false }",
            mentioning: "top-level declarations", "topInv"
        )
        expectRejected(
            "var stray = 0\nstruct A { var x = 0\n mutating func a() { x = 1 } }",
            mentioning: "top-level declarations", "stray"
        )
    }

    @Test("Top-level enums next to a single type are still allowed")
    func enumsNextToTypeAreAllowed() throws {
        let spec = """
        enum Phase { case idle, busy }
        @NoDeadlock
        struct S {
            var phase = Phase.idle
            mutating func go() {
                guard phase == .idle else { return }
                phase = .busy
            }
            var known: Bool { phase == .idle || phase == .busy }
        }
        """
        #expect(try check(spec).passed)
    }

    // MARK: - Collections

    @Test("Array isEmpty / count / contains use sequence semantics")
    func arrayCollectionSemantics() throws {
        let spec = """
        @NoDeadlock
        struct S {
            var items: [Int] = []
            var startedEmpty = false
            var seen = false
            var missing = true
            var size = 0
            mutating func go() {
                guard items.isEmpty else { return }
                startedEmpty = items.isEmpty
                items.append(3)
                seen = items.contains(3)
                missing = items.contains(4)
                size = items.count
            }
            var ok: Bool { items.isEmpty || (startedEmpty && seen && !missing && size == 1 && !items.isEmpty) }
        }
        """
        let res = try check(spec)
        #expect(res.passed)
        #expect(res.statistics.distinctStates == 2)
    }

    @Test("Set and dictionary isEmpty / count keep their own semantics; Set from an array literal is a set")
    func setAndDictionarySemantics() throws {
        let spec = """
        @NoDeadlock
        struct S {
            var bag: Set<Int> = [1, 1, 2]
            var scores: [Int: Int] = [:]
            var done = false
            mutating func go() {
                guard !done else { return }
                done = bag.count == 2 && !bag.isEmpty && bag.contains(2) && scores.isEmpty && scores.count == 0
                bag.insert(2)
                scores[7] = 1
            }
            var ok: Bool { !done || (bag.count == 2 && scores.count == 1 && !scores.isEmpty) }
            var reached: Bool { done == false }
        }
        """
        let res = try check(spec)
        // `reached` is violated only if the first `done = ...` evaluated to true: all collection facts held.
        #expect(res.counterexample?.propertyName == "reached")
        #expect(try check(spec.replacingOccurrences(of: "var reached: Bool { done == false }", with: "")).passed)
    }

    // MARK: - Arithmetic and strings

    @Test("/ and % truncate toward zero like Swift")
    func swiftDivisionSemantics() throws {
        let cases: [(Int, Int)] = [(-7, 2), (7, -2), (-7, -2), (7, 2), (0, -3), (-6, 3), (-1, 5)]
        for (a, b) in cases {
            let lit = { (n: Int) in n < 0 ? "(0 - \(-n))" : "\(n)" }
            let spec = """
            @NoDeadlock
            struct S {
                var q = 0
                var r = 0
                var done = false
                mutating func go() {
                    guard !done else { return }
                    q = \(lit(a)) / \(lit(b))
                    r = \(lit(a)) % \(lit(b))
                    done = true
                }
                var ok: Bool { !done || (q == \(lit(a / b)) && r == \(lit(a % b))) }
            }
            """
            #expect(try check(spec).passed, "\(a) / \(b)")
        }
    }

    @Test("String interpolation is rejected instead of being mangled into a literal")
    func stringInterpolationIsRejected() {
        expectRejected(
            "var x = 0\nvar s = \"\"\nfunc step() { s = \"v\\(x)\" }",
            mentioning: "String interpolation", "3:"
        )
    }

    @Test("Function parameters are rejected at transpile time with the choose(in:) fix")
    func functionParametersAreRejected() {
        expectRejected(
            "struct S { var b = 0\n mutating func deposit(amount: Int) { b += amount } }",
            mentioning: "parameter 'amount'", "choose(in:", "line 2"
        )
        expectRejected("var b = 0\nfunc deposit(_ amount: Int) { b += amount }", mentioning: "parameter 'amount'")
    }

    // MARK: - Emitted TLA+

    @Test("min/max and Swift division emit their helper operators so the module is self-contained")
    func helperOperatorsAreDefined() throws {
        let spec = """
        @NoDeadlock
        struct S {
            var b = 0
            mutating func go() {
                guard b < 3 else { return }
                b = min(b + 1, 2)
            }
            var ok: Bool { max(b, 0) <= 2 && b / 2 <= 1 }
        }
        """
        let out = try SwiftToTLATranspiler().transpile(source: spec, moduleName: "R")
        #expect(out.tlaSource.contains("Min(a__, b__) =="))
        #expect(out.tlaSource.contains("Max(a__, b__) =="))
        #expect(out.tlaSource.contains("SwiftDiv(a__, b__) =="))
        #expect(!out.tlaSource.contains("SwiftMod(a__, b__) =="))
        // The emitted text alone (re-parsed, no built-in fallbacks needed for Min/Max) checks the same way.
        let reparsed = try TLAParser.parseModule(out.tlaSource)
        #expect(reparsed.definition(named: "Min") != nil)
        let res = try TLAModelChecker(module: reparsed, config: out.config).check()
        #expect(res.passed)
        #expect(res.statistics.distinctStates == 3)

        // Specs that use none of them stay free of helper noise.
        let plain = try SwiftToTLATranspiler().transpile(
            source: "var x = 0\nfunc step() { guard x < 1 else { return }\n x += 1 }", moduleName: "P"
        )
        #expect(!plain.tlaSource.contains("Min("))
        #expect(!plain.tlaSource.contains("SwiftDiv"))
    }

    // MARK: - Shadowing, 0-based array indexing, class async rejection, return expressions

    @Test("A local `choose(in:)` named like a stored property writes the chosen value instead of UNCHANGED (C2)")
    func shadowedChooseLocalWritesState() throws {
        let spec = """
        @NoDeadlock
        struct Dial {
            var level = 0
            mutating func set() {
                let level = choose(in: 0...3)
                self.level = level
            }
            var staysZero: Bool { level == 0 }
        }
        """
        let res = try check(spec)
        #expect(res.outcome == .failed)
        #expect(res.counterexample?.steps.last?.state["level"] != .int(0))
    }

    @Test("Reading `self.prop` resolves the stored property even when a local shadows its name")
    func selfMemberBypassesLocalShadowing() throws {
        let spec = """
        @NoDeadlock
        struct Counter {
            var count = 0
            mutating func bump() {
                guard count < 2 else { return }
                let count = 10
                self.count = self.count + 1
                assume(count == 10)
            }
            var reachesTwo: Bool { count < 2 }
        }
        """
        let res = try check(spec)
        #expect(res.outcome == .failed)
        #expect(res.counterexample?.steps.last?.state["count"] == .int(2))
    }

    @Test("A `class` with `async`/`await` is rejected instead of lowered as atomic (H7)")
    func classWithAsyncAwaitIsRejected() {
        let spec = """
        class Service {
            var balance = 10
            func withdraw() async {
                let cur = balance
                await yield()
                balance = cur - 1
            }
        }
        """
        expectRejected(spec, mentioning: "actor", "async")
    }

    @Test("Array subscripts use 0-based Swift indexing on both reads and writes (H7)")
    func arraySubscriptsAreZeroIndexed() throws {
        let spec = """
        @NoDeadlock
        struct Slots {
            var items: [Int] = [10, 20]
            mutating func swapFirst() {
                guard items[0] == 10 else { return }
                items[0] = items[1]
            }
            var firstNeverTwenty: Bool { items[0] != 20 }
        }
        """
        let res = try check(spec)
        #expect(res.outcome == .failed)
        #expect(res.counterexample?.steps.last?.state["items"] == .sequence([.int(20), .int(20)]))
    }

    @Test("An effectful `return` expression in an action is rejected instead of silently dropped (H7)")
    func effectfulReturnExpressionIsRejected() {
        let spec = """
        @NoDeadlock
        struct Queue {
            var items: [Int] = [1, 2]
            mutating func pop() -> Int {
                guard !items.isEmpty else { return 0 }
                return items.removeFirst()
            }
        }
        """
        expectRejected(spec, mentioning: "return", "removeFirst")
    }
}
