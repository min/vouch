import Foundation
import Testing
import VerityChecker
import VerityCore

@Suite("VerityChecker & EmbeddedModel Comprehensive Coverage")
struct VerityCheckerCoverageTests {
    @Test("VerityCheck file-based Swift and TLA+ checking APIs")
    func fileBasedCheckAPIs() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("verity-checker-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 1. checkSwift(filePath:)
        let swiftFile = tmpDir.appendingPathComponent("SimpleCounter.swift")
        let swiftSrc = """
        var count: Int = 0
        func inc() {
            guard count < 3 else { return }
            count += 1
        }
        @Invariant
        func bounded() -> Bool {
            count <= 3
        }
        """
        try swiftSrc.write(to: swiftFile, atomically: true, encoding: .utf8)
        let (swiftRes, transpiled) = try VerityCheck.checkSwift(
            filePath: swiftFile.path,
            checkOptions: ModelCheckOptions(checkDeadlock: false)
        )
        #expect(swiftRes.passed)
        #expect(transpiled.module.name == "SimpleCounter")

        // 2. checkTLA(source:configSource:)
        let tlaSrc = """
        ---- MODULE Mini ----
        EXTENDS Integers
        VARIABLES x
        Init == x = 0
        Next == x < 2 /\\ x' = x + 1
        Inv == x <= 2
        ====
        """
        let cfgSrc = """
        INIT Init
        NEXT Next
        INVARIANT Inv
        CHECK_DEADLOCK FALSE
        """
        let (tlaInlineRes, mod) = try VerityCheck.checkTLA(source: tlaSrc, configSource: cfgSrc)
        #expect(tlaInlineRes.passed)
        #expect(mod.name == "Mini")

        let (tlaNoCfgRes, _) = try VerityCheck.checkTLA(
            source: tlaSrc,
            configSource: nil,
            options: ModelCheckOptions(checkDeadlock: false)
        )
        #expect(tlaNoCfgRes.passed)

        // 3. checkTLA(filePath:) with auto-discovered .cfg and without .cfg
        let tlaFile = tmpDir.appendingPathComponent("Mini.tla")
        let cfgFile = tmpDir.appendingPathComponent("Mini.cfg")
        try tlaSrc.write(to: tlaFile, atomically: true, encoding: .utf8)
        try cfgSrc.write(to: cfgFile, atomically: true, encoding: .utf8)

        let (tlaFileWithCfg, _) = try VerityCheck.checkTLA(filePath: tlaFile.path)
        #expect(tlaFileWithCfg.passed)

        let tlaOnlyFile = tmpDir.appendingPathComponent("MiniNoCfg.tla")
        try tlaSrc.write(to: tlaOnlyFile, atomically: true, encoding: .utf8)
        let (tlaFileNoCfg, _) = try VerityCheck.checkTLA(
            filePath: tlaOnlyFile.path,
            options: ModelCheckOptions(checkDeadlock: false)
        )
        #expect(tlaFileNoCfg.passed)
    }

    @Test("EmbeddedModel covers initial invariant failure, DFS, deadlock, maxStates, and liveness counterexamples")
    func embeddedModelEdgeCases() {
        struct IntState: Hashable, Sendable, CustomStringConvertible {
            var val: Int
            var description: String {
                "\(val)"
            }
        }

        struct BadInitModel: TLAModel {
            var initialStates: [IntState] {
                [IntState(val: -1)]
            }

            func transitions(from s: IntState) -> [(action: String, nextState: IntState)] {
                [("inc", IntState(val: s.val + 1))]
            }

            var invariants: [(name: String, check: @Sendable (IntState) -> Bool)] {
                [("nonNeg", { $0.val >= 0 })]
            }
        }
        let badInitRes = EmbeddedModelChecker(model: BadInitModel()).check()
        #expect(!badInitRes.passed)
        #expect(badInitRes.counterexample?.kind == .invariant)

        struct DeadlockModel: TLAModel {
            var initialStates: [IntState] {
                [IntState(val: 0)]
            }

            func transitions(from s: IntState) -> [(action: String, nextState: IntState)] {
                s.val == 0 ? [("advance", IntState(val: 1))] : []
            }

            var livenessProperties: [EmbeddedLivenessProperty<IntState>] {
                [.eventually(name: "neverReaches2") { $0.val == 2 }]
            }
        }
        let deadlockRes = EmbeddedModelChecker(
            model: DeadlockModel(),
            options: ModelCheckOptions(checkDeadlock: true, strategy: .dfs)
        ).check()
        #expect(!deadlockRes.passed)
        #expect(deadlockRes.counterexample?.kind == .deadlock)

        let terminalLiveFail = EmbeddedModelChecker(
            model: DeadlockModel(),
            options: ModelCheckOptions(checkDeadlock: false)
        ).check()
        #expect(!terminalLiveFail.passed)
        #expect(terminalLiveFail.counterexample?.kind == .liveness)

        struct GrowingModel: TLAModel {
            var initialStates: [IntState] {
                [IntState(val: 0)]
            }

            func transitions(from s: IntState) -> [(action: String, nextState: IntState)] {
                [("inc", IntState(val: s.val + 1))]
            }
        }
        let limitRes = EmbeddedModelChecker(
            model: GrowingModel(),
            options: ModelCheckOptions(maxStates: 4, checkDeadlock: false, checkLiveness: false)
        ).check()
        // A run cut short by `maxStates` is not a proof and must not report `passed`.
        #expect(!limitRes.passed)
        #expect(limitRes.counterexample == nil)
        #expect(limitRes.boundsHit == [.maxStates(4)])
        #expect(limitRes.statistics.hitStateLimit)

        struct CycleModel: TLAModel {
            var initialStates: [IntState] {
                [IntState(val: 0)]
            }

            func transitions(from s: IntState) -> [(action: String, nextState: IntState)] {
                switch s.val {
                case 0: [("go1", IntState(val: 1))]
                case 1: [("go2", IntState(val: 2))]
                default: [("go1", IntState(val: 1))]
                }
            }

            var livenessProperties: [EmbeddedLivenessProperty<IntState>] {
                [
                    .eventually(name: "never9") { $0.val == 9 },
                    .leadsTo(name: "oneToNine", from: { $0.val == 1 }, to: { $0.val == 9 }),
                    .alwaysEventually(name: "aeZero") { $0.val == 0 },
                ]
            }
        }
        let cycleModel = CycleModel()
        #expect(cycleModel.livenessProperties.map(\.name) == ["never9", "oneToNine", "aeZero"])
        let cycleRes = EmbeddedModelChecker(
            model: cycleModel,
            options: ModelCheckOptions(checkDeadlock: false)
        ).check()
        #expect(!cycleRes.passed)
        #expect(cycleRes.counterexample?.kind == .liveness)
        #expect(cycleRes.counterexample?.loopStartIndex != nil)

        struct LeadsToCycleModel: TLAModel {
            var initialStates: [IntState] {
                [IntState(val: 0)]
            }

            func transitions(from s: IntState) -> [(action: String, nextState: IntState)] {
                s.val == 0 ? [("go1", IntState(val: 1))] : [("loop", IntState(val: s.val == 1 ? 2 : 1))]
            }

            var livenessProperties: [EmbeddedLivenessProperty<IntState>] {
                [.leadsTo(name: "neverSettles", from: { $0.val == 1 }, to: { $0.val == 9 })]
            }
        }
        let leadsToFail = EmbeddedModelChecker(
            model: LeadsToCycleModel(),
            options: ModelCheckOptions(checkDeadlock: false)
        ).check()
        #expect(!leadsToFail.passed)
        #expect(leadsToFail.counterexample?.kind == .liveness)
    }
}
