import Foundation
@_exported import Vouch
@_exported import VouchCore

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
    /// When `false` (the default), a run whose exploration was cut short by `maxStates`, `maxDepth`, or
    /// `maxInFlightWork` reports `passed == false`: part of the state space was never checked, so the
    /// run is not a proof. Set to `true` to accept a bounded check; the report then says so prominently
    /// and liveness properties are reported as not checked.
    public var allowBoundedExploration: Bool
    /// When `true`, also explores cancellation that delivers no intent: `ViewModel.cancel(_:)` for an
    /// origin whose `cancellationIntent(for:)` is `nil`, and `ViewModel.cancelAllWork()`. Both drop
    /// in-flight work without changing state, which can strand a state that was waiting on that work.
    /// Off by default because it only matters for apps that call those APIs.
    public var exploreSilentCancellation: Bool
    /// When `true` (the default), explores external `IntentHandle.cancel()` / `ViewModel.cancel(_:)`
    /// transitions for every in-flight origin whose `cancellationIntent(for:)` is non-nil. Set to
    /// `false` (via `ignoreExternalCancellations()`) when slicing a focused sub-proof; the report
    /// notes that external cancellations were excluded.
    public var exploreExternalCancellations: Bool
    /// Set by `sliceWork`, `sliceTerminalWork` and `ignoreWork`: the proof replaced the machine's declared
    /// outcomes for some work, so completions the machine declares may not have been explored. The
    /// report says so, and `isExhaustive` is `false`.
    public var workOutcomesSliced = false

    public init(
        maxStates: Int = 100_000,
        maxDepth: Int? = nil,
        maxInFlightWork: Int = 8,
        maxStreamEmissions: Int = 2,
        checkDeadlock: Bool = false,
        checkLiveness: Bool = true,
        allowCancelRaces: Bool = false,
        requireFullCoverage: Bool = false,
        strategy: SearchStrategy = .bfs,
        allowBoundedExploration: Bool = false,
        exploreSilentCancellation: Bool = false,
        exploreExternalCancellations: Bool = true
    ) {
        self.allowBoundedExploration = allowBoundedExploration
        self.exploreSilentCancellation = exploreSilentCancellation
        self.exploreExternalCancellations = exploreExternalCancellations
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

/// An exploration bound that was actually reached during a verification run.
public enum ExplorationBound: Sendable, Hashable, CustomStringConvertible {
    /// The distinct-snapshot cap was reached; remaining states were never visited.
    case maxStates(Int)
    /// At least one state at the depth cap still had outgoing transitions that were not followed.
    case maxDepth(Int)
    /// At least one transition was discarded because it would exceed the in-flight work cap.
    case maxInFlightWork(Int)
    /// At least one stream reached its per-path emission cap; later emissions were not explored.
    case maxStreamEmissions(Int)
    /// External `cancellationIntent` transitions were excluded via `ignoreExternalCancellations()`.
    case externalCancellationsExcluded
    /// `sliceWork`, `sliceTerminalWork` or `ignoreWork` replaced the machine's declared outcomes for
    /// some work, so this is a proof of the sliced model only.
    case workOutcomesSliced
    /// The proof supplied the outcomes of `.dynamic` / `.dynamicStream` work (via `onWork`, `sliceWork` or
    /// `ignoreWork`). Such work declares none, and the runtime delivers whatever its handler returns, so
    /// this is a proof of the outcomes the proof assumed.
    case dynamicWorkOutcomesAssumed

    /// `true` when hitting this bound leaves reachable behaviour unchecked in a way that voids the proof.
    /// `maxStreamEmissions`, `externalCancellationsExcluded`, `workOutcomesSliced` and
    /// `dynamicWorkOutcomesAssumed` are declared modelling choices, so they are reported but do not fail the run.
    public var truncatesProof: Bool {
        switch self {
        case .maxStates, .maxDepth, .maxInFlightWork: true
        case .maxStreamEmissions, .externalCancellationsExcluded, .workOutcomesSliced,
             .dynamicWorkOutcomesAssumed: false
        }
    }

    public var description: String {
        switch self {
        case .maxStates(let limit): "maxStates limit (\(limit)) reached"
        case .maxDepth(let limit): "maxDepth limit (\(limit)) cut off deeper transitions"
        case .maxInFlightWork(let limit): "maxInFlightWork limit (\(limit)) discarded transitions"
        case .maxStreamEmissions(let limit): "maxStreamEmissions limit (\(limit)) reached"
        case .externalCancellationsExcluded: "external cancellations (cancellationIntent) were excluded"
        case .workOutcomesSliced: "work outcomes were sliced (sliceWork / ignoreWork)"
        case .dynamicWorkOutcomesAssumed: "outcomes of dynamic work were supplied by the proof"
        }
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
    /// In-flight work was cancelled without delivering any intent (`exploreSilentCancellation`):
    /// `origin` is the cancelled intent, or `nil` for `ViewModel.cancelAllWork()`.
    case workDropped(origin: Intent?)
    /// Non-streaming work that declares no outcomes finished without delivering an intent
    /// (fire-and-forget work). The runtime simply deregisters it.
    case workFinished(Work)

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
        case .workDropped(let origin):
            if let origin { "cancel(\(origin)) [no cancellationIntent]" } else { "cancelAllWork()" }
        case .workFinished(let work):
            "work \(work) finished [no outcome]"
        }
    }
}

public struct VerificationStep<M: StateMachine>: Sendable {
    public let stepIndex: Int
    public let event: VerificationEvent<M.Intent, M.Work>
    public let state: M.State
    /// The projected `ProofKey` recorded for this step, when supplied by the verifier.
    public let proofKey: M.ProofKey?
    public let inFlight: Set<M.Work>
    /// How many identical instances of each work item are in flight (the runtime tracks a multiset).
    public let inFlightCounts: [M.Work: Int]

    public init(
        stepIndex: Int,
        event: VerificationEvent<M.Intent, M.Work>,
        state: M.State,
        inFlight: Set<M.Work>,
        inFlightCounts: [M.Work: Int]? = nil,
        proofKey: M.ProofKey? = nil
    ) {
        self.stepIndex = stepIndex
        self.event = event
        self.state = state
        self.proofKey = proofKey
        self.inFlight = inFlight
        self.inFlightCounts = inFlightCounts ?? Dictionary(uniqueKeysWithValues: inFlight.map { ($0, 1) })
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
    /// User intents that were enabled at least once but never changed state, spawned work, or cancelled
    /// work in any explored state (the reducer ignored them everywhere). They have `hitCount == 0`.
    public let noEffectUserIntents: [String]
    /// Dynamic `allowIntents { ... }` / `UserIntents { ... }` rules that never produced an effective intent.
    public let vacuousDynamicRules: [String]

    public init(
        userIntents: [ActionCoverageEntry] = [],
        workOutcomes: [ActionCoverageEntry] = [],
        cancellations: [ActionCoverageEntry] = [],
        totalTransitions: Int = 0,
        noEffectUserIntents: [String] = [],
        vacuousDynamicRules: [String] = []
    ) {
        self.noEffectUserIntents = noEffectUserIntents
        self.vacuousDynamicRules = vacuousDynamicRules
        self.userIntents = userIntents
        self.workOutcomes = workOutcomes
        self.cancellations = cancellations
        self.totalTransitions = totalTransitions
    }

    /// Declared user intents that never fired effectively: either the guard/precondition was never
    /// enabled in any reachable state, or the reducer ignored the intent everywhere (`noEffectUserIntents`).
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
                let warn = if entry.hitCount > 0 {
                    ""
                } else if noEffectUserIntents.contains(entry.action) {
                    "  <-- NO EFFECT (enabled, but never changed state or work)"
                } else {
                    "  <-- UNREACHABLE (0 hits)"
                }
                lines.append("    \(padded)  \(String(format: "%6d", entry.hitCount)) hits (\(share))\(warn)")
            }
        }

        appendSection("User Intents", entries: userIntents)
        appendSection("Work Outcomes", entries: workOutcomes)
        appendSection("External Cancellations", entries: cancellations)
        for rule in vacuousDynamicRules {
            lines.append("  \(rule)  <-- VACUOUS (never produced an effective intent)")
        }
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

/// Summary of state-space field cardinalities and in-flight work growth, sorted descending by distinct values.
public struct StateSpaceDiagnostics: Sendable, Equatable {
    public let fieldCardinalities: [FieldCardinality]
    /// Number of distinct in-flight work multisets observed across sampled snapshots.
    public let distinctInFlightBags: Int
    /// Distinct variants of each in-flight work base kind (e.g. `loadHistory` with 6 generations).
    public let inFlightWorkCardinalities: [FieldCardinality]

    public init(
        fieldCardinalities: [FieldCardinality] = [],
        distinctInFlightBags: Int = 0,
        inFlightWorkCardinalities: [FieldCardinality] = []
    ) {
        self.fieldCardinalities = fieldCardinalities
        self.distinctInFlightBags = distinctInFlightBags
        self.inFlightWorkCardinalities = inFlightWorkCardinalities
    }

    /// Formatted advisory showing the highest-cardinality fields and in-flight work driving state growth.
    public var report: String {
        guard !fieldCardinalities.isEmpty || distinctInFlightBags > 1 else { return "" }
        var lines: [String] = []
        if !fieldCardinalities.isEmpty {
            lines.append("State-Space Field Cardinality (highest first):")
            let width = fieldCardinalities.map(\.field.count).max() ?? 10
            for item in fieldCardinalities.prefix(8) {
                let padded = item.field.padding(toLength: width, withPad: " ", startingAt: 0)
                let hint = item.distinctValues >= 10
                    ? "  <-- high growth (consider ProofKey, @ProofIgnored, or tighter .upTo)"
                    : ""
                lines.append("  \(padded)  \(item.distinctValues) distinct values\(hint)")
            }
        }
        if distinctInFlightBags > 1 {
            let bagHint = distinctInFlightBags >= 20 ?
                "  <-- high concurrency branching (consider sliceWork / ignoreWork)" : ""
            lines.append("In-Flight Work Bags: \(distinctInFlightBags) distinct combinations\(bagHint)")
            if !inFlightWorkCardinalities.isEmpty {
                let width = inFlightWorkCardinalities.map(\.field.count).max() ?? 10
                for item in inFlightWorkCardinalities.prefix(5) {
                    let padded = item.field.padding(toLength: width, withPad: " ", startingAt: 0)
                    lines.append("  \(padded)  \(item.distinctValues) distinct variants")
                }
            }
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
    /// Every exploration bound that was actually reached. Empty means the declared model was explored
    /// exhaustively.
    public let boundsHit: [ExplorationBound]
    /// `false` when liveness properties were declared but skipped because exploration was truncated
    /// (liveness cannot be decided on a partial graph).
    public let livenessChecked: Bool
    /// How many generated successor states had the same ``StateMachine/ProofKey`` as an already-explored
    /// state while differing from it as a full `State`. Those states had their invariants checked but were
    /// not explored further. Always `0` when `ProofKey` is the state itself. Counted on passing runs.
    public let projectedStatesMerged: Int

    /// `true` when no bound of any kind cut the exploration short.
    public var isExhaustive: Bool {
        boundsHit.isEmpty
    }

    /// Bounds that left reachable behaviour unchecked (`maxStates`, `maxDepth`, `maxInFlightWork`).
    /// When non-empty the run is not a proof; `passed` is `true` only with `allowBoundedExploration`.
    public var truncatingBounds: [ExplorationBound] {
        boundsHit.filter(\.truncatesProof)
    }

    public init(
        machineName: String,
        passed: Bool,
        counterexample: VerificationTrace<M>?,
        statistics: ModelCheckStatistics,
        coverage: StateMachineCoverage = StateMachineCoverage(),
        stateSpaceDiagnostics: StateSpaceDiagnostics = StateSpaceDiagnostics(),
        boundsHit: [ExplorationBound] = [],
        livenessChecked: Bool = true,
        projectedStatesMerged: Int = 0
    ) {
        self.projectedStatesMerged = projectedStatesMerged
        self.boundsHit = boundsHit
        self.livenessChecked = livenessChecked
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

        func appendBoundNotes() {
            for bound in boundsHit {
                switch bound {
                case .maxStates, .maxDepth, .maxInFlightWork:
                    lines.append("      NOTE: \(bound); states beyond it were NOT checked.")
                case .maxStreamEmissions(let limit):
                    lines.append(
                        "      NOTE: each stream was explored for at most \(limit) emissions (maxStreamEmissions); "
                            + "behaviour after more emissions was not explored."
                    )
                case .externalCancellationsExcluded:
                    lines.append(
                        "      NOTE: external cancellations (cancellationIntent) were excluded from this proof."
                    )
                case .workOutcomesSliced:
                    lines.append(
                        "      NOTE: work outcomes were overridden by sliceWork / ignoreWork; completions the "
                            + "machine declares for that work were NOT all explored. This proves the slice only."
                    )
                case .dynamicWorkOutcomesAssumed:
                    lines.append(
                        "      NOTE: this proof supplied the outcomes of .dynamic / .dynamicStream work. That work "
                            + "declares none and the runtime does not check what it delivers, so any other "
                            + "completion was NOT explored."
                    )
                }
            }
            if projectedStatesMerged > 0 {
                lines.append(
                    "      NOTE: state identity uses a custom ProofKey; \(projectedStatesMerged) generated "
                        + "state(s) differed from an already-explored state with the same key and were not "
                        + "explored separately. Sound only if the key holds everything the reducer branches on."
                )
            }
            if !livenessChecked {
                lines.append("      NOTE: liveness properties were NOT checked (exploration was truncated).")
            }
            if statistics.hitStateLimit, !stateSpaceDiagnostics.fieldCardinalities.isEmpty {
                lines.append("")
                lines.append(stateSpaceDiagnostics.report)
            }
        }

        if passed {
            if truncatingBounds.isEmpty {
                lines.append("PASS  \(machineName)")
            } else {
                lines.append("PASS (BOUNDED CHECK - NOT A PROOF)  \(machineName)")
            }
            lines.append(
                "      \(statistics.distinctStates) distinct states, \(statistics.transitionsExplored) transitions, max depth \(statistics.maxDepthReached) (\(ms))"
            )
            appendBoundNotes()
            return lines.joined(separator: "\n")
        }

        guard let ce = counterexample else {
            guard !truncatingBounds.isEmpty else { return "FAIL  \(machineName)" }
            lines.append("FAIL  \(machineName) — EXPLORATION TRUNCATED (not a proof)")
            lines.append(
                "      \(statistics.distinctStates) distinct states, \(statistics.transitionsExplored) transitions, max depth \(statistics.maxDepthReached) (\(ms))"
            )
            lines
                .append(
                    "      No violation was found in the explored part, but part of the state space was never visited."
                )
            appendBoundNotes()
            lines.append(
                "      Tighten `.upTo(...)` budgets or raise the bound; or add `allowBoundedExploration()` to accept a bounded check."
            )
            return lines.joined(separator: "\n")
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
        var prevState: M.State?
        var prevInFlight: [M.Work: Int]?
        let usesCustomProofKey = M.ProofKey.self != M.State.self

        for (idx, step) in ce.steps.enumerated() {
            let loopTag = ce.loopStartIndex == idx ? "  <-- cycle starts here" : ""
            let formattedEvent = formatTraceLabel("\(step.event)", machineName: machineName)
            lines.append("  State \(idx + 1): <\(formattedEvent)>\(loopTag)")

            let displayValue: Any = if usesCustomProofKey, let key = step.proofKey {
                unwrapProofKey(key)
            } else {
                step.state
            }
            let curFields = reflectStructFields(displayValue)
            if let curFields {
                if let prevFields {
                    let prevMap = Dictionary(prevFields, uniquingKeysWith: { _, last in last })
                    var anyDiff = false
                    for (name, val) in curFields {
                        if let old = prevMap[name], old != val {
                            lines.append("   * \(name): \(old) -> \(val)")
                            anyDiff = true
                        }
                    }
                    if !anyDiff {
                        if usesCustomProofKey, let prevState, prevState != step.state {
                            lines.append("     (proofKey unchanged; state changed)")
                        } else {
                            lines.append("     (state unchanged)")
                        }
                    }
                } else {
                    for (name, val) in curFields {
                        lines.append("     \(name) = \(val)")
                    }
                }
                prevFields = curFields
            } else {
                let desc = formatTraceLabel("\(displayValue)", machineName: machineName)
                let changed = prevStateDesc != nil && prevStateDesc != desc
                lines.append("   \(changed ? "*" : " ") state = \(desc)")
                prevStateDesc = desc
            }
            prevState = step.state

            if !step.inFlight.isEmpty || prevInFlight?.isEmpty == false {
                let fxChanged = prevInFlight != nil && prevInFlight != step.inFlightCounts
                let fxList = step.inFlightCounts
                    .map { work, count in
                        let label = formatTraceLabel("\(work)", machineName: machineName)
                        return count > 1 ? "\(label) x\(count)" : label
                    }
                    .sorted()
                    .joined(separator: ", ")
                lines.append("   \(fxChanged ? "*" : " ") inFlight = [\(fxList)]")
            }
            prevInFlight = step.inFlightCounts
        }

        if let loopStart = ce.loopStartIndex {
            lines.append("  --> loops back to State \(loopStart + 1)")
        }

        return lines.joined(separator: "\n")
    }

    private func reflectStructFields(_ value: Any) -> [(String, String)]? {
        reflectKeyFields(value, machineName: machineName)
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
            case .workDropped(let origin):
                lines.append("    // Work cancelled without an intent: \(origin.map { "\($0)" } ?? "cancelAllWork()")")
            case .workFinished(let work):
                lines.append("    // Work finished without an outcome: \(work)")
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
    ///
    /// What a passing result means, and what it does not:
    /// - `passed` is `true` only if the declared model was explored without hitting `maxStates`,
    ///   `maxDepth`, or `maxInFlightWork` (see `VerificationResult.boundsHit`), unless
    ///   `allowBoundedExploration` is set, in which case the report is labelled a bounded check.
    /// - In-flight work is a multiset: identical work items are separate tasks. An intent that spawns
    ///   work and can fire without limit makes the state space unbounded; give it a guard or `.upTo(n)`.
    /// - Liveness assumes only that non-streaming work with at least one outcome eventually completes.
    ///   User intents, cancellations, and stream emissions are never assumed to happen.
    /// - `@ProofIgnored` fields and custom ``StateMachine/ProofKey`` projections narrow state identity
    ///   for deduplication. Invariants are evaluated on every generated successor before deduplication,
    ///   so an invariant reading unprojected fields is checked on each successor, but two states with
    ///   the same `ProofKey` are explored once: include every control-flow predicate the reducer
    ///   branches on inside `ProofKey` (and do not mark a field `@ProofIgnored` if the reducer reads it).
    /// - Counterexamples are shortest only under `.bfs` (the default).
    func verify(
        invariants extraInvariants: [Invariant<State>] = [],
        liveness extraLiveness: [Liveness<State>] = [],
        options: VerificationOptions = VerificationOptions()
    ) -> VerificationResult<Self> {
        let verifier = StateMachineVerifier(
            machine: self,
            actionRules: nil,
            outcomeOverride: nil,
            terminalOutcomeOverride: nil,
            hasOutcomeOverride: nil,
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
        terminalOutcomeOverride: plan.terminalOutcomeOverride,
        hasOutcomeOverride: plan.hasOutcomeOverride,
        invariants: plan.invariants,
        transitionInvariants: plan.transitionInvariants,
        liveness: plan.liveness,
        reachability: plan.reachability,
        options: plan.options
    )
    return verifier.run()
}

/// Unwraps `AnyProofKey` so reflection inspects the concrete `ProofKey` fields rather than the box.
private func unwrapProofKey(_ value: Any) -> Any {
    if let erased = value as? AnyProofKey {
        return erased.underlyingValue
    }
    return value
}

/// Extracts `(label, formattedValue)` pairs from a struct or ``CompositeProofKey``.
private func reflectKeyFields(_ value: Any, machineName: String) -> [(String, String)]? {
    let unwrapped = unwrapProofKey(value)
    if let composite = unwrapped as? CompositeProofKey {
        var fields: [(String, String)] = []
        if let parent = composite.parent {
            let inner = unwrapProofKey(parent)
            if let parentFields = reflectKeyFields(inner, machineName: machineName) {
                fields.append(contentsOf: parentFields)
            } else {
                fields.append(("parent", formatTraceLabel("\(inner)", machineName: machineName)))
            }
        }
        var labelCounts: [String: Int] = [:]
        for child in composite.children {
            labelCounts[child.label, default: 0] += 1
        }
        var labelSeen: [String: Int] = [:]
        for child in composite.children {
            let prefix: String
            if (labelCounts[child.label] ?? 0) > 1 {
                let index = (labelSeen[child.label] ?? 0) + 1
                labelSeen[child.label] = index
                prefix = "\(child.label)#\(index)"
            } else {
                prefix = child.label
            }
            let inner = unwrapProofKey(child.key)
            if let childFields = reflectKeyFields(inner, machineName: machineName) {
                for (name, val) in childFields {
                    fields.append(("\(prefix).\(name)", val))
                }
            } else {
                fields.append((prefix, formatTraceLabel("\(inner)", machineName: machineName)))
            }
        }
        return fields.isEmpty ? nil : fields
    }
    let mirror = Mirror(reflecting: unwrapped)
    guard mirror.displayStyle == .struct, !mirror.children.isEmpty else { return nil }
    var fields: [(String, String)] = []
    for child in mirror.children {
        if child.value is ProofIgnoredProtocol { continue }
        guard let label = child.label else { continue }
        fields.append((label, formatTraceLabel("\(child.value)", machineName: machineName)))
    }
    return fields.isEmpty ? nil : fields
}

/// Strips verbose enclosing `<Module>.<MachineName>.` and Swift private-context qualifiers so
/// counterexample traces and coverage reports remain compact and scannable.
private func formatTraceLabel(_ raw: String, machineName: String) -> String {
    let privatePattern = #"[A-Za-z0-9_]+\.\(unknown context at \$[0-9a-fA-F]+\)\."#
    var text = raw.replacingOccurrences(of: privatePattern, with: "", options: .regularExpression)
    let escapedMachine = NSRegularExpression.escapedPattern(for: machineName)
    let qualifiedMachinePattern = #"(?:\b[A-Za-z0-9_]+\.)?\b"# + escapedMachine + #"\."#
    text = text.replacingOccurrences(of: qualifiedMachinePattern, with: "", options: .regularExpression)
    return text
}

// MARK: - Exhaustive StateMachine Verifier

private struct StateMachineVerifier<M: StateMachine>: Sendable {
    typealias Event = VerificationEvent<M.Intent, M.Work>
    struct Edge {
        let event: Event
        let isTerminal: Bool
        /// Work values for which every in-flight instance prior to this edge was cancelled
        /// (preventing a cancelled-and-replaced work item from looking starved in an SCC).
        let fullyCancelledWork: Set<M.Work>
        let target: Int
    }

    struct InFlightEntry: Hashable, Sendable {
        let work: M.Work
        let originIntent: M.Intent
        /// `true` for work that was cancelled but whose result was already on its way (`allowCancelRaces`).
        /// It is no longer registered with the runtime, so it cannot be cancelled again; it can only
        /// deliver its late outcome once.
        var lateAfterCancel = false
    }

    /// Multiset of in-flight work. The runtime keys every launched task by its own identity, so two
    /// identical `(work, originIntent)` items are two tasks that complete independently.
    struct InFlightBag: Hashable, Sendable {
        private(set) var counts: [InFlightEntry: Int] = [:]
        private(set) var total = 0

        var isEmpty: Bool {
            total == 0
        }

        var distinctEntries: [InFlightEntry] {
            Array(counts.keys)
        }

        var workCounts: [M.Work: Int] {
            var out: [M.Work: Int] = [:]
            for (entry, count) in counts {
                out[entry.work, default: 0] += count
            }
            return out
        }

        var distinctWork: Set<M.Work> {
            Set(counts.keys.map(\.work))
        }

        /// Origins of work that is still registered (and therefore still cancellable).
        var originIntents: Set<M.Intent> {
            Set(counts.keys.filter { !$0.lateAfterCancel }.map(\.originIntent))
        }

        func count(of entry: InFlightEntry) -> Int {
            counts[entry, default: 0]
        }

        mutating func insert(_ entry: InFlightEntry, count: Int = 1) {
            counts[entry, default: 0] += count
            total += count
        }

        mutating func removeOne(_ entry: InFlightEntry) {
            guard let count = counts[entry] else { return }
            counts[entry] = count > 1 ? count - 1 : nil
            total -= 1
        }

        /// Keeps every instance of the entries satisfying `keep` (cancellation removes all matching tasks).
        func filter(_ keep: (InFlightEntry) -> Bool) -> Self {
            var out = Self()
            for (entry, count) in counts where keep(entry) {
                out.counts[entry] = count
                out.total += count
            }
            return out
        }

        /// Returns a copy with all counts in `removed` subtracted.
        func subtracting(_ removed: Self) -> Self {
            var out = self
            for (entry, removeCount) in removed.counts {
                let existing = out.counts[entry, default: 0]
                let delta = min(existing, removeCount)
                if delta > 0 {
                    let remaining = existing - delta
                    out.counts[entry] = remaining > 0 ? remaining : nil
                    out.total -= delta
                }
            }
            return out
        }

        /// Every non-empty sub-bag of registered (non-`lateAfterCancel`) entries originating from `origin`.
        ///
        /// Models both cancelling a single `IntentHandle` dispatch (leaving sibling dispatches of the same
        /// intent running) and cancelling all dispatches via `ViewModel.cancel(origin)`.
        func nonEmptyRemovalSubsets(for origin: M.Intent) -> [Self] {
            let matching = counts.filter { !$0.key.lateAfterCancel && $0.key.originIntent == origin }
            guard !matching.isEmpty else { return [] }
            let pairs = Array(matching)
            if pairs.count == 1, pairs[0].value == 1 {
                var single = Self()
                single.insert(pairs[0].key)
                return [single]
            }
            var subsets: [Self] = [Self()]
            for (entry, maxCount) in pairs {
                var next: [Self] = []
                next.reserveCapacity(subsets.count * (maxCount + 1))
                for existing in subsets {
                    next.append(existing)
                    for k in 1...maxCount {
                        var copy = existing
                        copy.insert(entry, count: k)
                        next.append(copy)
                    }
                }
                subsets = next
            }
            return subsets.filter { !$0.isEmpty }
        }
    }

    struct SnapshotKey: Hashable, Sendable {
        let proofKey: M.ProofKey
        let entries: InFlightBag
        /// Tracks how many times each budgeted `Action(..., maxTimes:)` rule has fired.
        let actionCounts: [Int]
        /// Tracks emissions per active streaming `AsyncWork.stream` item (empty when no streams exist).
        let streamCounts: [M.Work: Int]
    }

    struct Snapshot: Sendable {
        let state: M.State
        let key: SnapshotKey

        var entries: InFlightBag {
            key.entries
        }

        var actionCounts: [Int] {
            key.actionCounts
        }

        var streamCounts: [M.Work: Int] {
            key.streamCounts
        }
    }

    struct Transition {
        let event: Event
        let next: Snapshot
        /// Index of the `actionRules` entry that produced this user intent, if any.
        let ruleIndex: Int?
        /// `true` for work completions that finish and remove an in-flight item (non-streaming work
        /// completions, fire-and-forget finishes, and terminal outcomes of finite streams).
        let isTerminal: Bool
        /// Work values whose every in-flight instance before this transition was cancelled.
        let fullyCancelledWork: Set<M.Work>
    }

    struct Expansion {
        var transitions: [Transition] = []
        /// At least one transition was discarded because it exceeded `maxInFlightWork`.
        var droppedByInFlightCap = false
        /// At least one stream could have emitted but had reached `maxStreamEmissions`.
        var streamCapReached = false
        /// At least one `cancellationIntent` was skipped because `exploreExternalCancellations == false`.
        var skippedExternalCancellation = false
        /// First unverified `.dynamic` / `.dynamicStream` work item encountered without a `sliceWork` / `ignoreWork`
        /// override.
        var unverifiedWork: M.Work?
        /// At least one `.dynamic` / `.dynamicStream` work item took its outcomes from the proof.
        var assumedDynamicOutcomes = false
        /// At least one non-dynamic work item had a declared outcome omitted by `onWork` / `sliceWork`.
        var workOutcomesSliced = false
    }

    let machine: M
    let actionRules: [ProofPlan<M>.ActionRule]?
    let outcomeOverride: (@Sendable (M.Work) -> [M.Intent])?
    let terminalOutcomeOverride: (@Sendable (M.Work) -> [M.Intent])?
    let hasOutcomeOverride: (@Sendable (M.Work) -> Bool)?
    let invariants: [Invariant<M.State>]
    let transitionInvariants: [TransitionInvariant<M>]
    let liveness: [Liveness<M.State>]
    let reachability: [ReachabilityExpectation<M.State>]
    let options: VerificationOptions

    func run() -> VerificationResult<M> {
        let startTime = Date()
        let name = String(describing: M.self)

        var snapshots: [Snapshot] = []
        var snapshotToId: [SnapshotKey: Int] = [:]
        var edges: [[Edge]] = []
        var parent: [Int: (from: Int, event: Event)] = [:]
        var depth: [Int] = []
        // `true` once a node's outgoing transitions were counted, checked, and recorded.
        var expanded: [Bool] = []
        // `true` while a node sits in the frontier waiting to be (re)processed.
        var queued: [Bool] = []

        let usesCustomProofKey = M.ProofKey.self != M.State.self
        let hasProofIgnored = PresentationDiff.containsProofIgnored(machine.initialState)
        var projectedStatesMerged = 0

        func intern(_ snap: Snapshot, d: Int, p: (Int, Event)? = nil) -> (Int, Bool) {
            if let id = snapshotToId[snap.key] {
                if (usesCustomProofKey && snapshots[id].state != snap.state)
                    || (hasProofIgnored && PresentationDiff.proofIgnoredDiffers(snapshots[id].state, snap.state)) {
                    projectedStatesMerged += 1
                }
                return (id, false)
            }
            let id = snapshots.count
            snapshots.append(snap)
            snapshotToId[snap.key] = id
            edges.append([])
            depth.append(d)
            expanded.append(false)
            queued.append(true)
            if let p { parent[id] = p }
            return (id, true)
        }

        func step(_ index: Int, _ event: Event, _ snap: Snapshot) -> VerificationStep<M> {
            VerificationStep(
                stepIndex: index,
                event: event,
                state: snap.state,
                inFlight: snap.entries.distinctWork,
                inFlightCounts: snap.entries.workCounts,
                proofKey: snap.key.proofKey
            )
        }

        func trace(to id: Int) -> [VerificationStep<M>] {
            var chain: [(event: Event, id: Int)] = []
            var cur = id
            while let p = parent[cur] {
                chain.append((p.event, cur))
                cur = p.from
            }
            chain.append((.initial, cur))
            chain.reverse()
            return chain.enumerated().map { idx, item in step(idx, item.event, snapshots[item.id]) }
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
            key: SnapshotKey(
                proofKey: machine.proofKey(for: machine.initialState),
                entries: InFlightBag(),
                actionCounts: initialCounts,
                streamCounts: [:]
            )
        )
        let (initId, _) = intern(initSnap, d: 0)

        if PresentationDiff.containsLiveSharedBox(initSnap.state) {
            let message =
                "initialState contains a live SharedBox-backed @SharedValue. Live SharedBox instances mutate "
                    + "shared storage across BFS branches; use @SharedValue(wrappedValue:) in initialState for proofs."
            return VerificationResult(
                machineName: name,
                passed: false,
                counterexample: VerificationTrace(
                    kind: .invariant, propertyName: message, steps: trace(to: initId)
                ),
                statistics: stats(transitions: 0, maxDepth: 0, hitLimit: false)
            )
        }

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
        var inFlightCapHit = false
        var streamCapHit = false
        var externalCancellationSkipped = false
        var dynamicOutcomesAssumed = false
        var workOutcomesSlicedAtRuntime = false
        // Unexpanded nodes sitting at the depth cap that still have outgoing transitions.
        var depthCutNodes: Set<Int> = []
        let needEdges = options.checkLiveness && !liveness.isEmpty

        var userHits: [String: Int] = [:]
        var userEnabled: Set<String> = []
        var workHits: [String: Int] = [:]
        var cancelHits: [String: Int] = [:]
        var dynamicRuleEffective: [Int: Bool] = [:]
        if let rules = actionRules {
            for (ruleIdx, rule) in rules.enumerated() {
                for declared in rule.declaredIntents {
                    userHits[cleanLabel(declared)] = 0
                }
                if rule.declaredIntents.isEmpty {
                    dynamicRuleEffective[ruleIdx] = false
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
                totalTransitions: transitionsExplored,
                noEffectUserIntents: userEnabled.filter { userHits[$0] == 0 }.sorted(),
                vacuousDynamicRules: dynamicRuleEffective.filter { !$0.value }.keys.sorted()
                    .map { "dynamic allowIntents rule #\($0 + 1)" }
            )
        }

        while options.strategy == .bfs ? head < frontier.count : !frontier.isEmpty {
            let curId: Int
            if options.strategy == .bfs {
                curId = frontier[head]; head += 1
            } else {
                curId = frontier.removeLast()
            }
            // A node can be queued more than once (DFS depth relaxation); stale entries are skipped.
            guard queued[curId] else { continue }
            queued[curId] = false

            let curDepth = depth[curId]
            if curDepth > maxDepthReached { maxDepthReached = curDepth }

            let curSnap = snapshots[curId]
            let expansion = enumerateTransitions(from: curSnap)

            if let maxD = options.maxDepth, curDepth >= maxD {
                // Not expanded. Only a real truncation if something was actually left unexplored.
                if !expansion.transitions.isEmpty || expansion.droppedByInFlightCap {
                    depthCutNodes.insert(curId)
                }
                continue
            }
            depthCutNodes.remove(curId)

            // A node already expanded is only revisited to relax its successors' depths (DFS + maxDepth);
            // its transitions were already counted, checked, and recorded.
            let firstExpansion = !expanded[curId]
            expanded[curId] = true

            if firstExpansion {
                if let unverified = expansion.unverifiedWork {
                    let message =
                        "Unverified dynamic work '\(unverified)' has no declared outcomes — "
                            + "declare finite outcomes on AsyncWork, or provide sliceWork / ignoreWork in this proof."
                    return VerificationResult(
                        machineName: name,
                        passed: false,
                        counterexample: VerificationTrace(
                            kind: .invariant, propertyName: message, steps: trace(to: curId)
                        ),
                        statistics: stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: false),
                        coverage: makeCoverage()
                    )
                }
                if expansion.droppedByInFlightCap { inFlightCapHit = true }
                if expansion.streamCapReached { streamCapHit = true }
                if expansion.skippedExternalCancellation { externalCancellationSkipped = true }
                if expansion.assumedDynamicOutcomes { dynamicOutcomesAssumed = true }
                if expansion.workOutcomesSliced { workOutcomesSlicedAtRuntime = true }
            }

            // A state whose only remaining behaviour was cut by a bound is not a real deadlock.
            if firstExpansion, expansion.transitions.isEmpty, options.checkDeadlock,
               !expansion.droppedByInFlightCap, !expansion.streamCapReached {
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

            for transition in expansion.transitions {
                let event = transition.event
                let nextSnap = transition.next

                if firstExpansion {
                    transitionsExplored += 1
                    switch event {
                    case .initial:
                        break
                    case .user(let intent):
                        // An intent only counts as covered when it actually did something: an enabled
                        // intent the reducer ignores must not satisfy `requireFullCoverage`.
                        let label = cleanLabel(intent)
                        let effective = nextSnap.key.proofKey != curSnap.key.proofKey
                            || nextSnap.state != curSnap.state
                            || nextSnap.entries != curSnap.entries
                        userEnabled.insert(label)
                        userHits[label, default: 0] += effective ? 1 : 0
                        if effective, let ruleIdx = transition.ruleIndex, dynamicRuleEffective[ruleIdx] != nil {
                            dynamicRuleEffective[ruleIdx] = true
                        }
                    case .workCompleted(_, let delivered):
                        workHits[cleanLabel(delivered), default: 0] += 1
                    case .cancelled(let origin, _):
                        cancelHits[cleanLabel(origin), default: 0] += 1
                    case .workDropped(let origin):
                        cancelHits[origin.map { cleanLabel($0) } ?? "cancelAllWork()", default: 0] += 1
                    case .workFinished:
                        break
                    }

                    // Both kinds of invariant are evaluated on EVERY generated successor, before
                    // deduplication. `@ProofIgnored` fields are excluded from state identity, so a
                    // successor that differs only in ignored fields would otherwise never be checked.
                    var violated: (kind: ViolationKind, name: String)?
                    if let transInv = transitionInvariants
                        .first(where: { !$0.check(curSnap.state, event, nextSnap.state) }) {
                        violated = (.transition, transInv.name)
                    } else if let inv = invariants.first(where: { !$0.check(nextSnap.state) }) {
                        violated = (.invariant, inv.name)
                    }
                    if let violated {
                        var steps = trace(to: curId)
                        steps.append(step(steps.count, event, nextSnap))
                        return VerificationResult(
                            machineName: name,
                            passed: false,
                            counterexample: VerificationTrace(
                                kind: violated.kind, propertyName: violated.name, steps: steps
                            ),
                            statistics: stats(
                                transitions: transitionsExplored, maxDepth: max(maxDepthReached, curDepth + 1),
                                hitLimit: false
                            ),
                            coverage: makeCoverage()
                        )
                    }
                }

                if snapshotToId[nextSnap.key] == nil, snapshots.count >= options.maxStates {
                    hitLimit = true
                    break
                }
                let (nextId, inserted) = intern(nextSnap, d: curDepth + 1, p: (curId, event))
                if firstExpansion, needEdges {
                    edges[curId].append(
                        Edge(
                            event: event,
                            isTerminal: transition.isTerminal,
                            fullyCancelledWork: transition.fullyCancelledWork,
                            target: nextId
                        )
                    )
                }
                if inserted {
                    frontier.append(nextId)
                } else if options.maxDepth != nil, curDepth + 1 < depth[nextId] {
                    // Reached again by a shorter path (possible under DFS): record the smaller depth and
                    // reprocess, otherwise `maxDepth` would cut states that are within the bound.
                    depth[nextId] = curDepth + 1
                    parent[nextId] = (curId, event)
                    if !queued[nextId] {
                        queued[nextId] = true
                        frontier.append(nextId)
                    }
                }
            }
            if hitLimit { break }
        }

        var boundsHit: [ExplorationBound] = []
        if hitLimit { boundsHit.append(.maxStates(options.maxStates)) }
        if let maxD = options.maxDepth, !depthCutNodes.isEmpty { boundsHit.append(.maxDepth(maxD)) }
        if inFlightCapHit { boundsHit.append(.maxInFlightWork(options.maxInFlightWork)) }
        if streamCapHit { boundsHit.append(.maxStreamEmissions(options.maxStreamEmissions)) }
        if externalCancellationSkipped { boundsHit.append(.externalCancellationsExcluded) }
        if options.workOutcomesSliced || workOutcomesSlicedAtRuntime { boundsHit.append(.workOutcomesSliced) }
        if dynamicOutcomesAssumed { boundsHit.append(.dynamicWorkOutcomesAssumed) }
        let truncated = boundsHit.contains(where: \.truncatesProof)
        let livenessChecked = !(needEdges && truncated)

        // Liveness verification needs the complete reachable graph: on a truncated graph, nodes whose
        // successors were cut look terminal and real cycles may be missing, so nothing can be concluded.
        if needEdges, !truncated {
            for prop in liveness {
                if let ce = checkLiveness(
                    prop: prop,
                    snapshots: snapshots,
                    edges: edges,
                    initId: initId,
                    traceFn: trace,
                    stepFn: step
                ) {
                    return VerificationResult(
                        machineName: name,
                        passed: false,
                        counterexample: ce,
                        statistics: stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: false),
                        coverage: makeCoverage(),
                        boundsHit: boundsHit
                    )
                }
            }
        }

        let finalCoverage = makeCoverage()
        let finalStats = stats(transitions: transitionsExplored, maxDepth: maxDepthReached, hitLimit: hitLimit)

        // A truncated run found no violation in what it explored, but it is not a proof.
        if truncated, !options.allowBoundedExploration {
            return VerificationResult(
                machineName: name,
                passed: false,
                counterexample: nil,
                statistics: finalStats,
                coverage: finalCoverage,
                stateSpaceDiagnostics: analyzeStateSpace(snapshots: snapshots),
                boundsHit: boundsHit,
                livenessChecked: livenessChecked
            )
        }

        func failure(_ kind: ViolationKind, _ property: String) -> VerificationResult<M> {
            VerificationResult(
                machineName: name,
                passed: false,
                counterexample: VerificationTrace(kind: kind, propertyName: property, steps: []),
                statistics: finalStats,
                coverage: finalCoverage,
                boundsHit: boundsHit,
                livenessChecked: livenessChecked
            )
        }

        // Reachability witness checks (anti-vacuity: ensure expected states were actually visited)
        for req in reachability where !snapshots.contains(where: { snap in req.predicate(snap.state) }) {
            return failure(.reachability, req.name)
        }

        // Optional strict action coverage check
        if options.requireFullCoverage {
            var problems: [String] = []
            if !finalCoverage.deadUserIntents.isEmpty {
                problems.append("Unreached declared intents: \(finalCoverage.deadUserIntents.joined(separator: ", "))")
            }
            if !finalCoverage.vacuousDynamicRules.isEmpty {
                problems.append(
                    "Vacuous rules (never produced an effective intent): "
                        + finalCoverage.vacuousDynamicRules.joined(separator: ", ")
                )
            }
            if !problems.isEmpty {
                return failure(.coverage, problems.joined(separator: "; "))
            }
        }

        return VerificationResult(
            machineName: name,
            passed: true,
            counterexample: nil,
            statistics: finalStats,
            coverage: finalCoverage,
            stateSpaceDiagnostics: analyzeStateSpace(snapshots: snapshots),
            boundsHit: boundsHit,
            livenessChecked: livenessChecked,
            projectedStatesMerged: projectedStatesMerged
        )
    }

    private func analyzeStateSpace(snapshots: [Snapshot]) -> StateSpaceDiagnostics {
        guard !snapshots.isEmpty else { return StateSpaceDiagnostics() }
        var distinctByField: [String: Set<String>] = [:]
        var distinctBags: Set<InFlightBag> = []
        var distinctWorkByKind: [String: Set<String>] = [:]
        let machineName = String(describing: M.self)
        // Sample up to 2,000 snapshots so diagnostics stay O(ms) even on huge graphs.
        let step = max(1, snapshots.count / 2000)
        var idx = 0
        while idx < snapshots.count {
            let snap = snapshots[idx]
            if let fields = reflectKeyFields(snap.key.proofKey, machineName: machineName) {
                for (label, val) in fields {
                    distinctByField[label, default: []].insert(val)
                }
            }
            distinctBags.insert(snap.entries)
            for work in snap.entries.distinctWork {
                let formatted = formatTraceLabel("\(work)", machineName: machineName)
                let baseKind = formatted.split(separator: "(", maxSplits: 1).first.map(String.init) ?? formatted
                distinctWorkByKind[baseKind, default: []].insert(formatted)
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
        let sortedWork = distinctWorkByKind
            .map { FieldCardinality(field: $0.key, distinctValues: $0.value.count) }
            .sorted { lhs, rhs in
                if lhs.distinctValues != rhs.distinctValues {
                    return lhs.distinctValues > rhs.distinctValues
                }
                return lhs.field < rhs.field
            }
        return StateSpaceDiagnostics(
            fieldCardinalities: sorted,
            distinctInFlightBags: distinctBags.count,
            inFlightWorkCardinalities: sortedWork
        )
    }

    private func cleanLabel(_ value: Any) -> String {
        formatTraceLabel("\(value)", machineName: String(describing: M.self))
    }

    private func isStreaming(_ work: M.Work) -> Bool {
        machine.workMetadata(for: work).isStreaming
    }

    private func shouldCancelByGroup(existing: M.Work, spawned: [M.Work]) -> Bool {
        guard let group = machine.workMetadata(for: existing).cancelGroup else { return false }
        return spawned.contains { newFx in
            let metadata = machine.workMetadata(for: newFx)
            return metadata.cancelsPreviousInGroup && metadata.cancelGroup == group
        }
    }

    private func pruneStreamCounts(_ counts: [M.Work: Int], keeping entries: InFlightBag) -> [M.Work: Int] {
        guard !counts.isEmpty else { return [:] }
        let activeWorks = entries.distinctWork
        return counts.filter { activeWorks.contains($0.key) }
    }

    private func enumerateTransitions(from snap: Snapshot) -> Expansion {
        var result = Expansion()

        func emit(
            _ event: Event,
            state: M.State,
            entries: InFlightBag,
            actionCounts: [Int],
            streamCounts: [M.Work: Int],
            ruleIndex: Int? = nil,
            isTerminal: Bool = false,
            fullyCancelledWork: Set<M.Work> = []
        ) {
            guard entries.total <= options.maxInFlightWork else {
                result.droppedByInFlightCap = true
                return
            }
            let prunedStreams = pruneStreamCounts(streamCounts, keeping: entries)
            result.transitions.append(
                Transition(
                    event: event,
                    next: Snapshot(
                        state: state,
                        key: SnapshotKey(
                            proofKey: machine.proofKey(for: state),
                            entries: entries,
                            actionCounts: actionCounts,
                            streamCounts: prunedStreams
                        )
                    ),
                    ruleIndex: ruleIndex,
                    isTerminal: isTerminal,
                    fullyCancelledWork: fullyCancelledWork
                )
            )
        }

        func emitDispatch(
            _ event: Event,
            intent: M.Intent,
            base: InFlightBag,
            actionCounts: [Int],
            streamCounts: [M.Work: Int],
            ruleIndex: Int? = nil,
            isTerminal: Bool = false,
            preCancelled: InFlightBag = InFlightBag()
        ) {
            // Applies `intent`'s cooperative cancellation to `base`, adds the spawned work, and emits the
            // transition (plus the non-cooperative raced variant when `allowCancelRaces` is on).
            var nextState = snap.state
            let spawned = machine.reduce(&nextState, intent: intent)
            // Work that already lost a cancel race is no longer registered, so it cannot be cancelled again.
            let afterExternal = preCancelled.isEmpty ? base : base.subtracting(preCancelled)
            let survivors = afterExternal.filter { entry in
                entry.lateAfterCancel
                    || (
                        !machine.shouldCancel(entry.work, on: intent, state: nextState)
                            && !shouldCancelByGroup(existing: entry.work, spawned: spawned)
                    )
            }
            // A work value whose every prior in-flight instance was cancelled cannot be considered starved
            // even if `spawned` immediately launches a fresh instance of the same work value.
            let survivorWorkCounts = survivors.workCounts
            let fullyCancelled = Set(
                base.distinctWork.filter { survivorWorkCounts[$0, default: 0] == 0 }
            )
            // Prune stream budgets against surviving streams BEFORE adding newly spawned ones so a
            // restarted stream starts with a fresh `maxStreamEmissions` budget.
            let survivingStreamCounts = pruneStreamCounts(streamCounts, keeping: survivors)
            var nextEntries = survivors
            for fx in spawned {
                nextEntries.insert(InFlightEntry(work: fx, originIntent: intent))
            }
            emit(
                event, state: nextState, entries: nextEntries, actionCounts: actionCounts,
                streamCounts: survivingStreamCounts, ruleIndex: ruleIndex, isTerminal: isTerminal,
                fullyCancelledWork: fullyCancelled
            )

            if options.allowCancelRaces {
                // Non-cooperative race: every cancelled item had already produced its result, which is
                // still delivered (once) after the cancellation.
                var racedEntries = nextEntries
                var anyRaced = false
                for entry in base.distinctEntries where !entry.lateAfterCancel {
                    let removed = base.count(of: entry) - survivors.count(of: entry)
                    guard removed > 0 else { continue }
                    var late = entry
                    late.lateAfterCancel = true
                    racedEntries.insert(late, count: removed)
                    anyRaced = true
                }
                if anyRaced {
                    emit(
                        event, state: nextState, entries: racedEntries, actionCounts: actionCounts,
                        streamCounts: survivingStreamCounts, ruleIndex: ruleIndex, isTerminal: isTerminal,
                        fullyCancelledWork: fullyCancelled
                    )
                }
            }
        }

        // 1. User intents (either from @ProofBuilder actionRules with automatic budgets, or machine.userIntents)
        if let rules = actionRules {
            for (ruleIdx, rule) in rules.enumerated() {
                if let maxT = rule.maxTimes, snap.actionCounts[ruleIdx] >= maxT { continue }
                if let cond = rule.condition, !cond(snap.state) { continue }
                var nextCounts = snap.actionCounts
                if rule.maxTimes != nil {
                    nextCounts[ruleIdx] += 1
                }
                for intent in rule.intents(snap.state) {
                    emitDispatch(
                        .user(intent), intent: intent, base: snap.entries, actionCounts: nextCounts,
                        streamCounts: snap.streamCounts, ruleIndex: ruleIdx
                    )
                }
            }
        } else {
            for intent in machine.userIntents(in: snap.state) {
                emitDispatch(
                    .user(intent), intent: intent, base: snap.entries, actionCounts: snap.actionCounts,
                    streamCounts: snap.streamCounts
                )
            }
        }

        // 2. External cancellation of any in-flight intent (when `cancellationIntent(for:)` is defined).
        //    Explores every non-empty subset of matching entries so both single-handle cancellation
        //    (`handle.cancel()`) and whole-intent cancellation (`viewModel.cancel(intent)`) are checked.
        let activeOriginIntents = snap.entries.originIntents
        if options.exploreExternalCancellations {
            for origin in activeOriginIntents {
                guard let cancelIntent = machine.cancellationIntent(for: origin) else { continue }
                for removed in snap.entries.nonEmptyRemovalSubsets(for: origin) {
                    emitDispatch(
                        .cancelled(origin, delivered: cancelIntent), intent: cancelIntent, base: snap.entries,
                        actionCounts: snap.actionCounts, streamCounts: snap.streamCounts,
                        preCancelled: removed
                    )
                }
            }
        } else if activeOriginIntents.contains(where: { machine.cancellationIntent(for: $0) != nil }) {
            result.skippedExternalCancellation = true
        }

        // 2b. Cancellation that delivers no intent: `cancel(_:)` / `handle.cancel()` for an origin without
        //     a cancellation intent, and `cancelAllWork()`. The work simply disappears; state is untouched.
        if options.exploreSilentCancellation, !snap.entries.isEmpty {
            for origin in activeOriginIntents where machine.cancellationIntent(for: origin) == nil {
                for removed in snap.entries.nonEmptyRemovalSubsets(for: origin) {
                    let remaining = snap.entries.subtracting(removed)
                    let remainingCounts = remaining.workCounts
                    let fullyCancelled = Set(
                        snap.entries.distinctWork.filter { remainingCounts[$0, default: 0] == 0 }
                    )
                    emit(
                        .workDropped(origin: origin), state: snap.state,
                        entries: remaining,
                        actionCounts: snap.actionCounts, streamCounts: snap.streamCounts,
                        fullyCancelledWork: fullyCancelled
                    )
                }
            }
            emit(
                .workDropped(origin: nil), state: snap.state, entries: InFlightBag(),
                actionCounts: snap.actionCounts, streamCounts: snap.streamCounts,
                fullyCancelledWork: snap.entries.distinctWork
            )
        }

        // 3. Any in-flight async effect completing (or streaming work emitting / finishing) in ANY order
        for entry in snap.entries.distinctEntries {
            let metadata = machine.workMetadata(for: entry.work)
            if metadata.hasUnverifiedOutcomes {
                guard hasOutcomeOverride?(entry.work) ?? false else {
                    result.unverifiedWork = entry.work
                    return result
                }
                result.assumedDynamicOutcomes = true
            }
            // A late result after cancellation is a single delivery, even for a stream.
            let isStream = metadata.isStreaming && !entry.lateAfterCancel
            let declaredOutcomes = machine.outcomes(of: entry.work)
            let declaredTerminals = machine.terminalOutcomes(of: entry.work)
            let outcomeIntents = outcomeOverride?(entry.work) ?? declaredOutcomes
            let terminalIntents = terminalOutcomeOverride?(entry.work) ?? declaredTerminals
            if !metadata.hasUnverifiedOutcomes {
                if outcomeOverride != nil, !declaredOutcomes.isEmpty {
                    let effective = Set(outcomeIntents)
                    if declaredOutcomes.contains(where: { !effective.contains($0) }) {
                        result.workOutcomesSliced = true
                    }
                }
                if terminalOutcomeOverride != nil, !declaredTerminals.isEmpty {
                    let effective = Set(terminalIntents)
                    if declaredTerminals.contains(where: { !effective.contains($0) }) {
                        result.workOutcomesSliced = true
                    }
                }
            }
            // Emissions are counted per work value, so identical streams in flight share the counter;
            // scale the cap by how many of them there are so each gets its own budget.
            let streamInstances = snap.entries.workCounts[entry.work, default: 1]
            let atStreamCap = isStream
                && snap.streamCounts[entry.work, default: 0] >= options.maxStreamEmissions * streamInstances

            if isStream {
                if atStreamCap {
                    if !outcomeIntents.isEmpty { result.streamCapReached = true }
                } else {
                    for outcomeIntent in outcomeIntents {
                        var nextStreamCounts = snap.streamCounts
                        nextStreamCounts[entry.work, default: 0] += 1
                        emitDispatch(
                            .workCompleted(entry.work, delivered: outcomeIntent), intent: outcomeIntent,
                            base: snap.entries, actionCounts: snap.actionCounts, streamCounts: nextStreamCounts,
                            isTerminal: false
                        )
                    }
                }
                // Terminal outcomes of a finite stream remain enabled even after `maxStreamEmissions`,
                // and remove one instance of the stream from the in-flight bag.
                for terminalIntent in terminalIntents {
                    var remaining = snap.entries
                    remaining.removeOne(entry)
                    emitDispatch(
                        .workCompleted(entry.work, delivered: terminalIntent), intent: terminalIntent,
                        base: remaining, actionCounts: snap.actionCounts, streamCounts: snap.streamCounts,
                        isTerminal: true
                    )
                }
            } else {
                // Non-streaming work OR a cancel-raced late delivery (which can deliver either a mid-stream
                // emission or a terminal outcome once before disappearing).
                let allSingleShot = entry.lateAfterCancel ? (outcomeIntents + terminalIntents) : outcomeIntents
                if allSingleShot.isEmpty {
                    // Fire-and-forget work: the runtime deregisters it when it finishes, with no dispatch.
                    var remaining = snap.entries
                    remaining.removeOne(entry)
                    emit(
                        .workFinished(entry.work), state: snap.state, entries: remaining,
                        actionCounts: snap.actionCounts, streamCounts: snap.streamCounts,
                        isTerminal: true
                    )
                }
                for outcomeIntent in allSingleShot {
                    var remaining = snap.entries
                    remaining.removeOne(entry)
                    emitDispatch(
                        .workCompleted(entry.work, delivered: outcomeIntent), intent: outcomeIntent,
                        base: remaining, actionCounts: snap.actionCounts, streamCounts: snap.streamCounts,
                        isTerminal: true
                    )
                }
            }
        }

        return result
    }

    // MARK: - Liveness (Weak Fairness of In-Flight Work Completion)

    /// Steps assumed to eventually happen under weak fairness: completions of non-streaming work,
    /// fire-and-forget finishes, and terminal outcomes of finite streams. User intents, cancellations,
    /// and mid-stream emissions are never forced: a user may stop tapping, and an unbounded stream may
    /// legally stay silent forever.
    private func isFairCompletion(_ edge: Edge) -> M.Work? {
        guard edge.isTerminal else { return nil }
        switch edge.event {
        case .workCompleted(let work, _): return work
        case .workFinished(let work): return work
        default: return nil
        }
    }

    private func checkLiveness(
        prop: Liveness<M.State>,
        snapshots: [Snapshot],
        edges: [[Edge]],
        initId: Int,
        traceFn: (Int) -> [VerificationStep<M>],
        stepFn: (Int, Event, Snapshot) -> VerificationStep<M>
    ) -> VerificationTrace<M>? {
        let allowed: Set<Int>
        var leadsToTriggers: Set<Int> = []
        switch prop {
        case .eventually(_, let pred):
            let notP = Set(snapshots.indices.filter { !pred(snapshots[$0].state) })
            allowed = reachable(from: notP.contains(initId) ? [initId] : [], within: notP, edges: edges)
        case .leadsTo(_, let fromPred, let toPred):
            let pStates = Set(snapshots.indices.filter { fromPred(snapshots[$0].state) })
            let notQ = Set(snapshots.indices.filter { !toPred(snapshots[$0].state) })
            leadsToTriggers = pStates.intersection(notQ)
            allowed = reachable(from: Array(leadsToTriggers), within: notQ, edges: edges)
        case .alwaysEventually(_, let pred):
            allowed = Set(snapshots.indices.filter { !pred(snapshots[$0].state) })
        }

        func validPrefix(to targets: Set<Int>) -> (anchor: Int, steps: [VerificationStep<M>])? {
            // Build a valid witness prefix from `initId` into `targets ⊆ allowed` respecting `prop`:
            // - `.eventually(P)`: stays inside `allowed` (`!P`) from `initId` to `target`.
            // - `.leadsTo(P, Q)`: reaches some `trigger ∈ P ∧ !Q`, then stays inside `allowed` (`!Q`) to `target`.
            // - `.alwaysEventually(P)`: shortest path from `initId` to `target`.
            guard !targets.isEmpty else { return nil }
            switch prop {
            case .alwaysEventually:
                var bestAnchor: Int?
                var bestSteps: [VerificationStep<M>] = []
                for t in targets.sorted() {
                    let candidate = traceFn(t)
                    if bestAnchor == nil || candidate.count < bestSteps.count {
                        bestAnchor = t
                        bestSteps = candidate
                    }
                }
                guard let anchor = bestAnchor else { return nil }
                return (anchor, bestSteps)

            case .eventually:
                if targets.contains(initId) {
                    return (initId, [stepFn(0, .initial, snapshots[initId])])
                }
                var cameFrom: [Int: (prev: Int, edge: Edge)] = [:]
                var queue = [initId]
                var head = 0
                var found: Int?
                search: while head < queue.count {
                    let u = queue[head]; head += 1
                    for e in edges[u]
                        where allowed.contains(e.target) && e.target != initId && cameFrom[e.target] == nil {
                        cameFrom[e.target] = (u, e)
                        if targets.contains(e.target) {
                            found = e.target
                            break search
                        }
                        queue.append(e.target)
                    }
                }
                guard let anchor = found else { return nil }
                var trail: [Edge] = []
                var cur = anchor
                while let hop = cameFrom[cur] {
                    trail.append(hop.edge)
                    cur = hop.prev
                }
                var steps = [stepFn(0, .initial, snapshots[initId])]
                for e in trail.reversed() {
                    steps.append(stepFn(steps.count, e.event, snapshots[e.target]))
                }
                return (anchor, steps)

            case .leadsTo:
                // Reverse BFS from `targets` staying inside `allowed` (`!Q`) to find the shortest
                // valid suffix from any trigger `t ∈ P ∧ !Q` to a target.
                var reverseEdges: [Int: [(from: Int, edge: Edge)]] = [:]
                for u in allowed {
                    for e in edges[u] where allowed.contains(e.target) {
                        reverseEdges[e.target, default: []].append((u, e))
                    }
                }
                var dist: [Int: Int] = [:]
                var nextHop: [Int: Edge] = [:]
                var queue: [Int] = []
                for t in targets.sorted() where allowed.contains(t) {
                    dist[t] = 0
                    queue.append(t)
                }
                var head = 0
                while head < queue.count {
                    let v = queue[head]; head += 1
                    let d = dist[v] ?? 0
                    for (u, edge) in reverseEdges[v] ?? [] where dist[u] == nil {
                        dist[u] = d + 1
                        nextHop[u] = edge
                        queue.append(u)
                    }
                }
                var bestTrigger: Int?
                var bestTotal = Int.max
                var bestStem: [VerificationStep<M>] = []
                for t in leadsToTriggers.sorted() {
                    guard let suffixLen = dist[t] else { continue }
                    let stem = traceFn(t)
                    let total = stem.count + suffixLen
                    if total < bestTotal {
                        bestTotal = total
                        bestTrigger = t
                        bestStem = stem
                    }
                }
                guard var cur = bestTrigger else { return nil }
                var steps = bestStem
                while !targets.contains(cur), let edge = nextHop[cur] {
                    steps.append(stepFn(steps.count, edge.event, snapshots[edge.target]))
                    cur = edge.target
                }
                return (cur, steps)
            }
        }

        // 1. Stuttering / terminal state in `allowed` where nothing is forced to happen
        //    (e.g. a UI stuck in `.loading` with no completable work in flight).
        let stuttering = Set(allowed.filter { u in !edges[u].contains(where: { isFairCompletion($0) != nil }) })
        if let witness = validPrefix(to: stuttering) {
            return VerificationTrace(
                kind: .liveness,
                propertyName: prop.name,
                steps: witness.steps,
                loopStartIndex: witness.steps.count - 1
            )
        }

        // 2. Fair non-trivial SCC inside `allowed`:
        //    An SCC is unfair iff some completable work stays in flight across every state of the SCC
        //    yet never completes on an edge inside it. Work that has no completion step in the model
        //    (unbounded streams, zero-outcome work) can never be "starved" and must not excuse a cycle.
        let sccs = tarjan(nodes: allowed, edges: edges)
        for scc in sccs {
            guard let firstNode = scc.first else { continue }
            let nonTrivial = scc.count > 1 || edges[firstNode].contains { $0.target == firstNode }
            guard nonTrivial else { continue }

            var persistentWork = snapshots[firstNode].entries.distinctWork
            var completable: Set<M.Work> = []
            // An instance of `w` is settled in the SCC if an internal edge either completes it
            // or cancels every prior instance of it (e.g. `.refresh` with `cancelsPrevious` replacing it).
            var settledInSCC: [M.Work: (from: Int, edge: Edge)] = [:]
            for u in scc {
                persistentWork.formIntersection(snapshots[u].entries.distinctWork)
                for e in edges[u] {
                    if let work = isFairCompletion(e) {
                        completable.insert(work)
                        if scc.contains(e.target), settledInSCC[work] == nil {
                            settledInSCC[work] = (u, e)
                        }
                    }
                    if scc.contains(e.target) {
                        for cancelled in e.fullyCancelledWork where settledInSCC[cancelled] == nil {
                            settledInSCC[cancelled] = (u, e)
                        }
                    }
                }
            }
            let mustSettle = persistentWork.intersection(completable)
            if mustSettle.contains(where: { settledInSCC[$0] == nil }) {
                // Unfair cycle (work was ready forever and never completed or replaced) — skip
                continue
            }

            guard let witness = validPrefix(to: scc) else { continue }
            let anchor = witness.anchor
            var steps = witness.steps
            let loopStart = steps.count - 1

            // Build the lasso: a closed walk from `anchor` that completes or replaces every persistently
            // in-flight work item at least once, so the printed loop is itself a fair execution.
            var walk: [Edge] = []
            var cur = anchor
            for work in mustSettle.sorted(by: { "\($0)" < "\($1)" }) {
                guard let settled = settledInSCC[work] else { continue }
                walk += path(from: cur, to: settled.from, within: scc, edges: edges)
                walk.append(settled.edge)
                cur = settled.edge.target
            }
            if walk.isEmpty, let first = edges[anchor].first(where: { scc.contains($0.target) }) {
                walk.append(first)
                cur = first.target
            }
            walk += path(from: cur, to: anchor, within: scc, edges: edges)
            for edge in walk {
                steps.append(stepFn(steps.count, edge.event, snapshots[edge.target]))
            }

            return VerificationTrace(
                kind: .liveness,
                propertyName: prop.name,
                steps: steps,
                loopStartIndex: loopStart
            )
        }

        return nil
    }

    /// Shortest edge path between two nodes staying inside `allowed` (empty when `from == to`).
    private func path(from: Int, to: Int, within allowed: Set<Int>, edges: [[Edge]]) -> [Edge] {
        guard from != to else { return [] }
        var cameFrom: [Int: (prev: Int, edge: Edge)] = [:]
        var queue = [from]
        var head = 0
        search: while head < queue.count {
            let u = queue[head]; head += 1
            for e in edges[u] where allowed.contains(e.target) && e.target != from && cameFrom[e.target] == nil {
                cameFrom[e.target] = (u, e)
                if e.target == to { break search }
                queue.append(e.target)
            }
        }
        var out: [Edge] = []
        var cur = to
        while let hop = cameFrom[cur] {
            out.append(hop.edge)
            cur = hop.prev
        }
        return out.reversed()
    }

    private func reachable(from starts: [Int], within allowed: Set<Int>, edges: [[Edge]]) -> Set<Int> {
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

    /// Iterative Tarjan SCC (an explicit stack, so deep graphs cannot overflow the call stack).
    private func tarjan(nodes: Set<Int>, edges: [[Edge]]) -> [Set<Int>] {
        var nextIndex = 0
        var indices: [Int: Int] = [:]
        var low: [Int: Int] = [:]
        var onStack: Set<Int> = []
        var stack: [Int] = []
        var out: [Set<Int>] = []
        var frames: [(node: Int, nextEdge: Int)] = []

        func visit(_ v: Int) {
            indices[v] = nextIndex
            low[v] = nextIndex
            nextIndex += 1
            stack.append(v)
            onStack.insert(v)
            frames.append((v, 0))
        }

        for root in nodes.sorted() where indices[root] == nil {
            visit(root)
            while let frame = frames.last {
                let v = frame.node
                if frame.nextEdge < edges[v].count {
                    frames[frames.count - 1].nextEdge += 1
                    let w = edges[v][frame.nextEdge].target
                    guard nodes.contains(w) else { continue }
                    if let wIndex = indices[w] {
                        if onStack.contains(w) {
                            low[v] = min(low[v, default: wIndex], wIndex)
                        }
                    } else {
                        visit(w)
                    }
                } else {
                    frames.removeLast()
                    let vLow = low[v, default: 0]
                    if let parentNode = frames.last?.node {
                        low[parentNode] = min(low[parentNode, default: vLow], vLow)
                    }
                    if vLow == indices[v] {
                        var comp: Set<Int> = []
                        while let w = stack.popLast() {
                            onStack.remove(w)
                            comp.insert(w)
                            if w == v { break }
                        }
                        out.append(comp)
                    }
                }
            }
        }
        return out
    }
}
