import Foundation

/// Formats model-checking results and counterexamples as human-readable traces, JSON, or Swift regression tests.
public struct TLADiagnostics: Sendable {
    public init() {}

    public static func formatText(
        result: ModelCheckResult,
        moduleName: String,
        includeCoverage: Bool = false
    ) -> String {
        var lines: [String] = []
        let stats = result.statistics
        let ms = String(format: "%.2fms", stats.durationSeconds * 1000)

        if result.outcome == .incomplete {
            lines.append("INCOMPLETE  \(moduleName) — NOT VERIFIED: exploration was cut short")
            lines.append(
                "      \(stats.distinctStates) distinct states, \(stats.transitionsExplored) transitions, max depth \(stats.maxDepthReached) (\(ms))"
            )
            if stats.hitStateLimit {
                lines.append("      The max state limit was reached before the state space was exhausted.")
            }
            if stats.hitDepthLimit {
                lines.append("      The max depth limit left reachable states unexpanded.")
            }
            lines.append(
                "      No violation was found in the explored part; unexplored states and all temporal (liveness)"
            )
            lines.append("      properties were NOT checked. Raise --max-states / --max-depth or shrink the model.")
            if includeCoverage {
                lines.append("")
                lines.append(formatCoverage(result.coverage))
            }
            return lines.joined(separator: "\n")
        }

        if result.passed {
            lines.append("PASS  \(moduleName)")
            lines.append(
                "      \(stats.distinctStates) distinct states, \(stats.transitionsExplored) transitions, max depth \(stats.maxDepthReached) (\(ms))"
            )
            if includeCoverage {
                lines.append("")
                lines.append(formatCoverage(result.coverage))
            }
            return lines.joined(separator: "\n")
        }

        guard let ce = result.counterexample else {
            return "FAIL  \(moduleName)"
        }

        let label = switch ce.kind {
        case .invariant: "INVARIANT VIOLATED: \(ce.propertyName)"
        case .transition: "TRANSITION INVARIANT VIOLATED: \(ce.propertyName)"
        case .deadlock: "DEADLOCK DETECTED"
        case .liveness: "LIVENESS VIOLATED: \(ce.propertyName)"
        case .reachability: "UNREACHABLE STATE: \(ce.propertyName)"
        case .coverage: "INCOMPLETE COVERAGE: \(ce.propertyName)"
        }

        lines.append("FAIL  \(moduleName) — \(label)")
        lines.append("      \(stats.distinctStates) distinct states, \(stats.transitionsExplored) transitions (\(ms))")
        lines.append("")
        lines.append("Counterexample trace (\(ce.steps.count) states):")

        var previous: TLAState?
        for (idx, step) in ce.steps.enumerated() {
            let loopMarker = (ce.loopStartIndex == idx) ? "  <-- cycle starts here" : ""
            lines.append("  State \(idx + 1): <\(step.action)>\(loopMarker)")
            for v in step.state.sortedVariables {
                guard let val = step.state.values[v] else { continue }
                let changed = previous.map { $0.values[v] != val } ?? false
                let marker = changed ? "*" : " "
                lines.append("   \(marker) \(v) = \(val.description)")
            }
            previous = step.state
        }

        if let loopStart = ce.loopStartIndex {
            lines.append("  --> loops back to State \(loopStart + 1)")
        }

        if includeCoverage {
            lines.append("")
            lines.append(formatCoverage(result.coverage))
        }

        return lines.joined(separator: "\n")
    }

    public static func formatCoverage(_ coverage: CoverageReport) -> String {
        guard !coverage.actions.isEmpty else {
            return "Coverage: (no actions recorded)"
        }
        var lines: [String] = []
        let pct = String(format: "%.1f%%", coverage.coveragePercentage)
        lines.append("Action Coverage (\(coverage.coveredCount)/\(coverage.actions.count) actions, \(pct)):")
        let width = coverage.actions.map(\.action.count).max() ?? 10
        for entry in coverage.actions {
            let padded = entry.action.padding(toLength: width, withPad: " ", startingAt: 0)
            let share =
                coverage.totalTransitions > 0
                    ? String(format: "%5.1f%%", (Double(entry.hitCount) / Double(coverage.totalTransitions)) * 100.0)
                    : "  0.0%"
            let warn = entry.hitCount == 0 ? "  <-- UNREACHABLE (0 hits)" : ""
            lines.append("  \(padded)  \(String(format: "%6d", entry.hitCount)) hits (\(share))\(warn)")
        }
        return lines.joined(separator: "\n")
    }

    /// - Parameter extras: additional top-level string fields (e.g. `tla`, `cfg`, `swiftTest`) so callers can keep
    ///   stdout a single valid JSON document.
    public static func formatJSON(
        result: ModelCheckResult,
        moduleName: String,
        extras: [String: String] = [:]
    ) -> String {
        var dict: [String: Any] = [
            "module": moduleName,
            "passed": result.passed,
            "complete": result.isComplete,
            "outcome": result.outcome.rawValue,
            "statistics": [
                "distinctStates": result.statistics.distinctStates,
                "transitionsExplored": result.statistics.transitionsExplored,
                "maxDepthReached": result.statistics.maxDepthReached,
                "durationSeconds": result.statistics.durationSeconds,
                "hitStateLimit": result.statistics.hitStateLimit,
                "hitDepthLimit": result.statistics.hitDepthLimit,
            ],
            "coverage": [
                "coveredCount": result.coverage.coveredCount,
                "totalActions": result.coverage.actions.count,
                "coveragePercentage": result.coverage.coveragePercentage,
                "deadActions": result.coverage.deadActions,
                "actions": result.coverage.actions.map { ["action": $0.action, "hits": $0.hitCount] },
            ],
        ]
        if let ce = result.counterexample {
            var ceDict: [String: Any] = [
                "kind": ce.kind.rawValue,
                "property": ce.propertyName,
                "steps": ce.steps.map { step -> [String: Any] in
                    var stateMap: [String: String] = [:]
                    for (k, v) in step.state.values {
                        stateMap[k] = v.description
                    }
                    return [
                        "index": step.stepIndex,
                        "action": step.action,
                        "state": stateMap,
                    ]
                },
            ]
            if let loopStart = ce.loopStartIndex {
                ceDict["loopStartIndex"] = loopStart
            }
            dict["counterexample"] = ceDict
        }
        for (key, value) in extras where dict[key] == nil {
            dict[key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    /// Generates a deterministic `swift-testing` regression test skeleton reproducing the counterexample.
    public static func formatSwiftTest(counterexample: Counterexample, moduleName: String) -> String {
        let safeProp = counterexample.propertyName
            .replacingOccurrences(of: " ", with: "_")
            .filter { $0.isLetter || $0.isNumber || $0 == "_" }
        var lines: [String] = []
        lines.append("import Testing")
        lines.append("")
        lines.append("@Test func regression_\(moduleName)_\(safeProp)() {")
        lines.append("    // Counterexample trace discovered by verity (shortest under the default BFS strategy):")
        for step in counterexample.steps {
            if step.stepIndex == 0 {
                lines.append("    // Init: \(step.state.description)")
            } else {
                lines.append("    // Step \(step.stepIndex): \(step.action)")
                lines.append("    //   State -> \(step.state.description)")
            }
        }
        if let loopIdx = counterexample.loopStartIndex {
            lines.append("    // Cycle loops back to step \(loopIdx)")
        }
        lines.append(
            "    Issue.record(\"Reproduce \(counterexample.kind.rawValue) violation: \(counterexample.propertyName)\")"
        )
        lines.append("}")
        return lines.joined(separator: "\n")
    }
}
