import Foundation
import Testing
import VerityChecker
import VerityCore

/// Holds Verity's TLA+ engine to the answers of the real TLC model checker.
///
/// `Tests/TLCConformance/expected.json` is produced by `Scripts/tlc-conformance.py`, which runs TLC on
/// every spec in `Tests/TLCConformance/specs` (hand-written TLA+) and `Tests/TLCConformance/transpiled`
/// (the Swift-to-TLA+ transpiler's output for the actor examples). CI re-runs TLC and fails if that
/// file is out of date.
@Suite("TLC conformance")
struct TLCConformanceTests {
    struct Expected: Decodable {
        let outcome: String
        let property: String?
        let distinctStates: Int?
        let traceLength: Int?
    }

    static let corpus = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("TLCConformance")

    static func expectations() throws -> [String: Expected] {
        let data = try Data(contentsOf: corpus.appendingPathComponent("expected.json"))
        return try JSONDecoder().decode([String: Expected].self, from: data)
    }

    static let specNames: [String] = ((try? expectations()) ?? [:]).keys.sorted()

    /// Specs TLC checks that Verity's engine does not support yet. Verity must refuse them with an
    /// error: a wrong answer here would be a soundness bug, an error is only a missing feature.
    static let unsupported: [String: String] = [
        "specs/Recursive": "RECURSIVE operator declarations",
        "specs/HigherOrder": "operators that take operators as arguments",
    ]

    /// TLC's verdict categories, from Verity's result.
    static func outcome(of result: ModelCheckResult) -> String {
        guard let counterexample = result.counterexample else {
            return result.passed && result.isComplete ? "pass" : "incomplete"
        }
        switch counterexample.kind {
        case .invariant: return "invariant"
        case .deadlock: return "deadlock"
        case .transition: return "actionProperty"
        case .liveness: return "temporal"
        case .reachability, .coverage: return counterexample.kind.rawValue
        }
    }

    @Test("Every spec in the corpus has a TLC answer, and every answer has a spec")
    func corpusAndExpectationsMatch() throws {
        let specs = try ["specs", "transpiled"].flatMap { group in
            try FileManager.default
                .contentsOfDirectory(atPath: Self.corpus.appendingPathComponent(group).path)
                .filter { $0.hasSuffix(".tla") }
                .map { "\(group)/\($0.dropLast(4))" }
        }.sorted()
        #expect(specs == Self.specNames)
        #expect(!specs.isEmpty)
    }

    /// Swift actor examples whose generated TLA+ is in the corpus. Keep in step with the script.
    static let transpiledExamples = [
        "Counter", "BankTransfer", "TokenRefreshActor", "TokenRefreshActorFixed", "OptionalToken",
    ]

    @Test("The checked-in transpiled specs are what the transpiler emits today", arguments: transpiledExamples)
    func transpiledSpecsAreCurrent(example: String) throws {
        let root = Self.corpus.deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Examples/\(example).swift"), encoding: .utf8
        )
        let output = try VerityCheck.transpileSwift(source: source, moduleName: example, options: TranspileOptions())
        let folder = Self.corpus.appendingPathComponent("transpiled")
        let tla = try String(contentsOf: folder.appendingPathComponent("\(output.module.name).tla"), encoding: .utf8)
        let cfg = try String(contentsOf: folder.appendingPathComponent("\(output.module.name).cfg"), encoding: .utf8)
        // If this fails, run `Scripts/tlc-conformance.py --transpile` so TLC judges the new output.
        #expect(tla == output.tlaSource)
        #expect(cfg == output.cfgSource)
    }

    @Test("Verity agrees with TLC", arguments: specNames)
    func agreesWithTLC(name: String) throws {
        let expected = try #require(try Self.expectations()[name])
        // "error" means TLC could not evaluate the spec; Verity must refuse it too, not answer.
        if Self.unsupported[name] != nil || expected.outcome == "error" {
            #expect(throws: (any Error).self, "must be refused, not answered") {
                try VerityCheck.checkTLA(
                    filePath: Self.corpus.appendingPathComponent("\(name).tla").path,
                    configPath: Self.corpus.appendingPathComponent("\(name).cfg").path,
                    options: ModelCheckOptions()
                )
            }
            return
        }
        let (result, _) = try VerityCheck.checkTLA(
            filePath: Self.corpus.appendingPathComponent("\(name).tla").path,
            configPath: Self.corpus.appendingPathComponent("\(name).cfg").path,
            options: ModelCheckOptions()
        )

        #expect(Self.outcome(of: result) == expected.outcome, "verdict")
        if let property = expected.property {
            #expect(result.counterexample?.propertyName == property, "violated property")
        }
        if let distinctStates = expected.distinctStates {
            #expect(result.statistics.distinctStates == distinctStates, "distinct states")
        }
        if let traceLength = expected.traceLength {
            #expect(result.counterexample?.steps.count == traceLength, "counterexample length")
        }
    }
}
