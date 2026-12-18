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

func printUsage() {
    let usage = """
    verity — Native Formal Verification & Model Checker for Swift

    USAGE:
      verity <file.swift | file.tla> [options]
      verity check <file.swift | file.tla> [options]
      verity transpile <file.swift> [options]

    OPTIONS:
      --config <file.cfg>    Explicit .cfg file (for .tla inputs)
      --tasks <N>            Concurrent tasks for Swift actor verification (default: 2)
      --max-states <N>       Maximum distinct states to explore (default: 200000)
      --max-depth <N>        Maximum BFS/DFS search depth
      --strategy <bfs|dfs>   Search strategy (default: bfs)
      --no-deadlock          Disable deadlock detection
      --no-liveness          Skip temporal/liveness property checking
      --coverage             Print action hit-count coverage report (flags dead actions)
      --emit-tla             Print generated .tla and .cfg (for Swift inputs)
      --emit-test            Print a swift-testing regression skeleton on failure
      --format <text|json>   Output format (default: text)
      -h, --help             Show this help message
    """
    print(usage)
}

func parseArgs(_ args: [String]) -> CLIOptions? {
    var opts = CLIOptions()
    var i = 1
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            printUsage()
            return nil
        case "check", "transpile":
            if opts.inputPath == nil, i == 1 {
                opts.command = arg
            } else {
                opts.inputPath = arg
            }
        case "--config":
            i += 1
            guard i < args.count else { fputs("Error: --config requires a path\n", stderr); exit(2) }
            opts.configPath = args[i]
        case "--tasks":
            i += 1
            guard i < args.count, let n = Int(args[i]), n >= 1 else {
                fputs("Error: --tasks requires a positive integer\n", stderr); exit(2)
            }
            opts.actorTasks = n
        case "--max-states":
            i += 1
            guard i < args.count, let n = Int(args[i]), n >= 1 else {
                fputs("Error: --max-states requires a positive integer\n", stderr); exit(2)
            }
            opts.maxStates = n
        case "--max-depth":
            i += 1
            guard i < args.count, let n = Int(args[i]), n >= 0 else {
                fputs("Error: --max-depth requires a non-negative integer\n", stderr); exit(2)
            }
            opts.maxDepth = n
        case "--strategy":
            i += 1
            guard i < args.count, let strat = SearchStrategy(rawValue: args[i].lowercased()) else {
                fputs("Error: --strategy must be 'bfs' or 'dfs'\n", stderr); exit(2)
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
            guard i < args.count else { fputs("Error: --format requires 'text' or 'json'\n", stderr); exit(2) }
            opts.format = args[i].lowercased()
        default:
            if arg.hasPrefix("-") {
                fputs("Error: Unknown option '\(arg)'\n", stderr)
                exit(2)
            }
            opts.inputPath = arg
        }
        i += 1
    }
    return opts
}

guard let opts = parseArgs(CommandLine.arguments) else {
    exit(0)
}

guard let inputPath = opts.inputPath else {
    printUsage()
    exit(2)
}

do {
    let url = URL(fileURLWithPath: inputPath)
    let ext = url.pathExtension.lowercased()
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
            fputs("Error: 'transpile' expects a .swift file\n", stderr)
            exit(2)
        }
        let source = try String(contentsOf: url, encoding: .utf8)
        let moduleName = url.deletingPathExtension().lastPathComponent
        let out = try VerityCheck.transpileSwift(source: source, moduleName: moduleName, options: transpileOptions)
        print(out.tlaSource)
        print("(* --- Generated .cfg --- *)")
        print(out.cfgSource)
        exit(0)
    }

    let result: ModelCheckResult
    let moduleName: String

    if ext == "swift" {
        let (res, transpiled) = try VerityCheck.checkSwift(
            filePath: inputPath,
            transpileOptions: transpileOptions,
            checkOptions: checkOptions
        )
        result = res
        moduleName = transpiled.module.name
        if opts.emitTLA {
            print(transpiled.tlaSource)
            print("(* --- Generated .cfg --- *)")
            print(transpiled.cfgSource)
        }
    } else if ext == "tla" {
        let (res, module) = try VerityCheck.checkTLA(
            filePath: inputPath,
            configPath: opts.configPath,
            options: checkOptions
        )
        result = res
        moduleName = module.name
    } else {
        fputs("Error: Unsupported file extension '.\(ext)' (expected .swift or .tla)\n", stderr)
        exit(2)
    }

    if opts.format == "json" {
        print(TLADiagnostics.formatJSON(result: result, moduleName: moduleName))
    } else {
        print(TLADiagnostics.formatText(result: result, moduleName: moduleName, includeCoverage: opts.showCoverage))
        if opts.emitSwiftTest, let ce = result.counterexample {
            print("")
            print(TLADiagnostics.formatSwiftTest(counterexample: ce, moduleName: moduleName))
        }
    }

    exit(result.passed ? 0 : 1)
} catch {
    fputs("Error: \(error)\n", stderr)
    exit(2)
}
