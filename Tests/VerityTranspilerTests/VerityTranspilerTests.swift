import Testing
import VerityCore
@testable import VerityTranspiler

@Suite("VerityTranspiler Tests")
struct VerityTranspilerTests {
    @Test("Top-level tla-ts style Swift file detects invariant violation")
    func topLevelCounterViolation() throws {
        let swift = """
        var count = 0

        func increment() {
            guard count < 5 else { return }
            count += 1
        }

        func small() -> Bool {
            count < 3
        }
        """
        let transpiler = SwiftToTLATranspiler()
        let out = try transpiler.transpile(source: swift, moduleName: "Counter")
        let result = try TLAModelChecker(module: out.module, config: out.config).check()

        #expect(!result.passed)
        let ce = try #require(result.counterexample)
        #expect(ce.kind == .invariant)
        #expect(ce.propertyName == "small")
        #expect(ce.steps.count == 4) // 0 -> 1 -> 2 -> 3
        #expect(ce.steps.last?.state["count"] == .int(3))

        // Generated .tla and .cfg must be valid standalone TLA+
        let reparsedMod = try TLAParser.parseModule(out.tlaSource)
        let reparsedCfg = try TLAConfigParser.parse(out.cfgSource)
        let rechecked = try TLAModelChecker(module: reparsedMod, config: reparsedCfg).check()
        #expect(!rechecked.passed)
    }

    @Test("Struct with enum, switch, choose(in:), and either() passes conservation invariant")
    func structNonDeterminismAndEnums() throws {
        let swift = """
        enum Mode {
            case open, closed
        }

        @NoDeadlock
        struct Vault {
            var mode = Mode.open
            var a = 3
            var b = 3

            mutating func step() {
                switch mode {
                case .open:
                    let amt = choose(in: 1...2)
                    either({
                        guard a >= amt else { return }
                        a -= amt
                        b += amt
                    }, {
                        guard b >= amt else { return }
                        b -= amt
                        a += amt
                    })
                case .closed:
                    mode = .open
                }
            }

            mutating func toggle() {
                if mode == .open {
                    mode = .closed
                } else {
                    mode = .open
                }
            }

            var conserved: Bool {
                a + b == 6 && a >= 0 && b >= 0
            }
        }
        """
        let out = try SwiftToTLATranspiler().transpile(source: swift)
        let res = try TLAModelChecker(module: out.module, config: out.config).check()
        #expect(res.passed)
        // 7 possible (a, b) splits * 2 modes = 14 distinct states
        #expect(res.statistics.distinctStates == 14)
    }

    @Test("Detects Swift actor async/await reentrancy bug automatically")
    func actorReentrancyBugDetected() throws {
        let swift = """
        @Tasks(2)
        @NoDeadlock
        actor TokenManager {
            var tokenValid = false
            var inFlight = 0
            var refreshCount = 0

            func getToken() async {
                if !tokenValid {
                    inFlight += 1
                    await fetchToken()
                    tokenValid = true
                    refreshCount += 1
                    inFlight -= 1
                }
            }

            var singleRefresh: Bool {
                inFlight <= 1 && refreshCount <= 1
            }
        }
        """
        let out = try SwiftToTLATranspiler().transpile(source: swift)
        let res = try TLAModelChecker(module: out.module, config: out.config).check()

        #expect(!res.passed)
        let ce = try #require(res.counterexample)
        #expect(ce.kind == .invariant)
        #expect(ce.propertyName == "singleRefresh")
        // Task 1 enters and suspends (inFlight=1), Task 2 re-enters (inFlight=2) -> 3 states total!
        #expect(ce.steps.count == 3)
        #expect(ce.steps.last?.state["inFlight"] == .int(2))
    }

    @Test("Proves fixed Swift actor with isRefreshing guard is reentrancy-safe")
    func actorReentrancyFixVerified() throws {
        let swift = """
        @Tasks(2)
        @NoDeadlock
        actor TokenManagerFixed {
            var tokenValid = false
            var isRefreshing = false
            var inFlight = 0
            var refreshCount = 0

            func getToken() async {
                if !tokenValid && !isRefreshing {
                    isRefreshing = true
                    inFlight += 1
                    await fetchToken()
                    tokenValid = true
                    refreshCount += 1
                    inFlight -= 1
                    isRefreshing = false
                }
            }

            var singleRefresh: Bool {
                inFlight <= 1 && refreshCount <= 1
            }
        }
        """
        let out = try SwiftToTLATranspiler().transpile(source: swift)
        let res = try TLAModelChecker(module: out.module, config: out.config).check()
        #expect(res.passed)
        #expect(res.statistics.distinctStates > 2)
    }

    @Test("Detects lost-update reentrancy bug when local variable spans an await")
    func actorPersistedLocalAcrossAwait() throws {
        let swift = """
        @Tasks(2)
        @NoDeadlock
        actor Wallet {
            var balance = 10
            var withdrawals = 0

            func withdrawOne() async {
                if withdrawals < 2 {
                    let snapshot = balance
                    await authorize()
                    balance = snapshot - 1
                    withdrawals += 1
                }
            }

            var noLostUpdate: Bool {
                balance == 10 - withdrawals
            }
        }
        """
        let out = try SwiftToTLATranspiler().transpile(source: swift)
        let res = try TLAModelChecker(module: out.module, config: out.config).check()
        #expect(!res.passed)
        let ce = try #require(res.counterexample)
        #expect(ce.propertyName == "noLostUpdate")
        // Both tasks snapshot balance=10 before await, both write balance=9, while withdrawals=2!
        #expect(ce.steps.last?.state["balance"] == .int(9))
        #expect(ce.steps.last?.state["withdrawals"] == .int(2))
    }

    @Test("Transpiles and checks Swift liveness property with @Fair")
    func swiftLivenessCheck() throws {
        let swift = """
        @NoDeadlock
        struct Job {
            var state = "queued"

            @Fair
            mutating func run() {
                guard state == "queued" else { return }
                state = "running"
            }

            @Fair
            mutating func finish() {
                guard state == "running" else { return }
                state = "done"
            }

            @Liveness
            var completes: Bool {
                eventually(state == "done")
            }
        }
        """
        let out = try SwiftToTLATranspiler().transpile(source: swift)
        let res = try TLAModelChecker(module: out.module, config: out.config).check()
        #expect(res.passed)
        #expect(res.statistics.distinctStates == 3)
    }
}
