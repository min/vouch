import Testing
import VerityCore
import VerityTranspiler

@Suite("VerityTranspiler Comprehensive Coverage")
struct VerityTranspilerCoverageTests {
    @Test("SwiftLexer & SwiftParser cover comments, escapes, imports, generics, collections, closures, and errors")
    func lexerAndParserFullSurface() throws {
        let src = #"""
        import Foundation.Collections
        // line comment
        /* outer /* nested */ comment */
        let limit: Int = 5
        let escaped: String = "a\n\t\r\"\\\x"
        let emptyArr: [Int] = []
        let emptyDict: [String: Int] = [:]
        let tuplePair = (1, 2)
        let unitTuple = ()
        let optVal: Int? = nil
        let dictLit: [String: Int] = ["a": 1, "b": 2]
        let arrLit: [Int] = [1, 2]
        var count: Int = 0
        var items: [Int] = []
        var bag: Set<Int> = Set([1, 2])
        var scores: [Int: Int] = [1: 0]

        @Fair
        func step() {
            let delta = choose(in: 0..<2)
            assume(delta >= 0)
            if count == 0 {
                count += 1
                items.append(1)
                bag.insert(3)
                scores[1] = 1
                scores[1] += 1
                scores[2] = delta != 0 || count == 1 ? 2 : -1
            } else if count == 1 {
                count *= 2
                items.removeFirst()
                bag.remove(3)
            } else {
                switch count {
                case 2, 3:
                    count = 0
                default:
                    count = 0
                }
            }
            return
        }

        @StrongFair
        func reset() {
            guard count > 0, limit > 0 else { return }
            if count > 0, limit >= 1 {
                count = 0
            }
        }

        @Invariant
        var valid: Bool {
            let ok = min(count, 10) <= max(count, 0)
            let s1 = Set([1])
            let s2 = Set([1, 2])
            let setChecks =
                s1.contains(1)
                && s1.isSubset(of: s2)
                && !s1.union(s2).isEmpty
                && s1.intersection(s2).count == 1
                && s2.subtracting(s1).count == 1
                && len(items) >= 0
                && cardinality(bag) >= 0
                && implies(count >= 0, forall(in: 1...2) { x in x > 0 })
                && exists(in: 1...2) { x in x == 2 }
            return ok && setChecks && scores[1] >= 0
        }

        @Liveness
        func alwaysReachesZero() -> Bool {
            alwaysEventually(count == 0)
        }
        """#

        let transpiled = try SwiftToTLATranspiler().transpile(source: src, moduleName: "FullTopLevel")
        let checker = TLAModelChecker(
            module: transpiled.module,
            config: transpiled.config,
            options: ModelCheckOptions(maxStates: 500, checkDeadlock: false)
        )
        let res = try checker.check()
        // `items` grows without bound, so 500 states cannot exhaust the space: a truncated run is INCOMPLETE,
        // never a pass (this expectation used to be `res.passed`, which only held because truncation was silent).
        #expect(!res.passed)
        #expect(res.outcome == .incomplete)
        #expect(res.statistics.hitStateLimit)
        #expect(res.counterexample == nil)

        // Exercise remaining parser constructs: static, nested enum, typed params, closures, try, parens-free trailing
        // closure
        let extraParseSrc = """
        @Model
        struct ComplexModel: Hashable, Sendable {
            enum Mode: String { case a, b }
            static let k: Int = 1
            var x: Int = 0
            var arr: [Int] = [1]
            var mode: Mode = .a

            func helper(_ a: Int, by b: Int) -> Int {
                return a + b
            }

            @StrongFair
            mutating func work() {
                self.x = try helper(self.x, by: 1)
                let _ = arr.first
                let _ = Set()
                let _ = { p, q in p + q }
                let _ = runBlock { self.x }
            }

            @Invariant
            func inv() -> Bool {
                let b = self.x >= 0
                return b
            }

            @Liveness
            func prop() -> Bool {
                always(self.x >= 0) && eventuallyAlways(self.x >= 0) && leadsTo(self.x == 0, self.x >= 0)
            }
        }
        """
        let ast = try SwiftParser.parse(extraParseSrc)
        #expect(ast.types.count == 1)
        #expect(ast.types[0].nestedEnums.count == 1)

        // SwiftLexer errors
        for bad in ["\"unterminated", "\"bad\\", "§"] {
            do {
                var lex = SwiftLexer(bad)
                _ = try lex.tokenize()
                Issue.record("Expected SwiftLexError for \(bad)")
            } catch let err as SwiftLexError {
                #expect(err.description.contains("Swift lex error"))
            }
        }

        // SwiftParser errors
        for bad in [
            "123",
            "struct S { 123 }",
            "func f() { switch x { 123 } }",
            "let x = )",
        ] {
            do {
                _ = try SwiftParser.parse(bad)
                Issue.record("Expected SwiftParseError for \(bad)")
            } catch let err as SwiftParseError {
                #expect(err.description.contains("Swift parse error"))
            }
        }
    }

    @Test(
        "ActorSplitter & SwiftToTLA handle let-await splitting, conditional awaits, persisted local updates, and @Fair/@StrongFair actor methods"
    )
    func actorSplittingAndFairness() throws {
        let actorSrc = """
        @Model
        @Tasks(2)
        actor WorkerActor: Sendable {
            let maxCount: Int = 2
            var count: Int = 0
            var busy: Bool = false

            @Fair
            func runFair() async {
                var localVal = count
                if !busy {
                    busy = true
                    let fetched = await choose(in: 0...1)
                    localVal += fetched
                    count = localVal
                    busy = false
                }
                count = count
            }

            @StrongFair
            func resetStrong() async {
                await yieldNow()
                if count >= maxCount {
                    count = 0
                }
            }

            @Invariant
            func bounded() -> Bool {
                return count >= 0
            }

            @Liveness
            func settles() -> Bool {
                eventually(count >= 0)
            }
        }
        """
        let out = try SwiftToTLATranspiler().transpile(source: actorSrc, moduleName: "WorkerActorSpec")
        #expect(out.tlaSource.contains("WF_vars"))
        #expect(out.tlaSource.contains("SF_vars"))
        #expect(out.tlaSource.contains("local_localVal"))
        #expect(out.tlaSource.contains("local_fetched"))

        let res = try TLAModelChecker(
            module: out.module,
            config: out.config,
            options: ModelCheckOptions(maxStates: 300, checkDeadlock: false)
        ).check()
        // `count` is unbounded when `resetStrong` is never scheduled, so this run is truncated: INCOMPLETE, not a
        // pass (the old `res.passed` expectation only held because truncation was reported as success).
        #expect(res.outcome == .incomplete)
        #expect(res.statistics.hitStateLimit)
        #expect(res.counterexample == nil)

        // Direct ActorSplitter helper checks (nested switch / either / return await detection)
        _ = ActorSplitter()
        let nestedAwaitAst = try SwiftParser.parse(
            """
            actor A {
                var x: Int = 0
                func f() async {
                    switch x {
                    case 0:
                        await ping()
                    default:
                        either({ await pong() }, { x = 1 })
                    }
                    guard x == 0 else {
                        await cleanup()
                        return
                    }
                    return await finish()
                }
            }
            """
        )
        let method = nestedAwaitAst.types[0].funcs[0]
        #expect(ActorSplitter.containsAwait(method.body))
    }

    @Test("SwiftToTLA reports clear transpile errors for invalid specs and unsupported constructs")
    func transpileErrorPaths() {
        let invalidSpecs: [String] = [
            "var x: Int\nfunc a() { x = 1 }",
            "let c: Int\nvar x: Int = 0\nfunc a() { x = 1 }",
            "let c: Int = 1\nfunc a() {}",
            "var x: Int = 0",
            "@Model struct S { let c: Int\n var x: Int = 0\n mutating func a() { x = 1 } }",
            "@Model struct S { var x: Int\n mutating func a() { x = 1 } }",
            "var x: Int = 0\nfunc a() { (x + 1) = 2 }",
            "var x: Int = 0\nfunc a() { (x + 1)[0] = 2 }",
            "var x: Int = 0\nfunc a() { x = 1 }\n@Invariant func bad() -> Bool { x = 2 }",
            "var x: Int = 0\nfunc a() { x = 1 }\n@Invariant func empty() -> Bool {}",
            "var x: Int = 0\nfunc a() { x = 1 }\n@Invariant func badMethod() -> Bool { x.unknownMethod() }",
            "var x: Int = 0\nfunc a() { x = 1 }\n@Invariant func badAlways() -> Bool { always() }",
            "var x: Int = 0\nfunc a() { x = 1 }\n@Invariant func badLeads() -> Bool { leadsTo(true) }",
            "var x: Int = 0\nfunc a() { x = 1 }\n@Invariant func badImplies() -> Bool { implies(true) }",
            "var x: Int = 0\nfunc a() { x = 1 }\n@Invariant func badForall() -> Bool { forall(in: 1...2) }",
            "var x: Int = 0\nfunc a() { x = 1 }\n@Invariant func badMin() -> Bool { min(1) == 1 }",
            "var x: Int = 0\nfunc a() { x = 1 }\n@Invariant func badMax() -> Bool { max(1) == 1 }",
            "var x: Int = 0\nfunc a() { x = 1 }\n@Invariant func badLen() -> Bool { len() == 0 }",
            "var x: Int = 0\nfunc a() { x = 1 }\n@Invariant func badCard() -> Bool { cardinality() == 0 }",
            "var x: Int = 0\nfunc a() { x = 1 }\n@Invariant func badClosure() -> Bool { { a in a } }",
        ]

        for bad in invalidSpecs {
            do {
                _ = try SwiftToTLATranspiler().transpile(source: bad, moduleName: "BadSpec")
                Issue.record("Expected SwiftTranspileError for: \(bad)")
            } catch let err as SwiftTranspileError {
                #expect(err.description.contains("Swift-to-TLA+ transpile error"))
            } catch {
                // Parse error is also acceptable if syntax rejected earlier
            }
        }
    }
}
