import Foundation
import Testing
import VerityChecker
import VerityCore

/// Anchors `Bundle(for:)` to this test bundle so the freshly built `verity` executable can be located.
private final class BundleLocator {}

/// Regression tests for `VerityCheck` file handling and the `verity` command-line tool: a run must never exit 0
/// with PASS for something that was not actually checked.
@Suite("VerityChecker & CLI Regression Tests")
struct VerityCheckerRegressionTests {
    private static let dieHard = """
    ---- MODULE Jugs ----
    EXTENDS Integers
    VARIABLES big, small
    Init == big = 0 /\\ small = 0
    FillBig == big' = 5 /\\ small' = small
    FillSmall == small' = 3 /\\ big' = big
    Pour == LET amount == IF small < 5 - big THEN small ELSE 5 - big
            IN big' = big + amount /\\ small' = small - amount
    EmptyBig == big' = 0 /\\ small' = small
    Next == FillBig \\/ FillSmall \\/ Pour \\/ EmptyBig
    NotSolved == big # 4
    ====
    """

    private static let counter = """
    var count = 0
    func increment() {
        guard count < 5 else { return }
        count += 1
    }
    func small() -> Bool { count < 3 }
    """

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("verity-regression-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func write(_ text: String, _ name: String, in dir: URL) throws -> String {
        let url = dir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    // MARK: - VerityCheck

    @Test("An explicit --config path that does not exist is an error, not an empty config")
    func missingExplicitConfigThrows() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tla = try write(Self.dieHard, "Jugs.tla", in: dir)
        let cfg = try write("INIT Init\nNEXT Next\nINVARIANT NotSolved\nCHECK_DEADLOCK FALSE\n", "Jugs.cfg", in: dir)
        let missing = dir.appendingPathComponent("nope.cfg").path

        #expect(throws: VerityCheckError.configNotFound(missing)) {
            _ = try VerityCheck.checkTLA(filePath: tla, configPath: missing)
        }
        #expect(throws: VerityCheckError.self) {
            _ = try VerityCheck.resolveConfigPath(forTLA: tla, explicit: missing)
        }
        #expect("\(VerityCheckError.configNotFound(missing))".contains("Config file not found"))

        // Sibling auto-discovery and an existing explicit path both still work (and find the violation).
        #expect(try VerityCheck.resolveConfigPath(forTLA: tla, explicit: nil) == cfg)
        #expect(try VerityCheck.resolveConfigPath(forTLA: tla, explicit: cfg) == cfg)
        #expect(try VerityCheck.checkTLA(filePath: tla).result.counterexample?.propertyName == "NotSolved")
        #expect(try VerityCheck.checkTLA(filePath: tla, configPath: cfg).result.outcome == .failed)

        // No sibling: resolves to nil so callers can warn that nothing but deadlock is checked.
        let lonely = try write(Self.dieHard, "Lonely.tla", in: dir)
        #expect(try VerityCheck.resolveConfigPath(forTLA: lonely, explicit: nil) == nil)
    }

    @Test("checkSwift surfaces truncation as an incomplete outcome")
    func checkSwiftTruncation() throws {
        let unbounded = "var n = 0\nfunc step() { n += 1 }\nfunc fine() -> Bool { n >= 0 }"
        let (res, _) = try VerityCheck.checkSwift(
            source: unbounded, checkOptions: ModelCheckOptions(maxStates: 25)
        )
        #expect(!res.passed)
        #expect(res.outcome == .incomplete)
    }

    // MARK: - CLI (spawns the built `verity` executable)

    private struct CLIRun {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private func verityExecutable() throws -> URL {
        // SwiftPM puts products next to the test bundle (`<build dir>/<Package>PackageTests.xctest`).
        var dir = Bundle(for: BundleLocator.self).bundleURL
        while dir.pathExtension != "xctest", dir.pathComponents.count > 1 {
            dir = dir.deletingLastPathComponent()
        }
        let url = dir.deletingLastPathComponent().appendingPathComponent("verity")
        try #require(
            FileManager.default.isExecutableFile(atPath: url.path),
            "verity executable not found next to the test bundle at \(url.path)"
        )
        return url
    }

    private func verity(_ args: String...) throws -> CLIRun {
        let process = Process()
        process.executableURL = try verityExecutable()
        process.arguments = args
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CLIRun(
            status: process.terminationStatus,
            stdout: String(bytes: outData, encoding: .utf8) ?? "",
            stderr: String(bytes: errData, encoding: .utf8) ?? ""
        )
    }

    private func json(_ text: String) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
        return try #require(object as? [String: Any])
    }

    @Test("CLI exit codes: 0 pass, 1 violation, 2 error, 3 incomplete")
    func cliExitCodes() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let failing = try write(Self.counter, "Counter.swift", in: dir)
        let passing = try write(
            Self.counter.replacingOccurrences(of: "count < 3", with: "count <= 5"), "Ok.swift", in: dir
        )

        let pass = try verity(passing, "--no-deadlock")
        #expect(pass.status == 0)
        #expect(pass.stdout.hasPrefix("PASS"))

        let fail = try verity(failing)
        #expect(fail.status == 1)
        #expect(fail.stdout.contains("INVARIANT VIOLATED: small"))

        let truncated = try verity(passing, "--no-deadlock", "--max-states", "3")
        #expect(truncated.status == 3)
        #expect(truncated.stdout.hasPrefix("INCOMPLETE"))
        #expect(!truncated.stdout.contains("PASS"))

        let depthCut = try verity(passing, "--no-deadlock", "--max-depth", "2")
        #expect(depthCut.status == 3)
        #expect(depthCut.stdout.contains("max depth limit"))

        let truncatedJSON = try json(verity(passing, "--no-deadlock", "--max-states", "3", "--format", "json").stdout)
        #expect(truncatedJSON["passed"] as? Bool == false)
        #expect(truncatedJSON["complete"] as? Bool == false)
        #expect(truncatedJSON["outcome"] as? String == "incomplete")

        let help = try verity("--help")
        #expect(help.status == 0)
        #expect(help.stdout.contains("EXIT CODES"))
        #expect(help.stdout.contains("INCOMPLETE"))
    }

    @Test("CLI rejects a missing --config and warns when a .tla has no .cfg")
    func cliConfigHandling() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tla = try write(Self.dieHard, "Jugs.tla", in: dir)

        let missing = try verity(tla, "--config", dir.appendingPathComponent("nope.cfg").path)
        #expect(missing.status == 2)
        #expect(missing.stderr.contains("Config file not found"))
        #expect(!missing.stdout.contains("PASS"))

        let noConfig = try verity(tla, "--no-deadlock")
        #expect(noConfig.status == 0)
        #expect(noConfig.stderr.contains("WARNING"))
        #expect(noConfig.stderr.contains("no INVARIANT or PROPERTY is checked"))

        let cfg = try write("INIT Init\nNEXT Next\nINVARIANT NotSolved\nCHECK_DEADLOCK FALSE\n", "Jugs.cfg", in: dir)
        let withConfig = try verity(tla)
        #expect(withConfig.status == 1)
        #expect(withConfig.stderr.isEmpty)
        #expect(try verity(tla, "--config", cfg).status == 1)

        try write("INIT Init\nNEXT Next\nCHECK_DEADLOCK FALSE\n", "Empty.cfg", in: dir)
        let emptyConfig = try verity(tla, "--config", dir.appendingPathComponent("Empty.cfg").path)
        #expect(emptyConfig.status == 0)
        #expect(emptyConfig.stderr.contains("lists no INVARIANT or PROPERTY"))
    }

    @Test("--format json keeps stdout a single JSON document with --emit-tla / --emit-test / --coverage")
    func cliJSONIsSingleDocument() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let failing = try write(Self.counter, "Counter.swift", in: dir)

        let run = try verity(failing, "--format", "json", "--emit-tla", "--emit-test", "--coverage")
        #expect(run.status == 1)
        let doc = try json(run.stdout)
        #expect(doc["outcome"] as? String == "failed")
        #expect((doc["tla"] as? String)?.contains("---- MODULE Counter ----") == true)
        #expect((doc["cfg"] as? String)?.contains("INVARIANT small") == true)
        #expect((doc["swiftTest"] as? String)?.contains("@Test func regression_Counter_small") == true)
        #expect(doc["coverage"] != nil)
        #expect(doc["counterexample"] != nil)

        let transpiled = try json(verity("transpile", failing, "--format", "json").stdout)
        #expect((transpiled["tla"] as? String)?.contains("MODULE Counter") == true)

        let badFormat = try verity(failing, "--format", "xml")
        #expect(badFormat.status == 2)
        #expect(badFormat.stderr.contains("--format must be 'text' or 'json'"))
        #expect(badFormat.stdout.isEmpty)
    }

    @Test("CLI argument handling: missing files, subcommand position, stray arguments")
    func cliArgumentHandling() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let spec = try write(Self.counter, "Counter.swift", in: dir)

        let missing = try verity(dir.appendingPathComponent("nope.swift").path)
        #expect(missing.status == 2)
        #expect(missing.stderr.hasPrefix("Error: Input file not found:"))
        #expect(!missing.stderr.contains("NSCocoaErrorDomain"))
        #expect(missing.stderr.split(separator: "\n").count == 1)

        // The subcommand is recognised after flags…
        let flagsFirst = try verity("--emit-tla", "transpile", spec)
        #expect(flagsFirst.status == 0)
        #expect(flagsFirst.stdout.contains("---- MODULE Counter ----"))
        #expect(!flagsFirst.stdout.contains("INVARIANT VIOLATED"))
        #expect(try verity("--coverage", "check", spec).status == 1)

        // …and a subcommand after the file is a clear usage error rather than "unsupported extension '.'".
        let trailing = try verity(spec, "check")
        #expect(trailing.status == 2)
        #expect(trailing.stderr.contains("Unexpected argument 'check'"))
        #expect(trailing.stderr.contains("must come before the file"))

        let noExtension = try verity(dir.appendingPathComponent("Counter").path)
        #expect(noExtension.status == 2)
        #expect(noExtension.stderr.contains("no file extension"))

        let transpileTLA = try verity("transpile", write(Self.dieHard, "Jugs.tla", in: dir))
        #expect(transpileTLA.status == 2)
        #expect(transpileTLA.stderr.contains("'transpile' expects a .swift file"))
    }

    @Test("CLI reports transpile rejections as errors (exit 2), never as PASS")
    func cliRejectsUnsupportedSwift() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dropped = try write(
            "var x = 0\nvar y = 0\nfunc step() {\n    y = 1\n    Task { x = 8 }\n}\nfunc inv() -> Bool { x == 0 }",
            "Dropped.swift", in: dir
        )
        let run = try verity(dropped)
        #expect(run.status == 2)
        #expect(run.stderr.contains("Unsupported statement"))
        #expect(run.stdout.isEmpty)

        let twoTypes = try write(
            "struct A { var x = 0\n mutating func a() { x = 1 } }\nstruct B { var y = 0\n mutating func b() { y = 1 } }",
            "Two.swift", in: dir
        )
        let multi = try verity(twoTypes)
        #expect(multi.status == 2)
        #expect(multi.stderr.contains("2 types"))
    }
}
