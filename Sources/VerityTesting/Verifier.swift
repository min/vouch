import Foundation
@_exported import Verity
@_exported import VerityCore

// MARK: - Verification Options & Results

public struct VerificationOptions: Sendable {
    public var maxStates: Int
    public var maxDepth: Int?
    public var maxInFlightWork: Int
    /// Maximum number of emissions explored per active streaming `AsyncWork.stream` item along a path.
    public var maxStreamEmissions: Int
    public var checkDeadlock: Bool
    public var checkLiveness: Bool
    /// When `true`, `.verify()` also explores the real-world background-thread race where an
    /// effect finishes and queues its intent right as `shouldCancel` fires (non-cooperative cancellation).
    public var allowCancelRaces: Bool
    /// When `true`, verification fails if any declared user intent has 0 hits (dead/unreachable action).
    public var requireFullCoverage: Bool
    public var strategy: SearchStrategy

    public init(
        maxStates: Int = 100_000,
        maxDepth: Int? = nil,
        maxInFlightWork: Int = 8,
        maxStreamEmissions: Int = 2,
        checkDeadlock: Bool = false,
        checkLiveness: Bool = true,
        allowCancelRaces: Bool = false,
        requireFullCoverage: Bool = false,
        strategy: SearchStrategy = .bfs
    ) {
        self.maxStates = maxStates
        self.maxDepth = maxDepth
        self.maxInFlightWork = maxInFlightWork
        self.maxStreamEmissions = maxStreamEmissions
        self.checkDeadlock = checkDeadlock
        self.checkLiveness = checkLiveness
        self.allowCancelRaces = allowCancelRaces
        self.requireFullCoverage = requireFullCoverage
        self.strategy = strategy
    }
}

/// Two-state transition invariant evaluated on every explored `(before, event, after)` step.
public struct TransitionInvariant<M: StateMachine>: Sendable {
    public let name: String
    public let check: @Sendable (M.State, VerificationEvent<M.Intent, M.Work>, M.State) -> Bool

    public init(
        _ name: String,
        check: @escaping @Sendable (M.State, VerificationEvent<M.Intent, M.Work>, M.State) -> Bool
    ) {
        self.name = name
        self.check = check
    }
}

/// Anti-vacuity witness asserting that at least one reachable state satisfies `predicate`.
public struct ReachabilityExpectation<State: Sendable>: Sendable {
    public let name: String
    public let predicate: @Sendable (State) -> Bool

    public init(_ name: String, predicate: @escaping @Sendable (State) -> Bool) {
        self.name = name
        self.predicate = predicate
    }
}

/// The transition event that moved the verified machine from one snapshot to the next.
public enum VerificationEvent<Intent: Sendable, Work: Sendable>: Sendable, CustomStringConvertible {
    case initial
    case user(Intent)
    case cancelled(Intent, delivered: Intent)
    case workCompleted(Work, delivered: Intent)

    public var description: String {
        switch self {
        case .initial:
            "Init"
        case .user(let intent):
            "user: \(intent)"
        case .cancelled(let original, let cancelIntent):
            "cancel(\(original)) -> \(cancelIntent)"
        case .workCompleted(let work, let intent):
            "work \(work) -> \(intent)"
        }
    }
}

public struct VerificationStep<M: StateMachine>: Sendable {
    public let stepIndex: Int
    public let event: VerificationEvent<M.Intent, M.Work>
    public let state: M.State
    public let inFlight: Set<M.Work>

    public init(
        stepIndex: Int,
        event: VerificationEvent<M.Intent, M.Work>,
        state: M.State,
        inFlight: Set<M.Work>
    ) {
        self.stepIndex = stepIndex
        self.event = event
        self.state = state
        self.inFlight = inFlight
    }
}

public struct VerificationTrace<M: StateMachine>: Sendable {
    public let kind: ViolationKind
    public let propertyName: String
    public let steps: [VerificationStep<M>]
    public let loopStartIndex: Int?

    public init(
        kind: ViolationKind,
        propertyName: String,
        steps: [VerificationStep<M>],
        loopStartIndex: Int? = nil
    ) {
        self.kind = kind
        self.propertyName = propertyName
        self.steps = steps
        self.loopStartIndex = loopStartIndex
    }
}

/// Per-transition coverage statistics collected during `StateMachine.verify()`.
public struct StateMachineCoverage: Sendable, Equatable {
    public let userIntents: [ActionCoverageEntry]
    public let workOutcomes: [ActionCoverageEntry]
    public let cancellations: [ActionCoverageEntry]
    public let totalTransitions: Int

    public init(
        userIntents: [ActionCoverageEntry] = [],
        workOutcomes: [ActionCoverageEntry] = [],
        cancellations: [ActionCoverageEntry] = [],
        totalTransitions: Int = 0
    ) {
        self.userIntents = userIntents
        self.workOutcomes = workOutcomes
        self.cancellations = cancellations
        self.totalTransitions = totalTransitions
    }

    /// Declared user intents whose guard/precondition was NEVER enabled in any reachable state.
    public var deadUserIntents: [String] {
        userIntents.filter { $0.hitCount == 0 }.map(\.action)
    }

    /// Percentage of declared/observed user intents & effect outcomes that fired at least once.
    public var coveragePercentage: Double {
        let all = userIntents + workOutcomes
        guard !all.isEmpty else { return 100.0 }
        let covered = all.count(where: { $0.hitCount > 0 })
        return (Double(covered) / Double(all.count)) * 100.0
    }

    /// Formatted coverage report showing hit counts, shares, and unreachable (0-hit) warnings.
    public var report: String {
        var lines: [String] = []
        let pct = String(format: "%.1f%%", coveragePercentage)
        lines.append("Coverage Summary (\(pct), \(totalTransitions) transitions):")

        func appendSection(_ title: String, entries: [ActionCoverageEntry]) {
            guard !entries.isEmpty else { return }
            lines.append("  \(title):")
            let width = entries.map(\.action.count).max() ?? 10
            for entry in entries {
                let padded = entry.action.padding(toLength: width, withPad: " ", startingAt: 0)
                let share =
                    totalTransitions > 0
                        ? String(format: "%5.1f%%", (Double(entry.hitCount) / Double(totalTransitions)) * 100.0)
                        : "  0.0%"
                let warn = entry.hitCount == 0 ? "  <-- UNREACHABLE (0 hits)" : ""
                lines.append("    \(padded)  \(String(format: "%6d", entry.hitCount)) hits (\(share))\(warn)")
            }
        }

        appendSection("User Intents", entries: userIntents)
        appendSection("Work Outcomes", entries: workOutcomes)
        appendSection("External Cancellations", entries: cancellations)
        return lines.joined(separator: "\n")
    }
}

/// Distinct-value cardinality of a single `State` field observed across the explored state graph,
/// used to diagnose state-space explosion when `maxStates` is reached.
public struct FieldCardinality: Sendable, Equatable {
    public let field: String
    public let distinctValues: Int

    public init(field: String, distinctValues: Int) {
        self.field = field
        self.distinctValues = distinctValues
    }
}

/// Summary of state-space field cardinalities sorted descending by distinct values.
public struct StateSpaceDiagnostics: Sendable, Equatable {
    public let fieldCardinalities: [FieldCardinality]

    public init(fieldCardinalities: [FieldCardinality] = []) {
        self.fieldCardinalities = fieldCardinalities
    }

    /// Formatted advisory showing the highest-cardinality fields driving state growth.
    public var report: String {
        guard !fieldCardinalities.isEmpty else { return "" }
        var lines = ["State-Space Field Cardinality (highest first):"]
        let width = fieldCardinalities.map(\.field.count).max() ?? 10
        for item in fieldCardinalities.prefix(8) {
            let padded = item.field.padding(toLength: width, withPad: " ", startingAt: 0)
            let hint = item.distinctValues >= 10 ? "  <-- high growth (consider @ProofIgnored or tighter .upTo)" : ""
            lines.append("  \(padded)  \(item.distinctValues) distinct values\(hint)")
        }
        return lines.joined(separator: "\n")
    }
}

public struct VerificationResult<M: StateMachine>: Sendable, CustomStringConvertible {
    public let machineName: String
    public let passed: Bool
    public let counterexample: VerificationTrace<M>?
    public let statistics: ModelCheckStatistics
    public let coverage: StateMachineCoverage
    public let stateSpaceDiagnostics: StateSpaceDiagnostics

    public init(
        machineName: String,
        passed: Bool,
        counterexample: VerificationTrace<M>?,
        statistics: ModelCheckStatistics,
        coverage: StateMachineCoverage = StateMachineCoverage(),
        stateSpaceDiagnostics: StateSpaceDiagnostics = StateSpaceDiagnostics()
    ) {
        self.machineName = machineName
        self.passed = passed
        self.counterexample = counterexample
        self.statistics = statistics
        self.coverage = coverage
        self.stateSpaceDiagnostics = stateSpaceDiagnostics
    }

    public var coverageReport: String {
        coverage.report
    }

    public var description: String {
        report
    }

    /// Human-readable verification report with state & in-flight effect diffs.
    public var report: String {
        var lines: [String] = []
        let ms = String(format: "%.2fms", statistics.durationSeconds * 1000)

        if passed {
            lines.append("PASS  \(machineName)")
            lines.append(
                "      \(statistics.distinctStates) distinct states, \(statistics.transitionsExplored) transitions, max depth \(statistics.maxDepthReached) (\(ms))"
            )
            if statistics.hitStateLimit {
                lines.append("      NOTE: Stopped early because maxStates limit was reached.")
                if !stateSpaceDiagnostics.fieldCardinalities.isEmpty {
                    lines.append("")
                    lines.append(stateSpaceDiagnostics.report)
                }
            }
            return lines.joined(separator: "\n")
        }

        guard let ce = counterexample else {
            return "FAIL  \(machineName)"
        }

        let headline = switch ce.kind {
        case .invariant: "INVARIANT VIOLATED: \(ce.propertyName)"
        case .transition: "TRANSITION INVARIANT VIOLATED: \(ce.propertyName)"
        case .deadlock: "DEADLOCK DETECTED"
        case .liveness: "LIVENESS VIOLATED: \(ce.propertyName)"
        case .reachability: "UNREACHABLE STATE: \(ce.propertyName)"
        case .coverage: "INCOMPLETE COVERAGE: \(ce.propertyName)"
        }

        lines.append("FAIL  \(machineName) — \(headline)")
        lines.append(
            "      \(statistics.distinctStates) distinct states, \(statistics.transitionsExplored) transitions (\(ms))"
        )
        if ce.steps.isEmpty {
            if ce.kind == .coverage {
                lines.append("")
                lines.append(coverage.report)
            }
            return lines.joined(separator: "\n")
        }
        lines.append("")
        lines.append("Counterexample trace (\(ce.steps.count) states):")

        var prevFields: [(String, String)]?
        var prevStateDesc: String?
        var prevInFlight: Set<M.Work>?

        for (idx, step) in ce.steps.enumerated() {
            let loopTag = ce.loopStartIndex == idx ? "  <-- cycle starts here" : ""
            lines.append("  State \(idx + 1): <\(step.event)>\(loopTag)")

            let curFields = reflectStructFields(step.state)
            if let curFields {
                if let prevFields {
                    let prevMap = Dictionary(uniqueKeysWithValues: prevFields)
                    var anyDiff = false
                    for (name, val) in curFields {
                        if let old = prevMap[name], old != val {
                            lines.append("   * \(name): \(old) -> \(val)")
                            anyDiff = true
                        }
                    }
                    if !anyDiff {
                        lines.append("     (state unchanged)")
                    }
                } else {
                    for (name, val) in curFields {
                        lines.append("     \(name) = \(val)")
                    }
                }
                prevFields = curFields
            } else {
                let desc = "\(step.state)"
                let changed = prevStateDesc != nil && prevStateDesc != desc
                lines.append("   \(changed ? "*" : " ") state = \(desc)")
                prevStateDesc = desc
            }

            if !step.inFlight.isEmpty || prevInFlight?.isEmpty == false {
                let fxChanged = prevInFlight != nil && prevInFlight != step.inFlight
                let fxList = step.inFlight.map { "\($0)" }.sorted().joined(separator: ", ")
                lines.append("   \(fxChanged ? "*" : " ") inFlight = [\(fxList)]")
            }
            prevInFlight = step.inFlight
        }

        if let loopStart = ce.loopStartIndex {
            lines.append("  --> loops back to State \(loopStart + 1)")
        }

        return lines.joined(separator: "\n")
    }

    private func reflectStructFields(_ value: M.State) -> [(String, String)]? {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .struct, !mirror.children.isEmpty else { return nil }
        var fields: [(String, String)] = []
        for child in mirror.children {
            if child.value is ProofIgnoredProtocol { continue }
            guard let label = child.label else { continue }
            fields.append((label, "\(child.value)"))
        }
        return fields.isEmpty ? nil : fields
    }

    /// Generates a deterministic `swift-testing` regression test reproducing the counterexample trace.
    public var swiftTestSnippet: String? {
        guard let ce = counterexample else { return nil }
        let safeProp = ce.propertyName.filter { $0.isLetter || $0.isNumber || $0 == "_" }
        var lines: [String] = []
        lines.append("import Testing")
        lines.append("")
        lines.append("@Test func regression_\(machineName)_\(safeProp)() {")
        lines.append("    let machine = \(machineName)()")
        lines.append("    var state = machine.initialState")
        for step in ce.steps.dropFirst() {
            switch step.event {
            case .initial:
                break
            case .user(let intent):
                lines.append("    _ = machine.reduce(&state, intent: .\(intent))")
            case .cancelled(let original, let cancelIntent):
                lines.append("    // Cancelled intent: \(original)")
                lines.append("    _ = machine.reduce(&state, intent: .\(cancelIntent))")
            case .workCompleted(let work, let intent):
                lines.append("    // Work completed: \(work)")
                lines.append("    _ = machine.reduce(&state, intent: .\(intent))")
            }
        }
        lines.append("    // Violates \(ce.kind.rawValue): \(ce.propertyName)")
        lines.append("    // Final state: \(ce.steps.last.map { "\($0.state)" } ?? "")")
        lines.append("}")
        return lines.joined(separator: "\n")
    }
}

// MARK: - Fluent `.verify()` API

public extension StateMachine {
    /// Exhaustively model-checks this `StateMachine` across all interleavings of user intents,
    /// in-flight async effect completions (including out-of-order delivery), and cancellations.
    func verify(
        invariants extraInvariants: [Invariant<State>] = [],
        liveness extraLiveness: [Liveness<State>] = [],
        options: VerificationOptions = VerificationOptions()
    ) -> VerificationResult<Self> {
        let verifier = StateMachineVerifier(
            machine: self,
            actionRules: nil,
            outcomeOverride: nil,
            invariants: invariants + extraInvariants,
            transitionInvariants: [],
            liveness: liveness + extraLiveness,
            reachability: [],
            options: options
        )
        return verifier.run()
    }
}

func runProofPlan<M: StateMachine>(machine: M, plan: ProofPlan<M>) -> VerificationResult<M> {
    let verifier = StateMachineVerifier(
        machine: machine,
        actionRules: plan.actionRules.isEmpty ? nil : plan.actionRules,
        outcomeOverride: plan.outcomeOverride,
        invariants: plan.invariants,
        transitionInvariants: plan.transitionInvariants,
        liveness: plan.liveness,
        reachability: plan.reachability,
        options: plan.options
    )
    return verifier.run()
}

// MARK: - Exhaustive StateMachine Verifier

private struct StateMachineVerifier<M: StateMachine>: Sendable {
    struct InFlightEntry: Hashable, Sendable {
        let work: M.Work
        let originIntent: M.Intent
    }

    struct Snapshot: Hashable, Sendable {
        let state: M.State
        let entries: Set<InFlightEntry>
        /// Tracks how many times each budgeted `Action(..., maxTimes:)` rule has fired.
        let actionCounts: [Int]
        /// Tracks emissions per active streaming `AsyncWork.stream` item (empty when no streams exist).
        let streamCounts: [M.Work: Int]

        var inFlight: Set<M.Work> {
            Set(entries.map(\.work))
        }
    }

    let machine: M
    let actionRules: [ProofPlan<M>.ActionRule]?
    let outcomeOverride: (@Sendable (M.Work) -> [M.Intent])?
    let invariants: [Invariant<M.State>]
    let transitionInvariants: [TransitionInvariant<M>]
    let liveness: [Liveness<M.State>]
    let reachability: [ReachabilityExpectation<M.State>]
    let options: VerificationOptions

    func run() -> VerificationResult<M> {
        let startTime = Date()
        let name = String(describing: M.self)

        var snapshots: [Snapshot] = []
        var snapshotToId: [Snapshot: Int] = [:]
        var edges: [[(event: VerificationEvent<M.Intent, M.Work>, target: Int)]] = []
        var parent: [Int: (from: Int, event: VerificationEvent<M.Intent, M.Work>)] = [:]
        var depth: [Int] = []

        func intern(_ snap: Snapshot, d: Int, p: (Int, VerificationEvent<M.Intent, M.Work>)? = nil) -> (Int, Bool) {
            if let id = snapshotToId[snap] { return (id, false) }
            let id = snapshots.count
            snapshots.append(snap)
            snapshotToId[snap] = id
            edges.append([])
            depth.append(d)
            if let p { parent[id] = p }
            return (id, true)
        }

        func trace(to id: Int) -> [VerificationStep<M>] {
            var chain: [(event: VerificationEvent<M.Intent, M.Work>, id: Int)] = []
            var cur = id
            while let p = parent[cur] {
                chain.append((p.event, cur))
                cur = p.from
            }
            chain.append((.initial, cur))
            chain.reverse()
            return chain.enumerated().map { idx, item in
                let snap = snapshots[item.id]
                return VerificationStep(
                    stepIndex: idx,
                    event: item.event,
                    state: snap.state,
                    inFlight: snap.inFlight
                )
            }
        }

        func stats(transitions: Int, maxDepth: Int, hitLimit: Bool) -> ModelCheckStatistics {
            ModelCheckStatistics(
                distinctStates: snapshots.count,
                transitionsExplored: transitions,
                maxDepthReached: maxDepth,
                durationSeconds: Date().timeIntervalSince(startTime),
                hitStateLimit: hitLimit
            )
        }

        let initialCounts = Array(repeating: 0, count: actionRules?.count ?? 0)
        let initSnap = Snapshot(
            state: machine.initialState,
            entries: [],
            actionCounts: initialCounts,
            streamCounts: [:]
        )
        let (initId, _) = intern(initSnap, d: 0)

        for inv in invariants where !inv.check(initSnap.state) {
            return VerificationResult(
                machineName: name,
                passed: false,
                counterexample: VerificationTrace(kind: .invariant, propertyName: inv.name, steps: trace(to: initId)),
                statistics: stats(transitions: 0, maxDepth: 0, hitLimit: false)
            )
        }

        var frontier = [initId]
        var head = 0
        var transitionsExplored = 0
        var maxDepthReached = 0
        var hitLimit = false
        let needEdges = options.checkLiveness && !liveness.isEmpty

        var userHits: [String: Int] = [:]
        var workHits: [String: Int] = [:]
        var cancelHits: [String: Int] = [:]
        if let rules = actionRules {
            for rule in rules {
                for declared in rule.declaredIntents {
                    userHits[cleanLabel(declared)] = 0
                }
            }
        }

        func makeCoverage() -> StateMachineCoverage {
            StateMachineCoverage(
                userIntents: userHits.keys.sorted()
                    .map { ActionCoverageEntry(action: $0, hitCount: userHits[$0] ?? 0) },
                workOutcomes: workHits.keys.sorted()
                    .map { ActionCoverageEntry(action: $0, hitCount: workHits[$0] ?? 0) },
                cancellations: cancelHits.keys.sorted().map { key in
                    ActionCoverageEntry(action: key, hitCount: cancelHits[key] ?? 0)
                },
                totalTransitions: transitionsExplored
            )
        }

        while options.strategy == .bfs ? head < frontier.count : !frontier.isEmpty {
            let curId: Int
            if options.strategy == .bfs {
                curId = frontier[head]; head += 1
            } else {
                curId = frontier.removeLast()
            }

            let curDepth = depth[curId]
            if curDepth > maxDepthReached { maxDepthReached = curDepth }
            if let maxD = options.maxDepth, curDepth >= maxD { continue }

            let curSnap = snapshots[curId]
            let nextTransitions = enumerateTransitions(from: curSnap)

            if nextTransitions.isEmpty, options.checkDeadlock {
                return VerificationResult(
                    machineName: name,
                    passed: false,
                    counterexample: VerificationTrace(
                        kind: .deadlock, propertyName: "Deadlock", steps: trace(to: curId)
                    ),
                    statistics: stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: false),
                    coverage: makeCoverage()
                )
            }

            for (event, nextSnap) in nextTransitions {
                transitionsExplored += 1
                switch event {
                case .initial:
                    break
                case .user(let intent):
                    userHits[cleanLabel(intent), default: 0] += 1
                case .workCompleted(_, let delivered):
                    workHits[cleanLabel(delivered), default: 0] += 1
                case .cancelled(let origin, _):
                    cancelHits[cleanLabel(origin), default: 0] += 1
                }

                for transInv in transitionInvariants where !transInv.check(curSnap.state, event, nextSnap.state) {
                    var steps = trace(to: curId)
                    steps.append(
                        VerificationStep(
                            stepIndex: steps.count,
                            event: event,
                            state: nextSnap.state,
                            inFlight: nextSnap.inFlight
                        )
                    )
                    return VerificationResult(
                        machineName: name,
                        passed: false,
                        counterexample: VerificationTrace(
                            kind: .transition, propertyName: transInv.name, steps: steps
                        ),
                        statistics: stats(
                            transitions: transitionsExplored, maxDepth: max(maxDepthReached, curDepth + 1),
                            hitLimit: false
                        ),
                        coverage: makeCoverage()
                    )
                }

                let (nextId, inserted) = intern(nextSnap, d: curDepth + 1, p: (curId, event))
                if needEdges {
                    edges[curId].append((event, nextId))
                }
                if inserted {
                    for inv in invariants where !inv.check(nextSnap.state) {
                        return VerificationResult(
                            machineName: name,
                            passed: false,
                            counterexample: VerificationTrace(
                                kind: .invariant, propertyName: inv.name, steps: trace(to: nextId)
                            ),
                            statistics: stats(
                                transitions: transitionsExplored, maxDepth: max(maxDepthReached, curDepth + 1),
                                hitLimit: false
                            ),
                            coverage: makeCoverage()
                        )
                    }
                    if snapshots.count >= options.maxStates {
                        hitLimit = true
                        break
                    }
                    frontier.append(nextId)
                }
            }
            if hitLimit { break }
        }

        // Liveness verification over the complete reachable graph:
        // Under weak fairness of effect delivery, any state with remaining in-flight effects
        // cannot stutter forever without completing effects, while a terminal state or fair cycle
        // avoiding the target predicate is a genuine liveness violation.
        if needEdges, !hitLimit {
            for prop in liveness {
                if let ce = checkLiveness(
                    prop: prop,
                    snapshots: snapshots,
                    edges: edges,
                    initId: initId,
                    traceFn: trace
                ) {
                    return VerificationResult(
                        machineName: name,
                        passed: false,
                        counterexample: ce,
                        statistics: stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: false),
                        coverage: makeCoverage()
                    )
                }
            }
        }

        let finalCoverage = makeCoverage()

        // Reachability witness checks (anti-vacuity: ensure expected states were actually visited)
        for req in reachability where !snapshots.contains(where: { snap in req.predicate(snap.state) }) {
            return VerificationResult(
                machineName: name,
                passed: false,
                counterexample: VerificationTrace(
                    kind: .reachability,
                    propertyName: req.name,
                    steps: []
                ),
                statistics: stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: hitLimit),
                coverage: finalCoverage
            )
        }

        // Optional strict action coverage check
        if options.requireFullCoverage, !finalCoverage.deadUserIntents.isEmpty {
            let deadList = finalCoverage.deadUserIntents.joined(separator: ", ")
            return VerificationResult(
                machineName: name,
                passed: false,
                counterexample: VerificationTrace(
                    kind: .coverage,
                    propertyName: "Unreached declared intents: \(deadList)",
                    steps: []
                ),
                statistics: stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: hitLimit),
                coverage: finalCoverage
            )
        }

        let diagnostics = analyzeStateSpace(snapshots: snapshots)
        return VerificationResult(
            machineName: name,
            passed: true,
            counterexample: nil,
            statistics: stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: hitLimit),
            coverage: finalCoverage,
            stateSpaceDiagnostics: diagnostics
        )
    }

    private func analyzeStateSpace(snapshots: [Snapshot]) -> StateSpaceDiagnostics {
        guard !snapshots.isEmpty else { return StateSpaceDiagnostics() }
        var distinctByField: [String: Set<String>] = [:]
        // Sample up to 2,000 snapshots so diagnostics stay O(ms) even on huge graphs.
        let step = max(1, snapshots.count / 2000)
        var idx = 0
        while idx < snapshots.count {
            let mirror = Mirror(reflecting: snapshots[idx].state)
            if mirror.displayStyle == .struct {
                for child in mirror.children {
                    if child.value is ProofIgnoredProtocol { continue }
                    guard let label = child.label else { continue }
                    distinctByField[label, default: []].insert("\(child.value)")
                }
            }
            idx += step
        }
        let sorted = distinctByField
            .map { FieldCardinality(field: $0.key, distinctValues: $0.value.count) }
            .sorted { lhs, rhs in
                if lhs.distinctValues != rhs.distinctValues {
                    return lhs.distinctValues > rhs.distinctValues
                }
                return lhs.field < rhs.field
            }
        return StateSpaceDiagnostics(fieldCardinalities: sorted)
    }

    private func cleanLabel(_ value: Any) -> String {
        let raw = "\(value)"
        // Strip Swift's noisy private/local module qualifiers like `Module.(unknown context at $...).Outer.`
        let pattern = #"[A-Za-z0-9_]+\.\(unknown context at \$[0-9a-fA-F]+\)\."#
        return raw.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
    }

    private func shouldCancelByGroup(existing: M.Work, spawned: [M.Work]) -> Bool {
        guard let existingSelf = existing as? any SelfDescribingWork,
              let group = existingSelf.autoCancelGroup else {
            return false
        }
        return spawned.contains { newFx in
            guard let newSelf = newFx as? any SelfDescribingWork else { return false }
            return newSelf.cancelsSameGroupOnSpawn && newSelf.autoCancelGroup == group
        }
    }

    private func pruneStreamCounts(
        _ counts: [M.Work: Int],
        keeping entries: Set<InFlightEntry>
    ) -> [M.Work: Int] {
        guard !counts.isEmpty else { return [:] }
        let activeWorks = Set(entries.map(\.work))
        return counts.filter { activeWorks.contains($0.key) }
    }

    private func enumerateTransitions(from snap: Snapshot) -> [(VerificationEvent<M.Intent, M.Work>, Snapshot)] {
        var result: [(VerificationEvent<M.Intent, M.Work>, Snapshot)] = []

        // 1. User intents (either from @ProofBuilder actionRules with automatic budgets, or machine.userIntents)
        let userCandidates: [(intent: M.Intent, nextCounts: [Int])]
        if let rules = actionRules {
            var candidates: [(M.Intent, [Int])] = []
            for (ruleIdx, rule) in rules.enumerated() {
                if let maxT = rule.maxTimes, snap.actionCounts[ruleIdx] >= maxT { continue }
                if let cond = rule.condition, !cond(snap.state) { continue }
                var nextCounts = snap.actionCounts
                if rule.maxTimes != nil {
                    nextCounts[ruleIdx] += 1
                }
                for intent in rule.intents(snap.state) {
                    candidates.append((intent, nextCounts))
                }
            }
            userCandidates = candidates
        } else {
            userCandidates = machine.userIntents(in: snap.state).map { ($0, snap.actionCounts) }
        }

        for (intent, nextCounts) in userCandidates {
            var nextState = snap.state
            let spawned = machine.reduce(&nextState, intent: intent)
            var cancelledEntries = snap.entries.filter { entry in
                !machine.shouldCancel(entry.work, on: intent, state: nextState)
                    && !shouldCancelByGroup(existing: entry.work, spawned: spawned)
            }
            for fx in spawned {
                cancelledEntries.insert(InFlightEntry(work: fx, originIntent: intent))
            }
            if cancelledEntries.count <= options.maxInFlightWork {
                result.append(
                    (
                        .user(intent),
                        Snapshot(
                            state: nextState,
                            entries: cancelledEntries,
                            actionCounts: nextCounts,
                            streamCounts: pruneStreamCounts(snap.streamCounts, keeping: cancelledEntries)
                        )
                    )
                )
            }

            if options.allowCancelRaces {
                var racedEntries = snap.entries
                for fx in spawned {
                    racedEntries.insert(InFlightEntry(work: fx, originIntent: intent))
                }
                if racedEntries != cancelledEntries, racedEntries.count <= options.maxInFlightWork {
                    result.append(
                        (
                            .user(intent),
                            Snapshot(
                                state: nextState,
                                entries: racedEntries,
                                actionCounts: nextCounts,
                                streamCounts: pruneStreamCounts(snap.streamCounts, keeping: racedEntries)
                            )
                        )
                    )
                }
            }
        }

        // 2. External cancellation of any in-flight intent (when `cancellationIntent(for:)` is defined)
        let activeOriginIntents = Set(snap.entries.map(\.originIntent))
        for origin in activeOriginIntents {
            guard let cancelIntent = machine.cancellationIntent(for: origin) else { continue }
            var nextState = snap.state
            let spawned = machine.reduce(&nextState, intent: cancelIntent)
            var remaining = snap.entries.filter { entry in
                entry.originIntent != origin
                    && !machine.shouldCancel(entry.work, on: cancelIntent, state: nextState)
                    && !shouldCancelByGroup(existing: entry.work, spawned: spawned)
            }
            for fx in spawned {
                remaining.insert(InFlightEntry(work: fx, originIntent: cancelIntent))
            }
            if remaining.count <= options.maxInFlightWork {
                result.append(
                    (
                        .cancelled(origin, delivered: cancelIntent),
                        Snapshot(
                            state: nextState,
                            entries: remaining,
                            actionCounts: snap.actionCounts,
                            streamCounts: pruneStreamCounts(snap.streamCounts, keeping: remaining)
                        )
                    )
                )
            }

            if options.allowCancelRaces {
                var raced = snap.entries
                for fx in spawned {
                    raced.insert(InFlightEntry(work: fx, originIntent: cancelIntent))
                }
                if raced != remaining, raced.count <= options.maxInFlightWork {
                    result.append(
                        (
                            .cancelled(origin, delivered: cancelIntent),
                            Snapshot(
                                state: nextState,
                                entries: raced,
                                actionCounts: snap.actionCounts,
                                streamCounts: pruneStreamCounts(snap.streamCounts, keeping: raced)
                            )
                        )
                    )
                }
            }
        }

        // 3. Any in-flight async effect completing (or streaming work emitting) in ANY order
        for entry in snap.entries {
            let isStream = (entry.work as? any SelfDescribingWork)?.isStreaming ?? false
            if isStream, snap.streamCounts[entry.work, default: 0] >= options.maxStreamEmissions {
                continue
            }
            let outcomeIntents = outcomeOverride?(entry.work) ?? machine.outcomes(of: entry.work)
            for outcomeIntent in outcomeIntents {
                var nextState = snap.state
                let spawned = machine.reduce(&nextState, intent: outcomeIntent)
                var baseEntries = snap.entries
                var nextStreamCounts = snap.streamCounts
                if isStream {
                    nextStreamCounts[entry.work, default: 0] += 1
                } else {
                    baseEntries.remove(entry)
                }

                var cancelledEntries = baseEntries.filter { item in
                    !machine.shouldCancel(item.work, on: outcomeIntent, state: nextState)
                        && !shouldCancelByGroup(existing: item.work, spawned: spawned)
                }
                for fx in spawned {
                    cancelledEntries.insert(InFlightEntry(work: fx, originIntent: outcomeIntent))
                }
                if cancelledEntries.count <= options.maxInFlightWork {
                    result.append(
                        (
                            .workCompleted(entry.work, delivered: outcomeIntent),
                            Snapshot(
                                state: nextState,
                                entries: cancelledEntries,
                                actionCounts: snap.actionCounts,
                                streamCounts: pruneStreamCounts(nextStreamCounts, keeping: cancelledEntries)
                            )
                        )
                    )
                }

                if options.allowCancelRaces {
                    var racedEntries = baseEntries
                    for fx in spawned {
                        racedEntries.insert(InFlightEntry(work: fx, originIntent: outcomeIntent))
                    }
                    if racedEntries != cancelledEntries, racedEntries.count <= options.maxInFlightWork {
                        result.append(
                            (
                                .workCompleted(entry.work, delivered: outcomeIntent),
                                Snapshot(
                                    state: nextState,
                                    entries: racedEntries,
                                    actionCounts: snap.actionCounts,
                                    streamCounts: pruneStreamCounts(nextStreamCounts, keeping: racedEntries)
                                )
                            )
                        )
                    }
                }
            }
        }

        return result
    }

    // MARK: - Liveness (Weak Fairness of In-Flight Effect Completion)

    private func checkLiveness(
        prop: Liveness<M.State>,
        snapshots: [Snapshot],
        edges: [[(event: VerificationEvent<M.Intent, M.Work>, target: Int)]],
        initId: Int,
        traceFn: (Int) -> [VerificationStep<M>]
    ) -> VerificationTrace<M>? {
        let allowed: Set<Int>
        switch prop {
        case .eventually(_, let pred):
            let notP = Set(snapshots.indices.filter { !pred(snapshots[$0].state) })
            allowed = reachable(from: notP.contains(initId) ? [initId] : [], within: notP, edges: edges)
        case .leadsTo(_, let fromPred, let toPred):
            let pStates = Set(snapshots.indices.filter { fromPred(snapshots[$0].state) })
            let notQ = Set(snapshots.indices.filter { !toPred(snapshots[$0].state) })
            allowed = reachable(from: Array(pStates.intersection(notQ)), within: notQ, edges: edges)
        case .alwaysEventually(_, let pred):
            allowed = Set(snapshots.indices.filter { !pred(snapshots[$0].state) })
        }

        // 1. Stuttering / terminal state in `allowed` where NO in-flight effect is waiting to complete
        //    (e.g. a UI stuck in `.loading` with no in-flight effect!)
        for u in allowed.sorted() {
            let hasInFlightCompletion = edges[u].contains { edge in
                if case .workCompleted = edge.event { return true }
                return false
            }
            if !hasInFlightCompletion {
                let steps = traceFn(u)
                return VerificationTrace(
                    kind: .liveness,
                    propertyName: prop.name,
                    steps: steps,
                    loopStartIndex: steps.count - 1
                )
            }
        }

        // 2. Fair non-trivial SCC inside `allowed`:
        //    An SCC is fair w.r.t. effect completion iff no effect stays persistently in-flight
        //    across every state in the SCC without ever completing inside the SCC.
        let sccs = tarjan(nodes: allowed, edges: edges)
        for scc in sccs {
            guard let firstNode = scc.first else { continue }
            let nonTrivial = scc.count > 1 || edges[firstNode].contains { $0.target == firstNode }
            guard nonTrivial else { continue }

            // Compute effects that remain persistently in-flight in ALL states of this SCC
            var persistentWork = snapshots[firstNode].inFlight
            for u in scc {
                persistentWork.formIntersection(snapshots[u].inFlight)
            }
            // Check whether every persistent effect actually completes on some edge inside the SCC
            var completedInSCC: Set<M.Work> = []
            for u in scc {
                for e in edges[u] where scc.contains(e.target) {
                    if case .workCompleted(let item, _) = e.event {
                        completedInSCC.insert(item)
                    }
                }
            }
            let starvedWork = persistentWork.subtracting(completedInSCC)
            if !starvedWork.isEmpty {
                // Unfair cycle (effect was ready forever and never completed) — skip
                continue
            }

            guard let anchor = scc.min() else { continue }
            let prefix = traceFn(anchor)
            return VerificationTrace(
                kind: .liveness,
                propertyName: prop.name,
                steps: prefix,
                loopStartIndex: prefix.count - 1
            )
        }

        return nil
    }

    private func reachable(
        from starts: [Int],
        within allowed: Set<Int>,
        edges: [[(event: VerificationEvent<M.Intent, M.Work>, target: Int)]]
    ) -> Set<Int> {
        var visited: Set<Int> = []
        var queue: [Int] = []
        for s in starts where allowed.contains(s) {
            if visited.insert(s).inserted { queue.append(s) }
        }
        var head = 0
        while head < queue.count {
            let u = queue[head]; head += 1
            for e in edges[u] where allowed.contains(e.target) {
                if visited.insert(e.target).inserted { queue.append(e.target) }
            }
        }
        return visited
    }

    private func tarjan(
        nodes: Set<Int>,
        edges: [[(event: VerificationEvent<M.Intent, M.Work>, target: Int)]]
    ) -> [Set<Int>] {
        var idx = 0
        var indices: [Int: Int] = [:]
        var low: [Int: Int] = [:]
        var onStack: Set<Int> = []
        var stack: [Int] = []
        var out: [Set<Int>] = []

        func dfs(_ v: Int) {
            indices[v] = idx; low[v] = idx; idx += 1
            stack.append(v); onStack.insert(v)
            for e in edges[v] where nodes.contains(e.target) {
                let w = e.target
                if indices[w] == nil {
                    dfs(w)
                    if let curLow = low[v], let childLow = low[w] {
                        low[v] = min(curLow, childLow)
                    }
                } else if onStack.contains(w), let curLow = low[v], let targetIdx = indices[w] {
                    low[v] = min(curLow, targetIdx)
                }
            }
            if low[v] == indices[v] {
                var comp: Set<Int> = []
                while true {
                    let w = stack.removeLast()
                    onStack.remove(w)
                    comp.insert(w)
                    if w == v { break }
                }
                out.append(comp)
            }
        }

        for v in nodes.sorted() where indices[v] == nil {
            dfs(v)
        }
        return out
    }
}
