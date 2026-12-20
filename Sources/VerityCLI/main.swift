import Foundation
import VerityChecker
import VerityCore
import VerityTranspiler

struct CLIOptions {
    var command: String = "check"
    var inputPath: String?
    var configPath: String?
    var maxStates: Int = 200_000
    var maxDepth: Int?
    var checkDeadlock: Bool = true
    var checkLiveness: Bool = true
    var strategy: SearchStrategy = .bfs
    var actorTasks: Int = 2
    var format: String = "text"
    var emitTLA: Bool = false
    var emitSwiftTest: Bool = false
    var showCoverage: Bool = false
}

/// Process exit codes (documented in `--help`).
enum ExitCode {
    static let passed: Int32 = 0
    static let violation: Int32 = 1
    static let usageOrError: Int32 = 2
    /// Exploration was truncated by `--max-states` / `--max-depth`: nothing was proved.
    static let incomplete: Int32 = 3
}

func printUsage() {
    let usage = """
    verity — Native Formal Verification & Model Checker for Swift

    USAGE:
      verity <file.swift | file.tla> [options]
      verity check <file.swift | file.tla> [options]
      verity transpile <file.swift> [options]

    OPTIONS:
      --config <file.cfg>    Explicit .cfg file (for .tla inputs; must exist)
      --tasks <N>            Concurrent tasks for Swift actor verification (default: 2)
      --max-states <N>       Maximum distinct states to explore (default: 200000)
      --max-depth <N>        Maximum BFS/DFS search depth
      --strategy <bfs|dfs>   Search strategy (default: bfs; only bfs guarantees shortest counterexamples)
      --no-deadlock          Disable deadlock detection
      --no-liveness          Skip temporal/liveness property checking
      --coverage             Print action hit-count coverage report (flags dead actions)
      --emit-tla             Print generated .tla and .cfg (for Swift inputs)
      --emit-test            Print a swift-testing regression skeleton on failure
      --format <text|json>   Output format (default: text). With json, stdout is one JSON document;
                             --emit-tla / --emit-test output is embedded as "tla" / "cfg" / "swiftTest" fields
      -h, --help             Show this help message

    EXIT CODES:
      0  PASS        every reachable state was explored and no property was violated
      1  FAIL        an invariant, deadlock, or temporal property was violated (counterexample printed)
      2  ERROR       bad usage, unreadable input, or a parse/transpile/evaluation error
      3  INCOMPLETE  --max-states / --max-depth cut the search short: nothing was proved, and temporal
                     properties were not checked
    """
    print(usage)
}

func usageError(_ message: String) -> Never {
    fputs("Error: \(message)\n", stderr)
    exit(ExitCode.usageOrError)
}

func parseArgs(_ args: [String]) -> CLIOptions? {
    var opts = CLIOptions()
    var positionals: [String] = []
    var i = 1
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            printUsage()
            return nil
        case "--config":
            i += 1
            guard i < args.count else { usageError("--config requires a path") }
            opts.configPath = args[i]
        case "--tasks":
            i += 1
            guard i < args.count, let n = Int(args[i]), n >= 1 else {
                usageError("--tasks requires a positive integer")
            }
            opts.actorTasks = n
        case "--max-states":
            i += 1
            guard i < args.count, let n = Int(args[i]), n >= 1 else {
                usageError("--max-states requires a positive integer")
            }
            opts.maxStates = n
        case "--max-depth":
            i += 1
            guard i < args.count, let n = Int(args[i]), n >= 0 else {
                usageError("--max-depth requires a non-negative integer")
            }
            opts.maxDepth = n
        case "--strategy":
            i += 1
            guard i < args.count, let strat = SearchStrategy(rawValue: args[i].lowercased()) else {
                usageError("--strategy must be 'bfs' or 'dfs'")
            }
            opts.strategy = strat
        case "--no-deadlock":
            opts.checkDeadlock = false
        case "--no-liveness":
            opts.checkLiveness = false
        case "--coverage":
            opts.showCoverage = true
        case "--emit-tla":
            opts.emitTLA = true
        case "--emit-test":
            opts.emitSwiftTest = true
        case "--format":
            i += 1
            guard i < args.count, ["text", "json"].contains(args[i].lowercased()) else {
                usageError("--format must be 'text' or 'json'")
            }
            opts.format = args[i].lowercased()
        default:
            if arg.hasPrefix("-") {
                usageError("Unknown option '\(arg)'")
            }
            positionals.append(arg)
        }
        i += 1
    }

    // The subcommand is the first positional argument wherever the flags are (`verity --emit-tla transpile f.swift`).
    if let first = positionals.first, first == "check" || first == "transpile", positionals.count > 1 {
        opts.command = first
        positionals.removeFirst()
    }
    if positionals.count > 1 {
        let extra = positionals[1]
        let hint =
            extra == "check" || extra == "transpile"
                ? " (the '\(extra)' subcommand must come before the file: verity \(extra) \(positionals[0]))" : ""
        usageError("Unexpected argument '\(extra)'\(hint); expected exactly one input file")
    }
    opts.inputPath = positionals.first
    return opts
}

func jsonString(_ fields: [String: String]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys]),
          let text = String(data: data, encoding: .utf8) else {
        return "{}"
    }
    return text
}

guard let opts = parseArgs(CommandLine.arguments) else {
    exit(ExitCode.passed)
}

guard let inputPath = opts.inputPath else {
    printUsage()
    exit(ExitCode.usageOrError)
}

let isJSON = opts.format == "json"

/// Warnings go to stderr so stdout stays clean (and, in JSON mode, a single JSON document).
func warn(_ message: String) {
    fputs("WARNING: \(message)\n", stderr)
}

do {
    let url = URL(fileURLWithPath: inputPath)
    let ext = url.pathExtension.lowercased()
    guard ext == "swift" || ext == "tla" else {
        let shown = ext.isEmpty ? "no file extension" : "unsupported file extension '.\(ext)'"
        usageError("'\(inputPath)' has \(shown) (expected a .swift or .tla file)")
    }
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: inputPath, isDirectory: &isDirectory), !isDirectory.boolValue else {
        usageError("Input file not found: \(inputPath)")
    }

    let checkOptions = ModelCheckOptions(
        maxStates: opts.maxStates,
        maxDepth: opts.maxDepth,
        checkDeadlock: opts.checkDeadlock,
        checkLiveness: opts.checkLiveness,
        strategy: opts.strategy
    )
    let transpileOptions = TranspileOptions(defaultActorTasks: opts.actorTasks)

    if opts.command == "transpile" {
        guard ext == "swift" else {
            usageError("'transpile' expects a .swift file")
        }
        let source = try String(contentsOf: url, encoding: .utf8)
        let moduleName = url.deletingPathExtension().lastPathComponent
        let out = try VerityCheck.transpileSwift(source: source, moduleName: moduleName, options: transpileOptions)
        if isJSON {
            print(jsonString(["module": out.module.name, "tla": out.tlaSource, "cfg": out.cfgSource]))
        } else {
            print(out.tlaSource)
            print("(* --- Generated .cfg --- *)")
            print(out.cfgSource)
        }
        exit(ExitCode.passed)
    }

    let result: ModelCheckResult
    let moduleName: String
    var jsonExtras: [String: String] = [:]
    var warnings: [String] = []

    if ext == "swift" {
        let (res, transpiled) = try VerityCheck.checkSwift(
            filePath: inputPath,
            transpileOptions: transpileOptions,
            checkOptions: checkOptions
        )
        result = res
        moduleName = transpiled.module.name
        if transpiled.config.invariants.isEmpty, transpiled.config.properties.isEmpty {
            warnings.append(
                "'\(inputPath)' declares no invariants or liveness properties — only deadlock freedom is checked."
            )
        }
        if opts.emitTLA {
            if isJSON {
                jsonExtras["tla"] = transpiled.tlaSource
                jsonExtras["cfg"] = transpiled.cfgSource
            } else {
                print(transpiled.tlaSource)
                print("(* --- Generated .cfg --- *)")
                print(transpiled.cfgSource)
            }
        }
    } else {
        let cfgPath = try VerityCheck.resolveConfigPath(forTLA: inputPath, explicit: opts.configPath)
        if let cfgPath {
            let config = try TLAConfigParser.parse(String(contentsOfFile: cfgPath, encoding: .utf8))
            if config.invariants.isEmpty, config.properties.isEmpty {
                warnings.append(
                    "'\(cfgPath)' lists no INVARIANT or PROPERTY — only deadlock freedom is checked."
                )
            }
        } else {
            warnings.append(
                "no .cfg file found for '\(inputPath)' — no INVARIANT or PROPERTY is checked "
                    + "(only deadlock freedom). Add a sibling .cfg or pass --config."
            )
        }
        let (res, module) = try VerityCheck.checkTLA(
            filePath: inputPath,
            configPath: cfgPath,
            options: checkOptions
        )
        result = res
        moduleName = module.name
    }

    for warning in warnings {
        warn(warning)
    }

    if isJSON {
        if opts.emitSwiftTest, let ce = result.counterexample {
            jsonExtras["swiftTest"] = TLADiagnostics.formatSwiftTest(counterexample: ce, moduleName: moduleName)
        }
        if !warnings.isEmpty {
            jsonExtras["warnings"] = warnings.joined(separator: "\n")
        }
        print(TLADiagnostics.formatJSON(result: result, moduleName: moduleName, extras: jsonExtras))
    } else {
        print(TLADiagnostics.formatText(result: result, moduleName: moduleName, includeCoverage: opts.showCoverage))
        if opts.emitSwiftTest, let ce = result.counterexample {
            print("")
            print(TLADiagnostics.formatSwiftTest(counterexample: ce, moduleName: moduleName))
        }
    }

    switch result.outcome {
    case .passed: exit(ExitCode.passed)
    case .failed: exit(ExitCode.violation)
    case .incomplete: exit(ExitCode.incomplete)
    }
} catch let error as CocoaError {
    fputs("Error: \(error.localizedDescription)\n", stderr)
    exit(ExitCode.usageOrError)
} catch {
    fputs("Error: \(error)\n", stderr)
    exit(ExitCode.usageOrError)
}
